//! An encode's progress, counted from the frames VapourSynth delivered
//! (task #179).
//!
//! The encoder's own count (ffmpeg's `-progress` `frame=`) lags what vspipe
//! has delivered by the encoder's delay: x264 `veryfast` writes its first
//! frame only after ~25 input frames, so a slow pipeline (QTGMC + an AI
//! upscale at ~2 fps) showed nothing for many seconds, and at the end the
//! count sat still while vspipe finished. And ffmpeg's `fps=` is an average
//! since the encoder started, start-up included, so the first ETA was absurd
//! (`fps 0.1, eta 2490 s`).
//!
//! So the encode's vspipe runs with `-p`, which writes `Frame: N/M\r` to
//! stderr as frames are written to the encoder; [`split_progress_lines`]
//! splits on `\r` as well as `\n`, [`parse_vspipe_progress`] reads the
//! count, and [`ProgressTracker`] turns the two counts into what is
//! reported: a frame that never goes back, and a rate (and ETA) measured
//! only past start-up.

use std::collections::VecDeque;
use std::io::BufRead;
use std::time::Instant;

/// The rate needs this many frames past the first delivered one...
pub const MIN_RATE_FRAMES: i32 = 5;
/// ...and this long past it, before a rate (and so an ETA) is reported.
pub const MIN_RATE_SECS: f64 = 3.0;
/// The rate is measured over this much of the recent past.
pub const RATE_WINDOW_SECS: f64 = 10.0;

/// The lines of a child's stderr, split at `\n` **and** `\r`, empty pieces
/// dropped, bytes that are not UTF-8 replaced (as `lossy_lines`). vspipe's
/// `-p` separates its progress updates with `\r` only, and ends with its
/// `Output N frames …` line after one: read by `\n` alone, that final line
/// would be glued to the updates, out of sight of `vspipe_exit`'s guard.
pub fn split_progress_lines<R: BufRead>(mut reader: R) -> impl Iterator<Item = String> {
    // Never `read_until(b'\n')`: vspipe writes no `\n` until its final
    // line, so every update would wait for the end of the encode.
    let mut line = Vec::new();
    std::iter::from_fn(move || loop {
        let (consumed, done) = match reader.fill_buf() {
            Ok([]) | Err(_) => {
                if line.is_empty() {
                    return None;
                }
                let out = String::from_utf8_lossy(&line).into_owned();
                line.clear();
                return Some(out);
            }
            Ok(chunk) => match chunk.iter().position(|b| *b == b'\n' || *b == b'\r') {
                Some(i) => {
                    line.extend_from_slice(&chunk[..i]);
                    (i + 1, true)
                }
                None => {
                    line.extend_from_slice(chunk);
                    (chunk.len(), false)
                }
            },
        };
        reader.consume(consumed);
        if done && !line.is_empty() {
            let out = String::from_utf8_lossy(&line).into_owned();
            line.clear();
            return Some(out);
        }
    })
}

/// A vspipe `-p` progress line: `Frame: N/M`, or `Frame: N` when the length
/// is unknown (R78 prints an fps after either when it has one). The frames
/// written so far, and the length if given.
pub fn parse_vspipe_progress(line: &str) -> Option<(i32, Option<i32>)> {
    let rest = line.trim().strip_prefix("Frame:")?.trim_start();
    let counts = rest.split_whitespace().next()?;
    match counts.split_once('/') {
        Some((n, m)) => Some((n.parse().ok()?, Some(m.parse().ok()?))),
        None => Some((counts.parse().ok()?, None)),
    }
}

/// What one poll reports.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ProgressReport {
    /// Frames done: the larger of delivered and encoded, never lower than
    /// the last report, at most `total`.
    pub frame: i32,
    pub total: i32,
    /// Frames the encoder has written (what is in the file).
    pub encoded: i32,
    /// Measured frames per second, 0 until measured.
    pub fps: f64,
    /// Seconds left, 0 until the rate is measured.
    pub eta: f64,
}

/// Turns the two counts into reports (see the module comment). Time is
/// passed in, so it is tested without processes.
#[derive(Debug, Default)]
pub struct ProgressTracker {
    last_frame: i32,
    max_total: i32,
    /// When the first frame arrived, and its count.
    first: Option<(Instant, i32)>,
    /// (time, frame) samples, the last [`RATE_WINDOW_SECS`].
    samples: VecDeque<(Instant, i32)>,
    smoothed: f64,
}

impl ProgressTracker {
    pub fn new() -> Self {
        Self::default()
    }

