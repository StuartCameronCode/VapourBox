//! Tracking hum removal: cathar's adaptive de-hum, decided on the whole track
//! and applied in blocks (task #150, issue #164).
//!
//! The algorithm is cathar 0.8.0's `dehum_adaptive` (`src/adehum.rs`), ported
//! here because cathar exposes it only as one call over a whole channel in
//! memory (~46 MB a minute of stereo, so 5–7 GB for a 2-hour capture), and
//! calling it on chunks re-decides per chunk: on music that left 2.9–4.4 dB
//! more hum (docs/reports/issue-164-audio-restoration-candidates, §5). It has
//! two halves, and each is streamed differently:
//!
//! 1. **The decision** ([`HumAnalyser`]) is made over the whole track, in one
//!    pass with bounded memory: 50 vs 60 Hz from the Welch mean spectrum, then
//!    each harmonic placed from the quietest second's spectrum. Both are sums
//!    and an argmin over windows, computed here in the same order as cathar,
//!    so the decision is cathar's exactly.
//! 2. **The canceller** ([`cancel_blocks`]) demodulates each line, low-passes
//!    it forward and backward (τ ≈ 80 ms), caps it over a running level
//!    (τ ≈ 0.32 s) and subtracts it. It runs on blocks read with
//!    [`MARGIN_SECONDS`] of context either side, so the filters' start-up
//!    differs from the whole-file run by e^-31 or less where it is kept, and
//!    the carrier phase is carried across blocks with cathar's own
//!    accumulator. `cathar::dehum_adaptive` is this module's oracle in its
//!    tests (a pinned dev-dependency).
//!
//! What it does: mains hum (50 or 60 Hz and up to [`HARMONICS`] harmonics),
//! each line gated on standing out of its neighbourhood, so sound without
//! hum is returned byte-identical. No delay, no length change.
//!
//! Ported from cathar 0.8.0 (crates.io; https://github.com/vbasky/cathar,
//! tag v0.8.0, `crates/cathar/src/adehum.rs`), licensed MIT OR Apache-2.0,
//! used here under the MIT licence:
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

use anyhow::{bail, Context, Result};
use realfft::RealFftPlanner;

/// How many harmonics are evaluated (each gated on standing out): cathar's
/// `vhs` chain default, and what the #164 probe measured.
pub const HARMONICS: usize = 8;

/// The canceller's block, and the context read on either side of it. The
/// low-pass settles in ~80 ms and the cap in ~0.32 s; 10 s leaves e^-31.
/// Each block costs (block + 2 margins) of work: 60 s keeps that to 1.33×,
/// at ~4 MB a second of block per channel.
pub const BLOCK_SECONDS: f64 = 60.0;
pub const MARGIN_SECONDS: f64 = 10.0;

// cathar's constants, unchanged.
const HUM_MIN_EXCESS_DB: f32 = 6.0;
const HARMONIC_MIN_EXCESS_DB: f32 = 3.0;
const EXTENDED_MIN_EXCESS_DB: f32 = 6.0;
const BANDWIDTH_BASE_HZ: f32 = 2.0;
const BANDWIDTH_SLOPE_HZ: f32 = 0.5;
const BANDWIDTH_MAX_HZ: f32 = 5.0;
const MAX_REFINE_HZ: f32 = 0.5;
const CAP_DB: f32 = 6.0;
const CAP_WINDOW_S: f32 = 2.0;
const MAINS_HARMONICS: usize = 8;
const LINE_SEARCH_HZ: f32 = 8.0;

/// One hum line to cancel.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HumLine {
    /// 1 for the fundamental.
    pub harmonic: usize,
    pub freq_hz: f64,
    pub bandwidth_hz: f32,
}

/// What was decided for one channel.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ChannelHum {
    /// The mains frequency the lines were placed from (50 or 60), or `None`
    /// when no hum stands out.
    pub mains_hz: Option<f32>,
    /// The lines cancelled, in order; empty when nothing is done.
    pub lines: Vec<HumLine>,
}

/// The decision for every channel of a track.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct HumDecision {
    pub channels: Vec<ChannelHum>,
}

impl HumDecision {
    /// Whether any channel has a line to cancel.
    pub fn removes_anything(&self) -> bool {
        self.channels.iter().any(|c| !c.lines.is_empty())
    }

    /// One line for the job log.
    pub fn describe(&self) -> String {
        if !self.removes_anything() {
            return "Hum removal (tracking): no mains hum stands out, so the sound is left as it is.".into();
        }
        let names = ["left", "right"];
        let per: Vec<String> = self
            .channels
            .iter()
            .enumerate()
            .map(|(i, c)| {
                let name = if self.channels.len() == 2 {
                    names[i].to_string()
                } else if self.channels.len() == 1 {
                    "mono".to_string()
                } else {
                    format!("channel {}", i + 1)
                };
                match (c.mains_hz, c.lines.is_empty()) {
                    (Some(hz), false) => {
                        let h: Vec<String> = c.lines.iter().map(|l| l.harmonic.to_string()).collect();
                        format!("{name}: {hz:.0} Hz, harmonics {}", h.join(", "))
                    }
                    _ => format!("{name}: none"),
                }
            })
            .collect();
        format!("Hum removal (tracking): {}.", per.join("; "))
    }
}

