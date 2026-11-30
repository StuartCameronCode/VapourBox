//! The output timeline the app's frame step controls move through (task #146).
//!
//! The encode's output frame `k` (0 at the in-point, `origin`) sits at source
//! position `origin + k * den / num`, where `num / den` is the whole
//! pipeline's frame-rate change ([`ProcessingPipeline::rate_ratio`]). The app
//! numbers these frames `N = k + first_output`, with
//! `first_output = floor(origin * num / den)`: without an in-point `N` is the
//! export's own frame number, and with one the numbering still counts from the
//! start of the source while keeping the trimmed export's phase (output 0 is
//! the first grid point at or after source position 0).
//!
//! Under a decimation (IVTC, Soft Telecine at 29.97) the position is the
//! output frame's nominal time on the output timeline; which source frame
//! VDecimate kept depends on the picture.
//!
//! `--output-timeline` prints this; `--output-frame N` previews output `N`.

use serde::Serialize;

use super::ProcessingPipeline;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OutputTimeline {
    /// The pipeline's frame-rate change, output/input, reduced.
    pub rate_num: u64,
    pub rate_den: u64,
    /// The encode's in-point: where its output frame 0 sits.
    pub origin: u64,
    /// The number of the encode's output frame 0.
    pub first_output: u64,
    /// The last output frame number there is.
    pub last_output: u64,
    /// The source's length in frames.
    pub source_frames: u64,
}

fn floor_div(a: i64, b: i64) -> i64 {
    a.div_euclid(b)
}

fn ceil_div(a: i64, b: i64) -> i64 {
    -(-a).div_euclid(b)
}

impl OutputTimeline {
    pub fn new(pipeline: &ProcessingPipeline, origin: u64, source_frames: u64) -> Self {
        let (num, den) = pipeline.rate_ratio();
        Self::with_ratio(num, den, origin, source_frames)
    }

    pub fn with_ratio(num: u64, den: u64, origin: u64, source_frames: u64) -> Self {
        let (num, den) = (num.max(1), den.max(1));
        let origin = origin.min(source_frames.saturating_sub(1));
        let first_output = origin * num / den;
        // As many outputs as the encode makes from the in-point to the end
        // (the passes floor their counts), at least one.
        let after = ((source_frames - origin.min(source_frames)) * num / den).max(1);
        Self {
            rate_num: num,
            rate_den: den,
            origin,
            first_output,
            last_output: first_output + after - 1,
            source_frames,
        }
    }

    pub fn is_identity(&self) -> bool {
        self.rate_num == self.rate_den
    }

    /// The encode's output index for output frame number `n`.
    pub fn encode_index(&self, n: u64) -> i64 {
        n as i64 - self.first_output as i64
    }

    /// The output frame number for the encode's output index `k`.
    pub fn output_number(&self, k: i64) -> i64 {
        k + self.first_output as i64
    }

    /// The source frame output `n` falls in: its position's whole part,
    /// within the source.
    pub fn source_frame(&self, n: u64) -> u64 {
        let k = self.encode_index(n);
        let t = self.origin as i64 + floor_div(k * self.rate_den as i64, self.rate_num as i64);
        t.clamp(0, self.source_frames.saturating_sub(1) as i64) as u64
    }

