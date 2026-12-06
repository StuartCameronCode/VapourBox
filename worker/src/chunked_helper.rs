//! Running a helper program over a long track in overlapping pieces
//! (task #156).
//!
//! DeepFilterNet's `deep-filter` reads its whole input into memory and keeps
//! about three float copies of it (~69 MB a minute of 48 kHz stereo; a 2-hour
//! capture needed ~8 GB), and it reads WAV through hound, which can neither
//! read RF64 nor write past 4 GB. So the worker hands it the track in pieces:
//! chunk `k` reads `[kL − W, (k+1)L + W]` (core `L`, warm-up `W` each side),
//! one helper process per chunk (its model state would otherwise carry from
//! file to file), and the outputs are joined with a linear cross-fade of `2H`
//! samples centred on each seam. Everything here is generic over the helper,
//! so another program run on the rendered track can use it.
//!
//! The track lives in raw interleaved `f32le` files on both sides (no WAV or
//! RF64 to parse); only the chunks the helper sees are WAV files, a plain
//! 44-byte header, never near 4 GB. Memory is one chunk in and one out.
//!
//! See docs/reports/task-156-deepfilternet-chunking for the measurements.

use anyhow::{bail, Context, Result};
use std::fs::File;
use std::io::{BufWriter, Read, Seek, SeekFrom, Write};
use std::ops::Range;
use std::path::{Path, PathBuf};

/// Where each chunk reads and where its output is used, in samples (frames).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ChunkGeometry {
    /// The track's length.
    pub total: u64,
    /// Core length `L`: each chunk's own share before the fades.
    pub core: u64,
    /// Warm-up `W` read before and after the core (discarded).
    pub warmup: u64,
    /// Half the cross-fade, `H`: the fade spans `[seam − H, seam + H)`.
    pub half_fade: u64,
}

/// One chunk: the samples it reads and the samples of its output used.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Chunk {
    pub index: usize,
    pub read: Range<u64>,
    pub used: Range<u64>,
}

impl ChunkGeometry {
    /// How many chunks. A remainder shorter than the warm-up past the last
    /// whole core is folded into the last chunk rather than made a chunk of
    /// its own: a sliver of a few ms would leave the chunk before it ending
    /// inside its own fade, short by the helper's tail.
    pub fn count(&self) -> usize {
        let core = self.core.max(1);
        let whole = self.total / core;
        if whole == 0 {
            return 1;
        }
        let rest = self.total % core;
        (whole + u64::from(rest >= self.warmup.max(1))) as usize
    }

    pub fn chunk(&self, k: usize) -> Chunk {
        let n = self.count();
        let a = k as u64 * self.core;
        let b = if k + 1 == n { self.total } else { ((k as u64 + 1) * self.core).min(self.total) };
        Chunk {
            index: k,
            read: a.saturating_sub(self.warmup)..(b + self.warmup).min(self.total),
            used: if k == 0 { 0 } else { a - self.half_fade }..if k + 1 == n {
                self.total
            } else {
                b + self.half_fade
            },
        }
    }

    pub fn chunks(&self) -> Vec<Chunk> {
        (0..self.count()).map(|k| self.chunk(k)).collect()
    }

    /// The incoming chunk's weight at offset `r` (0 ≤ r < 2H) into a fade;
    /// the outgoing chunk's is `1 −` it, so the two always sum to 1.
    pub fn fade_in(&self, r: u64) -> f64 {
        (r as f64 + 0.5) / (2 * self.half_fade) as f64
    }

    /// Whether the geometry is usable: the warm-up must hold the fade and the
    /// helper's own shortfall at a chunk's end (`tail` samples).
    pub fn check(&self, tail: u64) -> Result<()> {
        if self.core == 0 {
            bail!("chunk length is zero");
        }
        if self.core < self.half_fade + tail {
            bail!("a chunk ({} samples) must cover half the fade and the helper's tail", self.core);
        }
        if self.warmup < self.half_fade + tail {
            bail!(
                "warm-up ({} samples) must cover half the fade ({}) and the helper's tail ({})",
                self.warmup,
                self.half_fade,
                tail
            );
        }
        if 2 * self.half_fade > self.core {
            bail!("the fade is longer than a chunk");
        }
        Ok(())
    }
}