    /// One poll: `delivered` (vspipe's count), `encoded` (ffmpeg's) and the
    /// pipeline's output total (0 while unknown). `None` until the total is
    /// known.
    pub fn update(&mut self, now: Instant, delivered: i32, encoded: i32, total: i32) -> Option<ProgressReport> {
        // The total never goes down (a bar jumping back), and a count past
        // it means the metadata was wrong.
        if total > self.max_total {
            self.max_total = total;
        }
        let mut frame = delivered.max(encoded).max(self.last_frame);
        if self.max_total > 0 && frame > self.max_total {
            // Delivered past the encode's total: vspipe pads (Soft Telecine's
            // whole cycles) or the encoder stops early. The encoder's own
            // count is the authority then.
            frame = self.max_total.max(encoded);
            self.max_total = frame;
        }
        if frame < self.last_frame {
            frame = self.last_frame;
        }
        self.last_frame = frame;

        if frame > 0 {
            let first = *self.first.get_or_insert((now, frame));
            self.samples.push_back((now, frame));
            while self.samples.len() > 2
                && now.duration_since(self.samples[0].0).as_secs_f64() > RATE_WINDOW_SECS
            {
                self.samples.pop_front();
            }
            let since = now.duration_since(first.0).as_secs_f64();
            if frame - first.1 >= MIN_RATE_FRAMES && since >= MIN_RATE_SECS {
                let (t0, n0) = self.samples[0];
                let span = now.duration_since(t0).as_secs_f64();
                let rate = if self.samples.len() >= 2 && span > 0.0 && frame > n0 {
                    (frame - n0) as f64 / span
                } else {
                    (frame - first.1) as f64 / since
                };
                self.smoothed = if self.smoothed <= 0.0 {
                    rate
                } else {
                    0.15 * rate + 0.85 * self.smoothed
                };
            }
        }

        if self.max_total <= 0 {
            return None;
        }
        let eta = if self.smoothed > 0.0 && self.max_total > frame {
            (self.max_total - frame) as f64 / self.smoothed
        } else {
            0.0
        };
        Some(ProgressReport {
            frame,
            total: self.max_total,
            encoded,
            fps: self.smoothed,
            eta,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    /// A reader whose data ends in `\r` updates and then would block (a
    /// pipe vspipe has not written its final line to): each update must be
    /// returned before the reader is asked for more than it has.
    struct Chunks(Vec<&'static [u8]>, usize);
    impl std::io::Read for Chunks {
        fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
            let Some(chunk) = self.0.get(self.1) else {
                panic!("read past the data: an update was held back for a \\n");
            };
            self.1 += 1;
            out[..chunk.len()].copy_from_slice(chunk);
            Ok(chunk.len())
        }
    }

    #[test]
    fn updates_are_returned_before_any_newline_arrives() {
        let reader = std::io::BufReader::new(Chunks(
            vec![b"Script evaluation done\nFrame: 2/", b"10\rFrame: 4/10\r"],
            0,
        ));
        let mut lines = split_progress_lines(reader);
        assert_eq!(lines.next().as_deref(), Some("Script evaluation done"));
        assert_eq!(lines.next().as_deref(), Some("Frame: 2/10"));
        assert_eq!(lines.next().as_deref(), Some("Frame: 4/10"));
    }

    fn secs(s: f64) -> Duration {
        Duration::from_secs_f64(s)
    }

    #[test]
    fn vspipe_progress_lines_are_split_at_carriage_returns() {
        let bytes: &[u8] = b"Script evaluation done in 0.05 seconds\nFrame: 2/20\rFrame: 10/20\r\
            Frame: 20/20\rOutput 20 frames in 1.08 seconds (18.53 fps)\n";
        let lines: Vec<String> = split_progress_lines(bytes).collect();
        assert_eq!(lines, vec![
            "Script evaluation done in 0.05 seconds",
            "Frame: 2/20",
            "Frame: 10/20",
            "Frame: 20/20",
            "Output 20 frames in 1.08 seconds (18.53 fps)",
        ]);
        // CRLF, a last line without an end, and bytes that are not UTF-8.
        let lines: Vec<String> = split_progress_lines(&b"a\r\nbad \xff\nlast"[..]).collect();
        assert_eq!(lines, vec!["a", "bad \u{fffd}", "last"]);
        assert_eq!(split_progress_lines(&b""[..]).count(), 0);
    }

    #[test]
    fn vspipe_progress_is_parsed() {
        assert_eq!(parse_vspipe_progress("Frame: 10/20"), Some((10, Some(20))));
        assert_eq!(parse_vspipe_progress("Frame: 10/20 (3.10 fps)"), Some((10, Some(20))));
        assert_eq!(parse_vspipe_progress("Frame: 7"), Some((7, None)));
        assert_eq!(parse_vspipe_progress("Frame: 7 (1.00 fps)"), Some((7, None)));
        assert_eq!(parse_vspipe_progress("Output 20 frames in 1.08 seconds"), None);
        assert_eq!(parse_vspipe_progress("Frame: x/20"), None);
        assert_eq!(parse_vspipe_progress("Error: Frame: 1/2"), None);
    }

    /// Feeds `(seconds, delivered, encoded)` polls with a fixed total.
    fn run(total: i32, polls: &[(f64, i32, i32)]) -> Vec<Option<ProgressReport>> {
        let t0 = Instant::now();
        let mut tracker = ProgressTracker::new();
        polls
            .iter()
            .map(|&(t, d, e)| tracker.update(t0 + secs(t), d, e, total))
            .collect()
    }

    #[test]
    fn the_first_report_comes_with_the_total_and_no_rate() {
        let r = run(250, &[(0.0, 0, 0), (12.0, 1, 0)]);
        let first = r[0].unwrap();
        assert_eq!((first.frame, first.total, first.fps, first.eta), (0, 250, 0.0, 0.0));
        let one = r[1].unwrap();
        assert_eq!((one.frame, one.encoded, one.fps, one.eta), (1, 0, 0.0, 0.0));
        assert!(run(0, &[(1.0, 5, 0)])[0].is_none(), "no total, nothing to report");
    }

    #[test]
    fn no_rate_until_five_frames_and_three_seconds_past_the_first() {
        // 4 frames past the first, long after it: not yet.
        let r = run(250, &[(20.0, 1, 0), (30.0, 5, 0)]);
        assert_eq!(r[1].unwrap().eta, 0.0);
        // 9 frames past the first, but within 3 s: not yet.
        let r = run(250, &[(20.0, 1, 0), (22.0, 10, 0)]);
        assert_eq!(r[1].unwrap().fps, 0.0);
        // Both: a rate.
        let r = run(250, &[(20.0, 1, 0), (23.0, 7, 0)]);
        assert!(r[1].unwrap().fps > 0.0);
    }

    #[test]
    fn start_up_is_left_out_of_the_rate() {
        // 20 s of start-up, then 2 frames a second: about 2 fps, not the
        // ~0.1 an average from the start gives.
        let mut polls = vec![(0.0, 0, 0)];
        for i in 0..=40 {
            let t = 20.0 + i as f64 * 0.5;
            polls.push((t, 1 + i, (i - 25).max(0)));
        }
        let last = run(250, &polls).last().unwrap().unwrap();
        assert!((last.fps - 2.0).abs() < 0.05, "fps {}", last.fps);
        let left = (250 - last.frame) as f64 / 2.0;
        assert!((last.eta - left).abs() < 3.0, "eta {} vs {}", last.eta, left);
    }

    #[test]
    fn the_frame_never_goes_back_and_follows_whichever_count_is_ahead() {
        let r = run(100, &[(1.0, 10, 0), (2.0, 4, 2), (3.0, 12, 30), (4.0, 20, 30)]);
        let frames: Vec<i32> = r.iter().map(|p| p.unwrap().frame).collect();
        assert_eq!(frames, vec![10, 10, 30, 30]);
        assert_eq!(r[2].unwrap().encoded, 30);
    }

    #[test]
    fn delivery_keeps_advancing_while_the_encoder_count_stalls() {
        let r = run(250, &[(80.0, 150, 128), (90.0, 200, 128), (100.0, 250, 128)]);
        let frames: Vec<i32> = r.iter().map(|p| p.unwrap().frame).collect();
        assert_eq!(frames, vec![150, 200, 250]);
        assert!(r.iter().all(|p| p.unwrap().encoded == 128));
    }

    #[test]
    fn a_count_past_the_total_is_clamped_or_raises_it() {
        // vspipe delivered more than the encode keeps.
        let r = run(100, &[(1.0, 110, 90)]);
        assert_eq!((r[0].unwrap().frame, r[0].unwrap().total), (100, 100));
        // The encoder itself went past: the total was wrong.
        let r = run(100, &[(1.0, 110, 105)]);
        assert_eq!((r[0].unwrap().frame, r[0].unwrap().total), (105, 105));
        // A total that shrinks is not believed.
        let t0 = Instant::now();
        let mut tracker = ProgressTracker::new();
        tracker.update(t0, 1, 0, 100);
        assert_eq!(tracker.update(t0 + secs(1.0), 2, 0, 80).unwrap().total, 100);
    }
}
