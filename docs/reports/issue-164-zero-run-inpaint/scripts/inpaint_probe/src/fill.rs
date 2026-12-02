//! The detector under test: which interior zero runs count as a capture
//! dropout, filled with cathar's `inpaint_gap`. Two implementations that must
//! agree byte for byte:
//!
//! * [`fill_whole`]: the reference. Each accepted run is filled by
//!   `cathar::inpaint_gap` on the *whole* channel, exactly as cathar's own
//!   `inpaint_auto` calls it (a full copy per gap).
//! * [`Streamer`]: chunks in, chunks out, bounded memory. Each accepted run is
//!   filled on a slice holding exactly the window `inpaint_gap` reads, so the
//!   result is the reference's by construction.

/// The rule's numbers, in samples at the stream's rate.
#[derive(Clone, Copy, Debug)]
pub struct Rules {
    pub min: usize,
    pub max: usize,
    pub border: usize,
    pub border_db: f64,
}

/// cathar 0.8.0's `inpaint_gap` falls back to a linear ramp above this many
/// samples (`MAX_SOLVE`).
pub const CATHAR_MAX_SOLVE: usize = 2048;

impl Rules {
    pub fn for_rate(rate: u32, min_ms: f64, max_ms: f64, border_ms: f64, border_db: f64) -> Self {
        let s = |ms: f64| (ms / 1000.0 * rate as f64).round() as usize;
        Rules {
            min: s(min_ms).max(2),
            max: s(max_ms).min(CATHAR_MAX_SOLVE),
            border: s(border_ms).max(1),
            border_db,
        }
    }
}