/// What a chunk's output must look like to be stitched.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OutputCheck {
    /// Its sample rate (the helper must keep the input's).
    pub rate: u32,
    pub channels: u32,
    /// How much shorter than its input it is expected to come out
    /// (DeepFilterNet's `-D`: its 30 ms delay, dropped at the end) …
    pub shortfall: u64,
    /// … give or take this many samples.
    pub tolerance: u64,
}

/// A WAV file's PCM as float, with its rate and channel count.
#[derive(Debug, Clone, PartialEq)]
pub struct Pcm {
    pub rate: u32,
    pub channels: u32,
    /// Interleaved samples.
    pub samples: Vec<f32>,
}

impl Pcm {
    pub fn frames(&self) -> u64 {
        (self.samples.len() / self.channels.max(1) as usize) as u64
    }
}

/// A 32-bit float WAV with a plain 44-byte header.
pub fn write_wav_f32(path: &Path, rate: u32, channels: u32, samples: &[f32]) -> Result<()> {
    let bytes = samples.len() as u64 * 4;
    if bytes + 36 > u32::MAX as u64 {
        bail!("{} is too long for a WAV file", path.display());
    }
    let mut w = BufWriter::new(File::create(path).with_context(|| format!("create {}", path.display()))?);
    w.write_all(b"RIFF")?;
    w.write_all(&(36 + bytes as u32).to_le_bytes())?;
    w.write_all(b"WAVEfmt ")?;
    w.write_all(&16u32.to_le_bytes())?;
    w.write_all(&3u16.to_le_bytes())?; // IEEE float
    w.write_all(&(channels as u16).to_le_bytes())?;
    w.write_all(&rate.to_le_bytes())?;
    w.write_all(&(rate * channels * 4).to_le_bytes())?;
    w.write_all(&((channels * 4) as u16).to_le_bytes())?;
    w.write_all(&32u16.to_le_bytes())?;
    w.write_all(b"data")?;
    w.write_all(&(bytes as u32).to_le_bytes())?;
    for s in samples {
        w.write_all(&s.to_le_bytes())?;
    }
    w.flush()?;
    Ok(())
}

/// A WAV file's sample format, from its `fmt ` chunk.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WavFormat {
    /// 1 integer PCM, 3 IEEE float (the sub-format of `WAVE_FORMAT_EXTENSIBLE`).
    pub tag: u16,
    pub channels: u32,
    pub rate: u32,
    pub bits: u16,
}

impl WavFormat {
    /// 16-bit integer PCM: what DeepFilterNet's stock 0.5.6 build writes
    /// (task #161), rounding the quietest detail away and clipping above 0 dBFS.
    pub fn is_int16(&self) -> bool {
        self.tag == 1 && self.bits == 16
    }
}

fn parse_fmt(body: &[u8]) -> Result<WavFormat> {
    if body.len() < 16 {
        bail!("short fmt chunk");
    }
    let u16_at = |i: usize| u16::from_le_bytes([body[i], body[i + 1]]);
    let u32_at = |i: usize| u32::from_le_bytes([body[i], body[i + 1], body[i + 2], body[i + 3]]);
    let mut tag = u16_at(0);
    if tag == 0xFFFE {
        if body.len() < 26 {
            bail!("short extensible fmt chunk");
        }
        tag = u16_at(24);
    }
    Ok(WavFormat { tag, channels: u16_at(2) as u32, rate: u32_at(4), bits: u16_at(14) })
}

/// A WAV file's sample format, read from its header without reading its
/// samples (chunks before `fmt ` are skipped by seeking).
pub fn read_wav_format(path: &Path) -> Result<WavFormat> {
    let mut f = File::open(path).with_context(|| format!("open {}", path.display()))?;
    let mut head = [0u8; 12];
    f.read_exact(&mut head).with_context(|| format!("read {}", path.display()))?;
    if &head[..4] != b"RIFF" || &head[8..12] != b"WAVE" {
        bail!("{} is not a RIFF/WAVE file", path.display());
    }
    loop {
        let mut ch = [0u8; 8];
        f.read_exact(&mut ch).with_context(|| format!("{} has no fmt chunk", path.display()))?;
        let size = u32::from_le_bytes([ch[4], ch[5], ch[6], ch[7]]) as u64;
        if &ch[..4] == b"fmt " {
            let mut body = vec![0u8; size.min(64) as usize];
            f.read_exact(&mut body).with_context(|| format!("read {}", path.display()))?;
            return parse_fmt(&body).with_context(|| format!("read {}", path.display()));
        }
        f.seek(SeekFrom::Current((size + (size & 1)) as i64))?;
    }
}