/// Envelope bandwidth of harmonic `h` (1-based), widening with wow.
fn bandwidth_hz(h: usize) -> f32 {
    (BANDWIDTH_BASE_HZ + BANDWIDTH_SLOPE_HZ * (h.saturating_sub(1) as f32)).min(BANDWIDTH_MAX_HZ)
}

/// How far off `h * f0` a line may sit and still be that harmonic.
fn series_tolerance_hz(h: usize) -> f32 {
    0.5 * bandwidth_hz(h)
}

// ---------------------------------------------------------------------------
// The decision, streamed
// ---------------------------------------------------------------------------

struct Spectrum {
    power: Vec<f32>,
    hz_per_bin: f32,
}

impl Spectrum {
    fn bin(&self, hz: f32) -> usize {
        ((hz / self.hz_per_bin).round() as usize).min(self.power.len().saturating_sub(1))
    }
}

/// One channel's running state: the Welch mean spectrum and the quietest
/// window, each from a buffer that keeps only the samples still needed.
struct ChannelAnalyser {
    rate: u32,
    n: usize,
    /// Welch frame length and hop (cathar's `mean_spectrum`).
    fft_len: usize,
    welch_hop: usize,
    hann: Vec<f32>,
    power: Vec<f32>,
    count: usize,
    next_welch: usize,
    /// Quiet window length and hop (cathar's `quiet_spectrum`).
    win: usize,
    quiet_hop: usize,
    next_quiet: usize,
    best_start: usize,
    best_e: f32,
    best: Vec<f32>,
    /// Samples from `buf_start` on.
    buf: Vec<f32>,
    buf_start: usize,
    received: usize,
    r2c: std::sync::Arc<dyn realfft::RealToComplex<f32>>,
    in_buf: Vec<f32>,
    out_buf: Vec<realfft::num_complex::Complex<f32>>,
    /// The whole signal, only when it is too short for a Welch frame
    /// (cathar's single-frame fallback) — under 16384 samples.
    short: Vec<f32>,
}

impl ChannelAnalyser {
    fn new(rate: u32, n: usize) -> Self {
        let mut fft_len = 16384.min(n.next_power_of_two().clamp(4096, 1 << 17));
        if fft_len % 2 == 1 {
            fft_len += 1;
        }
        let sr = rate as usize;
        let win = sr.min(n).max(64);
        let mut planner = RealFftPlanner::<f32>::new();
        let r2c = planner.plan_fft_forward(fft_len);
        let in_buf = r2c.make_input_vec();
        let out_buf = r2c.make_output_vec();
        Self {
            rate,
            n,
            fft_len,
            welch_hop: fft_len / 4,
            hann: hann_window(fft_len),
            power: vec![0.0; fft_len / 2 + 1],
            count: 0,
            next_welch: 0,
            win,
            quiet_hop: 2048.min(win),
            next_quiet: 0,
            best_start: 0,
            best_e: f32::MAX,
            best: Vec::new(),
            buf: Vec::new(),
            buf_start: 0,
            received: 0,
            r2c,
            in_buf,
            out_buf,
            short: Vec::new(),
        }
    }

    fn push(&mut self, samples: &[f32]) {
        if self.n < self.fft_len || self.n < 64 {
            self.short.extend_from_slice(samples);
        }
        self.buf.extend_from_slice(samples);
        self.received += samples.len();
        self.drain();
    }

    fn at(&self, i: usize) -> &[f32] {
        &self.buf[i - self.buf_start..]
    }

    fn drain(&mut self) {
        // Welch frames whose samples have all arrived.
        if self.n >= self.fft_len {
            while self.next_welch + self.fft_len <= self.n && self.next_welch + self.fft_len <= self.received {
                let start = self.next_welch;
                let frame = &self.buf[start - self.buf_start..start - self.buf_start + self.fft_len];
                for (i, v) in self.in_buf.iter_mut().enumerate() {
                    *v = frame[i] * self.hann[i];
                }
                if self.r2c.process(&mut self.in_buf, &mut self.out_buf).is_ok() {
                    for (p, c) in self.power.iter_mut().zip(self.out_buf.iter()) {
                        *p += c.re * c.re + c.im * c.im;
                    }
                    self.count += 1;
                }
                self.next_welch += self.welch_hop;
            }
        }
        // Quiet windows: every start k·hop with start + win <= n.
        if self.n >= 64 {
            while self.next_quiet + self.win <= self.n && self.next_quiet + self.win <= self.received {
                let start = self.next_quiet;
                let e: f32 = self.at(start)[..self.win].iter().map(|v| v * v).sum();
                if e < self.best_e {
                    self.best_e = e;
                    self.best_start = start;
                    self.best = self.at(start)[..self.win].to_vec();
                }
                self.next_quiet += self.quiet_hop;
            }
        }
        // Keep what a pending frame, window or the tail window still needs.
        let tail = self.n.saturating_sub(self.win);
        let keep_from = self
            .next_welch
            .min(self.next_quiet)
            .min(tail)
            .min(self.received);
        if keep_from > self.buf_start {
            self.buf.drain(..keep_from - self.buf_start);
            self.buf_start = keep_from;
        }
    }