/// How far either side of a gap of `len` samples `inpaint_gap` reads
/// (cathar 0.8.0 inpaint.rs: `ctx = (len * 4).max(p * 8).max(1024)`,
/// `p = len.clamp(32, 128)`).
pub fn ctx_for(len: usize) -> usize {
    let p = len.clamp(32, 128);
    (len * 4).max(p * 8).max(1024)
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Verdict {
    Filled,
    TooShort,
    TooLong,
    Edge,
    Quiet,
}

impl Verdict {
    pub fn name(self) -> &'static str {
        match self {
            Verdict::Filled => "filled",
            Verdict::TooShort => "too_short",
            Verdict::TooLong => "too_long",
            Verdict::Edge => "edge",
            Verdict::Quiet => "quiet",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Run {
    pub start: u64,
    pub len: u64,
    pub before_db: f64,
    pub after_db: f64,
    pub verdict: Verdict,
}

fn rms_db(x: &[f32]) -> f64 {
    if x.is_empty() {
        return -200.0;
    }
    let s: f64 = x.iter().map(|&v| v as f64 * v as f64).sum();
    10.0 * (s / x.len() as f64 + 1e-20).log10()
}

/// Judge a run in `x` (local indices `s..e`); `x` must hold `border` samples
/// each side or the file's edge.
fn judge(x: &[f32], s: usize, e: usize, r: &Rules, at_file_start: bool, at_file_end: bool) -> Run {
    let len = e - s;
    let before = &x[s.saturating_sub(r.border)..s];
    let after = &x[e..(e + r.border).min(x.len())];
    let (b, a) = (rms_db(before), rms_db(after));
    let verdict = if at_file_start || at_file_end {
        Verdict::Edge
    } else if len < r.min {
        Verdict::TooShort
    } else if len > r.max {
        Verdict::TooLong
    } else if b < r.border_db || a < r.border_db {
        Verdict::Quiet
    } else {
        Verdict::Filled
    };
    // Borders are only judged for runs of a fillable length; an edge or long
    // run's may not be in a streamed buffer, so neither side reports them.
    let (b, a) = match verdict {
        Verdict::Edge | Verdict::TooLong => (f64::NEG_INFINITY, f64::NEG_INFINITY),
        _ => (b, a),
    };
    Run { start: s as u64, len: len as u64, before_db: b, after_db: a, verdict }
}

/// The reference: whole channel, `inpaint_gap` on the whole buffer.
pub fn fill_whole(x: &mut Vec<f32>, r: &Rules) -> Vec<Run> {
    let n = x.len();
    let mut runs = Vec::new();
    let mut i = 0;
    while i < n {
        if x[i] != 0.0 {
            i += 1;
            continue;
        }
        let s = i;
        while i < n && x[i] == 0.0 {
            i += 1;
        }
        let run = judge(x, s, i, r, s == 0, i == n);
        if run.verdict == Verdict::Filled {
            *x = cathar::inpaint_gap(x, s, i - s, 3);
        }
        runs.push(run);
    }
    runs
}

/// cathar's own function, for comparison.
pub fn cathar_auto(x: &[f32], rate: u32, max_ms: f32) -> Vec<f32> {
    cathar::inpaint_auto(x, rate, max_ms)
}

/// Chunks in, chunks out. Keeps at most the window an undecided run needs.
pub struct Streamer {
    r: Rules,
    buf: Vec<f32>,
    /// Global index of `buf[0]`.
    base: u64,
    /// Global index scanning resumes from (start of an undecided run, or past
    /// the last decided one).
    pos: u64,
    /// Global start of a run already longer than `max` whose end hasn't
    /// arrived: its samples are emitted as they come.
    long_run: Option<u64>,
    pub runs: Vec<Run>,
    pub peak_buf: usize,
}

impl Streamer {
    pub fn new(r: Rules) -> Self {
        Streamer { r, buf: Vec::new(), base: 0, pos: 0, long_run: None, runs: Vec::new(), peak_buf: 0 }
    }

    /// History kept behind `pos`: the left context of the largest gap and the
    /// before-border.
    fn history(&self) -> usize {
        ctx_for(self.r.max).max(self.r.border)
    }

    pub fn push(&mut self, chunk: &[f32]) -> Vec<f32> {
        self.buf.extend_from_slice(chunk);
        self.peak_buf = self.peak_buf.max(self.buf.len());
        self.process(false);
        self.emit(false)
    }

    pub fn finish(&mut self) -> Vec<f32> {
        self.process(true);
        self.emit(true)
    }

    fn process(&mut self, eof: bool) {
        let end = self.base + self.buf.len() as u64;
        loop {
            let li = |g: u64, base: u64| (g - base) as usize;
            // A long run still going: skip its zeros.
            if let Some(start) = self.long_run {
                let mut i = li(self.pos, self.base);
                while i < self.buf.len() && self.buf[i] == 0.0 {
                    i += 1;
                }
                let g = self.base + i as u64;
                if i == self.buf.len() && !eof {
                    self.pos = g;
                    return;
                }
                let len = (g - start) as usize;
                let ls = start.saturating_sub(self.base) as usize;
                let mut run = judge(&self.buf, ls.min(li(g, self.base)), li(g, self.base), &self.r, start == 0, i == self.buf.len());
                run.start = start;
                run.len = len as u64;
                if run.verdict != Verdict::Edge {
                    run.verdict = Verdict::TooLong;
                }
                run.before_db = f64::NEG_INFINITY;
                run.after_db = f64::NEG_INFINITY;
                self.runs.push(run);
                self.long_run = None;
                self.pos = g;
                continue;
            }
            // Next zero.
            let mut i = li(self.pos, self.base);
            while i < self.buf.len() && self.buf[i] != 0.0 {
                i += 1;
            }
            if i == self.buf.len() {
                self.pos = end;
                return;
            }
            let s = i;
            while i < self.buf.len() && self.buf[i] == 0.0 {
                i += 1;
            }
            let gs = self.base + s as u64;
            if i == self.buf.len() && !eof {
                if i - s > self.r.max {
                    // Too long whatever comes next.
                    self.long_run = Some(gs);
                    self.pos = end;
                } else {
                    self.pos = gs;
                }
                return;
            }
            let len = i - s;
            let need_after = if (self.r.min..=self.r.max).contains(&len) {
                ctx_for(len).max(self.r.border)
            } else {
                self.r.border
            };
            if !eof && i + need_after > self.buf.len() {
                self.pos = gs;
                return;
            }
            let at_end = eof && i == self.buf.len();
            let mut run = judge(&self.buf, s, i, &self.r, gs == 0, at_end);
            if run.verdict == Verdict::Filled {
                // The slice inpaint_gap reads on the whole buffer: [s - ctx, e + ctx),
                // clipped to the file. `buf` holds it (history / need_after).
                let ctx = ctx_for(len);
                let w0 = s.saturating_sub(ctx);
                assert!(w0 > 0 || self.base == 0 || s >= ctx, "history too short");
                let w1 = (i + ctx).min(self.buf.len());
                let filled = cathar::inpaint_gap(&self.buf[w0..w1], s - w0, len, 3);
                self.buf[s..i].copy_from_slice(&filled[s - w0..i - w0]);
            }
            run.start = gs;
            self.runs.push(run);
            self.pos = self.base + i as u64;
        }
    }

    fn emit(&mut self, eof: bool) -> Vec<f32> {
        let keep_from = if eof { self.base + self.buf.len() as u64 } else { self.pos.saturating_sub(self.history() as u64) };
        if keep_from <= self.base {
            return Vec::new();
        }
        let k = (keep_from - self.base) as usize;
        let out: Vec<f32> = self.buf.drain(..k).collect();
        self.base = keep_from;
        out
    }
}

/// Stream `x` through a [`Streamer`] in chunks of `chunk` samples.
pub fn fill_streamed(x: &[f32], r: &Rules, chunk: usize) -> (Vec<f32>, Vec<Run>, usize) {
    let mut st = Streamer::new(*r);
    let mut out = Vec::with_capacity(x.len());
    for c in x.chunks(chunk.max(1)) {
        out.extend(st.push(c));
    }
    out.extend(st.finish());
    (out, st.runs, st.peak_buf)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn noise(n: usize, seed: u64) -> Vec<f32> {
        let mut s = seed;
        (0..n)
            .map(|i| {
                s = s.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let u = ((s >> 33) as f64 / (1u64 << 31) as f64) - 0.5;
                (0.3 * (i as f64 * 0.05).sin() + 0.2 * u) as f32
            })
            .collect()
    }

    #[test]
    fn streamed_equals_whole() {
        let r = Rules::for_rate(48000, 1.0, 40.0, 10.0, -50.0);
        let mut x = noise(480_000, 7);
        // gaps: accepted, short, long, quiet-bordered, at both edges, near each other
        for (s, l) in [(1000usize, 300usize), (50_000, 20), (90_000, 1920), (90_000 + 1925, 900), (200_000, 5000),
                       (300_000, 2048), (301_000, 60), (420_000, 700)] {
            for v in &mut x[s..s + l] {
                *v = 0.0;
            }
        }
        for v in &mut x[..40] { *v = 0.0; }
        for v in &mut x[479_900..] { *v = 0.0; }
        for v in &mut x[399_000..400_000] { *v *= 1e-4; }
        for v in &mut x[400_000..400_100] { *v = 0.0; }
        let mut whole = x.clone();
        let wr = fill_whole(&mut whole, &r);
        for chunk in [1usize, 997, 4096, 48_000, 480_000] {
            let (s, sr, _) = fill_streamed(&x, &r, chunk);
            assert_eq!(s.len(), whole.len());
            assert!(s.iter().zip(&whole).all(|(a, b)| a.to_bits() == b.to_bits()), "chunk {chunk}");
            assert_eq!(sr, wr, "chunk {chunk}");
        }
        assert!(wr.iter().any(|r| r.verdict == Verdict::Filled));
        assert!(wr.iter().any(|r| r.verdict == Verdict::Quiet));
        assert!(wr.iter().any(|r| r.verdict == Verdict::TooLong));
        assert!(wr.iter().any(|r| r.verdict == Verdict::TooShort));
        assert_eq!(wr.iter().filter(|r| r.verdict == Verdict::Edge).count(), 2);
    }
}
