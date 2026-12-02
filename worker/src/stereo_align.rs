//! Stereo channel alignment ("azimuth"): one inter-channel delay per file,
//! measured and undone (task #151, issue #164).
//!
//! A mono recording carried on two channels (VHS linear audio, a mono film
//! transferred to stereo) whose heads are slightly out of line has one channel
//! a fraction of a millisecond late. Mixed to mono, that comb-filters the top
//! octave; played as stereo, the image smears. This module:
//!
//! 1. **Measures** the right channel's lag against the left with a
//!    generalised cross-correlation ([`Gcc`]): cathar 0.8.0's GCC-PHAT
//!    (`estimate_lag_with_method(.., LagMethod::GccPhat)`, `src/align.rs`,
//!    ported; [`gcc_phat_lag`] is it bit for bit), with each frequency bin
//!    weighted by the channels' coherence there ([`Weight::Coherence`])
//!    instead of equally: on tape, the bins above the programme hold only
//!    hiss, different in each channel, and PHAT's equal weights lost the
//!    peak under them. Once per [`BLOCK_FRAMES`] block of a window from the
//!    middle of the sound ([`block_lags`]); cathar reads only the first 2^17
//!    samples of whatever it is given and reports no confidence, so the
//!    blocks are ours, and [`skew_decision`] trusts the lag only when enough
//!    blocks are alike over a wide band and agree on it.
//! 2. **Applies** it with a Kaiser-windowed sinc fractional delay
//!    ([`FractionalDelay`]), streamed in blocks ([`align_blocks`]): the left
//!    channel is copied bit for bit, the right advanced by the lag. Never
//!    cathar's `shift_fractional` / `azimuth_correct*`: they interpolate
//!    linearly, about −4 dB at 20 kHz (docs/reports/issue-164-audio-restoration-candidates).
//!
//! Opt-in only: a spaced-microphone stereo recording has a real delay between
//! its channels, and nothing here can tell it from a skewed mono one.
//!
//! The lag estimate is ported from cathar 0.8.0 (crates.io;
//! https://github.com/vbasky/cathar, tag v0.8.0, `crates/cathar/src/align.rs`),
//! licensed MIT OR Apache-2.0, used here under the MIT licence:
//!
//! ```text
//! MIT License
//!
//! Copyright (c) The cathar Authors
//!
//! Permission is hereby granted, free of charge, to any person obtaining a copy
//! of this software and associated documentation files (the "Software"), to deal
//! in the Software without restriction, including without limitation the rights
//! to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//! copies of the Software, and to permit persons to whom the Software is
//! furnished to do so, subject to the following conditions:
//!
//! The above copyright notice and this permission notice shall be included in all
//! copies or substantial portions of the Software.
//!
//! THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//! IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//! FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//! AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//! LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//! OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//! SOFTWARE.
//! ```

use std::io::{Read, Seek, SeekFrom, Write};

use anyhow::{Context, Result};
use rustfft::num_complex::Complex;
use rustfft::FftPlanner;

/// How much sound is measured, from the middle of the output window.
pub const ANALYSIS_SECONDS: f64 = 120.0;
/// The measuring block: one GCC-PHAT lag each. Below cathar's 2^17 window
/// cap, so each call reads the whole block (1.4 s at 48 kHz).
pub const BLOCK_FRAMES: usize = 1 << 16;
/// The search limit either way, and so the largest delay corrected.
pub const SEARCH_MS: f32 = 3.0;
/// A block quieter than this on either channel is not measured.
pub const MIN_BLOCK_DB: f64 = -50.0;
/// At least this many measured blocks…
pub const MIN_BLOCKS: usize = 8;
/// …of which this share must lie within [`AGREE_SAMPLES`] of their median.
pub const AGREE_SHARE: f64 = 0.6;
pub const AGREE_SAMPLES: f64 = 0.25;
/// The coherence estimate's frame (Hann, half overlap) within a block.
pub const COHERENCE_FRAME: usize = 4096;
/// A block is measured only where the channels are alike over this much
/// bandwidth (bins with magnitude-squared coherence above
/// [`COHERENT_BIN`]): a lone tone, a pause with only hiss, or unrelated
/// channels have next to none.
pub const MIN_COHERENT_HZ: f32 = 500.0;
pub const COHERENT_BIN: f64 = 0.5;
/// A median lag below this is "already aligned".
pub const MIN_SAMPLES: f64 = 0.05;

/// The delay kernel: taps either side of the output position, and the Kaiser
/// window's β.
pub const HALF_TAPS: usize = 64;
pub const KAISER_BETA: f64 = 9.0;

/// The streaming block, in frames.
pub const APPLY_BLOCK_FRAMES: usize = 1 << 16;