/// Read a WAV file of 16-bit integer or 32-bit float PCM (plain or
/// `WAVE_FORMAT_EXTENSIBLE`), walking its chunks (`LIST` and the like are
/// skipped, odd sizes padded). 16-bit is scaled by 1/32768, as FFmpeg reads
/// it. A data chunk longer than the file is an error.
pub fn read_wav_pcm(path: &Path) -> Result<Pcm> {
    let mut buf = Vec::new();
    File::open(path)
        .with_context(|| format!("open {}", path.display()))?
        .read_to_end(&mut buf)?;
    parse_wav_pcm(&buf).with_context(|| format!("read {}", path.display()))
}

fn parse_wav_pcm(buf: &[u8]) -> Result<Pcm> {
    let u16_at = |i: usize| u16::from_le_bytes([buf[i], buf[i + 1]]);
    let u32_at = |i: usize| u32::from_le_bytes([buf[i], buf[i + 1], buf[i + 2], buf[i + 3]]);
    if buf.len() < 12 || &buf[..4] != b"RIFF" || &buf[8..12] != b"WAVE" {
        bail!("not a RIFF/WAVE file");
    }
    let mut pos = 12usize;
    let mut fmt: Option<WavFormat> = None;
    while pos + 8 <= buf.len() {
        let id = &buf[pos..pos + 4];
        let size = u32_at(pos + 4) as usize;
        let body = pos + 8;
        if id == b"fmt " {
            let end = (body + size).min(buf.len());
            if size >= 2 && body + 2 <= buf.len() && u16_at(body) == 0xFFFE && size < 40 {
                bail!("short extensible fmt chunk");
            }
            fmt = Some(parse_fmt(&buf[body..end])?);
        } else if id == b"data" {
            let WavFormat { tag, channels, rate, bits } = fmt.context("data before fmt")?;
            if body + size > buf.len() {
                bail!("data chunk says {size} bytes, the file holds {}", buf.len() - body);
            }
            let raw = &buf[body..body + size];
            let samples: Vec<f32> = match (tag, bits) {
                (1, 16) => raw.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.0).collect(),
                (3, 32) => raw.chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])).collect(),
                _ => bail!("unsupported sample format (tag {tag}, {bits} bits)"),
            };
            if channels == 0 {
                bail!("no channels");
            }
            return Ok(Pcm { rate, channels, samples });
        }
        pos = body + size + (size & 1);
    }
    bail!("no data chunk")
}

/// Joins chunk outputs into the raw output, keeping only the previous
/// chunk's fade tail.
pub struct Stitcher<W: Write> {
    geo: ChunkGeometry,
    channels: usize,
    out: W,
    /// The outgoing chunk's weighted samples over `[seam − H, seam + H)`.
    tail: Vec<f32>,
    next: usize,
    written: u64,
}

impl<W: Write> Stitcher<W> {
    pub fn new(geo: ChunkGeometry, channels: u32, out: W) -> Self {
        Self { geo, channels: channels.max(1) as usize, out, tail: Vec::new(), next: 0, written: 0 }
    }