    /// cathar's `mean_spectrum`.
    fn mean_spectrum(&mut self) -> Option<Spectrum> {
        let n = self.n;
        if n < 64 || self.rate == 0 {
            return None;
        }
        let fft_len = self.fft_len;
        let mut power = std::mem::take(&mut self.power);
        let mut count = self.count;
        if count == 0 {
            let signal = &self.short;
            self.in_buf.fill(0.0);
            let take = n.min(fft_len);
            if take > 1 {
                let scale = std::f32::consts::PI / (take - 1) as f32;
                for (i, v) in self.in_buf.iter_mut().take(take).enumerate() {
                    let w = 0.5 - 0.5 * (scale * i as f32).cos();
                    *v = signal[i] * w;
                }
            } else {
                self.in_buf[0] = signal[0];
            }
            self.r2c.process(&mut self.in_buf, &mut self.out_buf).ok()?;
            for (p, c) in power.iter_mut().zip(self.out_buf.iter()) {
                *p = c.re * c.re + c.im * c.im;
            }
            count = 1;
        }
        for p in &mut power {
            *p /= count as f32;
        }
        Some(Spectrum { power, hz_per_bin: self.rate as f32 / fft_len as f32 })
    }

    /// cathar's `quiet_spectrum`, from the quietest window kept (and the tail).
    fn quiet_spectrum(&mut self) -> Option<Spectrum> {
        let n = self.n;
        if n < 64 || self.rate == 0 {
            return None;
        }
        let win = self.win;
        let tail = n - win;
        let seg: Vec<f32> = if tail > self.best_start {
            let t = self.at(tail)[..win].to_vec();
            let e: f32 = t.iter().map(|v| v * v).sum();
            if e < self.best_e { t } else { std::mem::take(&mut self.best) }
        } else {
            std::mem::take(&mut self.best)
        };
        let mut fft_len = win.next_power_of_two().clamp(4096, 1 << 17);
        if fft_len % 2 == 1 {
            fft_len += 1;
        }
        let mut planner = RealFftPlanner::<f32>::new();
        let r2c = planner.plan_fft_forward(fft_len);
        let mut in_buf = r2c.make_input_vec();
        let mut out_buf = r2c.make_output_vec();
        in_buf[..win].copy_from_slice(&seg);
        if win > 1 {
            let scale = std::f32::consts::PI / (win - 1) as f32;
            for (i, v) in in_buf[..win].iter_mut().enumerate() {
                let w = 0.5 - 0.5 * (scale * i as f32).cos();
                *v *= w;
            }
        }
        r2c.process(&mut in_buf, &mut out_buf).ok()?;
        let power: Vec<f32> = out_buf.iter().map(|c| c.re * c.re + c.im * c.im).collect();
        Some(Spectrum { power, hz_per_bin: self.rate as f32 / fft_len as f32 })
    }

    /// cathar's `dehum_adaptive` up to the cancellation: which lines to cancel.
    fn decide(mut self, base_freq: f32, num_harmonics: usize) -> ChannelHum {
        if self.n < 64 || self.rate == 0 || num_harmonics == 0 {
            return ChannelHum::default();
        }
        let detected = self.mean_spectrum().and_then(|s| detect_from_mean(&s));
        let nominal = if base_freq <= 0.0 {
            match detected {
                Some(f) => f,
                None => return ChannelHum::default(),
            }
        } else if let Some(f) = detected {
            if (f - base_freq).abs() > 5.0 { f } else { base_freq }
        } else {
            base_freq
        };
        let Some(spec) = self.quiet_spectrum() else {
            return ChannelHum { mains_hz: Some(nominal), lines: Vec::new() };
        };
        let lines = plan_harmonics(&spec, self.rate, nominal, num_harmonics);
        if lines.is_empty() || !lines.iter().any(|l| l.harmonic == 1) {
            return ChannelHum { mains_hz: Some(nominal), lines: Vec::new() };
        }
        let lines = lines
            .into_iter()
            .take_while(|l| l.freq_hz < self.rate as f64 * 0.45)
            .collect();
        ChannelHum { mains_hz: Some(nominal), lines }
    }
}