/// How a cross-spectrum's bins are weighted before the inverse FFT.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Weight {
    /// cathar's PHAT: every bin to unit magnitude. Kept as the oracle for the
    /// port; the worker does not use it: on band-limited tape sound with
    /// hiss, the bins above the programme are hiss alone, independent in the
    /// two channels, and at equal weight they bury the peak (report, part E).
    Phat,
    /// PHAT scaled by the bin's coherence, γ²/(1 − γ²) (the
    /// Hannan–Thomson / maximum-likelihood weight): bins where the channels
    /// agree count, bins of independent hiss next to nothing.
    Coherence,
}

/// A generalised cross-correlation of two channels: cathar's
/// `estimate_lag_gcc_phat` up to its peak search (Hann window, zero-padded
/// FFT, the cross-spectrum `Y·conj(X)`, inverse FFT), with its weight a
/// choice. Reads at most 2^17 samples.
pub struct Gcc {
    corr: Vec<f32>,
    max_lag: isize,
    /// Hz of bandwidth with coherence above [`COHERENT_BIN`]
    /// ([`Weight::Coherence`] only; 0 for PHAT).
    pub coherent_hz: f32,
}

/// Magnitude-squared coherence per bin of a [`COHERENCE_FRAME`] FFT, from
/// Hann frames at half overlap (Welch), or `None` with fewer than 4 frames.
fn coherence(x: &[f32], y: &[f32], planner: &mut FftPlanner<f32>) -> Option<Vec<f64>> {
    let k = COHERENCE_FRAME;
    let n = x.len().min(y.len());
    if n < k * 5 / 2 {
        return None;
    }
    let fft = planner.plan_fft_forward(k);
    let w: Vec<f32> = (0..k).map(|i| 0.5 - 0.5 * (2.0 * std::f32::consts::PI * i as f32 / k as f32).cos()).collect();
    let bins = k / 2 + 1;
    let (mut sxy, mut sxx, mut syy) =
        (vec![Complex::new(0.0f64, 0.0); bins], vec![0.0f64; bins], vec![0.0f64; bins]);
    let mut a = vec![Complex::new(0.0f32, 0.0); k];
    let mut b = vec![Complex::new(0.0f32, 0.0); k];
    let mut start = 0;
    while start + k <= n {
        for i in 0..k {
            a[i] = Complex::new(x[start + i] * w[i], 0.0);
            b[i] = Complex::new(y[start + i] * w[i], 0.0);
        }
        fft.process(&mut a);
        fft.process(&mut b);
        for j in 0..bins {
            let (p, q) = (Complex::new(a[j].re as f64, a[j].im as f64), Complex::new(b[j].re as f64, b[j].im as f64));
            sxy[j] += q * p.conj();
            sxx[j] += p.norm_sqr();
            syy[j] += q.norm_sqr();
        }
        start += k / 2;
    }
    Some((0..bins).map(|j| (sxy[j].norm_sqr() / (sxx[j] * syy[j] + 1e-30)).clamp(0.0, 1.0)).collect())
}

impl Gcc {
    pub fn new(reference: &[f32], signal: &[f32], sample_rate: u32, max_ms: f32, weight: Weight) -> Option<Self> {
        const WINDOW_CAP: usize = 1 << 17;
        let n = reference.len().min(signal.len());
        if n < 16 || sample_rate == 0 {
            return None;
        }
        let max_lag = (((max_ms / 1000.0) * sample_rate as f32) as isize).max(1);
        let win = n.min(WINDOW_CAP);

        let mut n_fft = 1usize;
        while n_fft < 2 * win {
            n_fft <<= 1;
        }
        let mut planner = FftPlanner::<f32>::new();
        let coh = match weight {
            Weight::Phat => None,
            Weight::Coherence => Some(coherence(&reference[..win], &signal[..win], &mut planner)?),
        };
        let fft = planner.plan_fft_forward(n_fft);
        let ifft = planner.plan_fft_inverse(n_fft);

        let mut x = vec![Complex::new(0.0, 0.0); n_fft];
        let mut y = vec![Complex::new(0.0, 0.0); n_fft];
        for i in 0..win {
            let w = 0.5
                - 0.5 * (2.0 * std::f32::consts::PI * i as f32 / (win.saturating_sub(1).max(1) as f32)).cos();
            x[i] = Complex::new(reference[i] * w, 0.0);
            y[i] = Complex::new(signal[i] * w, 0.0);
        }
        fft.process(&mut x);
        fft.process(&mut y);
        // The coherence at bin i of the long FFT, interpolated from the
        // short one's (both from 0 to Nyquist, mirrored above it).
        let gamma = |i: usize| -> f64 {
            let c = coh.as_ref().unwrap();
            let fr = i.min(n_fft - i) as f64 / n_fft as f64 * COHERENCE_FRAME as f64;
            let j = (fr.floor() as usize).min(c.len() - 1);
            let t = fr - j as f64;
            c[j] * (1.0 - t) + c[(j + 1).min(c.len() - 1)] * t
        };
        for i in 0..n_fft {
            let mut r = y[i] * x[i].conj();
            let mag = r.norm();
            r = if mag > 1e-12 { r / mag } else { Complex::new(0.0, 0.0) };
            if coh.is_some() {
                let g = gamma(i);
                r *= (g / (1.0 - g).max(1e-4)).min(1e4) as f32;
            }
            x[i] = r;
        }
        ifft.process(&mut x);
        let coherent_hz = coh.map_or(0.0, |c| {
            c.iter().filter(|g| **g > COHERENT_BIN).count() as f32 * sample_rate as f32 / COHERENCE_FRAME as f32
        });
        Some(Self { corr: x.iter().map(|c| c.re).collect(), max_lag, coherent_hz })
    }