    /// Add chunk `k`'s output (interleaved, aligned to `chunk.read.start`),
    /// in order. An interior chunk must reach the end of its used range; the
    /// last may stop short (the helper's tail), and the track then ends there.
    pub fn push(&mut self, chunk: &Chunk, y: &[f32]) -> Result<()> {
        if chunk.index != self.next {
            bail!("chunk {} given, {} expected", chunk.index + 1, self.next + 1);
        }
        let ch = self.channels;
        let last = chunk.index + 1 == self.geo.count();
        let have = (y.len() / ch) as u64;
        let avail_end = chunk.read.start + have;
        if !last && avail_end < chunk.used.end {
            bail!(
                "chunk {} came out {} samples long, {} needed",
                chunk.index + 1,
                have,
                chunk.used.end - chunk.read.start
            );
        }
        let h2 = 2 * self.geo.half_fade;
        let end = chunk.used.end.min(avail_end);
        let at = |s: u64| ((s - chunk.read.start) as usize) * ch;
        let mut s = chunk.used.start;
        let mut buf: Vec<f32> = Vec::with_capacity(((end - s) as usize) * ch);
        // Fade in, over the previous chunk's tail.
        if chunk.index > 0 && h2 > 0 {
            let fade_end = (s + h2).min(end);
            while s < fade_end {
                let r = s - chunk.used.start;
                let w = self.geo.fade_in(r);
                for c in 0..ch {
                    let prev = self.tail[r as usize * ch + c] as f64;
                    buf.push((prev + y[at(s) + c] as f64 * w) as f32);
                }
                s += 1;
            }
        }
        // The middle, as it is.
        let body_end = if last { end } else { end - h2 };
        if s < body_end {
            buf.extend_from_slice(&y[at(s)..at(body_end)]);
            s = body_end;
        }
        // Fade out: kept, weighted, for the next chunk.
        self.tail.clear();
        while s < end {
            let r = s - (chunk.used.end - h2);
            let w = 1.0 - self.geo.fade_in(r);
            for c in 0..ch {
                self.tail.push((y[at(s) + c] as f64 * w) as f32);
            }
            s += 1;
        }
        let mut bytes = Vec::with_capacity(buf.len() * 4);
        for v in &buf {
            bytes.extend_from_slice(&v.to_le_bytes());
        }
        self.out.write_all(&bytes)?;
        self.written += (buf.len() / ch) as u64;
        self.next += 1;
        Ok(())
    }

    /// Samples written so far.
    pub fn written(&self) -> u64 {
        self.written
    }

    pub fn finish(mut self) -> Result<u64> {
        if self.next != self.geo.count() {
            bail!("{} of {} chunks stitched", self.next, self.geo.count());
        }
        self.out.flush()?;
        Ok(self.written)
    }
}