/// Streams a track (interleaved f32) through the decision.
pub struct HumAnalyser {
    channels: Vec<ChannelAnalyser>,
    scratch: Vec<f32>,
}

impl HumAnalyser {
    /// `frames` is the track's whole length per channel: cathar's frame
    /// sizes depend on it, so it must be known before the first sample.
    pub fn new(channels: usize, rate: u32, frames: usize) -> Self {
        Self {
            channels: (0..channels.max(1)).map(|_| ChannelAnalyser::new(rate, frames)).collect(),
            scratch: Vec::new(),
        }
    }

    /// Feed whole interleaved frames, in order.
    pub fn push_interleaved(&mut self, samples: &[f32]) {
        let ch = self.channels.len();
        for (c, a) in self.channels.iter_mut().enumerate() {
            self.scratch.clear();
            self.scratch.extend(samples.iter().skip(c).step_by(ch).copied());
            a.push(&self.scratch);
        }
    }

    /// The decision. `base_freq` 0 takes 50 vs 60 from the recording; 50 or
    /// 60 is honoured unless the other series is the one present (cathar's
    /// rule).
    pub fn finish(self, base_freq: f32, num_harmonics: usize) -> HumDecision {
        HumDecision {
            channels: self.channels.into_iter().map(|a| a.decide(base_freq, num_harmonics)).collect(),
        }
    }
}

fn detect_from_mean(spec: &Spectrum) -> Option<f32> {
    let e50 = series_excess(spec, 50.0, MAINS_HARMONICS);
    let e60 = series_excess(spec, 60.0, MAINS_HARMONICS);
    if e50 < HUM_MIN_EXCESS_DB && e60 < HUM_MIN_EXCESS_DB {
        return None;
    }
    if e50 >= e60 { Some(50.0) } else { Some(60.0) }
}

fn plan_harmonics(spec: &Spectrum, sample_rate: u32, f0: f32, count: usize) -> Vec<HumLine> {
    let mut core = Vec::new();
    for h in 1..=count.min(MAINS_HARMONICS) {
        if let Some((_hz, excess)) = line_near(spec, h as f32 * f0) {
            if excess >= HARMONIC_MIN_EXCESS_DB {
                core.push(h);
            }
        }
    }
    let Some(refined) = refine_f0(spec, f0, &core) else {
        return Vec::new();
    };
    let mut lines = Vec::new();
    for h in 1..=count {
        let target = h as f32 * refined;
        if target >= sample_rate as f32 * 0.45 {
            break;
        }
        let bar = if h <= MAINS_HARMONICS { HARMONIC_MIN_EXCESS_DB } else { EXTENDED_MIN_EXCESS_DB };
        let Some((hz, excess)) = line_near(spec, target) else {
            continue;
        };
        if excess < bar {
            continue;
        }
        if (hz - target).abs() > series_tolerance_hz(h) {
            continue;
        }
        lines.push(HumLine { harmonic: h, freq_hz: hz as f64, bandwidth_hz: bandwidth_hz(h) });
    }
    lines
}

fn refine_f0(spec: &Spectrum, f0: f32, harmonics: &[usize]) -> Option<f32> {
    if harmonics.is_empty() {
        return Some(f0);
    }
    let search = MAX_REFINE_HZ * 1.5;
    let mut offsets = Vec::with_capacity(harmonics.len());
    for &h in harmonics {
        let target = h as f32 * f0;
        let Some(hz) = peak_hz(spec, target, search * h as f32) else {
            continue;
        };
        offsets.push((hz - target) / h as f32);
    }
    if offsets.is_empty() {
        return Some(f0);
    }
    offsets.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let offset = offsets[offsets.len() / 2];
    if offset.abs() > MAX_REFINE_HZ {
        return None;
    }
    Some(f0 + offset)
}

fn series_excess(spec: &Spectrum, f0: f32, count: usize) -> f32 {
    let mut acc = 0.0;
    let mut n = 0usize;
    for h in 1..=count {
        if let Some((_hz, excess)) = line_near(spec, h as f32 * f0) {
            acc += excess;
            n += 1;
        }
    }
    if n == 0 { 0.0 } else { acc / n as f32 }
}

fn line_near(spec: &Spectrum, hz: f32) -> Option<(f32, f32)> {
    let lo = spec.bin((hz - LINE_SEARCH_HZ).max(spec.hz_per_bin));
    let hi = spec.bin(hz + LINE_SEARCH_HZ).min(spec.power.len());
    if hi <= lo + 2 {
        return None;
    }
    let local = lo
        + spec.power[lo..hi]
            .iter()
            .enumerate()
            .max_by(|a, b| a.1.partial_cmp(b.1).unwrap_or(std::cmp::Ordering::Equal))
            .map(|(i, _)| i)
            .unwrap_or(0);
    if local <= lo || local + 1 >= hi || local + 1 >= spec.power.len() {
        return None;
    }
    let peak = spec.power[local];
    let floor = neighbourhood_floor(spec, local);
    if floor <= 0.0 {
        return None;
    }
    let excess = 10.0 * (peak / floor).log10();
    let found = interpolated_hz(spec, local);
    Some((found, excess))
}