    /// The correlation at a whole lag (circular, as cathar reads it; rustfft
    /// does not normalise).
    pub fn at(&self, lag: isize) -> f32 {
        let n = self.corr.len() as isize;
        self.corr[lag.rem_euclid(n) as usize]
    }

    /// cathar's answer: the argmax within the search, refined by a parabola
    /// through it and its neighbours.
    pub fn cathar_lag(&self) -> f32 {
        peak_lag(self.max_lag, |l| self.at(l))
    }

    /// The peak of the band-limited correlation: cathar's parabola biases a
    /// sharp peak by up to ~0.15 samples (PHAT: 14.3 reads 14.18), so the peak is
    /// found again on the correlation interpolated with the delay kernel.
    pub fn lag(&self) -> f64 {
        let p = self.cathar_lag() as f64;
        let value = |t: f64| -> f64 {
            let base = t.floor();
            FractionalDelay::new(t - base).at(base as isize, |i| self.at(i)) as f64
        };
        // Golden-section search either side of the parabola's answer.
        let (mut a, mut b) = (p - 0.5, p + 0.5);
        let g = (5f64.sqrt() - 1.0) / 2.0;
        let mut c = b - g * (b - a);
        let mut d = a + g * (b - a);
        let (mut fc, mut fd) = (value(c), value(d));
        for _ in 0..40 {
            if fc > fd {
                b = d;
                d = c;
                fd = fc;
                c = b - g * (b - a);
                fc = value(c);
            } else {
                a = c;
                c = d;
                fc = fd;
                d = a + g * (b - a);
                fd = value(d);
            }
        }
        0.5 * (a + b)
    }

    /// The correlation's height at the lag found, over the FFT length (for
    /// PHAT: near 1 for a pure delay of a full-band signal, near 0 for
    /// unrelated channels).
    pub fn peak(&self) -> f32 {
        self.at(self.cathar_lag().round() as isize) / self.corr.len() as f32
    }
}

/// cathar's `estimate_lag_with_method(.., LagMethod::GccPhat)`, bit for bit:
/// the lag by which `signal` must be advanced to best match `reference`,
/// within `±max_ms`. Positive: `signal` is late.
pub fn gcc_phat_lag(reference: &[f32], signal: &[f32], sample_rate: u32, max_ms: f32) -> f32 {
    Gcc::new(reference, signal, sample_rate, max_ms, Weight::Phat).map_or(0.0, |p| p.cathar_lag())
}

/// cathar's `peak_lag`: the argmax within `±max_lag`, refined by a parabola.
fn peak_lag(max_lag: isize, corr: impl Fn(isize) -> f32) -> f32 {
    let mut best = 0isize;
    let mut best_v = f32::MIN;
    for lag in -max_lag..=max_lag {
        let v = corr(lag);
        if v > best_v {
            best_v = v;
            best = lag;
        }
    }
    let (a, b, c) = (corr(best - 1), corr(best), corr(best + 1));
    let denom = a - 2.0 * b + c;
    let delta = if denom.abs() > 1e-12 { 0.5 * (a - c) / denom } else { 0.0 };
    best as f32 + delta.clamp(-1.0, 1.0)
}

fn rms_db(x: &[f32]) -> f64 {
    let s: f64 = x.iter().map(|v| (*v as f64) * (*v as f64)).sum();
    10.0 * (s / x.len().max(1) as f64 + 1e-20).log10()
}

/// One block's measurement.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct BlockLag {
    /// The right channel's lag behind the left, in samples.
    pub lag: f32,
    /// Hz of bandwidth over which the channels are alike ([`Gcc::coherent_hz`]).
    pub coherent_hz: f32,
}