/// Run `helper` over `input` (raw interleaved `f32le`, `channels` wide) in
/// the chunks of `geo`, stitching its outputs into `output` (the same
/// format). `helper(chunk_wav, k)` runs the program on one chunk's WAV and
/// returns the path of the WAV it wrote. Chunk files go in `work` and are
/// removed as soon as each is used. `progress(done, total)` follows each
/// chunk; `on_cancel` is checked before each. Returns the samples written.
#[allow(clippy::too_many_arguments)]
pub fn run_chunked<H, P, C>(
    input: &Path,
    output: &Path,
    rate: u32,
    channels: u32,
    geo: ChunkGeometry,
    check: OutputCheck,
    work: &Path,
    mut helper: H,
    mut progress: P,
    on_cancel: C,
) -> Result<u64>
where
    H: FnMut(&Path, usize) -> Result<PathBuf>,
    P: FnMut(usize, usize),
    C: Fn() -> bool,
{
    let ch = channels.max(1) as usize;
    let frames = std::fs::metadata(input).with_context(|| format!("{} is missing", input.display()))?.len()
        / (4 * ch as u64);
    if frames != geo.total {
        bail!("the track holds {frames} samples, {} were planned", geo.total);
    }
    geo.check(check.shortfall + check.tolerance)?;
    let mut src = File::open(input)?;
    let mut stitcher = Stitcher::new(geo, channels, BufWriter::new(File::create(output)?));
    let n = geo.count();
    let mut raw = Vec::new();
    for chunk in geo.chunks() {
        if on_cancel() {
            bail!("Job cancelled");
        }
        let k = chunk.index;
        let len = (chunk.read.end - chunk.read.start) as usize;
        raw.resize(len * ch * 4, 0);
        src.seek(SeekFrom::Start(chunk.read.start * ch as u64 * 4))?;
        src.read_exact(&mut raw)?;
        let samples: Vec<f32> = raw.chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])).collect();
        let wav = work.join(format!("chunk{k:04}.wav"));
        write_wav_f32(&wav, rate, channels, &samples)?;
        drop(samples);
        let out = helper(&wav, k).with_context(|| format!("chunk {} of {n}", k + 1))?;
        let pcm = read_wav_pcm(&out).with_context(|| format!("chunk {} of {n}", k + 1))?;
        let _ = std::fs::remove_file(&wav);
        let _ = std::fs::remove_file(&out);
        if pcm.rate != check.rate || pcm.channels != check.channels {
            bail!(
                "chunk {} of {n} came out at {} Hz, {} channel(s); {} Hz, {} expected",
                k + 1,
                pcm.rate,
                pcm.channels,
                check.rate,
                check.channels
            );
        }
        let short = len as i64 - pcm.frames() as i64;
        if (short - check.shortfall as i64).unsigned_abs() > check.tolerance {
            bail!(
                "chunk {} of {n} came out {} samples long from {len}; about {} expected",
                k + 1,
                pcm.frames(),
                len as u64 - check.shortfall
            );
        }
        stitcher.push(&chunk, &pcm.samples)?;
        progress(k + 1, n);
    }
    stitcher.finish()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn geo(total: u64, core: u64, warmup: u64, half_fade: u64) -> ChunkGeometry {
        ChunkGeometry { total, core, warmup, half_fade }
    }

    #[test]
    fn every_sample_is_covered_once_with_weights_summing_to_one() {
        for rate in [32_000u64, 44_100, 48_000] {
            let g = geo(rate * 200 + 17, rate * 60, rate * 2, rate / 40);
            let mut weight = vec![0.0f64; g.total as usize];
            for c in g.chunks() {
                assert!(c.read.start <= c.used.start && c.used.end <= c.read.end, "{c:?}");
                for s in c.used.clone() {
                    let mut w = 1.0;
                    if c.index > 0 && s < c.used.start + 2 * g.half_fade {
                        w = g.fade_in(s - c.used.start);
                    }
                    if c.index + 1 < g.count() && s >= c.used.end - 2 * g.half_fade {
                        w *= 1.0 - g.fade_in(s - (c.used.end - 2 * g.half_fade));
                    }
                    weight[s as usize] += w;
                }
            }
            assert!(weight.iter().all(|w| (w - 1.0).abs() < 1e-12), "rate {rate}");
            let last = g.chunk(g.count() - 1);
            assert!(last.read.end - last.read.start < g.core, "last chunk is short");
        }
    }

    #[test]
    fn chunk_counts_at_the_boundaries() {
        let g = geo(1000, 100, 10, 2);
        assert_eq!(g.count(), 10);
        assert_eq!(g.chunk(0).read, 0..110);
        assert_eq!(g.chunk(0).used, 0..102);
        assert_eq!(g.chunk(9).read, 890..1000);
        assert_eq!(g.chunk(9).used, 898..1000);
        // A remainder shorter than the warm-up joins the last chunk …
        assert_eq!(geo(1001, 100, 10, 2).count(), 10);
        assert_eq!(geo(1001, 100, 10, 2).chunk(9).read, 890..1001);
        assert_eq!(geo(1001, 100, 10, 2).chunk(9).used, 898..1001);
        assert_eq!(geo(1009, 100, 10, 2).count(), 10);
        // … one as long is a chunk of its own.
        assert_eq!(geo(1010, 100, 10, 2).count(), 11);
        assert_eq!(geo(1010, 100, 10, 2).chunk(10).read, 990..1010);
        assert_eq!(geo(50, 100, 10, 2).chunks(), vec![Chunk { index: 0, read: 0..50, used: 0..50 }]);
    }

    #[test]
    fn check_refuses_a_warmup_that_cannot_hold_the_fade_and_tail() {
        assert!(geo(10_000, 1000, 50, 20).check(30).is_ok());
        assert!(geo(10_000, 1000, 49, 20).check(30).is_err());
        assert!(geo(10_000, 30, 100, 20).check(0).is_err());
        assert!(geo(10_000, 0, 100, 20).check(0).is_err());
    }

    fn stitch_all(g: ChunkGeometry, ch: u32, f: impl Fn(&Chunk) -> Vec<f32>) -> Vec<f32> {
        let mut out = Vec::new();
        let mut st = Stitcher::new(g, ch, &mut out);
        for c in g.chunks() {
            st.push(&c, &f(&c)).unwrap();
        }
        st.finish().unwrap();
        out.chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])).collect()
    }

    fn signal(n: u64, ch: u32) -> Vec<f32> {
        (0..n * ch as u64).map(|i| ((i as f32) * 0.013).sin() * 0.5).collect()
    }

    #[test]
    fn identical_chunk_outputs_reconstruct_the_input() {
        let ch = 2;
        let g = geo(10_000, 1000, 100, 25);
        let x = signal(g.total, ch);
        let y = stitch_all(g, ch, |c| x[(c.read.start * 2) as usize..(c.read.end * 2) as usize].to_vec());
        assert_eq!(y.len(), x.len());
        for (a, b) in x.iter().zip(&y) {
            assert!((a - b).abs() < 1e-7, "{a} {b}");
        }
    }

    #[test]
    fn a_per_chunk_offset_blends_linearly_across_the_seam() {
        let g = geo(3000, 1000, 100, 50);
        let y = stitch_all(g, 1, |c| vec![c.index as f32; (c.read.end - c.read.start) as usize]);
        assert_eq!(y.len(), 3000);
        assert_eq!(y[0], 0.0);
        assert_eq!(y[949], 0.0);
        // Over [950, 1050) the value rises from 0 to 1 linearly.
        for r in 0..100u64 {
            let want = (r as f64 + 0.5) / 100.0;
            assert!((y[950 + r as usize] as f64 - want).abs() < 1e-6);
        }
        assert_eq!(y[1050], 1.0);
        assert_eq!(y[2999], 2.0);
    }

    #[test]
    fn the_last_chunk_may_stop_short_and_an_interior_one_may_not() {
        let g = geo(3000, 1000, 100, 50);
        let y = stitch_all(g, 1, |c| {
            let n = (c.read.end - c.read.start) as usize;
            vec![1.0; if c.index == 2 { n - 30 } else { n - 30 }]
        });
        assert_eq!(y.len(), 2970);
        let mut out = Vec::new();
        let mut st = Stitcher::new(g, 1, &mut out);
        let c = g.chunk(0);
        assert!(st.push(&c, &vec![0.0; 1049]).is_err());
        assert!(st.push(&g.chunk(1), &vec![0.0; 1200]).is_err(), "out of order");
    }

    fn wav_bytes(fmt: &[u8], extra: &[u8], data: &[u8], claimed: Option<u32>) -> Vec<u8> {
        let mut b = b"RIFF\0\0\0\0WAVE".to_vec();
        b.extend_from_slice(b"fmt ");
        b.extend_from_slice(&(fmt.len() as u32).to_le_bytes());
        b.extend_from_slice(fmt);
        b.extend_from_slice(extra);
        b.extend_from_slice(b"data");
        b.extend_from_slice(&claimed.unwrap_or(data.len() as u32).to_le_bytes());
        b.extend_from_slice(data);
        b
    }

    fn fmt(tag: u16, ch: u16, rate: u32, bits: u16) -> Vec<u8> {
        let mut f = Vec::new();
        f.extend_from_slice(&tag.to_le_bytes());
        f.extend_from_slice(&ch.to_le_bytes());
        f.extend_from_slice(&rate.to_le_bytes());
        f.extend_from_slice(&(rate * ch as u32 * bits as u32 / 8).to_le_bytes());
        f.extend_from_slice(&(ch * bits / 8).to_le_bytes());
        f.extend_from_slice(&bits.to_le_bytes());
        f
    }

    #[test]
    fn reads_16_bit_and_float_with_other_chunks_in_between() {
        let s16: Vec<u8> = [0i16, 16384, -32768, 32767].iter().flat_map(|v| v.to_le_bytes()).collect();
        // A LIST chunk of odd size, padded.
        let list = [b"LIST".as_slice(), &3u32.to_le_bytes(), b"abc", &[0u8]].concat();
        let p = parse_wav_pcm(&wav_bytes(&fmt(1, 2, 44_100, 16), &list, &s16, None)).unwrap();
        assert_eq!((p.rate, p.channels, p.frames()), (44_100, 2, 2));
        assert_eq!(p.samples, vec![0.0, 0.5, -1.0, 32767.0 / 32768.0]);

        let f32s: Vec<u8> = [0.25f32, -0.75].iter().flat_map(|v| v.to_le_bytes()).collect();
        let p = parse_wav_pcm(&wav_bytes(&fmt(3, 1, 48_000, 32), &[], &f32s, None)).unwrap();
        assert_eq!(p.samples, vec![0.25, -0.75]);

        // WAVE_FORMAT_EXTENSIBLE, 16-bit PCM sub-format.
        let mut ext = fmt(0xFFFE, 1, 48_000, 16);
        ext.extend_from_slice(&22u16.to_le_bytes());
        ext.extend_from_slice(&16u16.to_le_bytes());
        ext.extend_from_slice(&4u32.to_le_bytes());
        ext.extend_from_slice(&1u16.to_le_bytes());
        ext.extend_from_slice(&[0u8; 14]);
        let p = parse_wav_pcm(&wav_bytes(&ext, &[], &s16[..4], None)).unwrap();
        assert_eq!(p.samples, vec![0.0, 0.5]);
    }

    #[test]
    fn reads_the_format_from_the_header_alone() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("a.wav");
        let s16 = [0u8; 8];
        let list = [b"LIST".as_slice(), &3u32.to_le_bytes(), b"abc", &[0u8]].concat();
        // A LIST chunk before fmt, as some writers put one.
        let mut b = wav_bytes(&fmt(1, 2, 44_100, 16), &[], &s16, None);
        b.splice(12..12, list.iter().copied());
        std::fs::write(&p, &b).unwrap();
        let f = read_wav_format(&p).unwrap();
        assert_eq!(f, WavFormat { tag: 1, channels: 2, rate: 44_100, bits: 16 });
        assert!(f.is_int16());

        write_wav_f32(&p, 48_000, 2, &[1.5, -0.25]).unwrap();
        let f = read_wav_format(&p).unwrap();
        assert_eq!(f, WavFormat { tag: 3, channels: 2, rate: 48_000, bits: 32 });
        assert!(!f.is_int16());

        // WAVE_FORMAT_EXTENSIBLE with a 16-bit PCM sub-format counts as 16-bit.
        let mut ext = fmt(0xFFFE, 1, 48_000, 16);
        ext.extend_from_slice(&22u16.to_le_bytes());
        ext.extend_from_slice(&16u16.to_le_bytes());
        ext.extend_from_slice(&4u32.to_le_bytes());
        ext.extend_from_slice(&1u16.to_le_bytes());
        ext.extend_from_slice(&[0u8; 14]);
        std::fs::write(&p, wav_bytes(&ext, &[], &s16[..4], None)).unwrap();
        assert!(read_wav_format(&p).unwrap().is_int16());

        std::fs::write(&p, b"RIFF\0\0\0\0WAVE").unwrap();
        assert!(read_wav_format(&p).is_err());
    }

    #[test]
    fn a_truncated_or_unsupported_file_is_an_error() {
        let s16 = [0u8; 8];
        assert!(parse_wav_pcm(&wav_bytes(&fmt(1, 2, 48_000, 16), &[], &s16, Some(16))).is_err());
        assert!(parse_wav_pcm(&wav_bytes(&fmt(1, 2, 48_000, 24), &[], &[0u8; 6], None)).is_err());
        assert!(parse_wav_pcm(b"RIFF\0\0\0\0WAVE").is_err());
        assert!(parse_wav_pcm(b"nope").is_err());
    }

    #[test]
    fn writes_what_it_reads() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("a.wav");
        write_wav_f32(&p, 44_100, 2, &[0.5, -0.25, 1.5, 0.0]).unwrap();
        let pcm = read_wav_pcm(&p).unwrap();
        assert_eq!((pcm.rate, pcm.channels), (44_100, 2));
        assert_eq!(pcm.samples, vec![0.5, -0.25, 1.5, 0.0]);
    }

    /// The driver against a stand-in helper that does what deep-filter -D
    /// does to timing: its tail dropped, written 16-bit as the stock 0.5.6
    /// build writes it (VapourBox's build writes float, task #161).
    fn fake_helper(tail: u64) -> impl FnMut(&Path, usize) -> Result<PathBuf> {
        move |inp, _k| {
            let pcm = read_wav_pcm(inp)?;
            let keep = (pcm.frames() - tail) as usize * pcm.channels as usize;
            let out = inp.with_extension("out.wav");
            let q: Vec<f32> = pcm.samples[..keep]
                .iter()
                .map(|s| ((s * 32767.0) as i16) as f32 / 32768.0)
                .collect();
            // Write as 16-bit, as the stock deep-filter 0.5.6 does.
            let mut b = wav_bytes(
                &fmt(1, pcm.channels as u16, pcm.rate, 16),
                &[],
                &q.iter().flat_map(|v| ((v * 32768.0) as i16).to_le_bytes()).collect::<Vec<u8>>(),
                None,
            );
            let len = (b.len() - 8) as u32;
            b[4..8].copy_from_slice(&len.to_le_bytes());
            std::fs::write(&out, b)?;
            Ok(out)
        }
    }

    #[test]
    fn the_driver_stitches_a_helper_that_drops_its_tail() {
        let dir = tempfile::tempdir().unwrap();
        let rate = 8000u32;
        let ch = 2u32;
        let n = 8000u64 * 25 + 333;
        let x = signal(n, ch);
        let inp = dir.path().join("in.f32");
        let out = dir.path().join("out.f32");
        std::fs::write(&inp, x.iter().flat_map(|v| v.to_le_bytes()).collect::<Vec<u8>>()).unwrap();
        let g = geo(n, 8000 * 6, 800, 100);
        let tail = 240;
        let mut seen = Vec::new();
        let written = run_chunked(
            &inp,
            &out,
            rate,
            ch,
            g,
            OutputCheck { rate, channels: ch, shortfall: tail, tolerance: 0 },
            dir.path(),
            fake_helper(tail),
            |d, t| seen.push((d, t)),
            || false,
        )
        .unwrap();
        assert_eq!(written, n - tail);
        assert_eq!(seen.last(), Some(&(5, 5)));
        let y: Vec<f32> = std::fs::read(&out)
            .unwrap()
            .chunks_exact(4)
            .map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]]))
            .collect();
        assert_eq!(y.len() as u64, (n - tail) * ch as u64);
        for (i, (a, b)) in x.iter().zip(&y).enumerate() {
            let q = ((a * 32767.0) as i16) as f32 / 32768.0;
            assert!((q - b).abs() < 1e-6, "sample {i}: {q} {b}");
        }
        // Chunk files are gone.
        let left: Vec<_> = std::fs::read_dir(dir.path()).unwrap().filter_map(|e| e.ok()).collect();
        assert_eq!(left.len(), 2, "{left:?}");
    }

    /// Every remainder past the last whole core stitches, including one of a
    /// few samples, which used to leave the chunk before it short.
    #[test]
    fn the_driver_handles_every_remainder() {
        let dir = tempfile::tempdir().unwrap();
        let (rate, tail) = (8000u32, 240u64);
        let core = 8000 * 3;
        for rest in [0u64, 1, 50, 239, 240, 339, 340, 799, 800, 801, 5000] {
            let n = 4 * core + rest;
            let x = signal(n, 1);
            let inp = dir.path().join("in.f32");
            let out = dir.path().join("out.f32");
            std::fs::write(&inp, x.iter().flat_map(|v| v.to_le_bytes()).collect::<Vec<u8>>()).unwrap();
            let g = geo(n, core, 800, 100);
            let written = run_chunked(
                &inp,
                &out,
                rate,
                1,
                g,
                OutputCheck { rate, channels: 1, shortfall: tail, tolerance: 0 },
                dir.path(),
                fake_helper(tail),
                |_, _| {},
                || false,
            )
            .unwrap_or_else(|e| panic!("remainder {rest}: {e:#}"));
            assert_eq!(written, n - tail, "remainder {rest}");
        }
    }

    #[test]
    fn the_driver_refuses_a_misaligned_chunk_and_stops_on_cancel() {
        let dir = tempfile::tempdir().unwrap();
        let n = 8000u64 * 20;
        let inp = dir.path().join("in.f32");
        std::fs::write(&inp, vec![0u8; (n * 4) as usize]).unwrap();
        let g = geo(n, 8000 * 6, 800, 100);
        let check = OutputCheck { rate: 8000, channels: 1, shortfall: 240, tolerance: 10 };
        let run = |tail: u64, cancel_after: usize| {
            let calls = std::cell::Cell::new(0usize);
            let mut helper = fake_helper(tail);
            run_chunked(
                &inp,
                &dir.path().join("out.f32"),
                8000,
                1,
                g,
                check,
                dir.path(),
                |p, k| {
                    calls.set(calls.get() + 1);
                    helper(p, k)
                },
                |_, _| {},
                || calls.get() >= cancel_after,
            )
            .map(|_| calls.get())
        };
        let e = run(300, usize::MAX).unwrap_err();
        assert!(format!("{e:#}").contains("chunk 1 of 4"), "{e:#}");
        let e = run(240, 2).unwrap_err();
        assert!(format!("{e:#}").contains("cancelled"), "{e:#}");
        assert_eq!(run(245, usize::MAX).unwrap(), 4);
    }
}