fn peak_hz(spec: &Spectrum, target: f32, search_hz: f32) -> Option<f32> {
    let lo = spec.bin((target - search_hz).max(spec.hz_per_bin));
    let hi = spec.bin(target + search_hz).min(spec.power.len() - 2);
    if hi <= lo {
        return None;
    }
    let peak = (lo..=hi)
        .max_by(|&a, &b| spec.power[a].partial_cmp(&spec.power[b]).unwrap_or(std::cmp::Ordering::Equal))?;
    if peak == 0 || peak + 1 >= spec.power.len() {
        return None;
    }
    Some(interpolated_hz(spec, peak))
}

fn interpolated_hz(spec: &Spectrum, bin: usize) -> f32 {
    let left = (spec.power[bin - 1] + 1e-30).ln();
    let centre = (spec.power[bin] + 1e-30).ln();
    let right = (spec.power[bin + 1] + 1e-30).ln();
    let denom = left - 2.0 * centre + right;
    let shift = if denom >= 0.0 { 0.0 } else { 0.5 * (left - right) / denom };
    (bin as f32 + shift) * spec.hz_per_bin
}

fn neighbourhood_floor(spec: &Spectrum, peak: usize) -> f32 {
    let lo = peak.saturating_sub(16).max(1);
    let hi = (peak + 17).min(spec.power.len());
    let mut nb: Vec<f32> = (lo..hi).filter(|&b| b.abs_diff(peak) > 2).map(|b| spec.power[b]).collect();
    if nb.is_empty() {
        return 0.0;
    }
    nb.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    nb[nb.len() / 2]
}

/// cathar's `util::hann_window`.
fn hann_window(size: usize) -> Vec<f32> {
    let n = size as f32 - 1.0;
    (0..size)
        .map(|i| {
            let x = i as f32 / n;
            0.5 - 0.5 * (2.0 * std::f32::consts::PI * x).cos()
        })
        .collect()
}

// ---------------------------------------------------------------------------
// The canceller, in blocks
// ---------------------------------------------------------------------------

/// cathar's carrier phase accumulator, which can be advanced to any later
/// sample so a block starts on exactly the phase the whole-file run had.
#[derive(Debug, Clone, Copy)]
struct Carrier {
    index: usize,
    phase: f64,
    w: f64,
}

impl Carrier {
    fn new(freq: f64, rate: u32) -> Self {
        Self { index: 0, phase: 0.0, w: 2.0 * std::f64::consts::PI * freq / rate as f64 }
    }

    fn step(&mut self) {
        let two_pi = 2.0 * std::f64::consts::PI;
        self.phase += self.w;
        if self.phase > two_pi {
            self.phase -= two_pi;
        }
        self.index += 1;
    }

    fn advance_to(&mut self, index: usize) {
        while self.index < index {
            self.step();
        }
    }
}

/// cathar's `cancel_line` on `out`, which starts at the carrier's index.
/// cathar evaluates the same phase sequence twice (demodulate, remodulate)
/// and uses each sine and cosine as an f32; they are kept from the first
/// pass, which gives the same samples for half the trigonometry.
fn cancel_line(out: &mut [f32], sample_rate: u32, start: Carrier, bandwidth_hz: f32, scratch: &mut Scratch) {
    let n = out.len();
    if n == 0 {
        return;
    }
    let sr = sample_rate as f64;
    let two_pi = 2.0 * std::f64::consts::PI;
    let lam = (1.0 - (-two_pi * bandwidth_hz as f64 / sr).exp()) as f32;

    scratch.resize(n);
    let Scratch { pc, ps, sin, cos } = scratch;
    let mut car = start;
    for i in 0..n {
        let (s, c) = car.phase.sin_cos();
        let (s, c) = (s as f32, c as f32);
        sin[i] = s;
        cos[i] = c;
        pc[i] = out[i] * c;
        ps[i] = out[i] * s;
        car.step();
    }
    let (pc, ps) = (&mut pc[..n], &mut ps[..n]);
    let (sin, cos) = (&sin[..n], &cos[..n]);
    lpf_zero_phase(pc, lam);
    lpf_zero_phase(ps, lam);

    let cap_lam = (1.0 - (-two_pi / (CAP_WINDOW_S as f64 * sr)).exp()) as f32;
    let cap_ratio = 10.0f32.powf(CAP_DB / 20.0);
    let mut run = (pc[0] * pc[0] + ps[0] * ps[0]).sqrt();
    for i in 0..n {
        let mag = (pc[i] * pc[i] + ps[i] * ps[i]).sqrt();
        run += cap_lam * (mag - run);
        let bound = run * cap_ratio;
        if mag > bound && mag > 1e-12 {
            let s = bound / mag;
            pc[i] *= s;
            ps[i] *= s;
        }
    }

    for i in 0..n {
        out[i] -= 2.0 * (pc[i] * cos[i] + ps[i] * sin[i]);
    }
}