/// One lag per [`BLOCK_FRAMES`] block of an interleaved stereo decode,
/// leaving out blocks quieter than [`MIN_BLOCK_DB`] on either channel and a
/// last block under half the length.
pub fn block_lags(interleaved: &[f32], rate: u32) -> Vec<BlockLag> {
    let frames = interleaved.len() / 2;
    let mut lags = Vec::new();
    let mut start = 0;
    while start + BLOCK_FRAMES / 2 <= frames {
        let end = (start + BLOCK_FRAMES).min(frames);
        let l: Vec<f32> = interleaved[2 * start..2 * end].iter().step_by(2).copied().collect();
        let r: Vec<f32> = interleaved[2 * start + 1..2 * end].iter().step_by(2).copied().collect();
        if rms_db(&l) >= MIN_BLOCK_DB && rms_db(&r) >= MIN_BLOCK_DB {
            if let Some(p) = Gcc::new(&l, &r, rate, SEARCH_MS, Weight::Coherence) {
                lags.push(BlockLag { lag: p.lag() as f32, coherent_hz: p.coherent_hz });
            }
        }
        start = end;
    }
    lags
}

/// Whether to move the right channel, and by how much.
#[derive(Debug, Clone, PartialEq)]
pub enum SkewDecision {
    /// Advance the right channel by this many samples (negative: delay it).
    Apply(f64),
    /// Leave the channels alone, and why.
    Skip(String),
}

impl SkewDecision {
    /// The job-log line.
    pub fn describe(&self, rate: u32) -> String {
        match self {
            SkewDecision::Apply(s) => format!(
                "Stereo alignment: the right channel is {:.3} ms ({:.2} samples) {}; moved into step with the left.",
                s.abs() * 1000.0 / rate.max(1) as f64,
                s.abs(),
                if *s > 0.0 { "late" } else { "early" }
            ),
            SkewDecision::Skip(why) => format!("Stereo alignment: {why}; the channels are left as they are."),
        }
    }
}

fn median(v: &[f64]) -> f64 {
    let mut s = v.to_vec();
    s.sort_by(|a, b| a.total_cmp(b));
    let n = s.len();
    if n % 2 == 1 { s[n / 2] } else { 0.5 * (s[n / 2 - 1] + s[n / 2]) }
}

/// Trust the blocks' lag only when they agree on one, it is inside the
/// search, and it is big enough to matter.
pub fn skew_decision(blocks: &[BlockLag], rate: u32) -> SkewDecision {
    if blocks.len() < MIN_BLOCKS {
        return SkewDecision::Skip(format!(
            "too little sound to measure ({} usable block(s), {MIN_BLOCKS} needed)",
            blocks.len()
        ));
    }
    let lags: Vec<f64> =
        blocks.iter().filter(|b| b.coherent_hz >= MIN_COHERENT_HZ).map(|b| b.lag as f64).collect();
    if lags.len() < MIN_BLOCKS {
        return SkewDecision::Skip(format!(
            "the channels are alike over too narrow a band to measure one delay ({} of {} blocks), \
             as with unrelated channels, a steady tone or hiss alone",
            lags.len(),
            blocks.len()
        ));
    }
    let m = median(&lags);
    let agree = lags.iter().filter(|v| (*v - m).abs() <= AGREE_SAMPLES).count() as f64 / lags.len() as f64;
    if agree < AGREE_SHARE {
        return SkewDecision::Skip(format!(
            "the channels don't agree on one delay ({:.0}% of blocks within {AGREE_SAMPLES} samples of the median), \
             as in real stereo or channels too different to align",
            agree * 100.0
        ));
    }
    let limit = ((SEARCH_MS / 1000.0) * rate as f32) as f64;
    if m.abs() >= limit - 1.0 {
        return SkewDecision::Skip(format!(
            "the best match is at the search limit ({SEARCH_MS} ms), which is not a head-alignment fault"
        ));
    }
    if m.abs() < MIN_SAMPLES {
        return SkewDecision::Skip(format!("already aligned ({m:.3} samples)"));
    }
    SkewDecision::Apply(m)
}

/// The zeroth-order modified Bessel function, by its series.
fn bessel_i0(x: f64) -> f64 {
    let mut sum = 1.0;
    let mut term = 1.0;
    let q = x * x / 4.0;
    for k in 1..200 {
        term *= q / (k * k) as f64;
        sum += term;
        if term < sum * 1e-17 {
            break;
        }
    }
    sum
}

/// Reading a channel at `n + lag`: an integer index offset and, for a
/// fractional lag, a windowed-sinc kernel over taps `-(HALF-1)..=HALF`.
#[derive(Debug, Clone)]
pub struct FractionalDelay {
    pub int: isize,
    /// `None` for a whole-sample lag: a plain copy, bit-exact.
    pub kernel: Option<Vec<f64>>,
}

impl FractionalDelay {
    pub fn new(lag: f64) -> Self {
        let int = lag.floor();
        let frac = lag - int;
        if frac == 0.0 {
            return Self { int: int as isize, kernel: None };
        }
        let half = HALF_TAPS as f64;
        let i0b = bessel_i0(KAISER_BETA);
        let mut k: Vec<f64> = (-(HALF_TAPS as isize) + 1..=HALF_TAPS as isize)
            .map(|t| {
                let x = t as f64 - frac;
                let sinc = if x == 0.0 { 1.0 } else { (std::f64::consts::PI * x).sin() / (std::f64::consts::PI * x) };
                let r = (x / half).clamp(-1.0, 1.0);
                sinc * bessel_i0(KAISER_BETA * (1.0 - r * r).sqrt()) / i0b
            })
            .collect();
        let sum: f64 = k.iter().sum();
        k.iter_mut().for_each(|v| *v /= sum);
        Self { int: int as isize, kernel: Some(k) }
    }