    /// The output a preview of source frame `t` shows on its own: the first
    /// output in `[t, t + 1)`, or, if `t` has none, the one before it (the
    /// rule `ProcessingPipeline::preview_output` applies).
    pub fn output_for_source_frame(&self, t: u64) -> u64 {
        let (num, den) = (self.rate_num as i64, self.rate_den as i64);
        let kt = t as i64 - self.origin as i64;
        let mut lo = ceil_div(kt * num, den);
        if lo * den >= (kt + 1) * num {
            lo -= 1;
        }
        self.output_number(lo).clamp(0, self.last_output as i64) as u64
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{FrameRateMethod, FrameRateParameters, QTGMCParameters};

    #[test]
    fn numbering_counts_from_the_source_in_the_exports_phase() {
        // 24 -> 60: 5/2.
        let t = OutputTimeline::with_ratio(5, 2, 0, 10);
        assert_eq!((t.first_output, t.last_output), (0, 24));
        assert_eq!(t.source_frame(0), 0);
        assert_eq!(t.source_frame(1), 0);
        assert_eq!(t.source_frame(3), 1);
        // In-point at 3: its output 0 is at 3.0, numbered floor(7.5) = 7, at
        // 3 - 7 * 0.4 = 0.2 from source 0.
        let t = OutputTimeline::with_ratio(5, 2, 3, 10);
        assert_eq!(t.first_output, 7);
        assert_eq!(t.encode_index(0), -7);
        assert_eq!(t.source_frame(0), 0);
        assert_eq!(t.source_frame(7), 3);
        assert_eq!(t.last_output, 7 + 17 - 1);
    }

    #[test]
    fn a_source_frame_shows_its_first_output_or_the_one_before() {
        let t = OutputTimeline::with_ratio(5, 2, 0, 10);
        let firsts: Vec<u64> = (0..5).map(|f| t.output_for_source_frame(f)).collect();
        assert_eq!(firsts, vec![0, 3, 5, 8, 10]);
        // 50 -> 25: odd source frames have none of their own.
        let t = OutputTimeline::with_ratio(1, 2, 0, 10);
        let firsts: Vec<u64> = (0..6).map(|f| t.output_for_source_frame(f)).collect();
        assert_eq!(firsts, vec![0, 0, 1, 1, 2, 2]);
        // Identity: output n is source frame n.
        let t = OutputTimeline::with_ratio(1, 1, 4, 10);
        assert!(t.is_identity());
        for f in 0..10 {
            assert_eq!(t.output_for_source_frame(f), f);
            assert_eq!(t.source_frame(f), f);
        }
    }

    #[test]
    fn the_ratio_is_the_whole_pipelines() {
        let doubled = ProcessingPipeline::default();
        assert_eq!(doubled.rate_ratio(), (2, 1));
        let p = ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: true, ..Default::default() },
            frame_rate: FrameRateParameters {
                enabled: true,
                target: crate::models::FrameRateTarget::Custom,
                custom_fps: 60.0,
                method: FrameRateMethod::Rife,
                source_fps_num: Some(25),
                source_fps_den: Some(1),
                ..Default::default()
            },
            ..Default::default()
        };
        assert_eq!(p.rate_ratio(), (12, 5));
        assert_eq!(OutputTimeline::new(&p, 0, 100).last_output, 239);
    }

    /// The app's twin (`OutputTimeline` in Dart) checks its arithmetic
    /// against these.
    #[test]
    fn the_vectors_file_is_current() {
        let cases: [(u64, u64, u64, u64); 7] =
            [(1, 1, 0, 30), (2, 1, 0, 30), (5, 2, 0, 30), (5, 2, 3, 30), (4, 5, 7, 30), (1, 2, 1, 30), (12, 5, 5, 30)];
        let mut rows = vec![];
        for (num, den, origin, frames) in cases {
            let t = OutputTimeline::with_ratio(num, den, origin, frames);
            let source_frame: Vec<u64> = (0..=t.last_output).map(|n| t.source_frame(n)).collect();
            let output_for: Vec<u64> = (0..frames).map(|f| t.output_for_source_frame(f)).collect();
            rows.push(serde_json::json!({
                "timeline": t,
                "sourceFrame": source_frame,
                "outputForSourceFrame": output_for,
            }).to_string());
        }
        let text = format!("[\n  {}\n]\n", rows.join(",\n  "));
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../Tests/TestResources/output_timeline_vectors.json");
        if std::env::var("VAPOURBOX_UPDATE_VECTORS").is_ok() {
            std::fs::write(&path, &text).unwrap();
        }
        let on_disk = std::fs::read_to_string(&path).unwrap_or_default().replace("\r\n", "\n");
        assert_eq!(on_disk, text, "run with VAPOURBOX_UPDATE_VECTORS=1 to regenerate {}", path.display());
    }
}