/// The canceller's working buffers, reused from line to line and block to block.
#[derive(Default)]
struct Scratch {
    pc: Vec<f32>,
    ps: Vec<f32>,
    sin: Vec<f32>,
    cos: Vec<f32>,
}

impl Scratch {
    fn resize(&mut self, n: usize) {
        for v in [&mut self.pc, &mut self.ps, &mut self.sin, &mut self.cos] {
            v.resize(n, 0.0);
        }
    }
}

fn lpf_zero_phase(x: &mut [f32], lam: f32) {
    if x.is_empty() {
        return;
    }
    let mut y = x[0];
    for v in x.iter_mut() {
        y += lam * (*v - y);
        *v = y;
    }
    y = *x.last().unwrap();
    for v in x.iter_mut().rev() {
        y += lam * (*v - y);
        *v = y;
    }
}

/// Block and margin lengths in frames.
#[derive(Debug, Clone, Copy)]
pub struct Blocks {
    pub block: usize,
    pub margin: usize,
}

impl Blocks {
    pub fn for_rate(rate: u32) -> Self {
        Self {
            block: (BLOCK_SECONDS * rate as f64) as usize,
            margin: (MARGIN_SECONDS * rate as f64) as usize,
        }
    }
}

/// Cancel `decision`'s lines from an interleaved f32 track of `frames`
/// frames read from `input`, writing the result to `output` block by block.
/// `progress` gets the frames written so far; `cancelled` is asked between
/// blocks.
#[allow(clippy::too_many_arguments)]
pub fn cancel_blocks<R: Read + Seek, W: Write>(
    input: &mut R,
    frames: usize,
    channels: usize,
    rate: u32,
    decision: &HumDecision,
    blocks: Blocks,
    output: &mut W,
    mut progress: impl FnMut(usize),
    cancelled: impl Fn() -> bool,
) -> Result<()> {
    let ch = channels.max(1);
    if decision.channels.len() != ch {
        bail!("hum decision has {} channel(s), the track {}", decision.channels.len(), ch);
    }
    let block = blocks.block.max(1);
    let mut carriers: Vec<Vec<Carrier>> = decision
        .channels
        .iter()
        .map(|c| c.lines.iter().map(|l| Carrier::new(l.freq_hz, rate)).collect())
        .collect();
    let mut start = 0usize;
    let mut raw: Vec<u8> = Vec::new();
    let mut chan: Vec<Vec<f32>> = vec![Vec::new(); ch];
    let mut out_bytes: Vec<u8> = Vec::new();
    let mut scratch = Scratch::default();
    while start < frames {
        if cancelled() {
            bail!("Job cancelled");
        }
        let end = (start + block).min(frames);
        let a = start.saturating_sub(blocks.margin);
        let b = (end + blocks.margin).min(frames);
        // Read frames a..b.
        raw.resize((b - a) * ch * 4, 0);
        input.seek(SeekFrom::Start((a * ch * 4) as u64))?;
        input.read_exact(&mut raw).context("reading the track for hum removal")?;
        for (c, buf) in chan.iter_mut().enumerate() {
            buf.clear();
            buf.extend((0..b - a).map(|i| {
                let o = (i * ch + c) * 4;
                f32::from_le_bytes([raw[o], raw[o + 1], raw[o + 2], raw[o + 3]])
            }));
        }
        for (c, buf) in chan.iter_mut().enumerate() {
            for (line, car) in decision.channels[c].lines.iter().zip(carriers[c].iter_mut()) {
                car.advance_to(a);
                cancel_line(buf, rate, *car, line.bandwidth_hz, &mut scratch);
            }
        }
        // Write the block's own frames.
        out_bytes.clear();
        for i in (start - a)..(end - a) {
            for buf in &chan {
                out_bytes.extend_from_slice(&buf[i].to_le_bytes());
            }
        }
        output.write_all(&out_bytes).context("writing the de-hummed track")?;
        progress(end);
        start = end;
    }
    output.flush()?;
    Ok(())
}