    /// How far either side of `n` the output reads.
    pub fn reach(&self) -> (isize, isize) {
        match self.kernel {
            None => (self.int, self.int),
            Some(_) => (self.int - HALF_TAPS as isize + 1, self.int + HALF_TAPS as isize),
        }
    }

    /// The output at `n`, given `x(i)` for any index (silence outside).
    #[inline]
    fn at(&self, n: isize, x: impl Fn(isize) -> f32) -> f32 {
        match &self.kernel {
            None => x(n + self.int),
            Some(k) => {
                let base = n + self.int - HALF_TAPS as isize + 1;
                let mut acc = 0.0f64;
                for (j, h) in k.iter().enumerate() {
                    acc += *h * x(base + j as isize) as f64;
                }
                acc as f32
            }
        }
    }

    /// A whole channel in memory, advanced by the lag.
    pub fn apply(&self, x: &[f32]) -> Vec<f32> {
        let n = x.len() as isize;
        let get = |i: isize| if i >= 0 && i < n { x[i as usize] } else { 0.0 };
        (0..n).map(|i| self.at(i, get)).collect()
    }
}

/// Advance the right channel of an interleaved stereo f32 track of `frames`
/// frames read from `input` by `delay`, writing the result to `output` in
/// [`APPLY_BLOCK_FRAMES`] blocks; the left channel is copied unchanged.
/// Same frame count in as out. `progress` gets the frames written;
/// `cancelled` is asked between blocks.
pub fn align_blocks<R: Read + Seek, W: Write>(
    input: &mut R,
    frames: usize,
    delay: &FractionalDelay,
    block: usize,
    output: &mut W,
    mut progress: impl FnMut(usize),
    cancelled: impl Fn() -> bool,
) -> Result<()> {
    let block = block.max(1);
    let (lo, hi) = delay.reach();
    let mut raw: Vec<u8> = Vec::new();
    let mut right: Vec<f32> = Vec::new();
    let mut out: Vec<u8> = Vec::with_capacity(block * 8);
    let mut start = 0usize;
    while start < frames {
        if cancelled() {
            anyhow::bail!("Job cancelled");
        }
        let end = (start + block).min(frames);
        // The input this block reads, clamped to the track.
        let a = (start as isize + lo).clamp(0, frames as isize) as usize;
        let b = (end as isize - 1 + hi + 1).clamp(0, frames as isize) as usize;
        let (ra, rb) = (a.min(start), b.max(end));
        raw.resize((rb - ra) * 8, 0);
        input.seek(SeekFrom::Start((ra * 8) as u64))?;
        input.read_exact(&mut raw).context("reading the track for stereo alignment")?;
        let sample = |i: usize, c: usize| {
            let o = (i * 2 + c) * 4;
            f32::from_le_bytes([raw[o], raw[o + 1], raw[o + 2], raw[o + 3]])
        };
        right.clear();
        right.extend((0..rb - ra).map(|i| sample(i, 1)));
        let get = |i: isize| {
            if i >= a as isize && i < b as isize { right[(i as usize) - ra] } else { 0.0 }
        };
        out.clear();
        for n in start..end {
            out.extend_from_slice(&sample(n - ra, 0).to_le_bytes());
            out.extend_from_slice(&delay.at(n as isize, get).to_le_bytes());
        }
        output.write_all(&out).context("writing the aligned track")?;
        progress(end);
        start = end;
    }
    output.flush()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Deterministic white noise.
    fn noise(n: usize, seed: u64) -> Vec<f32> {
        let mut s = seed | 1;
        (0..n)
            .map(|_| {
                s ^= s << 13;
                s ^= s >> 7;
                s ^= s << 17;
                ((s >> 11) as f64 / (1u64 << 53) as f64 * 2.0 - 1.0) as f32 * 0.3
            })
            .collect()
    }

    /// A long-sinc reference delay (Blackman window, 384 taps either side):
    /// `x` read at `n - d`, i.e. delayed by `d` samples.
    fn reference_delay(x: &[f32], d: f64) -> Vec<f32> {
        // Long enough to be exact where the tests look; short enough for a
        // debug build.
        let half = 384isize;
        let n = x.len() as isize;
        (0..n)
            .map(|i| {
                let mut acc = 0.0f64;
                let centre = i as f64 - d;
                let c0 = centre.floor() as isize;
                for j in (c0 - half + 1)..=(c0 + half) {
                    if j < 0 || j >= n {
                        continue;
                    }
                    let t = centre - j as f64;
                    let sinc = if t == 0.0 { 1.0 } else { (std::f64::consts::PI * t).sin() / (std::f64::consts::PI * t) };
                    let u = (t / half as f64 + 1.0) / 2.0;
                    let w = 0.42 - 0.5 * (2.0 * std::f64::consts::PI * u).cos() + 0.08 * (4.0 * std::f64::consts::PI * u).cos();
                    acc += sinc * w.max(0.0) * x[j as usize] as f64;
                }
                acc as f32
            })
            .collect()
    }

    /// Noise low-passed at 18 kHz (48 kHz rate), as programme is: the
    /// kernel and the reference delay both roll off above ~22 kHz, so
    /// full-band noise would measure the top band, not the alignment.
    fn programme(n: usize, seed: u64) -> Vec<f32> {
        lowpassed(n, seed, 18_000.0)
    }

    fn lowpassed(n: usize, seed: u64, cutoff: f64) -> Vec<f32> {
        let x = noise(n + 512, seed);
        let fc = cutoff / 48_000.0;
        let h: Vec<f64> = (-255i32..=255)
            .map(|t| {
                let t = t as f64;
                let sinc = if t == 0.0 { 2.0 * fc } else { (2.0 * std::f64::consts::PI * fc * t).sin() / (std::f64::consts::PI * t) };
                let w = 0.42 + 0.5 * (std::f64::consts::PI * t / 256.0).cos() + 0.08 * (2.0 * std::f64::consts::PI * t / 256.0).cos();
                sinc * w
            })
            .collect();
        (0..n).map(|i| h.iter().enumerate().map(|(j, c)| c * x[i + j] as f64).sum::<f64>() as f32).collect()
    }

    fn interleave(l: &[f32], r: &[f32]) -> Vec<f32> {
        l.iter().zip(r).flat_map(|(a, b)| [*a, *b]).collect()
    }

    fn stream(l: &[f32], r: &[f32], lag: f64, block: usize) -> (Vec<f32>, Vec<f32>) {
        let bytes: Vec<u8> = interleave(l, r).iter().flat_map(|v| v.to_le_bytes()).collect();
        let mut out = Vec::new();
        align_blocks(&mut std::io::Cursor::new(bytes), l.len(), &FractionalDelay::new(lag), block, &mut out, |_| {}, || false)
            .unwrap();
        let s: Vec<f32> = out.chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])).collect();
        (s.iter().step_by(2).copied().collect(), s.iter().skip(1).step_by(2).copied().collect())
    }

    #[test]
    fn the_port_measures_what_cathar_measures() {
        for (d, seed) in [(14.3, 1u64), (-6.7, 2), (0.0, 3), (40.5, 4), (2.25, 5)] {
            let x = noise(BLOCK_FRAMES, seed);
            let y = reference_delay(&x, d);
            let ours = gcc_phat_lag(&x, &y, 48_000, SEARCH_MS);
            let theirs = cathar::estimate_lag_with_method(&x, &y, 48_000, SEARCH_MS, cathar::LagMethod::GccPhat);
            assert_eq!(ours.to_bits(), theirs.to_bits(), "delay {d}");
        }
        // Past the window cap, both read the first 2^17 samples only.
        let x = noise(3 << 16, 9);
        let y = reference_delay(&x, 3.4);
        assert_eq!(
            gcc_phat_lag(&x, &y, 44_100, SEARCH_MS).to_bits(),
            cathar::estimate_lag_with_method(&x, &y, 44_100, SEARCH_MS, cathar::LagMethod::GccPhat).to_bits()
        );
    }

    #[test]
    fn a_late_right_channel_reads_positive() {
        let x = noise(BLOCK_FRAMES, 7);
        let late = reference_delay(&x, 14.3);
        let p = Gcc::new(&x, &late, 48_000, SEARCH_MS, Weight::Phat).unwrap();
        // cathar's parabola reads 14.18; the interpolated peak, 14.3.
        assert!((p.cathar_lag() - 14.3).abs() < 0.2, "{}", p.cathar_lag());
        assert!((p.lag() - 14.3).abs() < 0.01, "{}", p.lag());
        assert!(p.peak() > 0.5, "{}", p.peak());
        let p = Gcc::new(&late, &x, 48_000, SEARCH_MS, Weight::Phat).unwrap();
        assert!((p.lag() + 14.3).abs() < 0.01, "{}", p.lag());
        // Unrelated channels: a low peak.
        let peak = Gcc::new(&x, &noise(BLOCK_FRAMES, 8), 48_000, SEARCH_MS, Weight::Phat).unwrap().peak();
        assert!(peak < 0.05, "{peak}");
    }

    #[test]
    fn block_lags_skip_quiet_blocks_and_a_short_tail() {
        let n = BLOCK_FRAMES * 3 + BLOCK_FRAMES / 3;
        let mut l = noise(n, 11);
        // The second block is silent.
        l[BLOCK_FRAMES..2 * BLOCK_FRAMES].iter_mut().for_each(|v| *v = 0.0);
        let r = reference_delay(&l, 5.5);
        let lags = block_lags(&interleave(&l, &r), 48_000);
        assert_eq!(lags.len(), 2, "{lags:?}");
        assert!(lags.iter().all(|b| (b.lag - 5.5).abs() < 0.1 && b.coherent_hz > 20_000.0), "{lags:?}");
    }

    /// Tape sound: the programme only below 4 kHz, independent hiss 30 dB
    /// under it in each channel. PHAT weighs the hiss-only bins as much as
    /// the programme's and loses the peak; the coherence weight finds it.
    #[test]
    fn the_coherence_weight_finds_a_skew_under_hiss() {
        let n = BLOCK_FRAMES;
        let prog = lowpassed(n, 51, 4000.0);
        let late = reference_delay(&prog, 14.3);
        let level = (prog.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / n as f64).sqrt() as f32;
        let hiss = |seed| noise(n, seed).into_iter().map(|v| v * level * 0.0316 / 0.173).collect::<Vec<f32>>();
        let (h1, h2) = (hiss(57), hiss(59));
        let l: Vec<f32> = prog.iter().zip(&h1).map(|(a, b)| a + b).collect();
        let r: Vec<f32> = late.iter().zip(&h2).map(|(a, b)| a + b).collect();
        let c = Gcc::new(&l, &r, 48_000, SEARCH_MS, Weight::Coherence).unwrap();
        assert!((c.lag() - 14.3).abs() < 0.05, "coherence: {}", c.lag());
        assert!(c.coherent_hz > 2500.0 && c.coherent_hz < 4500.0, "{}", c.coherent_hz);
        let p = Gcc::new(&l, &r, 48_000, SEARCH_MS, Weight::Phat).unwrap();
        eprintln!("PHAT under hiss: {} (coherence {})", p.lag(), c.lag());
        // Unrelated channels and a lone tone are alike over next to no band.
        let other = noise(n, 61);
        assert!(Gcc::new(&l, &other, 48_000, SEARCH_MS, Weight::Coherence).unwrap().coherent_hz < 100.0);
        let tone: Vec<f32> = (0..n).map(|i| (i as f32 * 2.0 * std::f32::consts::PI * 1000.0 / 48_000.0).sin() * 0.3).collect();
        let tone_late = reference_delay(&tone, 14.3);
        // On tape a tone comes with hiss of its own in each channel.
        let tone: Vec<f32> = tone.iter().zip(&h1).map(|(a, b)| a + b).collect();
        let tone_late: Vec<f32> = tone_late.iter().zip(&h2).map(|(a, b)| a + b).collect();
        let t = Gcc::new(&tone, &tone_late, 48_000, SEARCH_MS, Weight::Coherence).unwrap();
        assert!(t.coherent_hz < MIN_COHERENT_HZ, "{}", t.coherent_hz);
    }

    #[test]
    fn the_decision_table() {
        let strong = |v: &[f32]| -> Vec<BlockLag> { v.iter().map(|&lag| BlockLag { lag, coherent_hz: 10_000.0 }).collect() };
        let agree = |v: f32| strong(&[v; 10]);
        assert!(matches!(skew_decision(&agree(14.3)[..7], 48_000), SkewDecision::Skip(w) if w.contains("too little")));
        assert_eq!(skew_decision(&agree(14.3), 48_000), SkewDecision::Apply(14.300000190734863));
        assert_eq!(skew_decision(&agree(-3.0), 48_000), SkewDecision::Apply(-3.0));
        assert!(matches!(skew_decision(&agree(0.02), 48_000), SkewDecision::Skip(w) if w.contains("already aligned")));
        assert!(matches!(skew_decision(&agree(143.5), 48_000), SkewDecision::Skip(w) if w.contains("search limit")));
        assert!(matches!(skew_decision(&agree(-143.0), 48_000), SkewDecision::Skip(w) if w.contains("search limit")));
        // 6 of 10 agree: applied; 5 of 10: not.
        let mut v = vec![2.0f32; 6];
        v.extend([30.0, -40.0, 90.0, -7.0]);
        assert!(matches!(skew_decision(&strong(&v), 48_000), SkewDecision::Apply(_)));
        let mut v = vec![2.0f32; 5];
        v.extend([30.0, -40.0, 90.0, -7.0, 60.0]);
        assert!(matches!(skew_decision(&strong(&v), 48_000), SkewDecision::Skip(w) if w.contains("don't agree")));
        // Weak blocks don't count: 7 strong of 10 is too few, and the weak
        // ones' lags (a tone's wrong period) don't outvote the strong.
        let mut b = agree(3.0);
        b.iter_mut().take(3).for_each(|x| *x = BlockLag { lag: 40.0, coherent_hz: MIN_COHERENT_HZ / 2.0 });
        assert!(matches!(skew_decision(&b, 48_000), SkewDecision::Skip(w) if w.contains("too narrow a band") && w.contains("7 of 10")));
        let mut b = agree(3.0);
        b.extend(vec![BlockLag { lag: 40.0, coherent_hz: 0.0 }; 20]);
        assert_eq!(skew_decision(&b, 48_000), SkewDecision::Apply(3.0));
        assert!(SkewDecision::Apply(14.3).describe(48_000).contains("0.298 ms (14.30 samples) late"));
        assert!(SkewDecision::Apply(-4.41).describe(44_100).contains("0.100 ms (4.41 samples) early"));
    }

    #[test]
    fn a_whole_sample_lag_is_an_exact_copy() {
        let x = noise(5000, 3);
        let y = FractionalDelay::new(7.0).apply(&x);
        assert_eq!(&y[..5000 - 7], &x[7..]);
        assert!(y[5000 - 7..].iter().all(|v| *v == 0.0));
        let y = FractionalDelay::new(-3.0).apply(&x);
        assert_eq!(&y[3..], &x[..5000 - 3]);
        assert_eq!(FractionalDelay::new(0.0).apply(&x), x);
    }

    #[test]
    fn streaming_equals_the_whole_buffer() {
        let l = noise(9001, 21);
        let r = noise(9001, 22);
        for lag in [14.3, -6.71, 0.5, 9.0, 0.0] {
            let whole = FractionalDelay::new(lag).apply(&r);
            for block in [1usize, 7, 127, 4096, 9001, 1 << 16] {
                let (ol, or) = stream(&l, &r, lag, block);
                assert_eq!(ol, l, "left, lag {lag} block {block}");
                assert_eq!(or, whole, "right, lag {lag} block {block}");
            }
        }
    }

    #[test]
    fn measuring_and_applying_undoes_a_skew() {
        let n = BLOCK_FRAMES * 10;
        let l = programme(n, 31);
        let r = reference_delay(&l, 14.3);
        let lags = block_lags(&interleave(&l, &r), 48_000);
        let SkewDecision::Apply(m) = skew_decision(&lags, 48_000) else { panic!("{lags:?}") };
        let fixed = FractionalDelay::new(m).apply(&r);
        let rest = Gcc::new(&l[..BLOCK_FRAMES], &fixed[..BLOCK_FRAMES], 48_000, SEARCH_MS, Weight::Coherence).unwrap().lag();
        assert!((m - 14.3).abs() < 0.02, "measured {m}");
        assert!(rest.abs() < 0.02, "left over {rest}, measured {m}");
        // SI-SDR of the fixed right against the left, away from the edges.
        let (a, b) = (&l[1000..n - 1000], &fixed[1000..n - 1000]);
        let dot: f64 = a.iter().zip(b).map(|(x, y)| *x as f64 * *y as f64).sum();
        let ee: f64 = a.iter().map(|x| (*x as f64).powi(2)).sum();
        let s = dot / ee;
        let err: f64 = a.iter().zip(b).map(|(x, y)| (*y as f64 - s * *x as f64).powi(2)).sum();
        let sdr = 10.0 * (s * s * ee / err).log10();
        eprintln!("measured {m:.4}, SI-SDR {sdr:.1} dB");
        assert!(sdr > 60.0, "SI-SDR {sdr:.1} dB");
    }

    /// The kernel's magnitude at frequency `f` (Hz) for a lag's fraction.
    fn response_db(frac: f64, f: f64, rate: f64) -> f64 {
        let k = FractionalDelay::new(frac).kernel.unwrap();
        let w = 2.0 * std::f64::consts::PI * f / rate;
        let (mut re, mut im) = (0.0, 0.0);
        for (j, h) in k.iter().enumerate() {
            let t = j as f64 - (HALF_TAPS as f64 - 1.0);
            re += h * (w * t).cos();
            im += h * (w * t).sin();
        }
        20.0 * (re * re + im * im).sqrt().log10()
    }

    #[test]
    fn the_kernel_is_flat_to_20_khz() {
        for (rate, limit_db) in [(48_000.0, 0.01), (44_100.0, 0.5)] {
            let mut worst: f64 = 0.0;
            for frac in [0.1, 0.25, 0.5, 0.75, 0.9] {
                for f in (0..=40).map(|i| i as f64 * 500.0) {
                    worst = worst.max(response_db(frac, f, rate).abs());
                }
            }
            eprintln!("rate {rate}: worst {worst:.4} dB to 20 kHz");
            assert!(worst < limit_db, "rate {rate}: {worst} dB");
        }
    }

    #[test]
    fn it_is_deterministic() {
        let l = noise(20_000, 41);
        let r = noise(20_000, 42);
        assert_eq!(stream(&l, &r, 3.3, 4096), stream(&l, &r, 3.3, 4096));
    }
}