/// The whole pipeline on one channel in memory: what `cathar::dehum_adaptive`
/// computes, through this module's streamed decision and blocked canceller.
pub fn dehum_channel(signal: &[f32], rate: u32, base_freq: f32, num_harmonics: usize, blocks: Blocks) -> Vec<f32> {
    let mut a = HumAnalyser::new(1, rate, signal.len());
    // Odd-sized pieces, as a pipe would deliver them.
    for piece in signal.chunks(7919) {
        a.push_interleaved(piece);
    }
    let decision = a.finish(base_freq, num_harmonics);
    if !decision.removes_anything() {
        return signal.to_vec();
    }
    let bytes: Vec<u8> = signal.iter().flat_map(|v| v.to_le_bytes()).collect();
    let mut out = Vec::with_capacity(bytes.len());
    cancel_blocks(&mut std::io::Cursor::new(bytes), signal.len(), 1, rate, &decision, blocks, &mut out, |_| {}, || false)
        .expect("in-memory hum removal");
    out.chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const SR: u32 = 48_000;

    /// A deterministic stand-in for programme: decaying plucked notes with
    /// harmonics, and a little noise. The notes and their harmonics stay
    /// clear of the 50/60 Hz series (cathar searches ±8 Hz round each line).
    fn programme(secs: f64, seed: u64) -> Vec<f32> {
        let n = (secs * SR as f64) as usize;
        let mut s = seed;
        let mut rnd = move || {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            (s >> 11) as f64 / (1u64 << 53) as f64
        };
        let mut x = vec![0.0f32; n];
        let notes = [523.3, 587.3, 659.3, 698.5, 784.0, 880.0];
        let mut t0 = 0usize;
        while t0 < n {
            let f = notes[(rnd() * notes.len() as f64) as usize % notes.len()];
            let len = ((0.2 + rnd() * 0.8) * SR as f64) as usize;
            let amp = 0.05 + rnd() * 0.1;
            for i in 0..len.min(n - t0) {
                let t = i as f64 / SR as f64;
                let env = (-t * 3.0).exp();
                let mut v = 0.0;
                for k in 1..=4 {
                    v += (2.0 * std::f64::consts::PI * f * k as f64 * t).sin() / k as f64;
                }
                x[t0 + i] += (amp * env * v) as f32;
            }
            // Pauses now and then, so there is a quiet second.
            t0 += len + if rnd() < 0.2 { SR as usize } else { 0 };
        }
        for v in x.iter_mut() {
            *v += ((rnd() - 0.5) * 2e-3) as f32;
        }
        x
    }

    /// A 50/60 Hz series of 8 harmonics at about −35 dBFS, wandering by
    /// `wander` (fraction) at 0.3 Hz.
    fn hum(n: usize, f0: f64, wander: f64) -> Vec<f32> {
        let mut phase = 0.0f64;
        (0..n)
            .map(|i| {
                let t = i as f64 / SR as f64;
                let f = f0 * (1.0 + wander * (2.0 * std::f64::consts::PI * 0.3 * t).sin());
                phase += 2.0 * std::f64::consts::PI * f / SR as f64;
                let mut v = 0.0;
                for k in 1..=8 {
                    v += 0.018 / k as f64 * (k as f64 * phase).sin();
                }
                v as f32
            })
            .collect()
    }

    fn max_diff(a: &[f32], b: &[f32]) -> f32 {
        assert_eq!(a.len(), b.len());
        a.iter().zip(b).map(|(x, y)| (x - y).abs()).fold(0.0, f32::max)
    }

    fn small_blocks() -> Blocks {
        // Many seams, and margins clipped at both ends of the track.
        Blocks { block: 3 * SR as usize, margin: 10 * SR as usize }
    }

    fn mix(a: &[f32], b: &[f32]) -> Vec<f32> {
        a.iter().zip(b).map(|(x, y)| x + y).collect()
    }

    #[test]
    fn matches_cathar_on_steady_and_wandering_hum() {
        let prog = programme(24.0, 7);
        // Automatic, asked for the right one, and asked for the wrong one.
        for (f0, wander, base) in [(50.0, 0.0, 0.0f32), (50.0, 0.005, 50.0), (60.0, 0.005, 50.0)] {
            let x = mix(&prog, &hum(prog.len(), f0, wander));
            {
                let ours = dehum_channel(&x, SR, base, HARMONICS, small_blocks());
                let theirs = cathar::dehum_adaptive(&x, SR, base, HARMONICS);
                assert!(ours != x, "{f0} Hz hum (base {base}) left alone");
                let d = max_diff(&ours, &theirs);
                assert!(d < 1e-5, "{f0} Hz, wander {wander}, base {base}: max |Δ| {d:e}");
            }
        }
    }

    #[test]
    fn the_decision_is_cathars() {
        let prog = programme(30.0, 3);
        for f0 in [50.0, 60.0] {
            let x = mix(&prog, &hum(prog.len(), f0, 0.0));
            let mut a = HumAnalyser::new(1, SR, x.len());
            a.push_interleaved(&x);
            let d = a.finish(0.0, HARMONICS);
            assert_eq!(d.channels[0].mains_hz, cathar::detect_mains_hz(&x, SR));
            assert_eq!(d.channels[0].mains_hz, Some(f0 as f32));
            assert!(d.channels[0].lines.iter().any(|l| l.harmonic == 1));
        }
    }

    #[test]
    fn sound_without_hum_is_returned_unchanged() {
        let x = programme(20.0, 11);
        assert_eq!(cathar::dehum_adaptive(&x, SR, 0.0, HARMONICS), x);
        assert_eq!(dehum_channel(&x, SR, 0.0, HARMONICS, small_blocks()), x);
        let mut a = HumAnalyser::new(1, SR, x.len());
        a.push_interleaved(&x);
        assert!(!a.finish(0.0, HARMONICS).removes_anything());
    }

    #[test]
    fn a_chord_is_not_hum() {
        // G major at 98 / 147 / 196 Hz looks like harmonics 2–4 of 49 Hz.
        let n = 4 * SR as usize;
        let x: Vec<f32> = (0..n)
            .map(|i| {
                let t = i as f32 / SR as f32;
                let w = 2.0 * std::f32::consts::PI;
                0.4 * (w * 98.0 * t).sin() + 0.3 * (w * 147.0 * t).sin() + 0.3 * (w * 196.0 * t).sin()
            })
            .collect();
        let theirs = cathar::dehum_adaptive(&x, SR, 50.0, HARMONICS);
        let ours = dehum_channel(&x, SR, 50.0, HARMONICS, small_blocks());
        assert!(max_diff(&ours, &theirs) < 1e-5);
    }

    #[test]
    fn short_tracks_match_cathar() {
        // Shorter than a Welch frame (the single-frame fallback) and than a second.
        for secs in [0.2, 0.9, 2.5] {
            let n = (secs * SR as f64) as usize;
            let x = mix(&programme(secs, 5)[..n], &hum(n, 50.0, 0.0));
            let theirs = cathar::dehum_adaptive(&x, SR, 0.0, HARMONICS);
            let ours = dehum_channel(&x, SR, 0.0, HARMONICS, small_blocks());
            assert!(max_diff(&ours, &theirs) < 1e-5, "{secs} s");
        }
    }

    #[test]
    fn stereo_channels_are_decided_and_cancelled_separately() {
        let prog = programme(20.0, 9);
        let left = mix(&prog, &hum(prog.len(), 50.0, 0.003));
        let right = prog.clone();
        let inter: Vec<f32> = left.iter().zip(&right).flat_map(|(l, r)| [*l, *r]).collect();
        let mut a = HumAnalyser::new(2, SR, left.len());
        for piece in inter.chunks(2 * 4001) {
            a.push_interleaved(piece);
        }
        let d = a.finish(0.0, HARMONICS);
        assert!(!d.channels[0].lines.is_empty());
        assert!(d.channels[1].lines.is_empty());
        assert!(d.describe().contains("left: 50 Hz"), "{}", d.describe());
        let bytes: Vec<u8> = inter.iter().flat_map(|v| v.to_le_bytes()).collect();
        let mut out = Vec::new();
        cancel_blocks(&mut std::io::Cursor::new(bytes), left.len(), 2, SR, &d, small_blocks(), &mut out, |_| {}, || false)
            .unwrap();
        let out: Vec<f32> = out.chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])).collect();
        let l: Vec<f32> = out.iter().step_by(2).copied().collect();
        let r: Vec<f32> = out.iter().skip(1).step_by(2).copied().collect();
        assert_eq!(r, right, "the hum-free channel is untouched");
        assert!(max_diff(&l, &cathar::dehum_adaptive(&left, SR, 0.0, HARMONICS)) < 1e-5);
    }

    #[test]
    fn the_carrier_phase_carries_across_ten_minutes() {
        let mut whole = Carrier::new(50.1, SR);
        let mut jump = Carrier::new(50.1, SR);
        for _ in 0..(600 * SR as usize) {
            whole.step();
        }
        jump.advance_to(600 * SR as usize);
        assert_eq!(whole.phase.to_bits(), jump.phase.to_bits());
    }

    #[test]
    fn a_cancel_stops_between_blocks() {
        let x = mix(&programme(10.0, 1), &hum(10 * SR as usize, 50.0, 0.0));
        let mut a = HumAnalyser::new(1, SR, x.len());
        a.push_interleaved(&x);
        let d = a.finish(0.0, HARMONICS);
        let bytes: Vec<u8> = x.iter().flat_map(|v| v.to_le_bytes()).collect();
        let err = cancel_blocks(&mut std::io::Cursor::new(bytes), x.len(), 1, SR, &d, small_blocks(), &mut Vec::new(), |_| {}, || true)
            .unwrap_err();
        assert!(err.to_string().contains("cancelled"));
    }
}
