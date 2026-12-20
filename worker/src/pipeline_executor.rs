//! Pipeline executor for vspipe | ffmpeg.

use std::fs;
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

#[cfg(unix)]
use std::os::unix::process::ExitStatusExt;

use anyhow::{bail, Context, Result};

/// Marker embedded in the error when vspipe skips VapourSynth plugin autoload
/// (a required plugin namespace fails to register). Under heavy parallel CI
/// load this happens intermittently; the worker detects this marker and retries
/// the encode with a fresh vspipe, which re-runs autoload and almost always
/// succeeds. Kept as a stable substring so `main` can match it on the error.
pub const PLUGIN_AUTOLOAD_MARKER: &str = "[plugin-autoload-failed]";

/// `prores_ks` declares `bits_per_mb` with this maximum. Above it ffmpeg
/// rejects the option and the encode dies having written nothing, so a value
/// arriving from a preset or an imported config is clamped rather than passed.
pub const PRORES_MAX_BITS_PER_MB: u32 = 8192;

/// True if a vspipe stderr line is VapourSynth's plugin-autoload-skip signature
/// (e.g. "There is no attribute or namespace named fmtc. Did you mistype a
/// plugin namespace or forget to install a plugin?").
fn is_autoload_skip_line(line: &str) -> bool {
    line.contains("Did you mistype a plugin namespace")
        || line.contains("forget to install a plugin")
}

/// Whether a `progress=end` line belongs to the run currently executing.
///
/// The progress file is named `vb_progress_{job.id}`, and `job.id` is the queue
/// item's id — identical every time that item is re-run. ffmpeg writes
/// `progress=end` as it terminates, so a cancelled run leaves one behind, and
/// the next run's loop polls before its own ffmpeg has opened and truncated the
/// file.
///
/// Believing that line ends the progress loop on its first iteration. The worker
/// then blocks in `decoder.wait()` while the pipeline encodes at full speed
/// behind it: no progress is ever reported and the job never completes, so the
/// app sits on "processing" with a spinner. Four fixes were made in the app for
/// that symptom before the cause was found here.
///
/// A `progress=end` before this run has reported a single frame cannot be ours.
/// The file is also deleted before the pipeline starts; this is the belt to that
/// pair of braces, and the part that can be tested deterministically — the file
/// race depends on how fast ffmpeg opens its output, which is why the bug showed
/// up against a network share and never locally.
fn progress_end_is_ours(current_frame: i32) -> bool {
    current_frame > 0
}

/// Format an exit status for error messages, including signal info on Unix and
/// the NTSTATUS meaning of a Windows crash code.
pub(crate) fn format_exit_status(status: &std::process::ExitStatus) -> String {
    if let Some(code) = status.code() {
        if let Some(explanation) = windows_crash_explanation(code) {
            return format!("exit code {} — {}", code, explanation);
        }
        return format!("exit code {}", code);
    }
    #[cfg(unix)]
    {
        if let Some(sig) = status.signal() {
            let name = match sig {
                1 => "SIGHUP",
                2 => "SIGINT",
                4 => "SIGILL",
                6 => "SIGABRT",
                8 => "SIGFPE",
                9 => "SIGKILL",
                11 => "SIGSEGV",
                13 => "SIGPIPE",
                15 => "SIGTERM",
                _ => "unknown",
            };
            return format!("signal {} ({})", sig, name);
        }
    }
    "unknown status".to_string()
}

/// Plain-language meaning of a Windows NTSTATUS exit code, if it is one.
///
/// A native crash inside a plugin kills vspipe before it writes the Y4M header,
/// so the *encoder* ffmpeg sees an empty pipe ("Header too large") and the only
/// trace of the real cause is this number, which the job error carries since
/// task #28 (`vspipe_failure::blame`). Reported as a bare
/// `exit code -1073741795`, it names nothing at all: issue #82 took a round trip
/// with the reporter to establish that it meant a plugin needing AVX2 on a CPU
/// without it, and issue #83's CTMF crash reads almost identically.
///
/// Deliberately not `#[cfg(windows)]`: these are Windows codes, but a Unix
/// process exit code is 0-255 so there is nothing to collide with, and decoding
/// them everywhere keeps the mapping testable on every platform.
fn windows_crash_explanation(code: i32) -> Option<&'static str> {
    match code as u32 {
        0xC000_0005 => Some(
            "access violation inside vspipe or a plugin (a native crash, not a script error)",
        ),
        0xC000_001D => Some(
            "illegal instruction: a plugin used a CPU feature this machine does not have. \
             Run the worker with --probe-cpu to see what it has",
        ),
        0xC000_00FD => Some("stack overflow inside vspipe or a plugin"),
        // __fastfail: the UCRT's abort() raises it too, so an uncaught C++
        // exception (std::terminate) reads this way, not only detected heap
        // or stack corruption. Task #96's DCTFilter race was the former; on
        // macOS and Linux the same abort prints "terminate called after
        // throwing ...", so reproduce it there.
        0xC000_0409 => Some(
            "fail-fast: vspipe or a plugin aborted (an uncaught C++ exception, \
             or memory corruption it detected)",
        ),
        0xC000_0094 => Some("integer divide by zero inside vspipe or a plugin"),
        _ => None,
    }
}

/// Whether a vspipe exit status is a genuine failure: not success, an
/// interrupt, or a closed pipe (SIGPIPE, or its 141 shell form).
fn vspipe_genuinely_failed(status: &std::process::ExitStatus) -> bool {
    !matches!(status.code(), Some(0) | Some(130) | Some(141)) && !is_sigpipe(status)
}

/// Whether an exit status is a native crash: a crash signal on Unix (not a
/// SIGKILL/SIGTERM from outside, e.g. the OOM killer), an NTSTATUS crash code
/// on Windows. Such a process prints no Python error.
fn is_native_crash(status: &std::process::ExitStatus) -> bool {
    #[cfg(unix)]
    if let Some(sig) = status.signal() {
        use nix::sys::signal::Signal;
        return [Signal::SIGILL, Signal::SIGABRT, Signal::SIGBUS, Signal::SIGFPE, Signal::SIGSEGV]
            .iter()
            .any(|s| *s as i32 == sig);
    }
    match status.code() {
        Some(code) => windows_crash_explanation(code).is_some(),
        None => false,
    }
}

/// A directory private to one preview run, in the temp directory (so it
/// follows Settings → Temporary Files through `TMPDIR`), removed when it
/// drops, on every exit path. The job id in its name is only for whoever
/// reads the temp directory: two previews of one job get two directories
/// (task #93).
pub(crate) struct PreviewScratch {
    path: std::path::PathBuf,
}

impl PreviewScratch {
    pub(crate) fn new(job_id: &str) -> Result<Self> {
        let path = std::env::temp_dir()
            .join(format!("vapourbox_preview_{}_{}", job_id, uuid::Uuid::new_v4().simple()));
        // create_dir, not create_dir_all: a directory that already exists is
        // somebody else's.
        fs::create_dir(&path)
            .with_context(|| format!("Failed to create the preview's scratch directory {:?}", path))?;
        Ok(Self { path })
    }

    pub(crate) fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for PreviewScratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

/// A child's output, line by line, to its end. A line that is not UTF-8 is
/// decoded lossily rather than ending the read, as `lines().map_while(Ok)`
/// did: that dropped the rest of the error, and closed the pipe, so the
/// child's next write failed (task #93). The line ending (`\n` or `\r\n`) is
/// removed.
pub(crate) fn lossy_lines<R: BufRead>(mut reader: R) -> impl Iterator<Item = String> {
    let mut buf = Vec::new();
    std::iter::from_fn(move || {
        buf.clear();
        match reader.read_until(b'\n', &mut buf) {
            Ok(0) | Err(_) => None,
            Ok(_) => {
                while matches!(buf.last(), Some(b'\n') | Some(b'\r')) {
                    buf.pop();
                }
                Some(String::from_utf8_lossy(&buf).into_owned())
            }
        }
    })
}

/// True if the process was terminated by SIGPIPE (Unix only; always false
/// elsewhere). A vspipe SIGPIPE means the downstream consumer (ffmpeg) closed
/// the pipe — usually because ffmpeg itself failed, so the ffmpeg error is the
/// one worth reporting.
fn is_sigpipe(status: &std::process::ExitStatus) -> bool {
    #[cfg(unix)]
    {
        status.signal() == Some(13)
    }
    #[cfg(not(unix))]
    {
        let _ = status;
        false
    }
}

/// Whether the decoder ffmpeg's exit only says vspipe stopped reading its
/// output: success, an interrupt, or a failed write to the pipe.
///
/// A closed pipe is SIGPIPE (141) on Linux and EPIPE (224) on macOS, but on
/// Windows the write fails with EINVAL and ffmpeg exits -22, a code it also
/// uses for real argument errors. So a muxer write failure is recognised by
/// what the decoder said: its only output is the raw pipe, so a muxing error
/// can only be that pipe closing.
fn decoder_lost_its_reader(code: i32, stderr_tail: &str) -> bool {
    matches!(code, 0 | 130 | 141 | 224)
        || stderr_tail.contains("Error submitting a packet to the muxer")
        || stderr_tail.contains("Error muxing a packet")
}

/// The line the preview script prints when it decimates: `1` when VDecimate
/// dropped a frame of the target's cycle at or before the target (task #46).
const PREVIEW_DECIMATE_PREFIX: &str = "PREVIEW_DECIMATE:corr=";

/// The prefix of each vspipe stderr line the preview echoes as it arrives
/// (task #122). The app leaves these lines out of a failed preview's error
/// text (`PreviewGenerator`), which quotes vspipe's error already.
pub const VSPIPE_ECHO_PREFIX: &str = "vspipe: +";

/// Where the encode's picture ends, as a source frame number plus one: the
/// out-point, else the source's length. A preview job carries the source's
/// length as `total_frames` (the encode's is the trimmed count, but the
/// encode never asks). `None` when neither is known.
fn preview_encode_end(job: &VideoJob) -> Option<u64> {
    match (job.end_frame, job.total_frames) {
        (Some(end), _) if end >= 0 => Some(end as u64 + 1),
        (_, Some(total)) if total > 0 => Some(total as u64),
        _ => None,
    }
}

/// Decode window for a frame-accurate preview of source frame `target`, given
/// a temporal `radius`. Returns `(first, local, num_frames)`:
/// - `first`: first source frame to decode (clamped so it never goes below 0),
/// - `local`: the target's index *within* the decoded window,
/// - `num_frames`: how many source frames to decode — the window is
///   `[first ..= target + radius]`.
///
/// Pulled out as a pure function so the clamp-at-start behaviour (which the old
/// "middle of 11 frames" heuristic got wrong near the head of the clip) is unit
/// testable without ffmpeg.
fn preview_window(target: i32, radius: i32) -> (i32, i32, i32) {
    let target = target.max(0);
    let radius = radius.max(0);
    let first = (target - radius).max(0);
    let local = target - first;
    let num_frames = local + radius + 1;
    (first, local, num_frames)
}

/// The source's length the output timeline spans: its model's count, else
/// the job's (a preview job carries the whole source's).
fn timeline_source_frames(job: &VideoJob) -> u64 {
    job.model_frame_count()
        .or(job.total_frames)
        .unwrap_or(0)
        .max(0) as u64
}

/// The output timeline of `job` (task #146): its pipeline's rate change from
/// its in-point, over the whole source. What `--output-timeline` prints and
/// `--output-frame` resolves against.
pub fn output_timeline(job: &VideoJob) -> crate::models::OutputTimeline {
    let origin = job.start_frame.unwrap_or(0).max(0) as u64;
    crate::models::OutputTimeline::new(&job.effective_pipeline(), origin, timeline_source_frames(job))
}

/// Which source frame, and which of its output frames, a preview renders to
/// show output frame `n` of `timeline` (task #146). Starts from the source
/// frame `n`'s position falls in and moves a frame either way when the
/// preview's own walk puts the output in a neighbour (a down-conversion's
/// frame with no output of its own, a decimation's rounding). `end` is where
/// the encode's picture ends (`preview_encode_end`).
fn resolve_output_frame(
    pipeline: &ProcessingPipeline,
    timeline: &crate::models::OutputTimeline,
    n: u64,
    radius: i32,
    end: Option<u64>,
) -> (i32, u32) {
    let k = timeline.encode_index(n.min(timeline.last_output));
    let last = timeline.source_frames.saturating_sub(1) as i64;
    let start = timeline.source_frame(n) as i64;
    let mut t = start;
    let mut tried = Vec::new();
    while !tried.contains(&t) {
        tried.push(t);
        let (first, _, num_frames) = preview_window(t as i32, radius);
        let out = pipeline.preview_output_in(
            timeline.origin,
            first as u64,
            t as u64,
            0,
            end.map(|e| (num_frames as u64, e)),
        );
        let sub = k - out.encode_index;
        if sub < 0 && t > 0 {
            t -= 1;
        } else if sub >= out.sub_frames as i64 && t < last {
            t += 1;
        } else {
            return (t as i32, sub.clamp(0, out.sub_frames as i64 - 1) as u32);
        }
    }
    (start as i32, 0)
}

use crate::audio_restoration::{self, EncoderPriming, RestoredTrack, SoundCopy, SoundCut};
/// The `PREVIEW_INFO:` line a preview reports on stderr after rendering: the
/// frame it rendered, which of that frame's outputs, and — when not square —
/// the display aspect the encode will declare for it. The PNG carries no
/// aspect, so without that last token the app had to guess, and it guessed the
/// *source's* shape: a 720x576 4:3 source upscaled and padded to 1920x1080 was
/// drawn squashed into 4:3 (issue #149).
fn preview_info_line(
    job: &VideoJob,
    target: i32,
    out: &crate::models::PreviewOutput,
    output: Option<i64>,
) -> String {
    let mut line = format!(
        "PREVIEW_INFO:frame={} sub_frame={} sub_frames={} generated={}",
        target, out.sub_frame, out.sub_frames, out.generated as u8
    );
    // The output frame number on the app's output timeline (task #146).
    if let Some(n) = output {
        line.push_str(&format!(" output={n}"));
    }
    if let Some(token) = job
        .effective_pipeline()
        .output_aspect(job.input_sar.as_deref())
        .preview_token()
    {
        line.push(' ');
        line.push_str(&token);
    }
    line
}

use crate::comment_metadata::{self, CommentFile};
use crate::gpu_plugin::GpuPlugin;
use crate::hdr_metadata::HdrMetadata;
use crate::dependency_locator::DependencyLocator;
use crate::encode_progress;
use crate::models::{parse_ratio, AspectDeclaration, DeinterlaceMethod, EncoderFamily, FieldOrderSignal, LogLevel, ProcessingPipeline, ProgressInfo, SubtitleForm, VideoCodec, VideoJob};
use crate::pixel_format;
use crate::source_decode;
use crate::vspipe_exit;
use crate::vspipe_failure::{self, Blame};
use crate::progress_reporter::ProgressReporter;
use crate::script_generator::{PreviewParams, ScriptGenerator};
use crate::source_timing::SourceTimeline;

/// The encoder arguments that declare a still-interlaced picture's field order.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct FieldOrderArgs {
    /// Before `-i -` on the Y4M input: `-top 1` (TFF) or `-top 0` (BFF).
    pub input: Vec<String>,
    /// After the codec's quality args: `-flags +ildct` for ProRes; for x264
    /// `-flags +ildct -x264-params tff=1|bff=1`.
    pub encoder: Vec<String>,
}

/// The one decision about how the encode declares field order, used by every
/// builder of the encoder's arguments. Which codecs take part, and how, is
/// `VideoCodec::field_order_signal`.
///
/// vspipe writes `Ip` (progressive) in every Y4M header, whatever
/// `_FieldBased` says, so without this an interlaced picture is written as
/// progressive by every codec. Measured against FFmpeg 9.0
/// (docs/reports/2026-11-v210-field-order, docs/reports/2026-11-field-order-other-codecs):
///
/// - `-field_order tt` as an output option is inert: the encoder's field
///   order is overwritten from the frames' flags.
/// - `-top 1|0` on the Y4M input flags the frames, which gives `fiel 0x0209`
///   (TFF) / `0x020e` (BFF) in MOV and `tb` / `bt` in MKV, and FFV1 writes it
///   in its own bitstream too. AVI has no field order to write. `setfield` in
///   `-vf` works too, but a Custom FFmpeg Argument `-vf` replaces the chain
///   and would drop it.
/// - ProRes also carries a field flag in its own frame header, which stays
///   progressive unless the frame is coded as fields (`-flags +ildct`).
/// - `-top` alone changes nothing in an x264 stream. `+ildct` makes it MBAFF,
///   but libx264 starts from its default top-field-first and only follows the
///   frame flags later: on a BFF picture the fields are coded bottom-first
///   while the `pic_struct` SEI said top-first on 46 of 79 frames. Naming the
///   order in `-x264-params` makes every frame agree. A Custom FFmpeg
///   Argument `-x264-params` comes later and replaces it (the stream stays
///   MBAFF; only a BFF picture's SEI goes back to disagreeing).
/// - x264 cannot code a 4:2:0 picture as fields when its height is not a
///   multiple of 4 (720x486): it gets nothing, as x265 does, and is coded
///   progressive (`VideoJob::field_order_signal`, task #92).
pub fn field_order_args(job: &VideoJob) -> FieldOrderArgs {
    let signal = job.field_order_signal();
    if signal == FieldOrderSignal::None {
        return FieldOrderArgs::default();
    }
    let pipeline = job.effective_pipeline();
    let Some(tff) = ScriptGenerator::output_field_order(job, &pipeline) else {
        return FieldOrderArgs::default();
    };
    let ildct = || vec!["-flags".to_string(), "+ildct".to_string()];
    FieldOrderArgs {
        input: vec!["-top".to_string(), if tff { "1" } else { "0" }.to_string()],
        encoder: match signal {
            FieldOrderSignal::None | FieldOrderSignal::Container => Vec::new(),
            FieldOrderSignal::ProResFields => ildct(),
            FieldOrderSignal::X264Interlaced => {
                let mut a = ildct();
                let order = if tff { "tff=1" } else { "bff=1" };
                // ffmpeg keeps only the last `-x264-params`: a preview
                // clip's go in the same one (task #179).
                let params = if job.preview_clip {
                    format!("{order}:{PREVIEW_CLIP_X264_PARAMS}")
                } else {
                    order.to_string()
                };
                a.extend(["-x264-params".to_string(), params]);
                a
            }
        },
    }
}

/// The preview's YUV -> RGB conversion for an SDR picture (task #56 F8).
/// `full_chroma_int` interpolates chroma for every source: without it swscale
/// converted 8-bit 4:2:0 on its fast path with nearest-neighbour chroma and
/// deeper formats with interpolation, so the same picture previewed 4.5 levels
/// apart at 8 and 10 bits on noisy chroma (0.000 with it). `accurate_rnd`
/// rounds instead of truncating. The app's before frame and thumbnails are
/// JPEGs that stay YUV (the image decoder interpolates their chroma), so they
/// have no twin of this.
pub fn preview_scale_filter(input_opts: &[String]) -> String {
    let mut opts = input_opts.to_vec();
    opts.push("out_range=pc".to_string());
    opts.push("flags=accurate_rnd+full_chroma_int".to_string());
    format!("scale={}", opts.join(":"))
}

/// The encoder's and the preview's `crop` from the size the script delivers
/// to the size the encoder can store (task #97, `VideoJob::grid_output`):
/// the repeated column / row that brought the picture onto a chroma grid.
/// `None` when nothing was added, so every other job's arguments are as they
/// were. `exact=1`: FFmpeg keeps a 63x33 4:2:0 frame's chroma at 32x17, the
/// samples pipe_source read, so this is a pointer move.
pub fn grid_crop_filter(job: &VideoJob) -> Option<String> {
    // A timed preview's composite stacks the padded picture to the right of
    // the original; a crop of its right edge would cut the processed half.
    if job.preview_clip {
        return None;
    }
    let g = job.grid_output()?;
    (g.encoded != g.script)
        .then(|| format!("crop={}:{}:0:0:exact=1", g.encoded.0, g.encoded.1))
}

/// The muxer options of a timed preview (task #169): Matroska writes a
/// cluster every 5 s or 5 MB by default, so the player window would see
/// nothing for seconds. 500 ms clusters, flushed as written, let it start
/// within about half a second (docs/reports/task-169-live-preview-playback).
/// Empty for every other job.
pub fn preview_clip_muxer_args(job: &VideoJob) -> Vec<String> {
    if !job.preview_clip {
        return Vec::new();
    }
    ["-cluster_time_limit", "500", "-flush_packets", "1"]
        .iter()
        .map(|a| a.to_string())
        .collect()
}

/// A timed preview's x264 options (task #179): no rate-control lookahead.
/// x264 `veryfast` holds 27 frames before it writes the first (lookahead,
/// B-frames, frame threads), so with a slow pipeline (an AI upscale at ~2
/// fps) the player waited ~13 s for frames VapourSynth had already made.
/// Without the lookahead it holds 16, at 99% of the speed and 2-13% larger
/// (CRF 14, 2880x1152 / 1440x576 4:2:2 composites).
///
/// **Never `-tune zerolatency`** (no B-frames, no lookahead, sliced
/// threads): it writes the first frame after one, but with the sound read
/// from a non-interleaved AVI on a network share and frames arriving slowly
/// the encode all but stopped (a 5 s clip: 311 s instead of 96, the encoder
/// idle 213 s after its first frame; ffmpeg alone fed at 10 fps: not done
/// in 10 min, 5.6 s without it). Any two of its three parts were fine, all
/// three were not; local files were fine either way. The reported source
/// was such a file (docs/reports/task-179-timed-preview-progress).
pub const PREVIEW_CLIP_X264_PARAMS: &str = "rc-lookahead=0:sync-lookahead=0";

/// A timed preview's encoder options: [`PREVIEW_CLIP_X264_PARAMS`], unless
/// [`field_order_args`] already carries them in its own `-x264-params`.
/// Empty for every other job.
pub fn preview_clip_encoder_args(job: &VideoJob) -> Vec<String> {
    if !job.preview_clip || field_order_args(job).encoder.iter().any(|a| a == "-x264-params") {
        return Vec::new();
    }
    vec!["-x264-params".to_string(), PREVIEW_CLIP_X264_PARAMS.to_string()]
}

/// The aspect stamped on a timed preview's composite (task #169): two
/// frames of the processed size side by side, so the same SAR, and twice a
/// forced display aspect. The player halves the whole frame's aspect.
pub fn preview_clip_aspect(decl: AspectDeclaration, preview_clip: bool) -> AspectDeclaration {
    match decl {
        AspectDeclaration::Dar(dar) if preview_clip => match parse_ratio(&dar) {
            Some(d) => AspectDeclaration::Dar(format!("{:.6}", 2.0 * d)),
            None => AspectDeclaration::None,
        },
        other => other,
    }
}

/// The job-log line for a picture left interlaced that the output cannot
/// declare as such, or `None` when it can (or the picture is progressive).
///
/// Players then show it as progressive, combing on every moving edge, and an
/// editor treats each woven frame as one picture. Said rather than refused:
/// the user may want exactly this file.
pub fn field_order_note(job: &VideoJob) -> Option<String> {
    let codec = job.encoding_settings.codec;
    let pipeline = job.effective_pipeline();
    ScriptGenerator::output_field_order(job, &pipeline)?;
    let h264_refuses = job.h264_cannot_code_fields_at();
    match job.field_order_signal() {
        // x264 would code it as fields, but can't at this size (task #92).
        FieldOrderSignal::None if codec.field_order_signal() == FieldOrderSignal::X264Interlaced => {
            let (w, h) = h264_refuses.unwrap_or_default();
            Some(format!(
                "The picture is still interlaced, but H.264 can only code a 4:2:0 picture as \
                 interlaced when its height is a multiple of 4, and this one is {w}x{h}. It is \
                 coded as progressive, so players will show it as progressive. To keep the \
                 fields, crop 2 lines with Crop & Resize, choose Color Format 4:2:2, or choose \
                 ProRes, v210 or FFV1."
            ))
        }
        FieldOrderSignal::None => Some(format!(
            "The picture is still interlaced, but {} cannot mark it as interlaced, so players \
             will show it as progressive. Deinterlace it, or choose {} to keep the fields.",
            codec.display_name(),
            // H.264 can't keep a 4:2:0 picture's fields at this height either.
            if h264_refuses.is_some() { "ProRes, v210 or FFV1" } else { "H.264, ProRes, v210 or FFV1" }
        )),
        // FFV1 writes the field order in its own bitstream, so AVI keeps it.
        FieldOrderSignal::Container
            if !job.encoding_settings.container.traits().field_flag && codec != VideoCodec::FFV1 =>
        {
            Some(format!(
                "The picture is still interlaced, but AVI cannot record its field order, so \
                 {} in AVI will be read as progressive. MKV or MOV keep it.",
                codec.display_name()
            ))
        }
        _ => None,
    }
}

/// The job error for a codec the chosen container doesn't hold, or `None`:
/// a refused pair of the output capability table (FFmpeg can't write it, or
/// AV1 in AVI), in the table's words (task #49). The app only offers allowed pairs
/// (`supportsContainer`); this catches a hand-written or imported job config
/// before ffmpeg fails with "Could not write header". `run_worker` asks it
/// before any work; `execute` again, for callers that skip `run_worker`.
pub fn container_problem(job: &VideoJob) -> Option<String> {
    let s = &job.encoding_settings;
    s.codec.container_problem(s.container).map(str::to_string)
}

/// The job error when the bundled FFmpeg lacks the codec's encoder, or `None`.
/// Only checked for AV1: every bundled FFmpeg has had `libsvtav1` since deps
/// 1.17.0-rc2 (before it, the macOS x64 build lacked it; task #45), but an
/// FFmpeg without it can still be pointed at. Every other software codec is in
/// every build. A failed check says nothing, so ffmpeg's own error still
/// reaches the user.
fn missing_encoder_problem(
    job: &VideoJob,
    ffmpeg: &Path,
    env: &std::collections::HashMap<String, String>,
) -> Option<String> {
    let codec = job.encoding_settings.codec;
    if !codec.is_av1() {
        return None;
    }
    let out = Command::new(ffmpeg).args(["-hide_banner", "-encoders"]).envs(env).output().ok()?;
    let listing = String::from_utf8_lossy(&out.stdout);
    (out.status.success() && !encoder_listed(&listing, codec.ffmpeg_codec()))
        .then(|| missing_encoder_message(codec))
}

/// Whether `ffmpeg -encoders` output names `encoder`.
pub fn encoder_listed(listing: &str, encoder: &str) -> bool {
    listing
        .lines()
        .any(|line| line.split_whitespace().nth(1) == Some(encoder))
}

/// What the user is told when `codec`'s encoder isn't in this FFmpeg.
pub fn missing_encoder_message(codec: VideoCodec) -> String {
    format!(
        "{} isn't available: this platform's FFmpeg has no {} encoder (Intel Macs don't \
         have it yet). Choose H.265 or H.264 instead.",
        codec.display_name(),
        codec.ffmpeg_codec()
    )
}

/// Extra environment for the encoder ffmpeg. SVT-AV1 prints a ~20-line
/// `Svt[info]` banner to stderr on every encode, which would fill the stderr
/// tail a failure is reported from; `SVT_LOG=2` keeps its warnings and errors.
pub fn encoder_env(codec: VideoCodec) -> Vec<(&'static str, &'static str)> {
    if codec.is_av1() {
        vec![("SVT_LOG", "2")]
    } else {
        Vec::new()
    }
}

/// Whether an MP4/MOV output gets `-movflags +faststart`. Not for the editing
/// intermediates (ProRes, v210): faststart moves the index to the front by
/// reading and rewriting the whole file after the last frame (in place, so no
/// extra space), which only helps progressive web playback — nothing an
/// editor does. Measured at 0.4-1.4 s/GB (median ~0.9) on an internal SSD;
/// an hour of ProRes HQ 1080p is ~86 GB, of v210 ~500 GB; far more on a USB
/// disk or NAS, with the progress bar sitting at 100% throughout
/// (docs/reports/2026-11-prores-faststart).
pub fn uses_faststart(codec: VideoCodec) -> bool {
    !codec.is_editing_intermediate()
}

/// Executes the ffmpeg (decode) | vspipe | ffmpeg (encode) pipeline.

/// A file path as the `filename` of ffmpeg's `subtitles` filter inside one
/// `-vf` chain. On Windows backslashes become `/` (ffmpeg takes either there;
/// elsewhere a backslash is part of the name), then
/// the path is escaped for the filter-option level (`\\ : ' =`) and that
/// result for the filtergraph level (`\\ ' [ ] , ;`), so any path reaches
/// libass unchanged: a drive colon, a quote, a comma.
pub fn subtitles_filename_arg(path: &str) -> String {
    fn escape(s: &str, special: &str) -> String {
        let mut out = String::with_capacity(s.len() * 2);
        for c in s.chars() {
            if special.contains(c) {
                out.push('\\');
            }
            out.push(c);
        }
        out
    }
    let path = if cfg!(windows) { path.replace('\\', "/") } else { path.to_string() };
    let option = escape(&path, "\\:'=");
    format!("filename={}", escape(&option, "\\'[],;"))
}

pub struct PipelineExecutor {
    reporter: ProgressReporter,
    deps: DependencyLocator,
    decoder_process: Option<Child>,
    vspipe_process: Option<Child>,
    ffmpeg_process: Option<Child>,
    /// A variable-frame-rate source's timeline (see `source_timing`), from
    /// which the encode and preview decoders take their window. `None` for a
    /// constant-rate source.
    timeline: Option<SourceTimeline>,
    /// The track audio restoration rendered for this job, mapped in place of
    /// the source's stream (see `audio_restoration`). `None` otherwise.
    restored_audio: Option<RestoredTrack>,
    /// A NUT copy of the source's sound, which the encoder seeks in place of
    /// the source when a delayed AVI cannot seek its sound (`source_decode`
    /// rule 9, `audio_restoration::needs_sound_sidecar`). `None` otherwise.
    sound_copy: Option<SoundCopy>,
    /// How the copied sound is cut when it goes into AVI, which cannot store
    /// a stream's start (`audio_restoration::sound_cut_applies`). `None`
    /// otherwise.
    sound_cut: Option<SoundCut>,
    /// The audio encoder's start-up, which AVI cannot mark: every encoded
    /// sound input is read this much later and the output keeps its
    /// timestamps (`audio_restoration::needs_priming_shift`). `None`
    /// otherwise.
    encoder_priming: Option<EncoderPriming>,
}

/// Watches for the pipeline making no progress at all.
///
/// Time is injected rather than read from the clock so the decision is testable:
/// the hang this guards against cannot be reproduced on demand, which is exactly
/// why a watchdog is the right answer to it.
struct StallWatchdog {
    /// `None` disables the watchdog entirely.
    limit: Option<Duration>,
    last_frame: i32,
    last_progress_at: Instant,
}

impl StallWatchdog {
    fn new(limit: Option<Duration>, now: Instant) -> Self {
        Self {
            limit,
            // No frame count has been seen yet, and 0 is a real value (nothing
            // encoded), so start from one the encoder can never report.
            last_frame: -1,
            last_progress_at: now,
        }
    }

    /// Feed the latest frame count. Returns how long the pipeline has been stuck
    /// once that exceeds the limit, and `None` while it is still healthy.
    fn tick(&mut self, frame: i32, now: Instant) -> Option<Duration> {
        // Any movement resets the clock. A single frame can legitimately take a
        // long time (QTGMC at Placebo on a large frame), hence a limit in minutes
        // rather than seconds.
        if frame != self.last_frame {
            self.last_frame = frame;
            self.last_progress_at = now;
            return None;
        }

        let limit = self.limit?;
        let stalled_for = now.duration_since(self.last_progress_at);
        (stalled_for >= limit).then_some(stalled_for)
    }

    /// How far the job got, for the error message.
    fn stage(frame: i32) -> String {
        if frame > 0 {
            format!("encoding (last frame {})", frame)
        } else {
            "starting up (no frame processed yet)".to_string()
        }
    }
}

/// The worker's stall limit when neither the job nor the environment sets one.
const DEFAULT_STALL_TIMEOUT_SECS: u64 = 600;

/// The environment variable that overrides the job's stall limit.
const STALL_TIMEOUT_ENV: &str = "VAPOURBOX_STALL_TIMEOUT_SECS";

/// Where the encode's stall limit came from, so the error names the control
/// that changes it (issue #314).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StallLimitSource {
    /// `VAPOURBOX_STALL_TIMEOUT_SECS`, a debugging override.
    Env,
    /// The job's `stallTimeoutSecs`: Settings -> General -> Stalled Jobs.
    Settings,
    /// Neither: [`DEFAULT_STALL_TIMEOUT_SECS`].
    Default,
}

/// The one decision of the encode's stall limit (#50, #314): the environment
/// variable when it parses, then the job's value, then the default. `None`
/// disables the watchdog (an explicit 0 from either). An unparsable variable
/// is ignored, never read as "off".
fn resolve_stall_timeout(env: Option<&str>, job: Option<u64>) -> (Option<Duration>, StallLimitSource) {
    let as_limit = |secs: u64| (secs > 0).then(|| Duration::from_secs(secs));
    if let Some(secs) = env.and_then(|value| value.trim().parse::<u64>().ok()) {
        return (as_limit(secs), StallLimitSource::Env);
    }
    match job {
        Some(secs) => (as_limit(secs), StallLimitSource::Settings),
        None => (as_limit(DEFAULT_STALL_TIMEOUT_SECS), StallLimitSource::Default),
    }
}

/// What the stall error tells the user to do about it.
fn stall_remedy(source: StallLimitSource) -> String {
    match source {
        StallLimitSource::Env => format!(
            "The limit comes from {STALL_TIMEOUT_ENV}: raise it, or set it to 0 to wait forever."
        ),
        StallLimitSource::Settings | StallLimitSource::Default => {
            "Raise the limit, or turn it off, in Settings → General → Stalled Jobs.".to_string()
        }
    }
}

/// The job-log line stating a limit that is not the default, or `None`.
fn stall_limit_note(limit: Option<Duration>, source: StallLimitSource) -> Option<String> {
    let origin = match source {
        StallLimitSource::Default => return None,
        StallLimitSource::Env => STALL_TIMEOUT_ENV,
        StallLimitSource::Settings => "Settings → General → Stalled Jobs",
    };
    Some(match limit {
        Some(limit) => format!(
            "Stall limit: a job with no progress for {}s is stopped (from {}).",
            limit.as_secs(),
            origin
        ),
        None => format!("Stall limit: off, a stalled job waits until cancelled (from {}).", origin),
    })
}

impl PipelineExecutor {
    /// Create a new pipeline executor.
    pub fn new(reporter: ProgressReporter) -> Result<Self> {
        let deps = DependencyLocator::new()?;
        Ok(Self {
            reporter,
            deps,
            decoder_process: None,
            vspipe_process: None,
            ffmpeg_process: None,
            timeline: None,
            restored_audio: None,
            sound_copy: None,
            sound_cut: None,
            encoder_priming: None,
        })
    }

    /// Set the source's variable-frame-rate timeline (see `self.timeline`).
    pub fn with_timeline(mut self, timeline: Option<SourceTimeline>) -> Self {
        self.timeline = timeline;
        self
    }

    /// Use a restored audio track (see `self.restored_audio`).
    pub fn with_restored_audio(mut self, track: Option<RestoredTrack>) -> Self {
        self.restored_audio = track;
        self
    }

    /// Take the source's sound from a copy (see `self.sound_copy`).
    pub fn with_sound_copy(mut self, copy: Option<SoundCopy>) -> Self {
        self.sound_copy = copy;
        self
    }

    /// Cut the copied sound for AVI (see `self.sound_cut`).
    pub fn with_sound_cut(mut self, cut: Option<SoundCut>) -> Self {
        self.sound_cut = cut;
        self
    }

    /// Account for the audio encoder's start-up (see `self.encoder_priming`).
    pub fn with_encoder_priming(mut self, priming: Option<EncoderPriming>) -> Self {
        self.encoder_priming = priming;
        self
    }

    /// Execute the deinterlacing pipeline.
    pub fn execute<F>(&mut self, script_path: &Path, job: &VideoJob, on_cancel: F) -> Result<()>
    where
        F: Fn() -> bool,
    {
        let vspipe_path = self.deps.pipeline_vspipe_path()?;
        let ffmpeg_path = self.deps.ffmpeg_path()?;
        let env = self.deps.build_environment();

        // Refuse what the encoder can't write before anything starts.
        if let Some(problem) = container_problem(job) {
            bail!("{}", problem);
        }
        if let Some(problem) = missing_encoder_problem(job, &ffmpeg_path, &env) {
            bail!("{}", problem);
        }

        self.reporter.send_log(
            LogLevel::Debug,
            &format!("vspipe: {:?}, ffmpeg: {:?}", vspipe_path, ffmpeg_path),
        );

        // Debug: log environment
        self.reporter.send_log(
            LogLevel::Debug,
            &format!("PYTHONHOME: {:?}", env.get("PYTHONHOME")),
        );
        self.reporter.send_log(
            LogLevel::Debug,
            &format!("PYTHONPATH: {:?}", env.get("PYTHONPATH")),
        );
        self.reporter.send_log(
            LogLevel::Debug,
            &format!(
                "VapourSynth plugins: {:?} ({})",
                self.deps.vapoursynth_plugin_path(),
                if cfg!(windows) { "VAPOURSYNTH_EXTRA_PLUGIN_PATH" } else { "autoloaded" }
            ),
        );

        // Determine input pixel format for the decoder. Formats pipe_source
        // can't read off the pipe (yuv411p was one until #50; RGB, gray,
        // semi-planar and alpha formats still are) are converted here rather
        // than failing the job — see pixel_format.rs.
        let pipe_format = pixel_format::decode_pixel_format(job.input_pixel_format.as_deref());
        if let Some(note) = pipe_format.conversion_note() {
            self.reporter.send_log(LogLevel::Info, &note);
        }
        let pix_fmt = pipe_format.name.as_str();
        // Declared frame size — must match the dimensions pipe_source uses in
        // the template (see script_generator), so the raw stream stays aligned.
        // The decoder is built to produce exactly this size without resampling
        // (full stored frame, size-guarded) — see source_decode.rs.
        let width = job.input_width.unwrap_or(720);
        let height = job.input_height.unwrap_or(480);

        // Frame trimming is handled by the decoder (faster than VapourSynth
        // trimming since FFmpeg can seek using the container index).
        //
        // A VFR source decodes its stored frames for the trim's window instead
        // — the same `window_for_trim` the script was generated from.
        // Clears a tag FFmpeg's scaler refuses (`reserved`), in case the
        // decoder converts to the pipe format — see source_decode.rs.
        let tag_fix = job.decode_tag_neutraliser();
        let decoder_args = match &self.timeline {
            Some(t) => source_decode::timeline_decoder_args(
                &job.input_path,
                width,
                height,
                pix_fmt,
                &t.window_for_trim(job.start_frame, job.end_frame),
                "pipe:1",
                tag_fix.as_deref(),
                job.seek_plan(),
            ),
            None => source_decode::encode_decoder_args(
                &job.input_path,
                width,
                height,
                pix_fmt,
                &job.decode_start(
                    job.start_frame.unwrap_or(0) as i64,
                    job.input_frame_rate.unwrap_or(29.97),
                ),
                job.start_frame,
                job.end_frame,
                job.total_frames,
                tag_fix.as_deref(),
            ),
        };

        self.reporter.send_log(
            LogLevel::Debug,
            &format!("Decoder args: {:?}", decoder_args),
        );

        // Start decoder FFmpeg process
        let mut decoder = Command::new(&ffmpeg_path)
            .args(&decoder_args)
            .envs(&env)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .with_context(|| format!("Failed to start decoder ffmpeg: {:?}", ffmpeg_path))?;

        let decoder_stdout = decoder.stdout.take().context("Failed to get decoder stdout")?;
        let decoder_stderr = decoder.stderr.take().context("Failed to get decoder stderr")?;

        // Start vspipe with stdin from decoder
        let mut vspipe = Command::new(&vspipe_path)
            // `-p`: vspipe reports the frames it has written to the encoder,
            // which progress counts (task #179, encode_progress.rs).
            .args(["-c", "y4m", "-p", script_path.to_string_lossy().as_ref(), "-"])
            .envs(&env)
            .stdin(decoder_stdout) // pipe decoder output → vspipe stdin
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .with_context(|| format!("Failed to start vspipe: {:?}", vspipe_path))?;

        // Get vspipe stdout for piping to ffmpeg
        let vspipe_stdout = vspipe.stdout.take().context("Failed to get vspipe stdout")?;
        let vspipe_stderr = vspipe.stderr.take().context("Failed to get vspipe stderr")?;

        // Use SAR from job (detected during import) or probe as fallback
        let input_sar = job.input_sar.clone().or_else(|| self.probe_sar(&job.input_path));
        if let Some(ref sar) = input_sar {
            self.reporter.send_log(LogLevel::Debug, &format!("Input SAR: {}", sar));
        }

        // Build FFmpeg arguments, using a temp file for progress to avoid
        // Windows pipe buffering which delays progress by ~10K frames.
        let progress_file = std::env::temp_dir().join(format!("vb_progress_{}", job.id));

        // Delete any file left over from a previous run of this job BEFORE the
        // pipeline starts.
        //
        // The name is derived from job.id, which is the queue item's id and so is
        // identical every time that item is re-run. ffmpeg writes `progress=end`
        // as it terminates, so a cancelled run leaves one behind — and the next
        // run's progress loop polls immediately, before its own ffmpeg has opened
        // and truncated the file. It reads the previous run's tail, concludes the
        // encode has already finished, breaks out of the loop on its first
        // iteration, and blocks forever in decoder.wait() while the pipeline
        // encodes at full speed behind it. No progress is ever reported and the
        // job never completes: the app sits on "processing" with a spinner.
        //
        // Whether that happens is a race between our first poll and ffmpeg's
        // truncate, which is why it came and went and never reproduced under
        // test — every test used a fresh job id, so the file never pre-existed.
        let _ = fs::remove_file(&progress_file);

        // The output's comment goes to ffmpeg in a file: a source's comment
        // can be long enough to overflow Windows' command line (issue #138).
        let existing_comment = self.deps.ffprobe_path().ok().and_then(|ffprobe| {
            comment_metadata::probe(&ffprobe, &self.deps.build_environment(), &job.input_path)
        });
        let comment_file = CommentFile::write(
            &job.id.to_string(),
            &comment_metadata::output_comment(existing_comment.as_deref()),
        )?;
        // HDR10 static metadata and Dolby Vision (issue #133): side data the
        // pipe drops, read from the source for the encoder.
        let hdr = match self.deps.ffprobe_path() {
            Ok(ffprobe) => HdrMetadata::probe(&ffprobe, &self.deps.build_environment(), &job.input_path),
            Err(_) => HdrMetadata::default(),
        };
        let hdr_transfer = job.color_metadata().is_hdr();
        for (level, line) in hdr.log_lines(job.encoding_settings.codec, hdr_transfer) {
            self.reporter.send_log(level, &line);
        }
        let ffmpeg_args = self.build_ffmpeg_args(
            job,
            &progress_file,
            input_sar.as_deref(),
            &comment_file,
            &hdr,
        );
        // The encoder's exact arguments, so a failed or short encode can be
        // replayed outside the job (task #99), as the decoder's above.
        self.reporter
            .send_log(LogLevel::Debug, &format!("Encoder args: {:?}", ffmpeg_args));

        // Start ffmpeg process
        let mut ffmpeg_command = Command::new(&ffmpeg_path);
        ffmpeg_command
            .args(&ffmpeg_args)
            .envs(&env)
            .envs(encoder_env(job.encoding_settings.codec))
            .stdin(vspipe_stdout)
            .stdout(Stdio::null())
            .stderr(Stdio::piped());
        encoder_process_group(&mut ffmpeg_command);
        let mut ffmpeg = ffmpeg_command
            .spawn()
            .with_context(|| format!("Failed to start ffmpeg: {:?}", ffmpeg_path))?;
        // A `Command` keeps the `Stdio` it was given until it is dropped, so
        // this one holds the read end of vspipe's stdout. Kept to the end of
        // the job, an encoder that exits before vspipe has finished (its own
        // error, `-shortest`, IVTC's early end) leaves vspipe blocked in
        // `fwrite` instead of getting EPIPE, and the job hangs (task #157).
        drop(ffmpeg_command);

        let ffmpeg_stderr = ffmpeg.stderr.take().context("Failed to get ffmpeg stderr")?;

        self.decoder_process = Some(decoder);
        self.vspipe_process = Some(vspipe);
        self.ffmpeg_process = Some(ffmpeg);

        // Monitor decoder stderr for errors (in background thread)
        let decoder_reporter = self.reporter.clone();
        let decoder_stderr_thread = thread::spawn(move || {
            let reader = BufReader::new(decoder_stderr);
            // Keep a bounded tail: enough to recognise a size-guard failure
            // (source_decode::explain_decoder_failure) and to report the cause.
            let mut tail: Vec<String> = Vec::new();
            for line in lossy_lines(reader) {
                decoder_reporter.send_log(LogLevel::Debug, &format!("decoder stderr: {}", line));
                tail.push(line);
                if tail.len() > 40 {
                    tail.remove(0);
                }
            }
            tail.join("\n")
        });

        // Parse vspipe stderr for input info (in background thread)
        let total_frames = Arc::new(AtomicI32::new(0));
        let total_frames_clone = total_frames.clone();
        // Frames vspipe has written to the encoder (its `-p` lines).
        let delivered = Arc::new(AtomicI32::new(0));
        let delivered_clone = delivered.clone();
        let reporter_clone = self.reporter.clone();
        // Stops a vspipe that printed its final line but does not exit
        // (task #122).
        let exit_guard = vspipe_exit::ExitGuard::new();
        let guard_clone = exit_guard.clone();
        let exit_grace = vspipe_exit::grace_from_env();

        let vspipe_thread = thread::spawn(move || {
            let reader = BufReader::new(vspipe_stderr);
            let mut autoload_failed = false;
            // vspipe's last lines, for the job error if it fails (task #28).
            let mut tail = std::collections::VecDeque::new();
            // Split at `\r` too: `-p`'s updates end with one (task #179).
            for line in encode_progress::split_progress_lines(reader) {
                // A progress update: counted, never logged or kept as the
                // failure's tail.
                if let Some((frames, _)) = encode_progress::parse_vspipe_progress(&line) {
                    delivered_clone.fetch_max(frames, Ordering::SeqCst);
                    continue;
                }
                // Log all stderr for debugging
                reporter_clone.send_log(LogLevel::Debug, &format!("vspipe stderr: {}", line));
                guard_clone.observe(&line);
                vspipe_failure::push_tail(&mut tail, &line, vspipe_failure::VSPIPE_TAIL_LINES);

                // Detect the plugin-autoload-skip signature so the worker can
                // retry the encode (intermittent under heavy parallel load).
                if is_autoload_skip_line(&line) {
                    autoload_failed = true;
                }

                if line.starts_with("INPUT_INFO:") {
                    // Parse: INPUT_INFO:frames=1234,fps_num=25,fps_den=1
                    for part in line["INPUT_INFO:".len()..].split(',') {
                        if let Some(frames_str) = part.strip_prefix("frames=") {
                            if let Ok(frames) = frames_str.parse::<i32>() {
                                total_frames_clone.store(frames, Ordering::SeqCst);
                            }
                        }
                    }
                }
            }
            (autoload_failed, tail.into_iter().collect::<Vec<_>>().join("\n"))
        });

        // How the pipeline remaps the frame count (double-rate QTGMC ×2, IVTC
        // decimation ×(cycle-1)/cycle, …). vspipe reports the *source* count via
        // INPUT_INFO; output_count() turns it into the encoder's output count.
        let pipeline = job.effective_pipeline();

        // Capture ffmpeg stderr in a background thread (for error messages).
        // Progress comes from the temp file, not stderr.
        let ffmpeg_reporter = self.reporter.clone();
        let ffmpeg_stderr_thread = thread::spawn(move || {
            let reader = BufReader::new(ffmpeg_stderr);
            // Keep the last few non-empty lines so a failed ffmpeg can report a
            // useful error (e.g. "Unknown encoder 'h264_qsv'"), not just its
            // final — often blank — stderr line.
            let mut tail: std::collections::VecDeque<String> = std::collections::VecDeque::new();
            for line in lossy_lines(reader) {
                ffmpeg_reporter.send_log(LogLevel::Debug, &format!("ffmpeg stderr: {}", line));
                if !line.trim().is_empty() {
                    tail.push_back(line);
                    if tail.len() > 12 {
                        tail.pop_front();
                    }
                }
            }
            tail.into_iter().collect::<Vec<_>>().join("\n")
        });

        // Poll the progress file for updates instead of reading piped stderr.
        // Windows buffers pipe writes (~64KB), delaying progress by thousands
        // of frames. File reads always return the latest data immediately.
        let reporter = self.reporter.clone();
        let progress_interval = Duration::from_millis(500);
        // ffmpeg's encoded count, for `progress=end` and the final report.
        let mut current_frame = 0i32;
        let mut current_fps = 0.0f64;
        let mut vspipe_total: i32 = 0;
        // What is reported: frames delivered or encoded, rate measured past
        // start-up (task #179).
        let mut tracker = encode_progress::ProgressTracker::new();
        let mut reported_frame = 0i32;

        // Stall watchdog (#50). Nothing else in this loop has a time limit: if a
        // child process wedges — the encoder blocked on an input that never
        // ends, vspipe deadlocked against a full pipe — ffmpeg never writes
        // progress=end and never exits, so the loop spins forever, the worker
        // never reports `complete`, and the UI sits on "processing" with no
        // diagnostics at all. That is the hang reported in #50, and whatever its
        // root cause, hanging silently is the wrong failure mode.
        let (stall_limit, stall_source) = Self::stall_timeout(job);
        if let Some(note) = stall_limit_note(stall_limit, stall_source) {
            reporter.send_log(LogLevel::Info, &note);
        }
        let mut watchdog = StallWatchdog::new(stall_limit, Instant::now());
        // Set when the guard stopped vspipe inside the loop.
        let mut guarded_exit: Option<vspipe_exit::ExitOutcome> = None;

        loop {
            // Check for cancellation
            if on_cancel() {
                // Let the encoder finish what it has, so the partial output
                // plays (task #148), rather than killing it mid-write.
                self.finish_partial(job);
                let _ = fs::remove_file(&progress_file);
                bail!("Job cancelled");
            }

            // Parse the progress file for the latest values.
            // Also check for "progress=end" which ffmpeg writes when done.
            let mut ffmpeg_done = false;
            if let Ok(content) = fs::read_to_string(&progress_file) {
                for line in content.lines() {
                    if let Some(val) = line.strip_prefix("frame=") {
                        if let Ok(f) = val.trim().parse::<i32>() {
                            current_frame = f;
                        }
                    } else if line.starts_with("progress=end") {
                        ffmpeg_done = progress_end_is_ours(current_frame);
                    }
                }
            }

            // Also check process exit as a fallback
            if !ffmpeg_done {
                ffmpeg_done = self
                    .ffmpeg_process
                    .as_mut()
                    .and_then(|p| p.try_wait().ok().flatten())
                    .is_some();
            }

            // Report as soon as the total is known, frame 0 included (the
            // app then knows the encode has started), counting the frames
            // vspipe delivered as well as those encoded (task #179). The
            // tracker keeps the frame and the total from going back.
            let reported = total_frames.load(Ordering::SeqCst);
            if reported > 0 {
                vspipe_total = reported;
            }
            let effective_total = if vspipe_total > 0 {
                pipeline.output_count(vspipe_total as u64) as i32
            } else {
                0
            };
            if let Some(report) = tracker.update(
                Instant::now(),
                delivered.load(Ordering::SeqCst),
                current_frame,
                effective_total,
            ) {
                reported_frame = report.frame;
                current_fps = report.fps;
                let progress = ProgressInfo::new(report.frame, report.total, report.fps, report.eta)
                    .with_encoded(report.encoded);
                reporter.send_progress(&progress);
            }

            if ffmpeg_done {
                break;
            }

            // vspipe has said its last word but not exited: the encoder is
            // still waiting for the end of its input. Stop vspipe so it gets
            // it (task #122).
            if guarded_exit.is_none() {
                if let (Some(line), Some(vspipe)) =
                    (exit_guard.overdue(exit_grace, Instant::now()), self.vspipe_process.as_mut())
                {
                    if vspipe.try_wait().ok().flatten().is_none() {
                        let outcome = vspipe_exit::stop_overdue(
                            vspipe, line, vspipe_exit::StopWaits::DEFAULT, Duration::from_millis(20),
                        )
                        .context("Failed to stop vspipe")?;
                        if let Some(note) = outcome.note() {
                            reporter.send_log(LogLevel::Warning, &note);
                        }
                        // The encoder is still waiting for the end of its
                        // input, which this vspipe holds: it never gets it
                        // (task #159).
                        if let vspipe_exit::ExitOutcome::Unkillable { .. } = outcome {
                            self.terminate();
                            let _ = fs::remove_file(&progress_file);
                            bail!(
                                "{}; the encoder never got the end of its input",
                                outcome.note().unwrap_or_default()
                            );
                        }
                        guarded_exit = Some(outcome);
                    }
                }
            }

            // A frame delivered is progress too (task #179): an encoder that
            // stalls holds vspipe's pipe, so delivery stops with it.
            let watched = reported_frame.max(current_frame);
            if let Some(stalled_for) = watchdog.tick(watched, Instant::now()) {
                // Say how far it got before giving up: without this the user has
                // a hang and nothing to report.
                let stage = StallWatchdog::stage(watched);
                reporter.send_log(
                    LogLevel::Error,
                    &format!(
                        "No progress for {}s while {} — giving up rather than hanging. \
                         The decoder, vspipe or the encoder has stopped making progress.",
                        stalled_for.as_secs(),
                        stage
                    ),
                );
                // Kill the children first: the waits below would otherwise block
                // on the same wedged process.
                self.terminate();
                let _ = fs::remove_file(&progress_file);
                bail!(
                    "Stalled: no progress for {}s while {}. {}",
                    stalled_for.as_secs(),
                    stage,
                    stall_remedy(stall_source)
                );
            }

            thread::sleep(progress_interval);
        }

        // Wait for processes to exit FIRST (closes their pipes, unblocking reader threads)
        let vspipe_outcome = match guarded_exit {
            Some(outcome) => Some(outcome),
            None => self
                .vspipe_process
                .as_mut()
                .map(|p| {
                    vspipe_exit::wait_after_final(
                        p,
                        &exit_guard,
                        exit_grace,
                        vspipe_exit::StopWaits::DEFAULT,
                        Duration::from_millis(20),
                    )
                })
                .transpose()
                .context("Failed to wait for vspipe")?,
        };
        if let Some(note) = vspipe_outcome.as_ref().and_then(|o| o.note()) {
            reporter.send_log(LogLevel::Warning, &note);
        }
        // Here the loop has ended because the encoder finished (or the guard
        // already stopped vspipe). A vspipe that outlived its kill after a
        // clean final line is then only a leftover process: every frame was
        // written (task #159). Anything else fails the job.
        if let Some(vspipe_exit::ExitOutcome::Unkillable { line, .. }) = &vspipe_outcome {
            if vspipe_exit::unkillable_fails(line, true) {
                self.terminate();
                let _ = fs::remove_file(&progress_file);
                bail!("{}", vspipe_outcome.and_then(|o| o.note()).unwrap_or_default());
            }
        }
        // A vspipe stopped after it finished cleanly is not a failure; one
        // stopped after an error is, with that error (task #122).
        let (vspipe_status, vspipe_status_text) = match &vspipe_outcome {
            None => (None, String::new()),
            Some(vspipe_exit::ExitOutcome::Exited(s)) => (Some(*s), format_exit_status(s)),
            Some(o @ (vspipe_exit::ExitOutcome::ResumedAfterFinal { .. }
                | vspipe_exit::ExitOutcome::KilledAfterFinal { .. })) => {
                let (line, waited, status) = o.stopped().expect("a stopped outcome");
                (
                    (!line.finished_cleanly()).then_some(status),
                    vspipe_exit::stopped_status(&format_exit_status(&status), waited),
                )
            }
            // Clean, with the encoder finished: checked above.
            Some(vspipe_exit::ExitOutcome::Unkillable { waited, .. }) => (
                None,
                format!("still running after its kill, {}s after its last line (task #159)", waited.as_secs()),
            ),
        };
        let vspipe_stopped = vspipe_outcome.as_ref().is_some_and(|o| {
            !matches!(o, vspipe_exit::ExitOutcome::Exited(_))
        });

        // The decoder after vspipe: a decoder writing into a vspipe stuck in
        // exit would block on the full pipe until the guard stopped vspipe.
        // A vspipe that outlived its kill may never close that pipe, so then
        // the decoder gets a few seconds and is stopped: vspipe finished its
        // output cleanly, so whatever it had left to write was never needed
        // (task #159).
        let vspipe_unkillable =
            matches!(vspipe_outcome, Some(vspipe_exit::ExitOutcome::Unkillable { .. }));
        let decoder_status = match self.decoder_process.as_mut() {
            None => None,
            Some(p) if vspipe_unkillable => {
                match vspipe_exit::exited_within(p, Duration::from_secs(5), Duration::from_millis(20))
                    .context("Failed to wait for decoder ffmpeg")?
                {
                    Some(status) => Some(status),
                    None => {
                        let _ = p.kill();
                        let _ = p.wait();
                        None
                    }
                }
            }
            Some(p) => Some(p.wait().context("Failed to wait for decoder ffmpeg")?),
        };


        let ffmpeg_status = self
            .ffmpeg_process
            .as_mut()
            .map(|p| p.wait())
            .transpose()
            .context("Failed to wait for ffmpeg")?;

        // Now safe to join threads (pipes are closed, readers will hit EOF)
        let decoder_stderr_tail = decoder_stderr_thread.join().unwrap_or_default();
        let (vspipe_autoload_failed, vspipe_stderr_tail) =
            vspipe_exit::join_bounded(vspipe_thread, Duration::from_secs(10)).unwrap_or_default();
        let ffmpeg_stderr_tail = ffmpeg_stderr_thread.join().unwrap_or_default();

        // Clean up progress file
        let _ = fs::remove_file(&progress_file);

        // A plugin-autoload skip in vspipe is the ROOT cause of any downstream
        // ffmpeg failure (ffmpeg gets no input and exits non-zero). Surface it
        // first, with the retry marker, so the worker re-runs the encode with a
        // fresh vspipe instead of reporting the misleading ffmpeg error. Don't
        // treat it as failure if the job was cancelled.
        if vspipe_autoload_failed && !on_cancel() {
            bail!(
                "{} vspipe failed to autoload a required VapourSynth plugin",
                PLUGIN_AUTOLOAD_MARKER
            );
        }

        // A decoder that stopped because the source isn't the size it was
        // probed at is the ROOT cause of whatever vspipe/ffmpeg then report
        // (a short or empty raw stream), so it is surfaced before them.
        if let Some(status) = decoder_status {
            if !status.success() && !on_cancel() {
                if let Some(msg) =
                    source_decode::explain_decoder_failure(&decoder_stderr_tail, width, height)
                {
                    bail!("{}", msg);
                }
            }
        }

        // Check exit codes.
        //
        // ffmpeg is checked FIRST on purpose: when the encoder ffmpeg fails
        // (e.g. an unavailable hardware encoder), vspipe dies with SIGPIPE as a
        // *symptom* of the closed pipe. Reporting ffmpeg's error — with its
        // stderr tail — surfaces the real cause instead of the misleading
        // "vspipe exited with signal 13 (SIGPIPE)".
        //
        // The one exception (task #28): vspipe failed and the encoder only
        // says it got no Y4M header. Then vspipe died before writing anything
        // (a Python exception while the script was evaluated, a native crash),
        // and its error is the cause. A vspipe SIGPIPE or closed-pipe code is
        // never a failure here; if ffmpeg was fine (e.g. IVTC VDecimate
        // finishing early) it's harmless.
        let encoder_failed = ffmpeg_status
            .map(|s| !matches!(s.code(), Some(0) | Some(130) | Some(141)))
            .unwrap_or(false);
        let vspipe_failed = vspipe_status.map(|s| vspipe_genuinely_failed(&s)).unwrap_or(false);
        match vspipe_failure::blame(encoder_failed, &ffmpeg_stderr_tail, vspipe_failed) {
            Blame::Vspipe => {
                let status = vspipe_status.expect("vspipe failed, so it has a status");
                bail!(
                    "{}",
                    vspipe_failure::vspipe_failure_message(
                        &vspipe_status_text,
                        !vspipe_stopped && is_native_crash(&status),
                        &vspipe_stderr_tail,
                    )
                );
            }
            Blame::Encoder => {
                let status = ffmpeg_status.expect("the encoder failed, so it has a status");
                let tail = ffmpeg_stderr_tail.trim();
                if tail.is_empty() {
                    bail!("ffmpeg exited with {}", format_exit_status(&status));
                }
                bail!("ffmpeg exited with {}:\n{}", format_exit_status(&status), tail);
            }
            Blame::Neither => {}
        }
        let ffmpeg_ok = ffmpeg_status.is_some();

        // The decoder may fail writing to a pipe vspipe has finished reading
        // (e.g. IVTC VDecimate reads fewer frames than available). Harmless:
        // vspipe and the encoder have already been checked above.
        if let Some(status) = decoder_status {
            let code = status.code().unwrap_or(-1);
            if !decoder_lost_its_reader(code, &decoder_stderr_tail) {
                let tail = decoder_stderr_tail.trim();
                if tail.is_empty() {
                    bail!("Decoder ffmpeg exited with {}", format_exit_status(&status));
                }
                bail!("Decoder ffmpeg exited with {}:\n{}", format_exit_status(&status), tail);
            }
        }

        // Send final 100% progress when job succeeds.
        // The source metadata total can be wrong (e.g. AVI containers),
        // so use the actual frame count ffmpeg processed as the definitive total.
        if ffmpeg_ok && current_frame > 0 {
            let final_progress = ProgressInfo::new(current_frame, current_frame, current_fps, 0.0);
            reporter.send_progress(&final_progress);
        }

        Ok(())
    }

    /// Probe the input file's sample aspect ratio (SAR) using ffprobe.
    /// Returns "N:M" string (e.g. "10:11") or None if SAR is 1:1 or unavailable.
    fn probe_sar(&self, input_path: &str) -> Option<String> {
        let ffprobe_path = self.deps.ffprobe_path().ok()?;
        let env = self.deps.build_environment();

        let output = Command::new(&ffprobe_path)
            .args([
                "-v", "quiet",
                "-select_streams", "v:0",
                "-show_entries", "stream=sample_aspect_ratio",
                "-of", "csv=p=0",
                input_path,
            ])
            .envs(&env)
            .output()
            .ok()?;

        let sar = String::from_utf8_lossy(&output.stdout).trim().to_string();

        // Ignore missing, unknown, or square pixel SAR
        if sar.is_empty() || sar == "N/A" || sar == "1:1" {
            return None;
        }

        // Validate format is "N:M"
        let parts: Vec<&str> = sar.split(':').collect();
        if parts.len() == 2 && parts[0].parse::<u32>().is_ok() && parts[1].parse::<u32>().is_ok() {
            Some(sar)
        } else {
            None
        }
    }

    /// Probe the input file's subtitle stream codec names in subtitle-relative
    /// order (so index N corresponds to the `s:N` stream specifier).
    /// Returns None if ffprobe is unavailable or fails; Some(empty) if there are
    /// no subtitle streams.
    fn probe_subtitle_codecs(&self, input_path: &str) -> Option<Vec<String>> {
        let ffprobe_path = self.deps.ffprobe_path().ok()?;
        let env = self.deps.build_environment();

        let output = Command::new(&ffprobe_path)
            .args([
                "-v", "quiet",
                "-select_streams", "s",
                "-show_entries", "stream=codec_name",
                "-of", "csv=p=0",
                input_path,
            ])
            .envs(&env)
            .output()
            .ok()?;

        if !output.status.success() {
            return None;
        }

        Some(
            String::from_utf8_lossy(&output.stdout)
                .lines()
                .map(|l| l.trim().to_string())
                .filter(|l| !l.is_empty())
                .collect(),
        )
    }

    /// Whether a subtitle codec is text-based and can therefore be transcoded to
    /// mov_text for MP4/MOV output. Image-based subtitles (hdmv_pgs_subtitle,
    /// dvd_subtitle, dvb_subtitle, xsub) cannot and are excluded. Uses an
    /// allowlist so unknown codecs are excluded (skipped) rather than risking a
    /// hard encode failure.
    pub fn is_text_subtitle(codec_name: &str) -> bool {
        matches!(
            codec_name,
            "subrip"
                | "srt"
                | "ass"
                | "ssa"
                | "mov_text"
                | "text"
                | "webvtt"
                | "subviewer"
                | "subviewer1"
                | "microdvd"
                | "stl"
        )
    }

    /// Build FFmpeg command-line arguments.
    fn build_ffmpeg_args(
        &self,
        job: &VideoJob,
        progress_file: &Path,
        input_sar: Option<&str>,
        comment_file: &CommentFile,
        hdr: &HdrMetadata,
    ) -> Vec<String> {
        let mut args = Vec::new();
        let settings = &job.encoding_settings;

        // Input 0: Processed video from vspipe (Y4M pipe)
        args.extend(["-f".to_string(), "yuv4mpegpipe".to_string()]);
        // Declare what the piped samples already are. The Y4M header cannot
        // carry colour tags, and an untagged input feeding the tagged output
        // below is not a relabelling: ffmpeg auto-inserts a scaler that reads
        // "unknown" as BT.601 and re-matrixes every pixel to the output's tag.
        // Declaring the same tags here leaves it nothing to convert. Must match
        // the output flags exactly — see ColorMetadata.
        args.extend(job.output_color_metadata().to_ffmpeg_input_args());
        // Field order of a still-interlaced picture, for the codecs that flag
        // it: the Y4M header always says progressive, so it is declared here,
        // on the input, where a Custom FFmpeg Argument `-vf` cannot drop it.
        let field_order = field_order_args(job);
        args.extend(field_order.input.iter().cloned());
        args.extend(["-i".to_string(), "-".to_string()]);

        // Input 1: Original file for audio stream
        // (Y4M from vspipe contains only video, so we need the original file for audio)
        // When trimming, seek the audio input to the same start point so ffmpeg
        // doesn't read the entire audio track (which hangs for small segments of
        // large files). One decision with the video delay below and Audio
        // Restoration's window: `VideoJob::source_audio_start`.
        // A job mixing Copy and Convert (task #185) reads its copied streams
        // here without the encoder's priming; the converted ones get their
        // own input below.
        let source_seek = source_audio_input_seek(job, audio_restoration::copy_input_priming(job, self.encoder_priming.as_ref()));
        args.extend(source_seek.iter().cloned());
        args.extend(["-i".to_string(), job.input_path.clone()]);

        // Input 2: the output's comment, as an FFMETADATA file (issue #138)
        args.extend(comment_file.input_args());

        // Input 3: the restored audio track, when audio restoration ran.
        let restored_priming = audio_restoration::restored_input_priming(job, self.restored_audio.as_ref(), self.encoder_priming.as_ref());
        args.extend(audio_restoration::encode_input_args(self.restored_audio.as_ref(), restored_priming));

        // Next input: the copy of the source's sound, when a delayed AVI
        // cannot seek its own near its start (rule 9). Input 1 is unchanged;
        // it still supplies subtitles (an AVI's XSUB, which MKV cannot copy).
        let sound = sound_copy_input(self.sound_copy.as_ref(), self.restored_audio.is_some());
        args.extend(sound_copy_input_args(job, self.sound_copy.as_ref(), audio_restoration::copy_input_priming(job, self.encoder_priming.as_ref())));

        // Next input: the same sound again, seeked half a packet early, when
        // a compressed stream is copied into AVI (audio_restoration::SoundCut).
        let cut = sound_cut_input(self.sound_cut.as_ref(), self.sound_copy.as_ref(), self.restored_audio.is_some());
        args.extend(sound_cut_input_args(job, self.sound_copy.as_ref(), self.sound_cut.as_ref()));

        // Next input: the sound again, read late by the encoder's priming, for
        // the converted streams of a job that also copies (task #185).
        let convert = convert_input_args(job, self.sound_copy.as_ref(), self.restored_audio.as_ref(), self.encoder_priming.as_ref());
        let convert_input = (!convert.is_empty()).then(|| input_count(&args));
        args.extend(convert);

        // Last input: the source again, for its subtitle streams only, seeked
        // exactly as input 1 (issue #266). A sparse subtitle stream sharing
        // the sound's input let the sound run ahead of the encoded picture
        // and be written up to ~40 s ahead of it (see `subtitle_mapping`).
        let subtitle_form = settings.container.traits().subtitles;
        let subtitle_codecs = if subtitle_mapping_probes(subtitle_form) {
            self.probe_subtitle_codecs(&job.input_path)
        } else {
            None
        };
        let subtitles = subtitle_mapping(
            subtitle_form,
            subtitle_codecs.as_deref(),
            input_count(&args),
            &job.dropped_subtitle_streams,
        );
        if subtitles.own_input {
            args.extend(subtitle_input_args(job, &source_seek));
        }

        // Progress output to a temp file (avoids Windows pipe buffering delay)
        args.extend(["-progress".to_string(), progress_file.to_string_lossy().to_string()]);

        // Map streams: video from input 0 (processed), audio from input 1
        // (original), subtitles from their own input of the source
        args.extend(["-map".to_string(), "0:v".to_string()]);  // Video from Y4M pipe
        // Audio from the original (every stream, `1:a?`), or — when audio
        // restoration rendered a track — that track (input 3) first, then the
        // source's other audio streams. One decision site: audio_restoration.
        args.extend(audio_restoration::encode_map_args(job, self.restored_audio.as_ref(), 3, sound, cut, convert_input));

        // Subtitles: from their own input (above), or none. Their tags too
        // when the audio maps named a stream's, which stops ffmpeg copying
        // any stream's tags itself (task #185).
        let subtitle_tags = subtitles.tags_for(&args);
        let subtitles_mapped = !subtitles.args.is_empty();
        args.extend(subtitles.args);
        args.extend(subtitle_tags);
        args.extend(seeked_subtitle_args(subtitles_mapped, !source_seek.is_empty()));
        // Each stream's language as the container stores it (MOV respells).
        let (language_args, unstored) = language_tag_args(
            job,
            audio_restoration::audio_stream_count(job, self.restored_audio.as_ref())
                .map(|n| audio_restoration::output_audio(job, self.restored_audio.as_ref(), n))
                .unwrap_or_default()
                .iter()
                .map(|o| o.source),
            &subtitles.kept,
        );
        args.extend(language_args);
        for note in unstored {
            self.reporter.send_log(LogLevel::Info, &note);
        }

        // Video codec
        args.extend(["-c:v".to_string(), settings.codec.ffmpeg_codec().to_string()]);

        // Encoder-family-specific quality and preset args
        Self::build_encoder_quality_args(&mut args, job);
        // ProRes and x264 code a still-interlaced picture as fields (`+ildct`).
        args.extend(field_order.encoder.iter().cloned());
        if let Some(note) = field_order_note(job) {
            self.reporter.send_log(LogLevel::Info, &note);
        }
        if let Some(note) = job.grid_note() {
            self.reporter.send_log(LogLevel::Info, &note);
        }

        // HDR10 mastering display / content light level (issue #133). The pipe
        // drops them with the rest of the side data; x265 is the one encoder
        // that takes them as options. A Custom FFmpeg Argument `-x265-params`
        // comes later and replaces these.
        args.extend(hdr.encoder_args(settings.codec, job.color_metadata().is_hdr()));

        // Force a compatible output pixel format for codecs that can't accept the
        // pipeline's native format (e.g. classic HuffYUV requires yuv422p, and
        // NVENC/QSV cannot encode 4:2:2 on most hardware — issue #74).
        let encoder_input = job.encoder_input_pix_fmt();
        if let Some(pix_fmt) = settings.codec.forced_pix_fmt(&encoder_input) {
            // Say so in the job log. A silent conversion is the right behaviour
            // — failing the whole encode helps nobody — but it changes the
            // output, so it must not also be invisible.
            if let Some(note) =
                Self::pix_fmt_change_note(settings.codec, &encoder_input, pix_fmt)
            {
                self.reporter.send_log(LogLevel::Info, &note);
            }
            args.extend(["-pix_fmt".to_string(), pix_fmt.to_string()]);
        }

        // MP4/MOV container fixups. QuickTime and other Apple players reject HEVC
        // with the default `hev1` sample-entry; force `hvc1` so the output is
        // playable. Also move the moov atom to the front (+faststart) for web
        // playback, except for editing intermediates. Both are no-ops for MKV/AVI.
        if settings.container.is_iso_media() {
            if settings.codec.is_h265() {
                args.extend(["-tag:v".to_string(), "hvc1".to_string()]);
            }
            if uses_faststart(settings.codec) {
                args.extend(["-movflags".to_string(), "+faststart".to_string()]);
            }
        }
        args.extend(preview_clip_encoder_args(job));
        args.extend(preview_clip_muxer_args(job));

        // Declare the output's aspect ratio. The Y4M pipe from vspipe strips it,
        // so it has to be re-applied whatever the pipeline did — including when
        // a resize ran, which used to drop it and leave an anamorphic source
        // squashed (#50).
        let pipeline = job.effective_pipeline();
        // `output_aspect` adjusts the SAR for a quarter turn; the preview
        // reports the same decision, so the two cannot disagree (#149).
        //
        // Filters accumulate into one chain. ffmpeg takes the LAST -vf and
        // silently drops any earlier one, so appending a second would throw
        // away the aspect stamp — which is exactly how burnt-in subtitles
        // would have broken issue #50's third leg.
        let mut vf: Vec<String> = Vec::new();

        // First, the repeated column / row that put the picture on a chroma
        // grid comes off again (task #97), so everything after sees the
        // picture's own size.
        let grid_crop = grid_crop_filter(job);
        vf.extend(grid_crop.clone());

        // A source whose video starts after its sound keeps that layout: the
        // picture is delayed by the gap (first, so burn-in draws each cue at
        // its output time). See `VideoJob::output_video_delay`.
        vf.extend(video_delay_filters(job));

        match preview_clip_aspect(pipeline.output_aspect(input_sar), job.preview_clip) {
            AspectDeclaration::Sar(sar) => {
                // '/' as the ratio separator — ':' is ffmpeg's filter option separator.
                vf.push(format!("setsar={}", sar.replace(':', "/")));
            }
            AspectDeclaration::Dar(dar) => {
                // ffmpeg derives the SAR from the actual frame size, which only
                // it knows: the dimensions are computed inside the .vpy.
                vf.push(format!("setdar={}", dar));
            }
            AspectDeclaration::None => {}
        }

        // Burn subtitles into the picture, if a file was supplied. This runs
        // after the whole VapourSynth graph, which for subtitles is correct
        // rather than merely tolerable — they are the last thing applied.
        if let Some(path) = job.burn_in_subtitle_path.as_deref() {
            if !path.trim().is_empty() {
                // Escaped for both of ffmpeg's parsing levels (filter option,
                // then filtergraph): a Windows path's drive colon must reach
                // the option parser as `\:`, never `\\:`, which ended the
                // file name at the drive letter and failed every burn-in on
                // Windows (task #191).
                vf.push(format!("subtitles={}", subtitles_filename_arg(path)));
            }
        }

        // Last: a matrix FFmpeg's scaler can't convert (ycgco, bt2020c, …)
        // is swapped for its stand-in around an explicit scale, so a pixel
        // format conversion by the encoder works and the tag is kept (task #76).
        let bridge = job.output_color_metadata().encoder_matrix_bridge();
        vf.extend(bridge.clone());

        if !vf.is_empty() {
            args.extend(["-vf".to_string(), vf.join(",")]);
        }
        args.extend(video_delay_encoder_args(job));
        let custom_vf = settings.custom_ffmpeg_args.split_whitespace().any(|a| a == "-vf" || a.starts_with("-vf:") || a == "-filter:v");
        if job.output_video_delay() > 0.0 && custom_vf {
            self.reporter.send_log(
                LogLevel::Warning,
                "A Custom FFmpeg Argument replaces the video filter chain, which also drops the delay that keeps \
                 this source's picture in sync with its sound (its video starts after its audio).",
            );
        }
        if grid_crop.is_some() && custom_vf {
            self.reporter.send_log(
                LogLevel::Warning,
                "A Custom FFmpeg Argument replaces the video filter chain, which also drops the crop that \
                 takes this picture back to its own size; the output keeps the repeated column or row.",
            );
        }
        if bridge.is_some() && custom_vf {
            self.reporter.send_log(
                LogLevel::Warning,
                "A Custom FFmpeg Argument replaces the video filter chain. This source's colour matrix is one \
                 FFmpeg cannot convert, so if the encoder needs another pixel format the encode will fail.",
            );
        }

        // Re-declare the source's colour tags for exactly the same reason as the
        // SAR above: the Y4M pipe strips them, so an untagged output results and
        // every player then reads it as BT.601 limited. Nothing in the pipeline
        // re-matrixes the samples, so the source's tags still describe them.
        // These equal the input-side declaration on the pipe, which is what
        // stops ffmpeg treating them as a conversion target. A Custom FFmpeg
        // Argument such as `-colorspace smpte170m` still wins (it comes later)
        // and is then a genuine conversion from the source's real matrix.
        args.extend(job.output_color_metadata().to_ffmpeg_output_args());

        // Audio handling: copy / convert / none, and a restored track is
        // always encoded (see audio_restoration::encode_codec_args).
        args.extend(audio_restoration::encode_codec_args(job, self.restored_audio.as_ref(), self.sound_cut.as_ref()));
        // A PCM copy that starts after the picture, into AVI: re-written in
        // its own codec behind silence (task #162).
        args.extend(audio_restoration::late_pcm_pad_args(job, self.restored_audio.as_ref(), self.sound_cut.as_ref()));
        // The encode's one audio filter: a Convert fills each lost packet's
        // gap with silence where it was (task #160), and into AVI pads a
        // sound that starts after the picture (task #162).
        let (gap_fill, gap_fill_note) = audio_restoration::encode_audio_filter(job, self.restored_audio.as_ref());
        args.extend(gap_fill);
        if let Some(note) = gap_fill_note {
            self.reporter.send_log(LogLevel::Warning, note);
        }

        // Timestamp normalization for modes that change frame rate.
        // Fixes audio sync offset caused by mismatched initial PTS between the
        // Y4M pipe (starts at 0) and audio from the original container.
        // Safe/no-op when timestamps are already aligned.
        let is_framerate_change = pipeline.deinterlace.enabled
            && match pipeline.deinterlace.method {
                DeinterlaceMethod::Ivtc => true,
                DeinterlaceMethod::SoftTelecine => pipeline.soft_telecine_decimates(),
                _ => false,
            };
        // An audio encoder's start-up in AVI keeps every stream where it is
        // instead (the sound is read late by it): shifting them is what
        // wrote a null frame at the head (audio_restoration::EncoderPriming).
        let priming = encoder_priming_output_args(self.encoder_priming.as_ref());
        if is_framerate_change {
            if priming.is_empty() {
                args.extend(["-avoid_negative_ts".to_string(), "make_zero".to_string()]);
            }
            args.push("-start_at_zero".to_string());
        }
        args.extend(priming);

        // When trimming, stop with the trimmed video: `-shortest`, or the
        // window's length under an encoder priming or with the subtitles'
        // own input (see `encode_end_args`).
        args.extend(encode_end_args(job, self.encoder_priming.as_ref(), subtitles.own_input));

        // Embed VapourBox version in output metadata, preserving any existing
        // comment: the global tags come from input 2, the metadata file.
        args.extend(CommentFile::map_args(2));

        // Custom arguments
        if !settings.custom_ffmpeg_args.is_empty() {
            args.extend(settings.custom_ffmpeg_args.split_whitespace().map(String::from));
        }

        // Output file (force overwrite)
        args.push("-y".to_string());
        args.push(job.output_path.clone());

        args
    }

    /// Best-effort average bitrate (kbps) for Intel-Mac VideoToolbox, which has
    /// no constant-quality (-q:v) mode. Maps the CRF-like quality (0-51, lower =
    /// better) to bits-per-pixel, then bitrate = width*height*fps*bpp. HEVC
    /// targets ~60% of H.264's bitrate for comparable quality. Floored at 500 kbps.
    #[cfg(not(target_arch = "aarch64"))]
    fn videotoolbox_bitrate_kbps(job: &VideoJob) -> u32 {
        let settings = &job.encoding_settings;
        let w = job.input_width.unwrap_or(720).max(1) as f64;
        let h = job.input_height.unwrap_or(480).max(1) as f64;
        let fps = job.input_frame_rate.unwrap_or(29.97).max(1.0);
        let q = settings.quality.clamp(0, 51) as f64;
        let mut bpp = 0.20 - (0.18 * q / 51.0); // q=0 -> 0.20, q=51 -> 0.02
        if matches!(settings.codec, VideoCodec::H265Videotoolbox) {
            bpp *= 0.6;
        }
        let bps = w * h * fps * bpp;
        ((bps / 1000.0).round() as u32).max(500)
    }

    /// What to tell the user when [`VideoCodec::forced_pix_fmt`] overrides the
    /// format the pipeline produced, or `None` when there is nothing to say.
    ///
    /// Split out of `build_ffmpeg_args` so it can be tested: the arg-building
    /// mirror used by the unit tests does not log, so any message written
    /// inline there ships as unverified prose.
    ///
    /// The wording matters because the two reasons a format is overridden are
    /// opposites. For a hardware encoder it is a genuine limitation and
    /// something is lost. For ProRes it is the profile's definition — the
    /// encoder could take the source format perfectly well, and a 4:2:0 source
    /// into ProRes 4444 is *padded up*, losing nothing. The original single
    /// sentence ("X cannot encode Y") was written for the first case and would
    /// have told ProRes users their encoder was broken while it did exactly
    /// what they asked.
    fn pix_fmt_change_note(codec: VideoCodec, from: &str, to: &str) -> Option<String> {
        if from == to {
            return None;
        }

        let (from_chroma, from_depth) = pixel_format::chroma_and_depth(from);
        let (to_chroma, to_depth) = pixel_format::chroma_and_depth(to);

        if codec.is_prores() || codec.is_uncompressed() {
            // Nothing is lost when both chroma and depth are kept or widened,
            // which is the common case for a ProRes job: say nothing rather
            // than report a conversion as if it were a cost.
            if to_chroma >= from_chroma && to_depth >= from_depth {
                return None;
            }
            return Some(format!(
                "{} stores {}; converting {} to {} for output",
                codec.display_name(),
                to_chroma.label(),
                from,
                to
            ));
        }

        Some(format!(
            "{} cannot encode {}; converting to {} for output",
            codec.display_name(),
            from,
            to
        ))
    }

    /// Build encoder-family-specific quality and preset arguments.
    fn build_encoder_quality_args(args: &mut Vec<String>, job: &VideoJob) {
        let settings = &job.encoding_settings;
        // Never pass another family's preset vocabulary to the encoder — ffmpeg
        // rejects the option and the encode dies. See `normalized_preset`.
        let preset = settings.codec.normalized_preset(&settings.encoder_preset);
        if let Some(profile) = settings.codec.prores_profile() {
            args.push("-profile:v".to_string());
            args.push(profile.to_string());

            // The three advanced ProRes options, each omitted when unset so the
            // default command line is exactly what it was before they existed.
            if settings.prores_vendor_apl0 {
                args.extend(["-vendor".to_string(), "apl0".to_string()]);
            }
            if let Some(bits) = settings.prores_bits_per_mb {
                // 0 is the plugin's own "use the profile default", which is
                // what omitting the option already does — and the encoder
                // rejects anything above 8192 outright, killing the job on a
                // value the user cannot see. Clamped here rather than only in
                // the UI, because a saved preset or an imported job config can
                // carry either. Same reasoning as `normalized_preset`.
                if bits > 0 {
                    args.extend([
                        "-bits_per_mb".to_string(),
                        bits.min(PRORES_MAX_BITS_PER_MB).to_string(),
                    ]);
                }
            }
            if let Some(mat) = settings.prores_quant_mat {
                args.extend([
                    "-quant_mat".to_string(),
                    mat.ffmpeg_name().to_string(),
                ]);
            }
        } else {
            match settings.codec.encoder_family() {
                EncoderFamily::Software => {
                    args.extend(["-crf".to_string(), settings.quality.to_string()]);
                    args.extend(["-preset".to_string(), preset.clone()]);
                }
                EncoderFamily::Nvenc => {
                    // VBR with constant quality (-cq) provides much better quality
                    // than constqp mode. -b:v 0 removes bitrate ceiling so the
                    // encoder allocates whatever bitrate the content needs.
                    args.extend(["-rc".to_string(), "vbr".to_string()]);
                    args.extend(["-cq".to_string(), settings.quality.to_string()]);
                    args.extend(["-b:v".to_string(), "0".to_string()]);
                    args.extend(["-preset".to_string(), preset.clone()]);
                    args.extend(["-tune".to_string(), "hq".to_string()]);
                    args.extend(["-multipass".to_string(), "fullres".to_string()]);
                    args.extend(["-rc-lookahead".to_string(), "32".to_string()]);
                    args.extend(["-spatial-aq".to_string(), "1".to_string()]);
                    args.extend(["-aq-strength".to_string(), "8".to_string()]);
                    args.extend(["-b_ref_mode".to_string(), "middle".to_string()]);
                    args.extend(["-bf".to_string(), "3".to_string()]);
                    if matches!(settings.codec, VideoCodec::H264Nvenc) {
                        args.extend(["-profile:v".to_string(), "high".to_string()]);
                    }
                }
                EncoderFamily::Qsv => {
                    args.extend(["-global_quality".to_string(), settings.quality.to_string()]);
                    args.extend(["-preset".to_string(), preset.clone()]);
                }
                EncoderFamily::Videotoolbox => {
                    // VideoToolbox's constant-quality mode (-q:v) is only
                    // supported on Apple Silicon. On Intel Macs the encoder has
                    // no qscale and fails to open with -q:v ("qscale not
                    // available for encoder. Use -b:v bitrate instead"), so use
                    // an average bitrate there. target_arch is per-slice in the
                    // universal binary (x86_64 == Intel, aarch64 == Apple Silicon).
                    #[cfg(target_arch = "aarch64")]
                    {
                        // CRF 0-51 -> q:v 100-1 (inverted scale)
                        let vt_quality =
                            ((51 - settings.quality) as f64 * 100.0 / 51.0).round().max(1.0) as i32;
                        args.extend(["-q:v".to_string(), vt_quality.to_string()]);
                    }
                    #[cfg(not(target_arch = "aarch64"))]
                    {
                        // Native Intel-VideoToolbox control: an explicit target
                        // bitrate set in the UI. Fall back to the resolution-derived
                        // estimate only when the UI didn't provide one.
                        let kbps = settings
                            .video_bitrate_kbps
                            .filter(|&k| k > 0)
                            .unwrap_or_else(|| Self::videotoolbox_bitrate_kbps(job));
                        args.extend(["-b:v".to_string(), format!("{}k", kbps)]);
                    }
                }
                EncoderFamily::Amf => {
                    args.extend(["-rc".to_string(), "cqp".to_string()]);
                    args.extend(["-qp_i".to_string(), settings.quality.to_string()]);
                    args.extend(["-qp_p".to_string(), settings.quality.to_string()]);
                    // B-frames were left on the encoder's default QP while I and
                    // P were pinned, so a GOP could mix a chosen quality with an
                    // unrelated one. AMF ignores the option on ASICs without
                    // B-frame support, so setting it is safe either way.
                    args.extend(["-qp_b".to_string(), settings.quality.to_string()]);
                    args.extend(["-quality".to_string(), preset.clone()]);
                }
                EncoderFamily::SvtAv1 => {
                    // SVT-AV1's CRF runs 0-63. A saved preset or imported job
                    // can carry anything, so clamp rather than let the encoder
                    // refuse to open. No `-svtav1-params` here: the HDR10
                    // metadata is its only user today (`HdrMetadata::encoder_args`).
                    let (lo, hi) = settings.codec.crf_range();
                    args.extend(["-crf".to_string(), settings.quality.clamp(lo, hi).to_string()]);
                    args.extend(["-preset".to_string(), preset.clone()]);
                }
                EncoderFamily::Lossless | EncoderFamily::ProRes | EncoderFamily::Uncompressed => {
                    // No quality/preset args needed
                }
            }
        }
    }

    /// Generate a preview of a specific source frame as PNG to stdout.
    ///
    /// Frame-accurate: decodes a window of source frames centred on
    /// `frame_index`, pipes the raw data through the full VapourSynth pipeline,
    /// then emits the exact output frame that `frame_index` maps to (accounting
    /// for any frame-rate change such as QTGMC double-rate). The requested frame
    /// is echoed back on stderr as `PREVIEW_INFO:frame=N sub_frame=K
    /// sub_frames=C generated=0|1 [sar=N/D | dar=N/D]` so the caller can
    /// label the result truthfully and draw it at the encode's display aspect
    /// (see [`preview_info_line`]).
    ///
    /// With `output_frame`, the frame is output frame `N` of the job's
    /// [`output_timeline`] instead (task #146): `frame_index` and `sub_frame`
    /// are ignored and the source frame and sub-frame are worked out from it.
    pub fn generate_preview(
        &self,
        job: &VideoJob,
        frame_index: i32,
        sub_frame: u32,
        output_frame: Option<u64>,
    ) -> Result<()> {
        use std::io::Write;

        let ffmpeg_path = self.deps.ffmpeg_path()?;
        let vspipe_path = self.deps.pipeline_vspipe_path()?;
        let env = self.deps.build_environment();

        let pipeline = job.effective_pipeline();
        let radius = pipeline.total_radius() as i32;
        let timeline = output_timeline(job);
        let (target, sub_frame) = match output_frame {
            Some(n) => {
                let (t, k) = resolve_output_frame(&pipeline, &timeline, n, radius, preview_encode_end(job));
                eprintln!("Preview: output frame {n} is source frame {t}, output {k} of it");
                (t, k)
            }
            None => (frame_index.max(0), sub_frame),
        };
        let frame_rate = job.input_frame_rate.unwrap_or(29.97);
        // Same normalization as the encode path, so a preview and the final
        // render always read the source through the same pipe format.
        let pipe_format = pixel_format::decode_pixel_format(job.input_pixel_format.as_deref());
        let pix_fmt = pipe_format.name.as_str();
        let width = job.input_width.unwrap_or(720);
        let height = job.input_height.unwrap_or(480);

        // Guard against zero dimensions. A failed/missing analysis stores 0x0,
        // which otherwise reaches VapourSynth as a cryptic "BlankClip: invalid
        // width". Surface an actionable error instead. (0 only occurs for an
        // explicit Some(0); None already falls back to the defaults above.)
        if width == 0 || height == 0 {
            bail!(
                "Invalid video dimensions ({}x{}). The file may not have been analyzed correctly \u{2014} try removing it from the queue and re-adding it.",
                width, height
            );
        }

        // Decode a window [first .. target+radius] of source frames so every
        // temporal filter has context, then emit exactly the target frame.
        let (first, local, num_frames) = preview_window(target, radius);

        // Seek so the FIRST decoded frame is exactly `first`. With `-ss` before
        // `-i` ffmpeg does an accurate (decode-and-discard) seek that keeps the
        // first frame whose PTS >= the seek time. Targeting the midpoint of the
        // interval *before* `first` (i.e. (first - 0.5)/fps) lands squarely on
        // `first` for CFR sources, avoiding the ±1-frame ambiguity of seeking to
        // the frame boundary itself.
        let start = job.decode_start(first as i64, frame_rate);
        // A VFR source's window is in grid slots, decoded from its stored
        // frames — the same derivation as the encode (issue #137).
        let window = self
            .timeline
            .as_ref()
            .map(|t| t.window(first as usize, (first + num_frames - 1) as usize));

        // Output frame the target source frame maps to after the pipeline (e.g.
        // ×2 for QTGMC double-rate), or the `sub_frame`th of those in its time
        // span, in the encode's phase. The template clamps defensively.
        let origin = job.start_frame.unwrap_or(0).max(0) as u64;
        let out = pipeline.preview_output_in(
            origin,
            first as u64,
            target as u64,
            sub_frame as u64,
            preview_encode_end(job).map(|end| (num_frames as u64, end)),
        );
        let output_index = out.local_index as i32;

        // What the decoder actually runs: on an MPEG-TS/PS it seeks a GOP
        // earlier and trims to the target (source_decode rule 6); near a
        // delayed AVI's start it counts pictures instead of seeking (rule 7).
        let planned = match &window {
            Some(w) => source_decode::decoder_seek(w.seek_time, job.seek_plan()),
            None => start.seek.unwrap_or_default(),
        };
        let decoder_seek = match (&window, start.seek) {
            (None, None) => start.ss.unwrap_or(0.0),
            _ => planned.ss.unwrap_or(0.0),
        };
        let mut plan_note = match planned.trim_from {
            Some(t) => format!(", MPEG-TS/PS: trim from {:.6}s", t),
            None => String::new(),
        };
        if let Some(n) = planned.trim_frames {
            plan_note.push_str(&format!(", decoding from the start and dropping {n} frames"));
        }
        if job.decoder_delay() > 0 && window.is_none() {
            plan_note.push_str(&format!(", decoder delay {} frame(s)", job.decoder_delay()));
        }
        // On the source's grid (source_decode rule 8): say so.
        if let (None, None, Some(g)) = (&window, start.seek, job.source_grid()) {
            plan_note.push_str(&format!(", grid {}/{} from slot {}", g.rate_num, g.rate_den, first));
        }
        if let Some(d) = out.decimate {
            plan_note.push_str(&format!(
                ", decimate: skip {} pad {} target {} (output {} if its cycle lost a frame at or before it){}",
                d.skip, d.pad, d.target, d.after_drop.0,
                if d.real_len > 0 { format!(", ends after {} of {}", d.real_len, d.len) } else { String::new() }
            ));
        }
        eprintln!(
            "Preview: source frame {} (window {}..{}, local {}, output index {}, output {} of {}, rate pad {}) seek {:.6}s ({}x{} {}{}{})",
            target, first, target + radius, local, output_index, out.sub_frame + 1, out.sub_frames, out.rate_pad,
            decoder_seek, width, height, pix_fmt,
            if window.is_some() { ", variable frame rate" } else { "" },
            plan_note
        );

        // Field order is derived inside the script generator (see
        // ScriptGenerator::field_based_for) so the preview and the encode can
        // never disagree about it — issue #49.

        // Every file this preview writes (its script, pitch factors, the
        // decoded frames) goes in a directory of its own, removed when it
        // drops, on every exit path. Named by `job.id` alone they were shared
        // by every preview of that job running at once, which deleted and
        // rewrote each other's script and frames (task #93).
        let scratch = PreviewScratch::new(&job.id.to_string())?;

        // FPS as rational
        let script_generator = ScriptGenerator::new()?
            .with_opencl_available(self.deps.opencl_available())
            .with_knlm_available(self.deps.knlm_available())
            .with_rife(if job.effective_pipeline().uses_rife() {
                self.deps.gpu_plugin_runtime(GpuPlugin::Rife)
            } else {
                Err("RIFE is not used by this job.".into())
            })
            .with_upscale(if job.effective_pipeline().uses_ai_upscale() {
                self.deps.gpu_plugin_runtime(GpuPlugin::Upscale)
            } else {
                Err("AI upscaling is not used by this job.".into())
            })
            .with_knlm(if job.effective_pipeline().uses_knlm() {
                self.deps.knlm_runtime()
            } else {
                Err("KNLMeans is not used by this job.".into())
            })
            .with_animejanai(self.deps.animejanai_runtime())
            .with_addons(self.deps.addons_dir(), self.deps.platform_suffix())
            .with_timeline(window.clone())
            .with_scratch_dir(scratch.path().to_path_buf());
        let (fps_num, fps_den) = script_generator.frame_rate_to_rational(frame_rate);

        let preview_params = PreviewParams {
            width,
            height,
            pix_fmt: pix_fmt.to_string(),
            num_frames,
            fps_num,
            fps_den,
            output_index,
            rate_pad: out.rate_pad,
            unblend_pad: out.unblend_pad,
            unblend_origin: out.unblend_origin,
            decimate: out.decimate,
            source_frame_offset: ProcessingPipeline::preview_source_offset(&out, first as u64) as i32,
        };

        let script_path = script_generator.generate_preview(job, &preview_params)?;

        eprintln!("Generated preview script: {:?}", script_path);

        // Decode frames to a temp raw file (avoids rawvideo muxer pipe issues on Windows)
        // For 11 frames this is tiny (~9MB) and near-instant with keyframe seeking
        let raw_path = scratch.path().join("frames.raw");

        // Same decode as the encode path: the full stored frame at exactly the
        // probed size, never resampled — see source_decode.rs.
        let tag_fix = job.decode_tag_neutraliser();
        let decoder_args = match &window {
            Some(w) => source_decode::timeline_decoder_args(
                &job.input_path,
                width,
                height,
                pix_fmt,
                w,
                raw_path.to_string_lossy().as_ref(),
                tag_fix.as_deref(),
                job.seek_plan(),
            ),
            None => source_decode::preview_decoder_args(
                &job.input_path,
                &start,
                num_frames,
                width,
                height,
                pix_fmt,
                raw_path.to_string_lossy().as_ref(),
                tag_fix.as_deref(),
            ),
        };
        let extract_result = Command::new(&ffmpeg_path)
            .args(decoder_args)
            .envs(&env)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .output()
            .with_context(|| "Failed to run ffmpeg for frame extraction")?;

        if !extract_result.status.success() {
            let stderr = String::from_utf8_lossy(&extract_result.stderr);
            if let Some(msg) = source_decode::explain_decoder_failure(&stderr, width, height) {
                bail!("{}", msg);
            }
            bail!("Failed to decode frames: {}", stderr);
        }

        if !raw_path.exists() {
            bail!("Failed to create raw frame file");
        }

        // Pipe raw frames from file to vspipe stdin
        let raw_file = fs::File::open(&raw_path)
            .with_context(|| format!("Failed to open raw file: {:?}", raw_path))?;

        // Start vspipe — reads raw frames from file via stdin, outputs Y4M
        let mut vspipe = Command::new(&vspipe_path)
            .args([
                "-c", "y4m",
                script_path.to_string_lossy().as_ref(),
                "-",
            ])
            .envs(&env)
            .stdin(raw_file)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .with_context(|| format!("Failed to start vspipe: {:?}", vspipe_path))?;

        let vspipe_stdout = vspipe.stdout.take().context("Failed to get vspipe stdout")?;
        let vspipe_stderr = vspipe.stderr.take();

        // Start encoder FFmpeg — converts Y4M to PNG.
        //
        // The Y4M pipe carries no colour information, so swscale would guess the
        // matrix here — while the app's "before" thumbnail comes from a separate
        // ffmpeg call on the original file that does see the real tags. That
        // mismatch showed a hue shift no filter had caused. `in_range` was also
        // hardcoded to `tv`, which stretched a full-range source a second time.
        //
        // An HDR source is tone-mapped for display instead (issue #133), with
        // the same chain the app uses for its "before" frame.
        //
        // The OUTPUT's tags, not the source's: when Crop & Resize converts a
        // BT.601 source to BT.709, the pipe carries 709 samples, and reading
        // them as 601 would show a colour shift the encode does not have.
        let color = job.output_color_metadata();
        let mut scale_filter = color
            .display_tonemap_filter()
            .unwrap_or_else(|| preview_scale_filter(&color.swscale_input_opts()));
        // The encoder's grid crop (task #97), after the conversion to RGB,
        // which has no chroma grid (the tone map's zscale needs one).
        if let Some(crop) = grid_crop_filter(job) {
            scale_filter = format!("{scale_filter},{}", crop.trim_end_matches(":exact=1"));
        }
        let mut ffmpeg_enc = Command::new(&ffmpeg_path)
            .args([
                "-f", "yuv4mpegpipe",
                "-i", "pipe:0",
                "-vframes", "1",
                "-vf", &scale_filter,
                "-f", "image2pipe",
                "-vcodec", "png",
                "pipe:1",
            ])
            .envs(&env)
            .stdin(vspipe_stdout)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .with_context(|| format!("Failed to start ffmpeg encoder: {:?}", ffmpeg_path))?;

        // Read vspipe stderr in background for error messages. Each line is
        // also echoed as it arrives (`vspipe: +<ms> ms <line>`), so a preview
        // that stops leaves a timeline of what vspipe said (task #122), and
        // fed to the exit guard, which stops a vspipe that has printed its
        // final line but does not exit.
        let exit_guard = vspipe_exit::ExitGuard::new();
        let vspipe_started = Instant::now();
        let stderr_thread = if let Some(stderr) = vspipe_stderr {
            let guard = exit_guard.clone();
            Some(thread::spawn(move || {
                let reader = BufReader::new(stderr);
                let mut errors = Vec::new();
                let mut decimate_corr = None;
                for line in lossy_lines(reader) {
                    eprintln!("{}{:>6} ms {}", VSPIPE_ECHO_PREFIX,
                        vspipe_started.elapsed().as_millis(), line);
                    guard.observe(&line);
                    // The preview script's decimation reports which of the
                    // two outputs it showed (task #46).
                    if let Some(v) = line.strip_prefix(PREVIEW_DECIMATE_PREFIX) {
                        decimate_corr = v.trim().parse::<u8>().ok();
                        continue;
                    }
                    if !line.starts_with("INPUT_INFO:") &&
                       !line.starts_with("Loaded template") &&
                       !line.trim().is_empty() {
                        errors.push(line);
                    }
                }
                (errors, decimate_corr)
            }))
        } else {
            None
        };

        // Wait for vspipe, stopping it if it has printed its final line and
        // not exited within the grace (task #122: seen stuck in ExitProcess
        // on Windows, so the preview never came back).
        let exit = vspipe_exit::wait_after_final(
            &mut vspipe,
            &exit_guard,
            vspipe_exit::grace_from_env(),
            vspipe_exit::StopWaits::DEFAULT,
            Duration::from_millis(5),
        )
        .context("Failed to wait for vspipe")?;
        if let Some(note) = exit.note() {
            eprintln!("Preview: {note}");
        }
        if matches!(exit, vspipe_exit::ExitOutcome::Unkillable { .. }) {
            // Its end of the pipe may never close: stop the encoder too, so
            // the worker returns instead of waiting on it.
            let _ = ffmpeg_enc.kill();
        }
        let output = ffmpeg_enc.wait_with_output().context("Failed to wait for ffmpeg")?;

        // Both processes have exited: nothing holds a file in the scratch
        // directory any more (Windows refuses to delete an open file).
        drop(scratch);

        let (errors, decimate_corr) = stderr_thread
            .and_then(|t| vspipe_exit::join_bounded(t, Duration::from_secs(5)))
            .unwrap_or_default();

        let png_ok = output.status.success() && !output.stdout.is_empty();
        // `None`: the guard stopped a vspipe that had finished cleanly and
        // the frame arrived.
        let vspipe_status = match exit {
            vspipe_exit::ExitOutcome::Exited(status) => Some(status),
            vspipe_exit::ExitOutcome::ResumedAfterFinal { ref line, waited, status }
            | vspipe_exit::ExitOutcome::KilledAfterFinal { ref line, waited, status } => {
                // vspipe flushes its output before it prints `Output …`, so
                // the encoder's result decides, unless vspipe said a frame
                // failed or ended on an error.
                if !line.finished_cleanly() {
                    bail!(
                        "{}",
                        vspipe_failure::vspipe_failure_message(
                            &vspipe_exit::stopped_status(&format_exit_status(&status), waited),
                            false,
                            &errors.join("\n"),
                        )
                    );
                }
                if !png_ok {
                    bail!(
                        "vspipe finished its output but did not exit, and the encoder got no \
                         frame (ffmpeg exited with {}); stopped it {}s after its last line \
                         (task #122)",
                        format_exit_status(&output.status),
                        waited.as_secs()
                    );
                }
                None
            }
            vspipe_exit::ExitOutcome::Unkillable { ref line, .. } => {
                if vspipe_exit::unkillable_fails(line, png_ok) {
                    bail!(
                        "{}{}",
                        exit.note().unwrap_or_default(),
                        if errors.is_empty() { String::new() } else { format!(":\n{}", errors.join("\n")) }
                    );
                }
                // The frame arrived: show it, as for a stopped vspipe.
                None
            }
        };

        // Check for errors
        if let Some(vspipe_status) = vspipe_status.filter(|s| !s.success()) {
            // The encode's wording (task #28), so a native crash says so
            // rather than quoting the first warning vspipe printed (task #56
            // F9b: a SIGFPE inside MVTools read as "plugin already loaded").
            bail!(
                "{}",
                vspipe_failure::vspipe_failure_message(
                    &format_exit_status(&vspipe_status),
                    is_native_crash(&vspipe_status),
                    &errors.join("\n"),
                )
            );
        }

        if !output.status.success() {
            bail!("ffmpeg encoder exited with {}", format_exit_status(&output.status));
        }

        // Echo the frame we actually rendered so the caller can label it (the
        // PNG itself is the only thing on stdout, so this goes to stderr).
        // A decimation whose target cycle lost a frame at or before the
        // target showed the other of the two outputs the walk computed.
        let mut shown = out;
        if let (Some(d), Some(1)) = (out.decimate, decimate_corr) {
            (shown.local_index, shown.sub_frame, shown.sub_frames, shown.generated) = d.after_drop;
            shown.encode_index = d.after_drop_encode_index;
        }
        if out.decimate.is_some() {
            eprintln!("Preview: decimation dropped a frame at or before the target: {}",
                if decimate_corr == Some(1) { "yes" } else { "no" });
        }
        let output_number = timeline.output_number(shown.encode_index).max(0);
        eprintln!("{}", preview_info_line(job, target, &shown, Some(output_number)));

        // Write PNG to stdout
        std::io::stdout().write_all(&output.stdout)?;
        std::io::stdout().flush()?;

        Ok(())
    }

    /// How long the pipeline may make no progress before the job is failed
    /// instead of hanging (#50), and where that limit came from (#314).
    ///
    /// `None` disables the watchdog. The default is deliberately generous: a
    /// single frame of QTGMC at Placebo on a large frame can take a long time,
    /// and finalizing a big MP4 can pause the frame counter. What it catches is
    /// the case where nothing will ever move again.
    fn stall_timeout(job: &VideoJob) -> (Option<Duration>, StallLimitSource) {
        let env = std::env::var(STALL_TIMEOUT_ENV).ok();
        resolve_stall_timeout(env.as_deref(), job.stall_timeout_secs)
    }

    /// Stop a cancelled encode so its output is a playable partial file
    /// (task #148): end the decoder and vspipe, so the encoder reads the end
    /// of its input and writes its trailer (an MP4's `moov`, MKV's cues),
    /// then wait up to [`PARTIAL_FINISH_GRACE`] for it before killing it.
    /// A partial whose sound runs past its picture is then cut at the
    /// picture's end (`partial_output`, task #157): the signal races the
    /// picture input ending, and Windows has no console for Ctrl+Break.
    fn finish_partial(&mut self, job: &VideoJob) {
        let output_path = job.output_path.as_str();
        self.reporter.send_log(
            LogLevel::Info,
            "Cancelled: finishing the partial output...",
        );
        // Ask the encoder to stop reading every input (the source's sound
        // too, which would otherwise run on to the end of the file) and
        // finish; its picture input ending also does, for the picture.
        if let Some(ffmpeg) = self.ffmpeg_process.as_ref() {
            ask_encoder_to_finish(ffmpeg);
        }
        if let Some(ref mut decoder) = self.decoder_process {
            let _ = decoder.kill();
        }
        if let Some(ref mut vspipe) = self.vspipe_process {
            let _ = vspipe.kill();
        }
        let finished = match self.ffmpeg_process.as_mut() {
            None => true,
            Some(ffmpeg) => wait_or_kill(ffmpeg, PARTIAL_FINISH_GRACE),
        };
        // Reap the others so nothing outlives the worker.
        for child in [self.decoder_process.as_mut(), self.vspipe_process.as_mut()]
            .into_iter()
            .flatten()
        {
            let _ = child.wait();
        }
        if !finished {
            self.reporter.send_log(
                LogLevel::Warning,
                &format!(
                    "The encoder did not finish within {}s and was stopped; the \
                     partial output may not play.",
                    PARTIAL_FINISH_GRACE.as_secs()
                ),
            );
        }
        if Path::new(output_path).is_file() {
            self.trim_partial_sound(job);
            self.reporter.send_log(
                LogLevel::Info,
                &format!("Partial output kept: {}", output_path),
            );
        }
    }

    /// Cut a cancelled partial's sound at its picture's end when it runs on
    /// past it (task #157). A failure is a warning; the file stays as it is.
    fn trim_partial_sound(&self, job: &VideoJob) {
        let (Ok(ffprobe), Ok(ffmpeg)) = (self.deps.ffprobe_path(), self.deps.ffmpeg_path()) else {
            return;
        };
        let settings = &job.encoding_settings;
        let faststart = settings.container.is_iso_media() && uses_faststart(settings.codec);
        let outcome = crate::partial_output::trim_sound_to_picture(
            &ffprobe,
            &ffmpeg,
            &self.deps.build_environment(),
            Path::new(&job.output_path),
            faststart,
        );
        match outcome {
            crate::partial_output::TrimOutcome::NotNeeded => {}
            crate::partial_output::TrimOutcome::Trimmed { picture, sound } => self.reporter.send_log(
                LogLevel::Info,
                &format!(
                    "Trimmed the partial output's sound to its picture ({picture:.2} s; it ran to {sound:.2} s)."
                ),
            ),
            crate::partial_output::TrimOutcome::Failed(why) => self.reporter.send_log(
                LogLevel::Warning,
                &format!("Could not trim the partial output's sound to its picture ({why}); it may run on past the picture."),
            ),
        }
    }

    /// Terminate all processes.
    fn terminate(&mut self) {
        if let Some(ref mut decoder) = self.decoder_process {
            let _ = decoder.kill();
        }
        if let Some(ref mut vspipe) = self.vspipe_process {
            let _ = vspipe.kill();
        }
        if let Some(ref mut ffmpeg) = self.ffmpeg_process {
            let _ = ffmpeg.kill();
        }
    }
}

impl Drop for PipelineExecutor {
    fn drop(&mut self) {
        self.terminate();
    }
}


/// How long a cancelled encode's encoder gets to finish the partial output
/// (task #148). The app's cancel grace (`_shutdownGrace` in
/// `worker_manager.dart`) must exceed it; `cancel_shutdown_grace_test.dart`
/// checks.
pub const PARTIAL_FINISH_GRACE: Duration = Duration::from_secs(10);

/// Put the encoder in a process group of its own on Windows, so
/// [`ask_encoder_to_finish`] can send it Ctrl+Break alone (task #148).
/// Nothing elsewhere: a Unix encoder is asked by signal.
fn encoder_process_group(command: &mut Command) {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
        command.creation_flags(CREATE_NEW_PROCESS_GROUP);
    }
    #[cfg(not(windows))]
    let _ = command;
}

/// Ask ffmpeg to stop and write its trailer, as Ctrl+C at a terminal does:
/// SIGINT on Unix, Ctrl+Break to its own process group on Windows (which
/// works only when the worker has a console; otherwise the encoder still
/// finishes when its picture input ends, after copying the rest of its
/// sound, which `partial_output` then cuts at the picture's end, task #157).
/// Best effort: [`wait_or_kill`] bounds the wait either way.
fn ask_encoder_to_finish(child: &Child) {
    #[cfg(unix)]
    {
        use nix::sys::signal::{kill, Signal};
        use nix::unistd::Pid;
        let _ = kill(Pid::from_raw(child.id() as i32), Signal::SIGINT);
    }
    #[cfg(windows)]
    {
        use windows::Win32::System::Console::{GenerateConsoleCtrlEvent, CTRL_BREAK_EVENT};
        // SAFETY: a plain Win32 call on a process group id we created.
        let _ = unsafe { GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, child.id()) };
    }
}

/// Wait for `child` to exit by itself for up to `grace`; kill it after.
/// Returns whether it exited by itself.
fn wait_or_kill(child: &mut Child, grace: Duration) -> bool {
    let deadline = Instant::now() + grace;
    loop {
        match child.try_wait() {
            Ok(Some(_)) => return true,
            Ok(None) if Instant::now() < deadline => {
                thread::sleep(Duration::from_millis(50));
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return false;
            }
        }
    }
}

/// Ticks per second of the time base the video delay is stamped in. A
/// multiple of every broadcast rate's frame duration (25, 50, 24, 30, 60, and
/// their /1001 variants all take a whole number of ticks), so the frames stay
/// evenly spaced; the encoder's default, 1/fps, would round the delay to a
/// whole frame (measured: 10 ms off on a 1.01 s gap).
pub const VIDEO_DELAY_TIMESCALE: u64 = 120_000;

/// The encoder `-vf` entries that delay the picture by
/// `VideoJob::output_video_delay`, or none.
pub fn video_delay_filters(job: &VideoJob) -> Vec<String> {
    let delay = job.output_video_delay();
    if delay <= 0.0 {
        return Vec::new();
    }
    let ticks = (delay * VIDEO_DELAY_TIMESCALE as f64).round() as u64;
    vec![
        format!("settb=1/{VIDEO_DELAY_TIMESCALE}"),
        format!("setpts=PTS+{ticks}"),
    ]
}

/// The output option that keeps [`video_delay_filters`]' time base through the
/// encoder, or none.
pub fn video_delay_encoder_args(job: &VideoJob) -> Vec<String> {
    if job.output_video_delay() <= 0.0 {
        return Vec::new();
    }
    vec!["-enc_time_base:v".to_string(), format!("1/{VIDEO_DELAY_TIMESCALE}")]
}

/// The `-ss` before the source input the encoder takes its sound from, or none.
/// An [`EncoderPriming`] reads it that much later
/// (`audio_restoration::encode_sound_start`), rounded up to the microsecond.
pub fn source_audio_input_seek(job: &VideoJob, priming: Option<&EncoderPriming>) -> Vec<String> {
    if priming.is_some() {
        let at = audio_restoration::encode_sound_start(job, priming);
        return vec!["-ss".to_string(), crate::source_decode::seek_arg(at)];
    }
    let start = job.source_audio_start();
    if start > 0.0 {
        vec!["-ss".to_string(), format!("{:.6}", start)]
    } else {
        Vec::new()
    }
}

/// How a trimmed encode stops with its picture: `-shortest`, so ffmpeg does
/// not read the rest of the source's sound. Two cases stop at the window's
/// length instead (`-t`, rounded up like a seek), which keeps every picture
/// and ends the sound with the picture:
///
/// - **An encoder priming** ([`EncoderPriming`], Convert into AVI): every
///   sound input is read late by the priming P, so a sound that ends with the
///   window (the restored track, always exactly the window long; a source
///   whose sound ends at the out point) ends P before the picture on ffmpeg's
///   timeline, and `-shortest` dropped the last picture: 49 stored for 50
///   (task #58).
/// - **The source's subtitles from an input of their own**
///   (`subtitle_input`, [`SubtitleMapping::own_input`], issue #266): that
///   input ends with its last cue, and `-shortest` ended the whole output
///   there, so a trim lost everything after the last subtitle (task #157).
/// - **A timed preview** (`preview_clip`, task #180): `-shortest`'s sync
///   queue held the picture while ffmpeg's scheduler held the sound input
///   back (its demuxer parked in `sch_demux_send`, x264 idle), so the clip
///   stopped growing part-way and wrote ~150 frames at once when the picture
///   ended. Seen with a non-interleaved AVI on an SMB share, in every run on
///   a window not read before; with `-t` in none, the sound still read from
///   the share (docs/reports/task-180-timed-preview-shortest-stall). The
///   player can only play what the file holds, so it waited at that point.
///
/// Without a frame count the window is unknown and it stays `-shortest`.
/// Untrimmed: none.
pub fn encode_end_args(job: &VideoJob, priming: Option<&EncoderPriming>, subtitle_input: bool) -> Vec<String> {
    let is_trimmed = job.start_frame.is_some() || job.end_frame.is_some();
    if !is_trimmed {
        return Vec::new();
    }
    let window = (priming.is_some() || subtitle_input || job.preview_clip)
        .then(|| audio_restoration::OutputWindow::for_job(job).duration)
        .flatten();
    match window {
        Some(d) => vec!["-t".to_string(), crate::source_decode::seek_arg(d)],
        None => vec!["-shortest".to_string()],
    }
}

/// The output option an [`EncoderPriming`] needs
/// (`audio_restoration::ENCODER_PRIMING_OUTPUT_ARGS`), or none.
pub fn encoder_priming_output_args(priming: Option<&EncoderPriming>) -> Vec<String> {
    match priming {
        Some(_) => audio_restoration::ENCODER_PRIMING_OUTPUT_ARGS.iter().map(|a| a.to_string()).collect(),
        None => Vec::new(),
    }
}

/// The input index and stream count of the sound copy, which comes after the
/// source (1), the metadata file (2) and the restored track (3, if any).
pub fn sound_copy_input(copy: Option<&SoundCopy>, restored: bool) -> Option<(usize, u32)> {
    copy.map(|c| (3 + usize::from(restored), c.streams))
}

/// The [`SoundCut`] and the index of its packet input, which comes after the
/// source (1), the metadata file (2), the restored track and the sound copy
/// (if any). The packet input exists only when a stream is copied by packet;
/// the index is unused otherwise.
pub fn sound_cut_input<'a>(cut: Option<&'a SoundCut>, copy: Option<&SoundCopy>, restored: bool) -> Option<(&'a SoundCut, usize)> {
    cut.map(|c| (c, 3 + usize::from(restored) + usize::from(copy.is_some())))
}

/// The packet input of a [`SoundCut`]: the file the sound is read from (the
/// sound copy, else the source), with `-copypriorss:a 0`'s threshold moved
/// half a packet before the sound's start, so it keeps the packet nearest the
/// in-point. Seeked there when that is inside the file; when it falls before
/// the file's start, the input's timestamps are offset later by the
/// remainder instead (`-itsoffset`, never beside an `-ss`, where #38 found it
/// inert). An untrimmed copy whose compressed sound starts with its
/// encoder's priming before 0 (task #43) is the case: every packet kept is
/// then at or after 0, so the muxer never shifts a stream. Nothing when no
/// stream is copied by packet. From the NUT copy, whose audio time base is the
/// sample rate, every compressed stream needs the early threshold
/// (`SoundCut::half_any_packet`); there is none at start 0.
pub fn sound_cut_input_args(job: &VideoJob, copy: Option<&SoundCopy>, cut: Option<&SoundCut>) -> Vec<String> {
    let Some(c) = cut.filter(|c| c.has_packet_streams()) else { return Vec::new() };
    let mut args = Vec::new();
    let half = if copy.is_some() { c.half_any_packet } else { c.half_packet };
    let at = job.source_audio_start() - half;
    if at > 0.0 {
        args.extend(["-ss".to_string(), crate::source_decode::seek_arg(at)]);
    } else if at < 0.0 {
        args.extend(["-itsoffset".to_string(), crate::source_decode::seek_arg(-at)]);
    }
    let path = copy.map_or_else(|| job.input_path.clone(), |c| c.path.to_string_lossy().to_string());
    args.extend(["-i".to_string(), path]);
    args
}

/// The sound copy's input, seeked exactly as the source's sound would be:
/// NUT, unlike the delayed AVI, seeks there sample-exact.
pub fn sound_copy_input_args(job: &VideoJob, copy: Option<&SoundCopy>, priming: Option<&EncoderPriming>) -> Vec<String> {
    let Some(c) = copy else { return Vec::new() };
    let mut args = source_audio_input_seek(job, priming);
    args.extend(["-i".to_string(), c.path.to_string_lossy().to_string()]);
    args
}

/// The input a job mixing Copy and Convert into AVI (task #185) reads its
/// converted streams from: the sound (the sound copy when there is one,
/// else the source), read late by the encoder's priming as a Convert reads
/// it ([`source_audio_input_seek`]). The copied streams stay on input 1,
/// seeked as Passthrough seeks, with any [`SoundCut`]: each mode keeps the
/// timing its rules were measured with. Nothing for every other job.
pub fn convert_input_args(
    job: &VideoJob,
    copy: Option<&SoundCopy>,
    track: Option<&audio_restoration::RestoredTrack>,
    priming: Option<&EncoderPriming>,
) -> Vec<String> {
    let Some(p) = priming.filter(|_| job.mixes_audio_modes()) else { return Vec::new() };
    if !audio_restoration::carries_source_sound(job, track, Some(audio_restoration::StreamAction::Convert)) {
        return Vec::new();
    }
    let mut args = source_audio_input_seek(job, Some(p));
    let path = copy.map_or_else(|| job.input_path.clone(), |c| c.path.to_string_lossy().to_string());
    args.extend(["-i".to_string(), path]);
    args
}

/// The number of inputs an ffmpeg argument list declares so far: the index
/// the next `-i` will have.
fn input_count(args: &[String]) -> usize {
    args.iter().filter(|a| *a == "-i").count()
}

/// The output's subtitle streams, and whether they need an input of their own.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SubtitleMapping {
    /// The maps read a second input of the source, added after every other
    /// input ([`subtitle_input_args`]).
    pub own_input: bool,
    /// `-map …` and `-c:s …`.
    pub args: Vec<String>,
    /// Each mapped stream's tags (`-map_metadata:s:s:J <input>:s:s:K`), for an
    /// encode that names an audio stream's: ffmpeg then copies no stream's
    /// tags by itself, and the subtitles lost their language (task #185).
    /// Empty when the streams come from input 1 (a failed probe), whose
    /// count is unknown.
    pub tags: Vec<String>,
    /// The source subtitle stream (`s:K`) of each output subtitle stream, in
    /// order; empty when they come from input 1 (a failed probe).
    pub kept: Vec<u32>,
}

impl SubtitleMapping {
    /// [`Self::tags`] when `args` (the encode's so far) name a stream's tags.
    pub fn tags_for(&self, args: &[String]) -> Vec<String> {
        if args.iter().any(|a| a.starts_with("-map_metadata:s:")) {
            self.tags.clone()
        } else {
            Vec::new()
        }
    }
}

/// Tags for subtitle streams `kept` of `input`, in output order.
fn subtitle_tags(input: usize, kept: impl Iterator<Item = u32>) -> Vec<String> {
    kept.enumerate()
        .flat_map(|(j, k)| [format!("-map_metadata:s:s:{j}"), format!("{input}:s:s:{k}")])
        .collect()
}

/// Whether [`subtitle_mapping`] needs the source's subtitle codecs probed.
///
/// A transcript embedded after the encode no longer stops MP4/MOV taking the
/// source's subtitles (task #185): the mux copies every stream the encode
/// wrote and adds the transcript after them, as in Matroska.
pub fn subtitle_mapping_probes(form: SubtitleForm) -> bool {
    match form {
        SubtitleForm::Copy | SubtitleForm::MovText => true,
        SubtitleForm::None => false,
    }
}

/// Which subtitle streams the encode copies, and from where (issue #266).
///
/// **Never from the input the sound comes from.** FFmpeg's scheduler lets an
/// input run only while it feeds the output stream furthest behind, and a
/// sparse subtitle stream is that stream between cues. Sharing input 1 with
/// the sound let the source's sound run ahead of the picture (which vspipe
/// makes far slower than the file demuxes), and once the muxer's queue
/// spanned `max_interleave_delta` (10 s) it wrote the sound out ahead: an
/// MKV with ~38 s of sound clusters before the matching picture, whose sound
/// a player with a bounded read-ahead dropped. From an input of their own
/// the sound is held to the picture's pace and the subtitle input reads to
/// its end at once. Never `-max_interleave_delta 0` instead: it buffers the
/// sound until the next cue (docs/reports/issue-266-subtitle-interleave).
///
/// `codecs` is the source's subtitle codecs (`s:N` order), `None` when the
/// probe failed; `input` is the index the subtitle input would take. No
/// subtitle stream adds no input, so the source is read twice only when it
/// has one. A failed probe keeps Matroska's old copy from input 1 (losing
/// the user's subtitles to a probe is worse) and maps none into MP4/MOV, as
/// before: mov_text can't take image subtitles and the encode would fail.
///
/// `dropped` is the streams Track selection leaves out (task #185): with
/// none, the maps are exactly as before; otherwise each kept stream is
/// mapped on its own, and with none kept no input is added.
pub fn subtitle_mapping(
    form: SubtitleForm,
    codecs: Option<&[String]>,
    input: usize,
    dropped: &[u32],
) -> SubtitleMapping {
    let none = SubtitleMapping { own_input: false, args: Vec::new(), tags: Vec::new(), kept: Vec::new() };
    if !subtitle_mapping_probes(form) {
        return none;
    }
    match (form, codecs) {
        (SubtitleForm::Copy, None) if dropped.is_empty() => SubtitleMapping {
            own_input: false,
            args: vec!["-map".into(), "1:s?".into(), "-c:s".into(), "copy".into()],
            tags: Vec::new(),
            kept: Vec::new(),
        },
        // A failed probe with streams left out: the negative maps leave
        // them out of input 1's subtitles, whatever their number.
        (SubtitleForm::Copy, None) => {
            let mut args = vec!["-map".to_string(), "1:s?".to_string()];
            for k in dropped {
                args.extend(["-map".to_string(), format!("-1:s:{k}?")]);
            }
            args.extend(["-c:s".to_string(), "copy".to_string()]);
            SubtitleMapping { own_input: false, args, tags: Vec::new(), kept: Vec::new() }
        }
        (SubtitleForm::Copy, Some(c)) if !c.is_empty() && dropped.is_empty() => SubtitleMapping {
            own_input: true,
            args: vec!["-map".into(), format!("{input}:s?"), "-c:s".into(), "copy".into()],
            tags: subtitle_tags(input, 0..c.len() as u32),
            kept: (0..c.len() as u32).collect(),
        },
        (SubtitleForm::Copy, Some(c)) if !c.is_empty() => {
            let kept: Vec<u32> = (0..c.len() as u32).filter(|k| !dropped.contains(k)).collect();
            if kept.is_empty() {
                return none;
            }
            let mut args = Vec::new();
            for k in &kept {
                args.extend(["-map".to_string(), format!("{input}:s:{k}")]);
            }
            args.extend(["-c:s".to_string(), "copy".to_string()]);
            SubtitleMapping { own_input: true, args, tags: subtitle_tags(input, kept.iter().copied()), kept }
        }
        (SubtitleForm::MovText, Some(c)) => {
            // mov_text only holds text subtitles. Image-based subs (PGS/VobSub
            // from DVD/Blu-ray rips) cannot be transcoded to mov_text: ffmpeg
            // does NOT skip them, it aborts the whole encode with "Subtitle
            // encoding currently only possible from text to text..." (exit
            // -22). So only text-based streams are mapped.
            let kept: Vec<u32> = (0..c.len() as u32)
                .filter(|k| PipelineExecutor::is_text_subtitle(&c[*k as usize]) && !dropped.contains(k))
                .collect();
            if kept.is_empty() {
                return none;
            }
            let mut args = Vec::new();
            for k in &kept {
                args.extend(["-map".to_string(), format!("{input}:s:{k}")]);
            }
            args.extend(["-c:s".to_string(), "mov_text".to_string()]);
            SubtitleMapping { own_input: true, args, tags: subtitle_tags(input, kept.iter().copied()), kept }
        }
        _ => none,
    }
}

/// `-metadata:s:<a|s>:J language=…` for each output audio stream (`audio`:
/// its source stream, in output order) and subtitle stream (`subtitles`)
/// whose source language the container spells differently
/// ([`ContainerFormat::stored_language`]; MOV, task #185), and a note for
/// each language it can't store. Nothing for a container that stores the
/// code as given, so every other job's arguments are unchanged.
pub fn language_tag_args(
    job: &VideoJob,
    audio: impl Iterator<Item = u32>,
    subtitles: &[u32],
) -> (Vec<String>, Vec<String>) {
    let (mut args, mut notes) = (Vec::new(), Vec::new());
    let Some(model) = job.source.as_ref() else { return (args, notes) };
    let container = job.encoding_settings.container;
    let audio_langs: Vec<Option<&str>> =
        audio.map(|k| model.audio_streams.get(k as usize).and_then(|s| s.language.as_deref())).collect();
    let sub_langs: Vec<Option<&str>> =
        subtitles.iter().map(|k| model.subtitle_streams.get(*k as usize).and_then(|s| s.language.as_deref())).collect();
    for (kind, langs) in [("a", audio_langs), ("s", sub_langs)] {
        for (j, lang) in langs.into_iter().enumerate() {
            let Some(lang) = lang.filter(|l| !l.is_empty() && *l != "und") else { continue };
            match container.stored_language(lang) {
                Some(stored) if stored == lang => {}
                Some(stored) => args.extend([format!("-metadata:s:{kind}:{j}"), format!("language={stored}")]),
                None => notes.push(format!(
                    "{} {}: {} can't store the language '{lang}', so it goes out without one",
                    if kind == "a" { "Audio track" } else { "Subtitle track" },
                    j + 1,
                    container.extension().to_uppercase(),
                )),
            }
        }
    }
    (args, notes)
}

/// The subtitle input of [`subtitle_mapping`]: the source, with input 1's own
/// seek (`source_seek`), so every cue keeps its time against the sound.
/// The subtitle streams' cues set to the in-point of a seeked input (task
/// #185): drop every cue that ends before it, and start one that spans it at
/// 0, ending where it did.
///
/// ffmpeg's input `-ss` keeps a subtitle stream's packets from where the
/// demuxer lands, before the in-point, at negative times. Matroska shifts the
/// whole file by them (a cue that ended before the picture starts is still
/// there); MP4/MOV's mov_text came out mistimed (a cue 0.5 s after a trim's
/// in-point started at 0 and lasted twice as long). `noise` drops, `setts`
/// clamps: both run on the output packets, after the seek's offset.
pub const SEEKED_SUBTITLE_BSF: &str =
    r"noise=drop='lte(pts+duration\,0)',setts=pts='max(PTS\,0)':dts='max(DTS\,0)':duration='DURATION+min(PTS\,0)'";

/// `-bsf:s` [`SEEKED_SUBTITLE_BSF`] when subtitles are mapped from a seeked
/// input; nothing otherwise, so an untrimmed job's arguments are unchanged.
pub fn seeked_subtitle_args(mapped: bool, seeked: bool) -> Vec<String> {
    if mapped && seeked {
        vec!["-bsf:s".to_string(), SEEKED_SUBTITLE_BSF.to_string()]
    } else {
        Vec::new()
    }
}

pub fn subtitle_input_args(job: &VideoJob, source_seek: &[String]) -> Vec<String> {
    let mut args = source_seek.to_vec();
    args.extend(["-i".to_string(), job.input_path.clone()]);
    args
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{AudioCodec, AudioMode, AudioQuality, ChromaSubsampling, ContainerFormat, EncodingSettings, ProResQuantMat, QTGMCParameters, VideoCodec};
    use uuid::Uuid;

    /// Task #93: two previews of one job wrote, read and deleted the same
    /// script and frames file. Each gets its own directory, gone on drop.
    #[test]
    fn two_previews_of_one_job_get_their_own_scratch_directory() {
        let id = Uuid::new_v4().to_string();
        let a = PreviewScratch::new(&id).unwrap();
        let b = PreviewScratch::new(&id).unwrap();
        assert_ne!(a.path(), b.path());
        for s in [&a, &b] {
            assert!(s.path().is_dir());
            assert!(s.path().starts_with(std::env::temp_dir()));
            assert!(s.path().file_name().unwrap().to_string_lossy().contains(&id));
        }
        fs::write(a.path().join("frames.raw"), b"x").unwrap();
        let (pa, pb) = (a.path().to_path_buf(), b.path().to_path_buf());
        drop(a);
        assert!(!pa.exists(), "dropped with its files");
        assert!(pb.is_dir(), "the other preview's directory is untouched");
        drop(b);
        assert!(!pb.exists());
    }

    /// A line that is not UTF-8 no longer ends the read of a child's stderr
    /// (task #93): the lines after it are the error.
    #[test]
    fn lossy_lines_reads_past_a_line_that_is_not_utf8() {
        let bytes: &[u8] = b"Script evaluation failed:\r\nbad \xff\xfe bytes\npath\nlast";
        let lines: Vec<String> = lossy_lines(bytes).collect();
        assert_eq!(lines, vec![
            "Script evaluation failed:".to_string(),
            "bad \u{fffd}\u{fffd} bytes".to_string(),
            "path".to_string(),
            "last".to_string(),
        ]);
        assert_eq!(lossy_lines(&b""[..]).count(), 0);
    }

    /// The two codes that have actually cost debugging time must be named in
    /// the error, and an ordinary exit code must not be dressed up as a crash.
    ///
    /// `-1073741795` was all the reporter of issue #82 had to go on, and it took
    /// a round trip to establish that it meant "a plugin needs AVX2 and this CPU
    /// has none". `-1073741819` is the CTMF crash of issue #83. A tool exiting
    /// 1 or 255 is not a fault code and must read as it always did.
    #[test]
    fn windows_crash_codes_are_named_in_the_error() {
        let illegal = windows_crash_explanation(0xC000_001D_u32 as i32)
            .expect("0xC000001D must be explained");
        assert!(
            illegal.contains("illegal instruction") && illegal.contains("CPU feature"),
            "the AVX2 case must say what it means: {illegal}"
        );
        assert!(
            illegal.contains("--probe-cpu"),
            "and how to find out what this machine has: {illegal}"
        );

        let violation = windows_crash_explanation(0xC000_0005_u32 as i32)
            .expect("0xC0000005 must be explained");
        assert!(violation.contains("access violation"), "got: {violation}");

        // Task #96: 0xC0000409 was DCTFilter's uncaught std::out_of_range
        // (abort), not corruption; the text must not send anyone hunting for
        // a heap overrun only.
        let fail_fast = windows_crash_explanation(0xC000_0409_u32 as i32)
            .expect("0xC0000409 must be explained");
        assert!(
            fail_fast.contains("aborted") && fail_fast.contains("uncaught C++ exception"),
            "got: {fail_fast}"
        );

        // Not fault codes: a real exit status from a tool that ran and failed.
        for ordinary in [0, 1, 2, 130, 141, 255, -1] {
            assert!(
                windows_crash_explanation(ordinary).is_none(),
                "{ordinary} is an exit code, not a crash"
            );
        }
    }

    /// A leftover `progress=end` must not end a run that has produced no frames.
    ///
    /// This is the bug that produced "the UI sits on processing with a spinner
    /// and never updates". The progress file is keyed on job.id, which is the
    /// queue item's id and so is reused on every re-run of that item; a
    /// cancelled run leaves `progress=end` behind, and the next run read it
    /// before its own ffmpeg had truncated the file, broke out of the progress
    /// loop immediately, and blocked in decoder.wait() forever.
    ///
    /// It is tested here rather than end-to-end because the failure is a race
    /// between the first poll and ffmpeg's truncate: it reproduces reliably over
    /// a network share and essentially never against a local file, so an
    /// integration test passes with or without the fix. (Verified: the heavy
    /// stale-progress tests pass against the broken worker too.)
    #[test]
    fn test_94_stale_progress_end_is_not_ours() {
        assert!(
            !progress_end_is_ours(0),
            "a progress=end seen before this run reported any frame is a \
             leftover from the previous run; trusting it ends the loop on the \
             first iteration and hangs the job"
        );
    }

    #[test]
    fn test_95_progress_end_after_frames_ends_the_run() {
        assert!(
            progress_end_is_ours(1),
            "once this run has reported frames, progress=end is genuinely ours \
             and must end the loop — otherwise the job never finishes"
        );
        assert!(progress_end_is_ours(150_000));
    }

    /// SIGILL is what a plugin needing a CPU feature the machine lacks dies
    /// of (issue #92); it must be named, not reported as "unknown".
    #[cfg(unix)]
    #[test]
    fn test_signal_names_cover_native_crashes() {
        use std::os::unix::process::ExitStatusExt;
        let status = |sig: i32| std::process::ExitStatus::from_raw(sig);
        assert_eq!(format_exit_status(&status(4)), "signal 4 (SIGILL)");
        assert_eq!(format_exit_status(&status(8)), "signal 8 (SIGFPE)");
        assert_eq!(format_exit_status(&status(11)), "signal 11 (SIGSEGV)");
        assert!(is_native_crash(&status(11)));
        assert!(is_native_crash(&status(4)));
        assert!(!is_native_crash(&status(9)), "SIGKILL comes from outside (OOM killer)");
        assert!(!is_native_crash(&status(15)));
        assert!(!vspipe_genuinely_failed(&status(13)), "SIGPIPE is a symptom, not a failure");
        assert!(vspipe_genuinely_failed(&status(11)));
        // Exit code 1 (wait status 1 << 8): a failure, not a crash.
        assert!(vspipe_genuinely_failed(&status(1 << 8)));
        assert!(!is_native_crash(&status(1 << 8)));
    }

    /// The decoder's write into a pipe vspipe has closed, as each platform
    /// reports it. Windows' wording is the one that failed the DV 4:1:1 job.
    #[test]
    fn test_decoder_closed_pipe_is_harmless_on_every_platform() {
        let windows = "[vost#0:0/rawvideo @ 0000] Error submitting a packet to the muxer: Invalid argument\n\
                       [out#0/rawvideo @ 0000] Error muxing a packet\n\
                       [out#0/rawvideo @ 0000] Task finished with error code: -22 (Invalid argument)";
        assert!(decoder_lost_its_reader(-22, windows));
        assert!(decoder_lost_its_reader(224, "Error muxing a packet: Broken pipe"));
        assert!(decoder_lost_its_reader(141, ""));
        assert!(decoder_lost_its_reader(0, ""));
        // A real failure, with the same exit code, still fails the job.
        assert!(!decoder_lost_its_reader(-22, "Option foo not found."));
        assert!(!decoder_lost_its_reader(1, "pipe:1: Invalid data found when processing input"));
    }

    #[test]
    fn test_preview_window_centered() {
        // Mid-clip: window is symmetric, target sits at `radius` within it.
        assert_eq!(preview_window(100, 5), (95, 5, 11));
    }

    #[test]
    fn test_preview_window_clamped_near_start() {
        // Near the head the window can't extend below frame 0, so `first`
        // clamps and the target's local index shrinks accordingly — the case
        // the old "middle of 11" heuristic rendered as the wrong frame.
        assert_eq!(preview_window(2, 5), (0, 2, 8));
        assert_eq!(preview_window(0, 5), (0, 0, 6));
    }

    #[test]
    fn test_preview_window_zero_radius() {
        // Degenerate radius still yields a single-frame window at the target.
        assert_eq!(preview_window(42, 0), (42, 0, 1));
        // Negative inputs are clamped, never panicking.
        assert_eq!(preview_window(-3, 5), (0, 0, 6));
    }

    #[test]
    fn test_watchdog_resets_on_any_movement() {
        let start = Instant::now();
        let limit = Duration::from_secs(60);
        let mut watchdog = StallWatchdog::new(Some(limit), start);

        // Nothing encoded yet, but well inside the limit.
        assert_eq!(watchdog.tick(0, start + Duration::from_secs(30)), None);
        // A frame arrives at 30s, so the clock restarts from there...
        assert_eq!(watchdog.tick(1, start + Duration::from_secs(30)), None);
        // ...and 59s later is still fine, even though 89s have passed overall.
        assert_eq!(watchdog.tick(1, start + Duration::from_secs(89)), None);
        // One more frame and we are healthy again.
        assert_eq!(watchdog.tick(2, start + Duration::from_secs(89)), None);
        assert_eq!(watchdog.tick(2, start + Duration::from_secs(140)), None);
    }

    #[test]
    fn test_watchdog_trips_once_the_limit_is_reached() {
        let start = Instant::now();
        let limit = Duration::from_secs(60);
        let mut watchdog = StallWatchdog::new(Some(limit), start);

        // Frame 7 arrives, then nothing ever again.
        assert_eq!(watchdog.tick(7, start), None);
        assert_eq!(watchdog.tick(7, start + Duration::from_secs(59)), None);
        assert_eq!(
            watchdog.tick(7, start + Duration::from_secs(60)),
            Some(Duration::from_secs(60)),
            "exactly at the limit counts as stalled"
        );
        assert_eq!(
            watchdog.tick(7, start + Duration::from_secs(120)),
            Some(Duration::from_secs(120))
        );
    }

    #[test]
    fn test_watchdog_trips_when_nothing_is_ever_encoded() {
        // The reported symptom: a job that never produces a frame at all. Frame 0
        // must not be mistaken for "progress arrived", or the watchdog would
        // reset forever on a pipeline that never started.
        let start = Instant::now();
        let mut watchdog = StallWatchdog::new(Some(Duration::from_secs(60)), start);

        assert_eq!(watchdog.tick(0, start), None, "first sighting is not a stall");
        assert_eq!(
            watchdog.tick(0, start + Duration::from_secs(61)),
            Some(Duration::from_secs(61))
        );
        assert_eq!(StallWatchdog::stage(0), "starting up (no frame processed yet)");
        assert_eq!(StallWatchdog::stage(1234), "encoding (last frame 1234)");
    }

    #[test]
    fn test_watchdog_disabled_never_trips() {
        let start = Instant::now();
        let mut watchdog = StallWatchdog::new(None, start);
        assert_eq!(watchdog.tick(3, start), None);
        // Ten hours with no movement, and still no complaint.
        assert_eq!(watchdog.tick(3, start + Duration::from_secs(36_000)), None);
    }

    #[test]
    fn test_stall_timeout_default_and_job_value() {
        use StallLimitSource::*;
        assert_eq!(resolve_stall_timeout(None, None), (Some(Duration::from_secs(600)), Default));
        assert_eq!(resolve_stall_timeout(None, Some(90)), (Some(Duration::from_secs(90)), Settings));
        // 0 from Settings turns the watchdog off.
        assert_eq!(resolve_stall_timeout(None, Some(0)), (None, Settings));
    }

    #[test]
    fn test_stall_timeout_env_overrides_the_job() {
        use StallLimitSource::*;
        assert_eq!(resolve_stall_timeout(Some("90"), None), (Some(Duration::from_secs(90)), Env));
        assert_eq!(resolve_stall_timeout(Some(" 90 "), Some(1200)), (Some(Duration::from_secs(90)), Env));
        // 0 means "wait forever", for debugging an actual stall.
        assert_eq!(resolve_stall_timeout(Some("0"), Some(1200)), (None, Env));
        assert_eq!(resolve_stall_timeout(Some("0"), None), (None, Env));
    }

    #[test]
    fn test_stall_timeout_ignores_an_unparsable_env() {
        use StallLimitSource::*;
        // Garbage never disables the guard: it falls through to the job, then the default.
        assert_eq!(resolve_stall_timeout(Some("soon"), None), (Some(Duration::from_secs(600)), Default));
        assert_eq!(resolve_stall_timeout(Some("soon"), Some(1800)), (Some(Duration::from_secs(1800)), Settings));
        assert_eq!(resolve_stall_timeout(Some(""), Some(0)), (None, Settings));
    }

    #[test]
    fn test_stall_messages_name_the_control_that_set_the_limit() {
        use StallLimitSource::*;
        assert!(stall_remedy(Env).contains("VAPOURBOX_STALL_TIMEOUT_SECS"));
        for source in [Settings, Default] {
            let remedy = stall_remedy(source);
            assert!(remedy.contains("Settings → General → Stalled Jobs"), "{remedy}");
            assert!(!remedy.contains("VAPOURBOX_STALL_TIMEOUT_SECS"), "{remedy}");
        }
        // The default limit adds nothing to the job log.
        assert_eq!(stall_limit_note(Some(Duration::from_secs(600)), Default), None);
        let note = stall_limit_note(Some(Duration::from_secs(1800)), Settings).unwrap();
        assert!(note.contains("1800s") && note.contains("Stalled Jobs"), "{note}");
        let off = stall_limit_note(None, Env).unwrap();
        assert!(off.contains("off") && off.contains("VAPOURBOX_STALL_TIMEOUT_SECS"), "{off}");
    }

    #[test]
    fn test_is_autoload_skip_line() {
        // The two real VapourSynth phrasings seen in the wild (missing namespace
        // vs missing attribute) both end with this guidance.
        assert!(is_autoload_skip_line(
            "Python exception: There is no attribute or namespace named fmtc. \
             Did you mistype a plugin namespace or forget to install a plugin?"
        ));
        assert!(is_autoload_skip_line(
            "AttributeError: No attribute with the name knlm exists. \
             Did you mistype a plugin namespace or forget to install a plugin?"
        ));
        // Unrelated stderr must not trip the retry.
        assert!(!is_autoload_skip_line("vspipe stderr: Output 0 done"));
        assert!(!is_autoload_skip_line("INPUT_INFO:frames=100,fps_num=25,fps_den=1"));
    }

    thread_local! {
        static TEST_HDR: std::cell::RefCell<HdrMetadata> = std::cell::RefCell::new(HdrMetadata::default());
    }

    /// Build args as if the source had probed as `hdr`.
    fn build_ffmpeg_args_with_hdr(job: &VideoJob, hdr: HdrMetadata) -> Vec<String> {
        TEST_HDR.with(|h| *h.borrow_mut() = hdr);
        let args = build_ffmpeg_args_for_test(job);
        TEST_HDR.with(|h| *h.borrow_mut() = HdrMetadata::default());
        args
    }

    thread_local! {
        static TEST_SOUND_CUT: std::cell::RefCell<Option<SoundCut>> = const { std::cell::RefCell::new(None) };
    }

    thread_local! {
        static TEST_SOUND_COPY: std::cell::RefCell<Option<SoundCopy>> = const { std::cell::RefCell::new(None) };
    }

    thread_local! {
        static TEST_PRIMING: std::cell::RefCell<Option<EncoderPriming>> = const { std::cell::RefCell::new(None) };
    }

    /// Build args as the job would run them, with a sound copy whenever
    /// `needs_sound_sidecar` asks for one.
    fn build_ffmpeg_args_with_sound_copy(job: &VideoJob) -> Vec<String> {
        let priming = TEST_PRIMING.with(|p| *p.borrow());
        let copy = audio_restoration::needs_sound_sidecar(job, None, priming.as_ref())
            .then(|| SoundCopy { path: "/tmp/sound.nut".into(), streams: 1 });
        TEST_SOUND_COPY.with(|c| *c.borrow_mut() = copy);
        let args = build_ffmpeg_args_for_test(job);
        TEST_SOUND_COPY.with(|c| *c.borrow_mut() = None);
        args
    }

    /// Rule 9: a delayed AVI trimmed at frame 2 takes its sound from the NUT
    /// copy, seeked as the source would have been; input 1 is unchanged.
    /// Past COUNT_SEEK_BELOW, or with no delay, nothing changes.
    #[test]
    fn a_delayed_avi_trimmed_near_its_start_seeks_a_copy_of_its_sound() {
        let mut job = create_test_job("/tmp/out.mkv");
        job.input_path = "input.avi".to_string();
        job.input_frame_rate = Some(30000.0 / 1001.0);
        job.start_frame = Some(2);
        job.end_frame = Some(61);
        let plain = build_ffmpeg_args_with_sound_copy(&job);
        job.decoder_delay_frames = Some(2);
        let args = build_ffmpeg_args_with_sound_copy(&job);
        let joined = args.join(" ");
        assert!(
            joined.contains("-ss 0.066733 -i input.avi -ss 0.066733 -i /tmp/sound.nut"),
            "{joined}"
        );
        assert!(joined.contains("-map 2:a? -map_metadata:s:a:0 1:s:a:0"), "{joined}");
        assert!(!joined.contains("1:a?"), "{joined}");
        assert!(plain.join(" ").contains("-map 1:a?"));
        assert!(!plain.join(" ").contains("sound.nut"));

        job.start_frame = Some(20);
        assert!(!build_ffmpeg_args_with_sound_copy(&job).join(" ").contains("sound.nut"));
        job.start_frame = None;
        job.end_frame = None;
        assert!(!build_ffmpeg_args_with_sound_copy(&job).join(" ").contains("sound.nut"));
    }

    #[test]
    fn the_sound_copy_follows_the_restored_track() {
        let c = SoundCopy { path: "/tmp/s.nut".into(), streams: 2 };
        assert_eq!(sound_copy_input(Some(&c), false), Some((3, 2)));
        assert_eq!(sound_copy_input(Some(&c), true), Some((4, 2)));
        assert_eq!(sound_copy_input(None, true), None);
        let job = create_test_job("/tmp/out.mkv");
        assert!(sound_copy_input_args(&job, None, None).is_empty());
        assert_eq!(sound_copy_input_args(&job, Some(&c), None), ["-i", "/tmp/s.nut"]);
    }

    /// Build args as the job would run them, with the sound cut `cut`.
    fn build_ffmpeg_args_with_sound_cut(job: &VideoJob, cut: Option<SoundCut>) -> Vec<String> {
        let use_cut = cut.filter(|c| audio_restoration::sound_cut_applies(job, None, c));
        TEST_SOUND_CUT.with(|c| *c.borrow_mut() = use_cut);
        let args = build_ffmpeg_args_with_sound_copy(job);
        TEST_SOUND_CUT.with(|c| *c.borrow_mut() = None);
        args
    }

    fn avi_trim_job(container: ContainerFormat) -> VideoJob {
        let mut job = create_test_job(&format!("/tmp/out.{}", container.extension()));
        job.input_path = "input.mp4".to_string();
        job.input_frame_rate = Some(30000.0 / 1001.0);
        job.start_frame = Some(20);
        job.end_frame = Some(61);
        job.encoding_settings.container = container;
        job.encoding_settings.codec = VideoCodec::FFV1;
        job.encoding_settings.audio_mode = AudioMode::Passthrough;
        job
    }

    /// Task 24: a trim into AVI re-writes PCM in its own codec from the seeked
    /// source, and copies a compressed stream from a second input seeked half
    /// a packet early with `-copypriorss:a 0`.
    #[test]
    fn a_passthrough_trim_into_avi_cuts_its_sound() {
        let job = avi_trim_job(ContainerFormat::Avi);
        let pcm = SoundCut { streams: vec![audio_restoration::CutStream::Exact("pcm_s16le")], half_packet: 0.0, half_any_packet: 0.0, head_before_start: vec![] };
        let joined = build_ffmpeg_args_with_sound_cut(&job, Some(pcm)).join(" ");
        assert!(joined.contains("-ss 0.667333 -i input.mp4 -progress"), "{joined}");
        assert!(joined.contains("-map 1:a:0 -map_metadata:s:a:0 1:s:a:0"), "{joined}");
        assert!(joined.contains("-c:a copy -c:a:0 pcm_s16le"), "{joined}");
        assert!(!joined.contains("copypriorss"), "{joined}");
        assert_eq!(joined.matches(" -i input.mp4").count(), 1);

        let ac3 = SoundCut { streams: vec![audio_restoration::CutStream::Packet], half_packet: 0.016, half_any_packet: 0.016, head_before_start: vec![] };
        let joined = build_ffmpeg_args_with_sound_cut(&job, Some(ac3.clone())).join(" ");
        // 20 * 1001 / 30000 - 0.016 = 0.651333.., rounded up.
        assert!(joined.contains("-ss 0.667333 -i input.mp4 -ss 0.651334 -i input.mp4 -progress"), "{joined}");
        assert!(joined.contains("-map 2:a:0 -map_metadata:s:a:0 1:s:a:0"), "{joined}");
        assert!(joined.contains("-c:a copy -copypriorss:a 0"), "{joined}");
        assert_eq!(joined.matches("\"-af\"").count() + joined.matches(" -af ").count(), 0);

        // An in-point within half a packet of 0: no seek on the packet input;
        // its timestamps are offset by the remainder instead, so the
        // threshold is still half a packet before the in-point (task #43).
        let mut early = job.clone();
        early.start_frame = Some(1);
        let early_cut = SoundCut { half_packet: 0.04, ..ac3.clone() };
        let joined = build_ffmpeg_args_with_sound_cut(&early, Some(early_cut)).join(" ");
        assert!(joined.contains("-ss 0.033367 -i input.mp4 -itsoffset 0.006634 -i input.mp4 -progress"), "{joined}");
        assert!(!joined.contains("-ss 0.033367 -i input.mp4 -ss"), "never -itsoffset beside an -ss: {joined}");

        // A delayed AVI near its start: both from the NUT copy (input 2 here,
        // the packet input 3).
        let mut delayed = job.clone();
        delayed.input_path = "input.avi".to_string();
        delayed.start_frame = Some(2);
        delayed.decoder_delay_frames = Some(2);
        let joined = build_ffmpeg_args_with_sound_cut(&delayed, Some(ac3)).join(" ");
        assert!(joined.contains("-i /tmp/sound.nut -ss 0.050734 -i /tmp/sound.nut -progress"), "{joined}");
        assert!(joined.contains("-map 3:a:0 -map_metadata:s:a:0 1:s:a:0"), "{joined}");
        // An AVI's MP3 is counted in packets (half_packet 0), but its NUT copy
        // is counted in samples, so from the copy it still seeks early.
        let mp3_avi = SoundCut { streams: vec![audio_restoration::CutStream::Packet], half_packet: 0.0, half_any_packet: 0.013, head_before_start: vec![] };
        let joined = build_ffmpeg_args_with_sound_cut(&delayed, Some(mp3_avi.clone())).join(" ");
        assert!(joined.contains("-i /tmp/sound.nut -ss 0.053734 -i /tmp/sound.nut -progress"), "{joined}");
        let joined = build_ffmpeg_args_with_sound_cut(&job, Some(mp3_avi)).join(" ");
        assert!(joined.contains("-ss 0.667333 -i input.mp4 -ss 0.667334 -i input.mp4 -progress"), "{joined}");
    }

    /// Task 30: AVI cannot store a picture that starts after its sound
    /// (avienc wrote null frames at 1/600, the first picture held from 0), so
    /// an untrimmed late video starts both with the picture there: no delay,
    /// the sound seeked to the first picture and cut as a trim's is. MKV, MP4
    /// and MOV keep the delay and copy from the start, unchanged.
    #[test]
    fn an_untrimmed_late_video_into_avi_starts_both_with_the_picture() {
        let ac3 = SoundCut { streams: vec![audio_restoration::CutStream::Packet], half_packet: 0.016, half_any_packet: 0.016, head_before_start: vec![] };
        for container in [ContainerFormat::Mp4, ContainerFormat::Mov, ContainerFormat::Mkv, ContainerFormat::Avi] {
            for mode in [AudioMode::Passthrough, AudioMode::Convert] {
                let mut job = avi_trim_job(container);
                job.input_frame_rate = Some(25.0);
                job.start_frame = None;
                job.end_frame = None;
                job.encoding_settings.audio_mode = mode;
                job.video_start_offset = Some(1.010022);
                let joined = build_ffmpeg_args_with_sound_cut(&job, Some(ac3.clone())).join(" ");
                if container.stores_stream_start() {
                    assert!(joined.contains("-vf settb=1/120000,setpts=PTS+121203"), "{container:?} {joined}");
                    assert!(joined.contains("-enc_time_base:v 1/120000"), "{container:?} {joined}");
                    assert!(!joined.contains("-ss "), "{container:?}: copied from the start: {joined}");
                    assert_eq!(job.lead_sound_left_out(), None);
                } else {
                    assert!(!joined.contains("settb") && !joined.contains("setpts") && !joined.contains("enc_time_base"), "{joined}");
                    assert!(joined.contains("-ss 1.010022 -i input.mp4"), "{mode:?}: {joined}");
                    assert_eq!(audio_restoration::needs_sound_cut(&job, None), mode == AudioMode::Passthrough);
                    if mode == AudioMode::Passthrough {
                        assert!(joined.contains("-ss 1.010022 -i input.mp4 -ss 0.994022 -i input.mp4"), "{joined}");
                        assert!(joined.contains("-copypriorss:a 0"), "{joined}");
                    }
                    assert_eq!(job.lead_sound_left_out(), Some(1.010022));
                }

                // No gap: AVI and every other container are as before, with no
                // delay, no seek and no cut.
                job.video_start_offset = None;
                let joined = build_ffmpeg_args_with_sound_cut(&job, Some(ac3.clone())).join(" ");
                assert!(!joined.contains("settb") && !joined.contains("-ss ") && !joined.contains("copypriorss"), "{joined}");
                assert_eq!(build_ffmpeg_args_with_sound_cut(&job, None), build_ffmpeg_args_for_test(&job));
            }
        }
    }

    /// Every job a cut does not apply to keeps its arguments byte for byte:
    /// MKV/MP4/MOV, Convert, None, untrimmed.
    #[test]
    fn a_sound_cut_changes_nothing_outside_a_seeked_copy_into_avi() {
        let cut = SoundCut {
            streams: vec![audio_restoration::CutStream::Exact("pcm_s16le"), audio_restoration::CutStream::Packet],
            half_packet: 0.016,
            half_any_packet: 0.016,
            head_before_start: vec![],
        };
        for container in [ContainerFormat::Mp4, ContainerFormat::Mov, ContainerFormat::Mkv, ContainerFormat::Avi] {
            for mode in [AudioMode::Passthrough, AudioMode::Convert, AudioMode::None] {
                for start in [None, Some(0), Some(20)] {
                    let mut job = avi_trim_job(container);
                    job.encoding_settings.audio_mode = mode;
                    job.start_frame = start;
                    let applies = container == ContainerFormat::Avi
                        && mode == AudioMode::Passthrough
                        && start == Some(20);
                    assert_eq!(audio_restoration::needs_sound_cut(&job, None), applies, "{container:?} {mode:?} {start:?}");
                    if !applies {
                        assert_eq!(
                            build_ffmpeg_args_with_sound_cut(&job, Some(cut.clone())),
                            build_ffmpeg_args_with_sound_copy(&job),
                            "{container:?} {mode:?} {start:?}"
                        );
                    }
                    // A primed head (task #43) changes only an untrimmed
                    // Passthrough into AVI; everything else is byte for byte.
                    let primed = SoundCut { head_before_start: vec![0.0, 0.021333], ..cut.clone() };
                    let head = container == ContainerFormat::Avi && mode == AudioMode::Passthrough && start != Some(20);
                    assert_eq!(audio_restoration::sound_cut_applies(&job, None, &primed), applies || head, "{container:?} {mode:?} {start:?}");
                    if !applies && !head {
                        assert_eq!(
                            build_ffmpeg_args_with_sound_cut(&job, Some(primed)),
                            build_ffmpeg_args_with_sound_copy(&job),
                            "{container:?} {mode:?} {start:?}"
                        );
                    }
                }
            }
        }
    }

    /// Task #43: an untrimmed Passthrough into AVI whose copied compressed
    /// sound starts with its encoder's priming before 0 (AAC/MP3 encoded by
    /// ffmpeg into MKV/MP4) copies it from the packet input, offset half a
    /// packet so `-copypriorss:a 0` keeps the packet nearest 0. No output
    /// option: every packet kept is at or after 0, so nothing is shifted and
    /// an IVTC job keeps its `make_zero`.
    #[test]
    fn an_untrimmed_copy_into_avi_cuts_a_primed_head() {
        let mut job = avi_trim_job(ContainerFormat::Avi);
        job.start_frame = None;
        job.end_frame = None;
        let aac = SoundCut {
            streams: vec![audio_restoration::CutStream::Packet],
            half_packet: 0.010667,
            half_any_packet: 0.010667,
            head_before_start: vec![0.021333],
        };
        let joined = build_ffmpeg_args_with_sound_cut(&job, Some(aac.clone())).join(" ");
        assert!(joined.contains("-i - -i input.mp4 -itsoffset 0.010667 -i input.mp4 -progress"), "{joined}");
        assert!(joined.contains("-map 2:a:0 -map_metadata:s:a:0 1:s:a:0"), "{joined}");
        assert!(joined.contains("-c:a copy -copypriorss:a 0"), "{joined}");
        assert!(!joined.contains("-avoid_negative_ts") && !joined.contains("-ss "), "{joined}");

        // Every copied stream starts with the container: unchanged.
        let flac = SoundCut { head_before_start: vec![0.0], ..aac.clone() };
        assert!(!audio_restoration::sound_cut_applies(&job, None, &flac));
        assert_eq!(build_ffmpeg_args_with_sound_cut(&job, Some(flac)), build_ffmpeg_args_with_sound_copy(&job));
        // Under a microsecond is timestamp rounding, not a priming.
        let tiny = SoundCut { head_before_start: vec![5e-7], ..aac.clone() };
        assert!(!audio_restoration::sound_cut_applies(&job, None, &tiny));
        // PCM never has a priming: an early PCM stream alone does not cut.
        let pcm = SoundCut { streams: vec![audio_restoration::CutStream::Exact("pcm_s16le")], ..aac.clone() };
        assert!(!audio_restoration::sound_cut_applies(&job, None, &pcm));

        // A trimmed copy is the seeked cut, as before.
        let mut trimmed = job.clone();
        trimmed.start_frame = Some(20);
        trimmed.end_frame = Some(61);
        let joined = build_ffmpeg_args_with_sound_cut(&trimmed, Some(aac)).join(" ");
        assert!(joined.contains("-ss 0.667333 -i input.mp4 -ss 0.656667 -i input.mp4 -progress"), "{joined}");

        // IVTC's make_zero is untouched: the cut adds no output option, and
        // the test builder does not mirror make_zero (see
        // test_real_ffmpeg_builder_applies_the_encoder_priming, which pins it).
    }

    /// Build args as the job would run them with the encoder's priming `p`
    /// (only where `needs_priming_shift` would measure one).
    fn build_ffmpeg_args_with_priming(job: &VideoJob, p: Option<EncoderPriming>) -> Vec<String> {
        let use_p = p.filter(|_| audio_restoration::needs_priming_shift(job));
        TEST_PRIMING.with(|c| *c.borrow_mut() = use_p);
        let args = build_ffmpeg_args_with_sound_copy(job);
        TEST_PRIMING.with(|c| *c.borrow_mut() = None);
        args
    }

    const AAC_PRIMING: EncoderPriming = EncoderPriming { secs: 1024.0 / 48000.0 };

    // ------------------------------------------------------------------
    // Track selection (task #185)
    // ------------------------------------------------------------------

    /// A job whose source has `codecs` audio streams and `subs` subtitle
    /// streams, in `container`, with `mode`.
    fn tracks_job(container: ContainerFormat, mode: AudioMode, codecs: &[&str], subs: usize) -> VideoJob {
        let mut job = create_test_job(&format!("/tmp/out.{}", container.extension()));
        job.input_frame_rate = Some(25.0);
        job.encoding_settings.container = container;
        job.encoding_settings.codec = VideoCodec::FFV1;
        job.encoding_settings.audio_mode = mode;
        job.encoding_settings.audio_codec = AudioCodec::Aac;
        let mut m = crate::source_model::sample_model();
        m.audio_streams = codecs
            .iter()
            .enumerate()
            .map(|(i, c)| crate::source_model::AudioStreamFacts {
                index: i as u32 + 1,
                codec: Some((*c).into()),
                sample_rate: Some(48000),
                channels: Some(2),
                ..Default::default()
            })
            .collect();
        m.subtitle_streams = (0..subs)
            .map(|i| crate::source_model::SubtitleStreamFacts { index: (codecs.len() + 1 + i) as u32, codec: Some("subrip".into()), ..Default::default() })
            .collect();
        job.source = Some(m);
        job
    }

    /// MOV respells a language its own table names differently (`fre` →
    /// `fra`), per output stream; Matroska and MP4 get nothing; a language
    /// MOV can't store is said, and `und` is not.
    #[test]
    fn mov_respells_each_streams_language() {
        let tagged = |container| {
            let mut job = tracks_job(container, AudioMode::Passthrough, &["ac3", "mp2", "aac"], 3);
            let m = job.source.as_mut().unwrap();
            for (s, l) in m.audio_streams.iter_mut().zip(["eng", "fre", "hrv"]) {
                s.language = Some(l.into());
            }
            for (s, l) in m.subtitle_streams.iter_mut().zip(["deu", "und", "fre"]) {
                s.language = Some(l.into());
            }
            job
        };
        // Output audio: source 1 then 2 (0 left out); subtitles: 0 and 2.
        let (args, notes) = language_tag_args(&tagged(ContainerFormat::Mov), [1, 2].into_iter(), &[0, 2]);
        assert_eq!(
            args,
            ["-metadata:s:a:0", "language=fra", "-metadata:s:s:0", "language=ger", "-metadata:s:s:1", "language=fra"]
        );
        assert_eq!(notes, ["Audio track 2: MOV can't store the language 'hrv', so it goes out without one"]);
        for c in [ContainerFormat::Mkv, ContainerFormat::Mp4] {
            assert_eq!(language_tag_args(&tagged(c), [0, 1, 2].into_iter(), &[0, 1, 2]), (vec![], vec![]));
        }
        // No source model: nothing to respell.
        let mut job = tagged(ContainerFormat::Mov);
        job.source = None;
        assert_eq!(language_tag_args(&job, [0].into_iter(), &[0]), (vec![], vec![]));
    }

    fn override_mode(job: &mut VideoJob, stream: u32, mode: AudioMode) {
        job.audio_stream_modes.push(crate::models::AudioStreamMode { stream, mode });
    }

    /// Nothing selected, nothing changed: the selection's absence is the old
    /// job exactly, and a selection that keeps everything in one mode
    /// normalises to it.
    #[test]
    fn track_selection_that_changes_nothing_keeps_the_arguments() {
        for container in [ContainerFormat::Mkv, ContainerFormat::Mp4, ContainerFormat::Avi] {
            for mode in [AudioMode::Passthrough, AudioMode::Convert] {
                let plain = tracks_job(container, mode, &["aac", "ac3"], 0);
                let before = build_ffmpeg_args_with_priming(&plain, Some(AAC_PRIMING));
                let mut same = plain.clone();
                override_mode(&mut same, 0, mode);
                override_mode(&mut same, 1, mode);
                assert!(same.apply_track_selection().is_empty());
                assert!(same.audio_stream_modes.is_empty());
                assert_eq!(build_ffmpeg_args_with_priming(&same, Some(AAC_PRIMING)), before, "{container:?} {mode:?}");
                // Every stream overridden to the other mode is that mode.
                let other = if mode == AudioMode::Convert { AudioMode::Passthrough } else { AudioMode::Convert };
                let mut flipped = plain.clone();
                override_mode(&mut flipped, 0, other);
                override_mode(&mut flipped, 1, other);
                flipped.apply_track_selection();
                assert_eq!(flipped.encoding_settings.audio_mode, other);
                assert!(flipped.audio_stream_modes.is_empty());
            }
        }
    }

    #[test]
    fn track_selection_normalises_once() {
        let mut job = tracks_job(ContainerFormat::Mkv, AudioMode::Passthrough, &["aac", "ac3", "dts"], 2);
        job.dropped_audio_streams = vec![9, 1, 1];
        job.dropped_subtitle_streams = vec![1, 5];
        override_mode(&mut job, 1, AudioMode::Convert); // dropped: goes
        override_mode(&mut job, 2, AudioMode::Convert);
        override_mode(&mut job, 0, AudioMode::Passthrough); // the job's mode: goes
        assert!(job.apply_track_selection().is_empty());
        assert_eq!(job.dropped_audio_streams, vec![1]);
        assert_eq!(job.dropped_subtitle_streams, vec![1]);
        assert_eq!(job.audio_stream_modes, vec![crate::models::AudioStreamMode { stream: 2, mode: AudioMode::Convert }]);
        assert!(job.mixes_audio_modes());
        assert_eq!(job.audio_mode_of(0), AudioMode::Passthrough);
        assert_eq!(job.audio_mode_of(2), AudioMode::Convert);

        // Every audio stream left out: silent.
        let mut silent = tracks_job(ContainerFormat::Mkv, AudioMode::Passthrough, &["aac", "ac3"], 0);
        silent.dropped_audio_streams = vec![0, 1];
        assert_eq!(silent.apply_track_selection().len(), 1);
        assert_eq!(silent.encoding_settings.audio_mode, AudioMode::None);
        assert!(build_ffmpeg_args_for_test(&silent).contains(&"-an".to_string()));

        // No model: the streams are unknown, so everything is kept.
        let mut blind = tracks_job(ContainerFormat::Mkv, AudioMode::Passthrough, &["aac"], 0);
        blind.source = None;
        blind.dropped_audio_streams = vec![0];
        assert_eq!(blind.apply_track_selection().len(), 1);
        assert!(blind.dropped_audio_streams.is_empty());
        assert_eq!(blind.encoding_settings.audio_mode, AudioMode::Passthrough);
    }

    fn restoring(job: &mut VideoJob, stream: u32) {
        let mut pipeline = crate::models::ProcessingPipeline::default();
        pipeline.audio.enabled = true;
        pipeline.audio.stream_index = stream;
        pipeline.audio.declip = true;
        job.processing_pipeline = Some(pipeline);
    }

    /// Copy when possible (task #185): a stream the container can't take a
    /// copy of is converted with the codec for converted tracks, never
    /// refused; the others are still copied.
    #[test]
    fn copy_when_possible_converts_what_the_container_cannot_hold() {
        let mut job = tracks_job(ContainerFormat::Mp4, AudioMode::Passthrough, &["aac", "truehd"], 0);
        job.encoding_settings.track_settings_version = Some(2);
        let notes = job.apply_track_selection();
        assert_eq!(notes.len(), 1, "{notes:?}");
        assert!(notes[0].contains("TRUEHD") && notes[0].contains("MP4"), "{notes:?}");
        assert_eq!(job.audio_mode_of(0), AudioMode::Passthrough);
        assert_eq!(job.audio_mode_of(1), AudioMode::Convert);
        let a = build_ffmpeg_args_for_test(&job).join(" ");
        assert!(a.contains("-c:a:0 copy -c:a:1 aac"), "{a}");
        // Every stream uncopyable: one mode, as a Convert job.
        let mut all = tracks_job(ContainerFormat::Mp4, AudioMode::Passthrough, &["truehd"], 0);
        all.apply_track_selection();
        assert_eq!(all.encoding_settings.audio_mode, AudioMode::Convert);
        assert!(all.audio_stream_modes.is_empty());
    }

    /// Automatic: lossless where the container holds it, AAC in MP4/MOV.
    #[test]
    fn automatic_codec_is_resolved_per_container() {
        for (container, video, want) in [
            (ContainerFormat::Mkv, VideoCodec::FFV1, AudioCodec::Flac),
            (ContainerFormat::Mp4, VideoCodec::H264, AudioCodec::Aac),
            (ContainerFormat::Mov, VideoCodec::H264, AudioCodec::Aac),
            (ContainerFormat::Avi, VideoCodec::FFV1, AudioCodec::Pcm),
            (ContainerFormat::Mov, VideoCodec::ProResHQ, AudioCodec::Pcm),
        ] {
            let mut job = tracks_job(container, AudioMode::Convert, &["aac"], 0);
            job.encoding_settings.codec = video;
            job.encoding_settings.track_settings_version = Some(2);
            job.encoding_settings.audio_codec_auto = true;
            job.apply_track_selection();
            assert_eq!(job.encoding_settings.audio_codec, want, "{container:?} {video:?}");
        }
    }

    /// From task #185 the restored track is encoded with the codec for
    /// converted tracks; under Automatic it keeps the per-container one
    /// (FLAC in MKV), so an older Passthrough job is unchanged.
    #[test]
    fn a_restored_track_follows_the_codec_for_converted_tracks() {
        let t = audio_restoration::RestoredTrack { path: "r.wav".into(), stream: 0, source_streams: 2 };
        let mut auto = tracks_job(ContainerFormat::Mkv, AudioMode::Passthrough, &["aac", "ac3"], 0);
        restoring(&mut auto, 0);
        auto.encoding_settings.track_settings_version = Some(2);
        auto.encoding_settings.audio_codec_auto = true;
        auto.apply_track_selection();
        assert_eq!(audio_restoration::encode_codec_args(&auto, Some(&t), None).join(" "), "-c:a copy -c:a:0 flac");

        let mut chosen = tracks_job(ContainerFormat::Mkv, AudioMode::Passthrough, &["aac", "ac3"], 0);
        restoring(&mut chosen, 0);
        chosen.encoding_settings.track_settings_version = Some(2);
        chosen.apply_track_selection();
        let kbps = chosen.encoding_settings.audio_quality.bitrate();
        assert_eq!(
            audio_restoration::encode_codec_args(&chosen, Some(&t), None).join(" "),
            format!("-c:a:0 aac -b:a:0 {kbps}k -c:a:1 copy"),
        );

        // An older app's Passthrough: the per-container codec, as before.
        let mut legacy = tracks_job(ContainerFormat::Mkv, AudioMode::Passthrough, &["aac", "ac3"], 0);
        restoring(&mut legacy, 0);
        legacy.apply_track_selection();
        assert_eq!(audio_restoration::encode_codec_args(&legacy, Some(&t), None).join(" "), "-c:a copy -c:a:0 flac");
    }

    /// The restored stream is never left out: the rendered track replaces it.
    #[test]
    fn track_selection_keeps_the_restored_stream() {
        let mut job = tracks_job(ContainerFormat::Mkv, AudioMode::Passthrough, &["aac", "ac3"], 0);
        let mut pipeline = crate::models::ProcessingPipeline::default();
        pipeline.audio.enabled = true;
        pipeline.audio.stream_index = 1;
        pipeline.audio.declip = true;
        assert!(pipeline.audio.has_effect());
        job.processing_pipeline = Some(pipeline);
        job.dropped_audio_streams = vec![0, 1];
        let notes = job.apply_track_selection();
        assert_eq!(notes.len(), 1, "{notes:?}");
        assert_eq!(job.dropped_audio_streams, vec![0]);
        assert_eq!(job.encoding_settings.audio_mode, AudioMode::Passthrough);
    }

    #[test]
    fn dropped_audio_streams_are_not_mapped() {
        let mut job = tracks_job(ContainerFormat::Mkv, AudioMode::Passthrough, &["aac", "ac3", "flac"], 0);
        job.dropped_audio_streams = vec![1];
        job.apply_track_selection();
        let a = build_ffmpeg_args_for_test(&job).join(" ");
        assert!(a.contains("-map 1:a:0 -map 1:a:2 -map_metadata:s:a:0 1:s:a:0 -map_metadata:s:a:1 1:s:a:2"), "{a}");
        assert!(!a.contains("1:a?") && !a.contains("1:a:1 "), "{a}");
        assert!(a.contains("-c:a copy"), "{a}");

        // With a restored track: the others beside it, less the dropped one.
        let t = audio_restoration::RestoredTrack { path: "r.wav".into(), stream: 2, source_streams: 3 };
        let m = audio_restoration::encode_map_args(&job, Some(&t), 3, None, None, None).join(" ");
        assert_eq!(m, "-map 3:a:0 -map 1:a:0 -map_metadata:s:a:0 1:s:a:2 -map_metadata:s:a:1 1:s:a:0");
    }

    /// Copy and Convert in MKV/MP4: one input, each stream named, the gap
    /// fill on the converted one only (ffmpeg refuses a filter on a copy).
    #[test]
    fn mixed_modes_name_every_stream() {
        for container in [ContainerFormat::Mkv, ContainerFormat::Mp4] {
            let mut job = tracks_job(container, AudioMode::Passthrough, &["aac", "dts"], 0);
            override_mode(&mut job, 1, AudioMode::Convert);
            job.apply_track_selection();
            assert!(job.mixes_audio_modes());
            let a = build_ffmpeg_args_with_priming(&job, Some(AAC_PRIMING)).join(" ");
            let kbps = job.encoding_settings.audio_quality.bitrate();
            assert!(a.contains("-map 1:a:0 -map 1:a:1 "), "{a}");
            assert!(a.contains(&format!("-c:a:0 copy -c:a:1 aac -b:a:1 {kbps}k")), "{a}");
            assert!(a.contains(&format!("-filter:a:1 {}", audio_restoration::ENCODE_GAP_FILL)), "{a}");
            assert!(!a.contains("-af ") && !a.contains("-c:a copy"), "{a}");
            assert!(!a.contains("-avoid_negative_ts"), "no priming outside AVI: {a}");
            assert_eq!(input_count(&build_ffmpeg_args_for_test(&job)), 2, "{a}");
        }
    }

    /// Into AVI the converted streams are read late by the encoder's priming
    /// from an input of their own; the copied ones keep input 1's seek.
    #[test]
    fn mixed_modes_into_avi_read_converted_streams_late() {
        let mut job = tracks_job(ContainerFormat::Avi, AudioMode::Passthrough, &["mp3", "pcm_s16le"], 0);
        override_mode(&mut job, 1, AudioMode::Convert);
        job.apply_track_selection();
        assert!(audio_restoration::needs_priming_shift(&job));
        let args = build_ffmpeg_args_with_priming(&job, Some(AAC_PRIMING));
        let a = args.join(" ");
        let p = crate::source_decode::seek_arg(AAC_PRIMING.secs);
        assert!(a.contains(&format!("-i - -i input.mp4 -ss {p} -i input.mp4 ")), "{a}");
        assert!(a.contains("-map 1:a:0 -map 2:a:1 "), "{a}");
        assert!(a.contains("-c:a:0 copy -c:a:1 aac"), "{a}");
        assert!(a.contains("-avoid_negative_ts disabled"), "{a}");

        // Trimmed: input 1 seeks to the in-point and the copy is cut there.
        job.start_frame = Some(20);
        job.end_frame = Some(61);
        assert!(audio_restoration::needs_sound_cut(&job, None));
        let cut = SoundCut { streams: vec![CutStreamForTest::packet(), CutStreamForTest::exact()], half_packet: 0.0, half_any_packet: 0.0, head_before_start: vec![] };
        TEST_PRIMING.with(|c| *c.borrow_mut() = Some(AAC_PRIMING));
        let a = build_ffmpeg_args_with_sound_cut(&job, Some(cut)).join(" ");
        TEST_PRIMING.with(|c| *c.borrow_mut() = None);
        let start = job.source_audio_start();
        assert!(a.contains(&format!("-ss {start:.6} -i input.mp4 ")), "{a}");
        let late = crate::source_decode::seek_arg(start + AAC_PRIMING.secs);
        assert!(a.contains(&format!("-ss {late} -i input.mp4")), "{a}");
        // Stream 0 (MP3) from the packet input (2), stream 1 converted (3).
        assert!(a.contains("-map 2:a:0 -map 3:a:1 "), "{a}");
        assert!(a.contains("-c:a:0 copy -c:a:1 aac"), "{a}");
        assert!(a.contains("-copypriorss:a 0"), "{a}");
    }

    struct CutStreamForTest;
    impl CutStreamForTest {
        fn packet() -> audio_restoration::CutStream {
            audio_restoration::CutStream::Packet
        }
        fn exact() -> audio_restoration::CutStream {
            audio_restoration::CutStream::Exact("pcm_s16le")
        }
    }

    /// A restored track's own mode decides its codec in a mixed job.
    #[test]
    fn a_restored_track_takes_its_own_mode() {
        let mut job = tracks_job(ContainerFormat::Mp4, AudioMode::Passthrough, &["aac", "ac3"], 0);
        override_mode(&mut job, 1, AudioMode::Convert);
        job.apply_track_selection();
        let t = audio_restoration::RestoredTrack { path: "r.wav".into(), stream: 0, source_streams: 2 };
        let kbps = job.encoding_settings.audio_quality.bitrate();
        assert_eq!(
            audio_restoration::encode_codec_args(&job, Some(&t), None).join(" "),
            format!("-c:a:0 aac -b:a:0 {kbps}k -c:a:1 aac -b:a:1 {kbps}k"),
        );
        // A copied restored track into AVI is 24-bit PCM and reads no priming.
        let mut avi = tracks_job(ContainerFormat::Avi, AudioMode::Passthrough, &["aac", "ac3"], 0);
        override_mode(&mut avi, 1, AudioMode::Convert);
        avi.apply_track_selection();
        assert!(audio_restoration::encode_codec_args(&avi, Some(&t), None).join(" ").starts_with("-c:a:0 pcm_s24le -c:a:1 aac"));
        assert!(audio_restoration::restored_input_priming(&avi, Some(&t), Some(&AAC_PRIMING)).is_none());
        let conv = audio_restoration::RestoredTrack { stream: 1, ..t };
        assert!(audio_restoration::restored_input_priming(&avi, Some(&conv), Some(&AAC_PRIMING)).is_some());
    }

    #[test]
    fn dropped_subtitle_streams_are_not_mapped() {
        let c: Vec<String> = ["subrip", "hdmv_pgs_subtitle", "ass"].iter().map(|s| s.to_string()).collect();
        let m = subtitle_mapping(SubtitleForm::Copy, Some(&c), 4, &[1]);
        assert!(m.own_input);
        assert_eq!(m.args.join(" "), "-map 4:s:0 -map 4:s:2 -c:s copy");
        assert_eq!(subtitle_mapping(SubtitleForm::Copy, Some(&c), 4, &[0, 1, 2]).args, Vec::<String>::new());
        let mov = subtitle_mapping(SubtitleForm::MovText, Some(&c), 3, &[0]);
        assert_eq!(mov.args.join(" "), "-map 3:s:2 -c:s mov_text");
        let failed = subtitle_mapping(SubtitleForm::Copy, None, 3, &[1]);
        assert!(!failed.own_input);
        assert_eq!(failed.args.join(" "), "-map 1:s? -map -1:s:1? -c:s copy");
        // Each kept stream's tags, by its output index, for an encode that
        // names an audio stream's (which turns ffmpeg's own copying off).
        assert_eq!(m.tags.join(" "), "-map_metadata:s:s:0 4:s:s:0 -map_metadata:s:s:1 4:s:s:2");
        assert_eq!(mov.tags.join(" "), "-map_metadata:s:s:0 3:s:s:2");
        assert!(failed.tags.is_empty());
        let named = ["-map_metadata:s:a:0".to_string(), "1:s:a:1".to_string()];
        assert_eq!(m.tags_for(&named), m.tags);
        assert!(m.tags_for(&["-map".to_string(), "1:a?".to_string()]).is_empty(),
            "a job that names no stream's tags keeps its arguments");
        let all = subtitle_mapping(SubtitleForm::Copy, Some(&c), 4, &[]);
        assert_eq!(all.tags.len(), 6);
    }

    /// The copy check in main.rs asks about copied streams only, and the
    /// Convert codec check only when some stream converts.
    #[test]
    fn container_checks_follow_each_streams_mode() {
        let mut job = tracks_job(ContainerFormat::Avi, AudioMode::Passthrough, &["aac", "opus"], 0);
        job.encoding_settings.audio_codec = AudioCodec::Opus;
        assert!(job.audio_container_problem().is_none(), "nothing converts");
        override_mode(&mut job, 1, AudioMode::Convert);
        job.apply_track_selection();
        assert!(job.audio_container_problem().is_some(), "Opus can't go into AVI");
    }

    fn convert_avi_job() -> VideoJob {
        let mut job = avi_trim_job(ContainerFormat::Avi);
        job.start_frame = None;
        job.end_frame = None;
        job.input_frame_rate = Some(25.0);
        job.encoding_settings.audio_mode = AudioMode::Convert;
        job.encoding_settings.audio_codec = AudioCodec::Aac;
        job
    }

    /// Task #160: a Convert's encode has exactly one `-af`, the gap fill,
    /// beside its codec (and beside an AVI's priming arguments); a
    /// Passthrough's has none.
    #[test]
    fn a_convert_encode_fills_gaps_and_a_copy_does_not() {
        let mut job = convert_avi_job();
        for p in [None, Some(AAC_PRIMING)] {
            let args = build_ffmpeg_args_with_priming(&job, p);
            assert_eq!(args.iter().filter(|a| *a == "-af").count(), 1, "{args:?}");
            let joined = args.join(" ");
            assert!(joined.contains(&format!("-c:a aac -b:a 192k -af {}", audio_restoration::ENCODE_GAP_FILL)), "{joined}");
        }
        job.encoding_settings.custom_ffmpeg_args = "-af volume=2".into();
        let joined = build_ffmpeg_args_with_priming(&job, Some(AAC_PRIMING)).join(" ");
        assert!(!joined.contains(audio_restoration::ENCODE_GAP_FILL), "{joined}");
        job.encoding_settings.custom_ffmpeg_args.clear();
        job.encoding_settings.audio_mode = AudioMode::Passthrough;
        assert!(!build_ffmpeg_args_with_priming(&job, None).iter().any(|a| a == "-af"));
    }

    /// `job` with a source whose one audio stream of `codec` starts `lead`
    /// seconds after its picture.
    fn with_late_sound(mut job: VideoJob, codec: &str, lead: f64) -> VideoJob {
        let mut m = crate::source_model::sample_model();
        m.audio_streams = vec![crate::source_model::AudioStreamFacts {
            index: 1,
            codec: Some(codec.into()),
            sample_rate: Some(48000),
            channels: Some(2),
            channel_layout: None,
            bit_rate: None,
            start_time: Some(lead),
            ..Default::default()
        }];
        job.source = Some(m);
        job
    }

    /// Task #162: a sound that starts after its picture, into AVI. Convert
    /// pads it in its one `-af` (with or without the priming), a PCM copy is
    /// re-written padded, a compressed copy keeps its arguments; MKV and an
    /// on-time sound are untouched.
    #[test]
    fn a_late_sound_into_avi_is_padded_where_it_can_be() {
        let late = with_late_sound(convert_avi_job(), "aac", 0.5);
        for p in [None, Some(AAC_PRIMING)] {
            let args = build_ffmpeg_args_with_priming(&late, p);
            assert_eq!(args.iter().filter(|a| *a == "-af").count(), 1, "{args:?}");
            assert!(args.join(" ").contains(&format!("-af {}", audio_restoration::ENCODE_GAP_FILL_PADDED)), "{args:?}");
        }
        let on_time = with_late_sound(convert_avi_job(), "aac", 0.0);
        assert_eq!(build_ffmpeg_args_with_priming(&on_time, None), build_ffmpeg_args_with_priming(&convert_avi_job(), None));
        let mut mkv = late.clone();
        mkv.encoding_settings.container = ContainerFormat::Mkv;
        mkv.output_path = "/tmp/out.mkv".into();
        assert!(build_ffmpeg_args_with_priming(&mkv, None).join(" ").contains(&format!("-af {}", audio_restoration::ENCODE_GAP_FILL)));
        assert!(!build_ffmpeg_args_with_priming(&mkv, None).join(" ").contains("first_pts"));

        let mut pcm = with_late_sound(convert_avi_job(), "pcm_s16le", 0.5);
        pcm.encoding_settings.audio_mode = AudioMode::Passthrough;
        let joined = build_ffmpeg_args_with_priming(&pcm, None).join(" ");
        assert!(
            joined.contains(&format!("-c:a copy -c:a:0 pcm_s16le -filter:a:0 {}", audio_restoration::LATE_PCM_PAD)),
            "{joined}"
        );
        let mut aac = with_late_sound(convert_avi_job(), "aac", 0.5);
        aac.encoding_settings.audio_mode = AudioMode::Passthrough;
        let mut plain = convert_avi_job();
        plain.encoding_settings.audio_mode = AudioMode::Passthrough;
        assert_eq!(build_ffmpeg_args_with_priming(&aac, None), build_ffmpeg_args_with_priming(&plain, None));
    }

    /// Task 38: Convert into AVI reads its sound later by the encoder's
    /// priming, untrimmed, behind a late video and trimmed, and keeps every
    /// stream's timestamps, so no null frame is written.
    #[test]
    fn convert_into_avi_reads_its_sound_late_by_the_priming() {
        let mut job = convert_avi_job();
        let joined = build_ffmpeg_args_with_priming(&job, Some(AAC_PRIMING)).join(" ");
        assert!(joined.contains("-ss 0.021334 -i input.mp4"), "{joined}");
        assert!(joined.contains("-avoid_negative_ts disabled -y /tmp/out.avi"), "{joined}");
        assert!(!build_ffmpeg_args_with_priming(&job, None).join(" ").contains("-avoid_negative_ts"));

        // A late video starts both with the picture in AVI.
        job.video_start_offset = Some(1.0);
        let joined = build_ffmpeg_args_with_priming(&job, Some(AAC_PRIMING)).join(" ");
        assert!(joined.contains("-ss 1.021334 -i input.mp4"), "{joined}");

        // Trimmed: the in-point plus the priming.
        job.start_frame = Some(30);
        job.end_frame = Some(89);
        let joined = build_ffmpeg_args_with_priming(&job, Some(AAC_PRIMING)).join(" ");
        assert!(joined.contains("-ss 2.221334 -i input.mp4"), "{joined}");
    }

    /// Task 58: a trimmed Convert into AVI stops at the window's length, not
    /// with the shortest stream: every sound input is read late by the
    /// priming, so a sound that ends with the window (the restored track) ends
    /// before the picture and `-shortest` dropped the last picture.
    #[test]
    fn a_primed_trim_stops_at_the_window_not_the_shortest_stream() {
        let mut job = convert_avi_job();
        job.total_frames = Some(50);
        assert!(encode_end_args(&job, Some(&AAC_PRIMING), false).is_empty(), "untrimmed: no end option");
        job.start_frame = Some(2);
        job.end_frame = Some(51);
        assert_eq!(encode_end_args(&job, Some(&AAC_PRIMING), false), vec!["-t", "2.000000"]);
        assert_eq!(encode_end_args(&job, None, false), vec!["-shortest"]);
        let joined = build_ffmpeg_args_with_priming(&job, Some(AAC_PRIMING)).join(" ");
        assert!(joined.contains("-avoid_negative_ts disabled -t 2.000000 -y /tmp/out.avi"), "{joined}");
        assert!(!joined.contains("-shortest"), "{joined}");
        let plain = build_ffmpeg_args_with_priming(&job, None).join(" ");
        assert!(plain.contains("-shortest -y /tmp/out.avi") && !plain.contains(" -t "), "{plain}");
        // Without a frame count the window is unknown: -shortest as before.
        job.total_frames = None;
        assert_eq!(encode_end_args(&job, Some(&AAC_PRIMING), false), vec!["-shortest"]);
    }

    /// Task #157: the source's subtitles from an input of their own end with
    /// their last cue, and `-shortest` ended a trimmed encode there. With that
    /// input a trim stops at the window's length; without it, as before.
    #[test]
    fn a_trim_with_its_own_subtitle_input_stops_at_the_window() {
        let mut job = avi_trim_job(ContainerFormat::Mkv);
        job.input_frame_rate = Some(25.0);
        job.start_frame = None;
        job.end_frame = None;
        job.total_frames = Some(1000);
        assert!(encode_end_args(&job, None, true).is_empty(), "untrimmed: no end option");
        job.start_frame = Some(125);
        job.end_frame = Some(999);
        job.total_frames = Some(875);
        assert_eq!(encode_end_args(&job, None, true), vec!["-t", "35.000000"]);
        assert_eq!(encode_end_args(&job, None, false), vec!["-shortest"], "no subtitle input: unchanged");
        // Without a frame count the window is unknown: -shortest as before.
        job.total_frames = None;
        assert_eq!(encode_end_args(&job, None, true), vec!["-shortest"]);
    }

    /// Task #180: a timed preview stops at its window's length, never with
    /// `-shortest`, whose sync queue stalled the clip part-way on a network
    /// AVI; a trim that is not a preview keeps `-shortest`.
    #[test]
    fn a_preview_clip_stops_at_the_window_not_the_shortest_stream() {
        let mut job = preview_clip_job();
        job.input_frame_rate = Some(25.0);
        job.total_frames = Some(125);
        assert!(encode_end_args(&job, None, false).is_empty(), "untrimmed: no end option");
        job.start_frame = Some(12000);
        job.end_frame = Some(12124);
        assert_eq!(encode_end_args(&job, None, false), vec!["-t", "5.000000"]);
        let args = build_ffmpeg_args_for_test(&job);
        assert!(has_arg_pair(&args, "-t", "5.000000"), "{args:?}");
        assert!(!args.iter().any(|a| a == "-shortest"), "{args:?}");
        job.preview_clip = false;
        assert_eq!(encode_end_args(&job, None, false), vec!["-shortest"], "not a preview: unchanged");
        // Without a frame count the window is unknown: -shortest as before.
        job.preview_clip = true;
        job.total_frames = None;
        assert_eq!(encode_end_args(&job, None, false), vec!["-shortest"]);
    }

    /// Task #157: the encoder's `Command` holds the `Stdio` it was given, here
    /// vspipe's stdout. Kept alive through the job, an encoder that exits
    /// before vspipe has finished (its own error, `-shortest`, IVTC's early
    /// end) leaves vspipe blocked writing to a pipe nobody reads, and the job
    /// hangs. It must be dropped straight after the spawn.
    #[test]
    fn the_encoder_command_is_dropped_after_its_spawn() {
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let spawn = src.find("let mut ffmpeg = ffmpeg_command\n            .spawn()").expect("encoder spawn");
        let drop_at = src.find("drop(ffmpeg_command);").expect("the encoder command is dropped");
        let stderr = src.find("let ffmpeg_stderr = ffmpeg.stderr.take()").expect("stderr");
        assert!(spawn < drop_at && drop_at < stderr, "dropped right after the spawn");
        // No other named Command is handed vspipe's stdout.
        let needle = format!(".stdin({})", "vspipe_stdout");
        assert_eq!(src.matches(needle.as_str()).count(), 2, "encode and preview");
        let preview = src.find("let mut ffmpeg_enc = Command::new(&ffmpeg_path)").expect("preview encoder");
        assert!(src[preview..preview + 600].contains(".spawn()"), "the preview's Command is a temporary");
    }

    /// The real builder ends the encode through `encode_end_args`.
    #[test]
    fn test_real_ffmpeg_builder_ends_through_encode_end_args() {
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let body = &src[start..];
        let body = &body[..body.find("\n    }\n").expect("end of builder")];
        assert!(body.contains("args.extend(encode_end_args(job, self.encoder_priming.as_ref(), subtitles.own_input));"));
        assert!(!body.contains("\"-shortest\""), "-shortest only through encode_end_args");
    }

    /// The NUT copy is read late by the priming too, and an untrimmed delayed
    /// AVI needs it once the priming moves its seek off 0 (rule 9).
    #[test]
    fn the_sound_copy_is_read_late_by_the_priming() {
        let mut job = convert_avi_job();
        job.input_path = "input.avi".to_string();
        job.input_frame_rate = Some(30000.0 / 1001.0);
        job.decoder_delay_frames = Some(2);
        assert!(!build_ffmpeg_args_with_priming(&job, None).join(" ").contains("sound.nut"));
        let joined = build_ffmpeg_args_with_priming(&job, Some(AAC_PRIMING)).join(" ");
        assert!(joined.contains("-ss 0.021334 -i input.avi -ss 0.021334 -i /tmp/sound.nut"), "{joined}");
        assert!(joined.contains("-map 2:a?"), "{joined}");
    }

    /// Every job the priming does not apply to keeps its arguments byte for
    /// byte: MKV/MP4/MOV, Passthrough, None, any codec, trimmed or not.
    #[test]
    fn a_priming_shift_changes_nothing_outside_convert_into_avi() {
        for container in [ContainerFormat::Mp4, ContainerFormat::Mov, ContainerFormat::Mkv, ContainerFormat::Avi] {
            for mode in [AudioMode::Passthrough, AudioMode::Convert, AudioMode::None] {
                for codec in [AudioCodec::Aac, AudioCodec::Mp3, AudioCodec::Ac3, AudioCodec::Flac, AudioCodec::Pcm] {
                    for start in [None, Some(20)] {
                        let mut job = convert_avi_job();
                        job.output_path = format!("/tmp/out.{}", container.extension());
                        job.encoding_settings.container = container;
                        job.encoding_settings.audio_mode = mode;
                        job.encoding_settings.audio_codec = codec;
                        job.start_frame = start;
                        job.end_frame = start.map(|_| 61);
                        let applies = container == ContainerFormat::Avi && mode == AudioMode::Convert;
                        assert_eq!(audio_restoration::needs_priming_shift(&job), applies);
                        let plain = build_ffmpeg_args_with_sound_copy(&job);
                        assert_eq!(build_ffmpeg_args_with_priming(&job, None), plain);
                        if !applies {
                            assert_eq!(
                                build_ffmpeg_args_with_priming(&job, Some(AAC_PRIMING)),
                                plain,
                                "{container:?} {mode:?} {codec:?} {start:?}"
                            );
                        }
                    }
                }
            }
        }
    }

    /// The real builder takes the priming's seeks and output option from the
    /// helpers, and an IVTC job's `make_zero` gives way to it.
    #[test]
    fn test_real_ffmpeg_builder_applies_the_encoder_priming() {
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let body = &src[start..];
        let body = &body[..body.find("\n    }\n").expect("end of builder")];
        assert!(body.contains("let priming = encoder_priming_output_args(self.encoder_priming.as_ref());"));
        assert!(body.contains("if priming.is_empty() {\n                args.extend([\"-avoid_negative_ts\".to_string(), \"make_zero\".to_string()]);"));
        assert!(body.contains("args.extend(priming);"));
        assert_eq!(body.matches("\"-avoid_negative_ts\"").count(), 1, "one place per option");
    }

    #[test]
    fn the_packet_input_follows_the_sound_copy() {
        let c = SoundCopy { path: "/tmp/s.nut".into(), streams: 1 };
        let cut = SoundCut { streams: vec![audio_restoration::CutStream::Packet], half_packet: 0.01, half_any_packet: 0.01, head_before_start: vec![] };
        assert_eq!(sound_cut_input(Some(&cut), None, false).map(|x| x.1), Some(3));
        assert_eq!(sound_cut_input(Some(&cut), Some(&c), false).map(|x| x.1), Some(4));
        assert_eq!(sound_cut_input(Some(&cut), Some(&c), true).map(|x| x.1), Some(5));
        assert!(sound_cut_input(None, Some(&c), true).is_none());
        let job = avi_trim_job(ContainerFormat::Avi);
        let pcm = SoundCut { streams: vec![audio_restoration::CutStream::Exact("pcm_s16le")], half_packet: 0.0, half_any_packet: 0.0, head_before_start: vec![] };
        assert!(sound_cut_input_args(&job, None, Some(&pcm)).is_empty(), "PCM needs no packet input");
        assert!(sound_cut_input_args(&job, None, None).is_empty());
    }

    /// An HDR10 source encoded with x265 keeps its mastering display and light
    /// levels; the same source to any other encoder, or an SDR one, gets none.
    #[test]
    fn test_hdr10_metadata_reaches_x265_only() {
        use crate::hdr_metadata::{ContentLight, MasteringDisplay};
        let hdr = HdrMetadata {
            mastering_display: Some(MasteringDisplay {
                red: (34000, 16000),
                green: (13250, 34500),
                blue: (7500, 3000),
                white_point: (15635, 16450),
                max_luminance: 10_000_000,
                min_luminance: 1,
            }),
            content_light: Some(ContentLight { max_cll: 1000, max_fall: 400 }),
            dolby_vision: None,
        };
        let mut job = create_test_job("out.mkv");
        job.input_color_matrix = Some("bt2020nc".to_string());
        job.input_color_primaries = Some("bt2020".to_string());
        job.input_color_transfer = Some("smpte2084".to_string());
        job.encoding_settings.codec = VideoCodec::H265;

        let args = build_ffmpeg_args_with_hdr(&job, hdr.clone());
        let i = args.iter().position(|a| a == "-x265-params").expect("-x265-params");
        assert_eq!(
            args[i + 1],
            "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400"
        );
        // Before the output path and any custom arguments, so those still win.
        assert!(i < args.iter().position(|a| a == "-y").unwrap());

        job.encoding_settings.codec = VideoCodec::H264;
        assert!(!build_ffmpeg_args_with_hdr(&job, hdr.clone()).iter().any(|a| a == "-x265-params"));

        job.encoding_settings.codec = VideoCodec::H265;
        job.input_color_transfer = Some("bt709".to_string());
        assert!(!build_ffmpeg_args_with_hdr(&job, hdr).iter().any(|a| a == "-x265-params"));
    }

    /// Task #40: AV1 gets SVT-AV1's CRF (clamped to 0-63) and a numeric preset,
    /// `+faststart` in MP4, no `-tag:v`, and `yuv420p`/`yuv420p10le` pinned to
    /// what the script delivers.
    #[test]
    fn test_av1_encoder_args() {
        let mut job = create_test_job("out.mp4");
        job.encoding_settings.codec = VideoCodec::Av1;
        job.encoding_settings.container = ContainerFormat::Mp4;
        job.encoding_settings.quality = 28;
        job.encoding_settings.encoder_preset = "medium".to_string();
        job.input_pixel_format = Some("yuv422p10le".to_string());
        let args = build_ffmpeg_args_for_test(&job);
        let after = |flag: &str| {
            args.iter().position(|a| a == flag).map(|i| args[i + 1].clone())
        };
        assert_eq!(after("-c:v").as_deref(), Some("libsvtav1"));
        assert_eq!(after("-crf").as_deref(), Some("28"));
        assert_eq!(after("-preset").as_deref(), Some("6"), "x264's preset normalised");
        assert_eq!(after("-pix_fmt").as_deref(), Some("yuv420p10le"));
        assert_eq!(after("-movflags").as_deref(), Some("+faststart"));
        assert_eq!(after("-tag:v"), None);
        assert_eq!(after("-svtav1-params"), None, "SDR: no HDR parameters");

        job.encoding_settings.quality = 99;
        job.encoding_settings.encoder_preset = "4".to_string();
        job.input_pixel_format = Some("yuv420p".to_string());
        let args = build_ffmpeg_args_for_test(&job);
        let after = |flag: &str| {
            args.iter().position(|a| a == flag).map(|i| args[i + 1].clone())
        };
        assert_eq!(after("-crf").as_deref(), Some("63"));
        assert_eq!(after("-preset").as_deref(), Some("4"));
        assert_eq!(after("-pix_fmt").as_deref(), Some("yuv420p"));

        // MKV: no MP4 fixups.
        job.encoding_settings.container = ContainerFormat::Mkv;
        assert!(!build_ffmpeg_args_for_test(&job).iter().any(|a| a == "-movflags"));
    }

    /// An HDR10 source to AV1 carries its metadata in `-svtav1-params`, never
    /// in x265's option.
    #[test]
    fn test_hdr10_metadata_reaches_svtav1() {
        use crate::hdr_metadata::{ContentLight, MasteringDisplay};
        let hdr = HdrMetadata {
            mastering_display: Some(MasteringDisplay {
                red: (34000, 16000),
                green: (13250, 34500),
                blue: (7500, 3000),
                white_point: (15635, 16450),
                max_luminance: 10_000_000,
                min_luminance: 1,
            }),
            content_light: Some(ContentLight { max_cll: 1000, max_fall: 400 }),
            dolby_vision: None,
        };
        let mut job = create_test_job("out.mkv");
        job.input_color_matrix = Some("bt2020nc".to_string());
        job.input_color_primaries = Some("bt2020".to_string());
        job.input_color_transfer = Some("smpte2084".to_string());
        job.encoding_settings.codec = VideoCodec::Av1;
        job.encoding_settings.container = ContainerFormat::Mkv;
        let args = build_ffmpeg_args_with_hdr(&job, hdr.clone());
        let i = args.iter().position(|a| a == "-svtav1-params").expect("-svtav1-params");
        assert!(args[i + 1].starts_with("mastering-display=G(0.265,0.69)"));
        assert!(args[i + 1].ends_with(":content-light=1000,400"));
        assert!(i < args.iter().position(|a| a == "-y").unwrap());
        assert!(!args.iter().any(|a| a == "-x265-params"));

        job.input_color_transfer = Some("bt709".to_string());
        assert!(!build_ffmpeg_args_with_hdr(&job, hdr).iter().any(|a| a == "-svtav1-params"));
    }

    #[test]
    fn test_av1_container_and_encoder_checks() {
        let mut job = create_test_job("out.mov");
        job.encoding_settings.codec = VideoCodec::Av1;
        for (container, ok) in [
            (ContainerFormat::Mp4, true),
            (ContainerFormat::Mkv, true),
            (ContainerFormat::Mov, false),
            (ContainerFormat::Avi, false),
        ] {
            job.encoding_settings.container = container;
            assert_eq!(container_problem(&job).is_none(), ok, "{container:?}");
        }
        job.encoding_settings.codec = VideoCodec::ProResHQ;
        job.encoding_settings.container = ContainerFormat::Mov;
        assert_eq!(container_problem(&job), None);

        let listing = " V....D libaom-av1           libaom AV1 (codec av1)\n \
                       V....D libx265              libx265 H.265 / HEVC (codec hevc)\n";
        assert!(!encoder_listed(listing, "libsvtav1"));
        assert!(encoder_listed(listing, "libx265"));
        assert!(encoder_listed(
            " V..... libsvtav1            SVT-AV1(Scalable Video Technology for AV1) encoder (codec av1)",
            "libsvtav1"
        ));
        assert!(missing_encoder_message(VideoCodec::Av1).contains("libsvtav1"));

        assert_eq!(encoder_env(VideoCodec::Av1), vec![("SVT_LOG", "2")]);
        assert!(encoder_env(VideoCodec::H265).is_empty());
    }

    /// Issue #138: the source's comment is unbounded, so the real builder
    /// must hand it to ffmpeg as the metadata file (input 2, after the source)
    /// and never put it on the command line, where a long one overflowed
    /// Windows' 32,767-character limit and ffmpeg could not start.
    #[test]
    fn test_real_ffmpeg_builder_takes_the_comment_from_a_file() {
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let body = &src[start..];
        let body = &body[..body.find("\n    }\n").expect("end of builder")];
        assert!(!body.contains("\"-metadata\""), "no -metadata on the command line");
        let source = body
            .find(r#"args.extend(["-i".to_string(), job.input_path.clone()]);"#)
            .expect("source input");
        let file = body.find("comment_file.input_args()").expect("metadata file input");
        assert!(source < file, "the metadata file must be input 2, after the source");
        assert!(body.contains("CommentFile::map_args(2)"));
    }

    /// The real builder must carry the same call as the copy above.
    #[test]
    fn test_real_ffmpeg_builder_passes_hdr_metadata() {
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let body = &src[start..];
        let body = &body[..body.find("\n    }\n").expect("end of builder")];
        assert!(
            body.contains("hdr.encoder_args(settings.codec, job.color_metadata().is_hdr())"),
            "build_ffmpeg_args must pass the HDR10 metadata to the encoder"
        );
    }

    /// The real builder takes every audio decision from audio_restoration,
    /// with the restored track as input 3 (after the source and the metadata
    /// file); the copy below cannot show that, having neither.
    #[test]
    fn test_real_ffmpeg_builder_delegates_audio_to_audio_restoration() {
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let body = &src[start..];
        let body = &body[..body.find("\n    }\n").expect("end of builder")];
        let file = body.find("comment_file.input_args()").expect("metadata file input");
        let track = body
            .find("audio_restoration::encode_input_args(self.restored_audio.as_ref(), restored_priming)")
            .expect("restored track input");
        assert!(file < track, "the restored track must be input 3, after the metadata file");
        assert!(body.contains("audio_restoration::encode_map_args(job, self.restored_audio.as_ref(), 3, sound, cut, convert_input)"));
        let copy = body
            .find("args.extend(sound_copy_input_args(job, self.sound_copy.as_ref(), audio_restoration::copy_input_priming(job, self.encoder_priming.as_ref())));")
            .expect("sound copy input");
        assert!(track < copy, "the sound copy comes after the restored track");
        assert!(body.contains("sound_copy_input(self.sound_copy.as_ref(), self.restored_audio.is_some())"));
        assert!(body.contains("audio_restoration::encode_codec_args(job, self.restored_audio.as_ref(), self.sound_cut.as_ref())"));
        let cut = body
            .find("args.extend(sound_cut_input_args(job, self.sound_copy.as_ref(), self.sound_cut.as_ref()));")
            .expect("sound cut input");
        assert!(copy < cut, "the packet input comes after the sound copy");
        assert!(body.contains("sound_cut_input(self.sound_cut.as_ref(), self.sound_copy.as_ref(), self.restored_audio.is_some())"));
        assert!(!body.contains("\"1:a?\""), "audio mapping belongs to audio_restoration");
        assert!(
            body.contains("audio_restoration::encode_audio_filter(job, self.restored_audio.as_ref())"),
            "the encode's only audio filter is audio_restoration's gap fill"
        );
        assert_eq!(body.matches("\"-af\"").count(), 0, "the encode's only audio filter is audio_restoration's gap fill");
        assert!(
            body.contains("audio_restoration::late_pcm_pad_args(job, self.restored_audio.as_ref(), self.sound_cut.as_ref())"),
            "a late PCM copy into AVI is padded by audio_restoration"
        );
    }

    /// A source whose video starts after its sound keeps that layout: the
    /// encoder delays the picture by the gap in a fine time base and copies
    /// the sound from the container's start. Trimmed, both start at the
    /// in-point and the sound's seek carries the gap. No gap, no change.
    #[test]
    fn a_late_video_is_delayed_in_the_encoder_not_cut_from_the_sound() {
        let mut job = create_test_job("/tmp/out.mkv");
        job.input_frame_rate = Some(25.0);
        assert!(video_delay_filters(&job).is_empty());
        assert!(video_delay_encoder_args(&job).is_empty());
        assert!(source_audio_input_seek(&job, None).is_empty());

        job.video_start_offset = Some(1.010022);
        assert_eq!(video_delay_filters(&job), ["settb=1/120000", "setpts=PTS+121203"]);
        assert_eq!(video_delay_encoder_args(&job), ["-enc_time_base:v", "1/120000"]);
        assert!(source_audio_input_seek(&job, None).is_empty(), "the sound is copied from the start");

        job.start_frame = Some(30);
        assert!(video_delay_filters(&job).is_empty());
        assert_eq!(source_audio_input_seek(&job, None), ["-ss", "2.210022"]);

        // Every broadcast rate's frame is a whole number of ticks.
        for (num, den) in [(25u64, 1u64), (50, 1), (24, 1), (30, 1), (60, 1), (24000, 1001), (30000, 1001), (60000, 1001)] {
            assert_eq!((VIDEO_DELAY_TIMESCALE * den) % num, 0, "{num}/{den}");
        }
    }

    /// The real builder takes the delay and the sound's seek from the helpers
    /// above, the delay first in the one -vf (so burn-in draws at output time).
    #[test]
    fn test_real_ffmpeg_builder_uses_the_video_start_helpers() {
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let body = &src[start..];
        let body = &body[..body.find("\n    }\n").expect("end of builder")];
        let seek = body
            .find("let source_seek = source_audio_input_seek(job, audio_restoration::copy_input_priming(job, self.encoder_priming.as_ref()));\n        args.extend(source_seek.iter().cloned());")
            .expect("audio seek");
        let input = body.find(r#"args.extend(["-i".to_string(), job.input_path.clone()]);"#).unwrap();
        assert!(seek < input, "the sound's seek is an input option of the source");
        let delay = body.find("vf.extend(video_delay_filters(job));").expect("delay filters");
        let aspect = body.find("pipeline.output_aspect(input_sar)").unwrap();
        let burn = body.find("subtitles={}").unwrap();
        assert!(delay < aspect && delay < burn, "the delay comes first in the chain");
        assert!(body.contains("args.extend(video_delay_encoder_args(job));"));
        assert!(!body.contains("start as f64 / fps"), "no second derivation of the sound's start");
    }

    /// Helper to build FFmpeg args without requiring a full PipelineExecutor.
    /// This mirrors the logic in PipelineExecutor::build_ffmpeg_args for testing.
    fn build_ffmpeg_args_for_test(job: &VideoJob) -> Vec<String> {
        let mut args = Vec::new();
        let settings = &job.encoding_settings;

        // Input 0: Processed video from vspipe (Y4M pipe), with the source's
        // colour tags declared on it (mirrors build_ffmpeg_args).
        args.extend(["-f".to_string(), "yuv4mpegpipe".to_string()]);
        args.extend(job.output_color_metadata().to_ffmpeg_input_args());
        let field_order = field_order_args(job);
        args.extend(field_order.input.iter().cloned());
        args.extend(["-i".to_string(), "-".to_string()]);

        // Input 1: Original file for audio stream, seeked as build_ffmpeg_args
        // does, later by the encoder's priming when one applies (tests set it
        // through `TEST_PRIMING`).
        let priming = TEST_PRIMING.with(|p| *p.borrow());
        let copy_priming = audio_restoration::copy_input_priming(job, priming.as_ref());
        args.extend(source_audio_input_seek(job, copy_priming));
        args.extend(["-i".to_string(), job.input_path.clone()]);

        // Input 2: the sound copy, when the job needs one (mirrors
        // build_ffmpeg_args; tests set it through `TEST_SOUND_COPY`).
        let copy = TEST_SOUND_COPY.with(|c| c.borrow().clone());
        args.extend(sound_copy_input_args(job, copy.as_ref(), copy_priming));

        // Next: the sound cut's packet input (mirrors build_ffmpeg_args; tests
        // set the cut through `TEST_SOUND_CUT`). Index 2 + the copy here.
        let sound_cut = TEST_SOUND_CUT.with(|c| c.borrow().clone());
        args.extend(sound_cut_input_args(job, copy.as_ref(), sound_cut.as_ref()));

        // Next: the converted streams' own input in a job mixing Copy and
        // Convert into AVI (mirrors build_ffmpeg_args, task #185).
        let convert = convert_input_args(job, copy.as_ref(), None, priming.as_ref());
        let convert_input = (!convert.is_empty()).then(|| input_count(&args));
        args.extend(convert);

        // Progress output to temp file
        args.extend(["-progress".to_string(), "/tmp/test_progress.txt".to_string()]);

        // The grid crop, a late video's delay and the matrix bridge (mirrors
        // build_ffmpeg_args; the rest of its -vf chain is not mirrored here).
        let mut delay: Vec<String> = grid_crop_filter(job).into_iter().collect();
        delay.extend(video_delay_filters(job));
        delay.extend(job.output_color_metadata().encoder_matrix_bridge());
        if !delay.is_empty() {
            args.extend(["-vf".to_string(), delay.join(",")]);
        }
        args.extend(video_delay_encoder_args(job));

        // Map streams: video from input 0 (processed), audio from input 1
        // (original) if not disabled, or from the sound copy (rule 9;
        // mirrors build_ffmpeg_args, at index 2 since this has no metadata file).
        args.extend(["-map".to_string(), "0:v".to_string()]);
        let sound = TEST_SOUND_COPY.with(|c| c.borrow().clone());
        let cut = sound_cut.as_ref().map(|c| (c, 2 + usize::from(copy.is_some())));
        args.extend(audio_restoration::encode_map_args(job, None, 2, sound.as_ref().map(|c| (2, c.streams)), cut, convert_input));

        // Video codec
        args.extend(["-c:v".to_string(), settings.codec.ffmpeg_codec().to_string()]);

        // Encoder-family-specific quality and preset args
        PipelineExecutor::build_encoder_quality_args(&mut args, job);
        args.extend(field_order.encoder.iter().cloned());

        // HDR10 static metadata (mirrors build_ffmpeg_args); the probe needs a
        // real file, so tests set `TEST_HDR` through `with_hdr` instead.
        args.extend(TEST_HDR.with(|h| {
            h.borrow().encoder_args(settings.codec, job.color_metadata().is_hdr())
        }));

        // Force a compatible output pixel format (e.g. HuffYUV requires yuv422p,
        // NVENC/QSV cannot encode 4:2:2 on most hardware)
        if let Some(pix_fmt) = settings.codec.forced_pix_fmt(&job.encoder_input_pix_fmt()) {
            args.extend(["-pix_fmt".to_string(), pix_fmt.to_string()]);
        }

        // MP4/MOV container fixups (mirrors build_ffmpeg_args): hvc1 tag for HEVC
        // so Apple players accept it, plus +faststart (not for intermediates).
        if settings.container.is_iso_media() {
            if settings.codec.is_h265() {
                args.extend(["-tag:v".to_string(), "hvc1".to_string()]);
            }
            if uses_faststart(settings.codec) {
                args.extend(["-movflags".to_string(), "+faststart".to_string()]);
            }
        }
        args.extend(preview_clip_encoder_args(job));
        args.extend(preview_clip_muxer_args(job));

        // Colour tags. This helper duplicates build_ffmpeg_args rather than
        // calling it, so anything added there has to be added here too — the
        // SAR block was missed that way and is still absent below.
        args.extend(job.output_color_metadata().to_ffmpeg_output_args());

        // Audio handling (mirrors build_ffmpeg_args; no restored track here).
        args.extend(audio_restoration::encode_codec_args(job, None, sound_cut.as_ref()));
        args.extend(audio_restoration::late_pcm_pad_args(job, None, sound_cut.as_ref()));
        args.extend(audio_restoration::encode_audio_filter(job, None).0);

        // The encoder's priming keeps every stream's timestamps (mirrors
        // build_ffmpeg_args; its IVTC `make_zero` is not mirrored here).
        args.extend(encoder_priming_output_args(priming.as_ref()));
        // No subtitle input is mirrored here, so `false` (the subtitle case is
        // tested on `encode_end_args` itself).
        args.extend(encode_end_args(job, priming.as_ref(), false));

        // Custom arguments
        if !settings.custom_ffmpeg_args.is_empty() {
            args.extend(settings.custom_ffmpeg_args.split_whitespace().map(String::from));
        }

        // Output file (force overwrite)
        args.push("-y".to_string());
        args.push(job.output_path.clone());

        args
    }

    fn preview_out() -> crate::models::PreviewOutput {
        crate::models::PreviewOutput {
            local_index: 3,
            rate_pad: 0,
            sub_frame: 0,
            sub_frames: 2,
            generated: false,
            encode_index: 6,
            unblend_pad: 0,
            unblend_origin: 0,
            decimate: None,
        }
    }

    /// Where a preview's decimation ends its clip (task #46): the out-point
    /// the app sends, else the source's length.
    #[test]
    fn a_preview_ends_where_the_encode_ends() {
        let mut job = create_test_job("/tmp/out.mkv");
        job.total_frames = Some(90);
        job.end_frame = None;
        assert_eq!(preview_encode_end(&job), Some(90));
        job.end_frame = Some(70);
        assert_eq!(preview_encode_end(&job), Some(71), "the out-point is the last frame kept");
        job.total_frames = None;
        job.end_frame = None;
        assert_eq!(preview_encode_end(&job), None);
    }

    /// Every output frame number resolves to the source frame and sub-frame
    /// whose preview is that output, each exactly once (task #146).
    #[test]
    fn every_output_frame_resolves_to_its_preview() {
        use crate::models::{FrameRateMethod, FrameRateParameters, FrameRateTarget, OutputTimeline, QTGMCParameters};
        let retimed = |target: f64, src: u32, method, deinterlace: bool| ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: deinterlace, ..Default::default() },
            frame_rate: FrameRateParameters {
                enabled: true,
                target: FrameRateTarget::Custom,
                custom_fps: target,
                method,
                source_fps_num: Some(src),
                source_fps_den: Some(1),
                ..Default::default()
            },
            ..Default::default()
        };
        let progressive = ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            ..Default::default()
        };
        let cases = [
            progressive,
            ProcessingPipeline::default(),
            retimed(60.0, 24, FrameRateMethod::Rife, false),
            retimed(25.0, 50, FrameRateMethod::Duplicate, false),
            retimed(24.0, 25, FrameRateMethod::FlowFps, false),
            retimed(60.0, 25, FrameRateMethod::Rife, true),
        ];
        const SRC: u64 = 40;
        for p in &cases {
            let radius = p.total_radius() as i32;
            for origin in [0u64, 3, 7] {
                let tl = OutputTimeline::new(p, origin, SRC);
                let mut seen = vec![];
                for n in 0..=tl.last_output {
                    let (t, k) = resolve_output_frame(p, &tl, n, radius, Some(SRC));
                    let (first, _, num_frames) = preview_window(t, radius);
                    let out = p.preview_output_in(origin, first as u64, t as u64, k as u64, Some((num_frames as u64, SRC)));
                    assert_eq!(
                        tl.output_number(out.encode_index), n as i64,
                        "{:?} origin {origin}: output {n} resolved to {t}/{k}", p.rate_ratio()
                    );
                    assert_eq!(tl.source_frame(n), t as u64, "{:?} origin {origin} output {n}", p.rate_ratio());
                    seen.push((t, k));
                }
                let mut unique = seen.clone();
                unique.dedup();
                assert_eq!(unique.len(), seen.len(), "{:?}: an output resolved twice", p.rate_ratio());
            }
        }
    }

    /// The preview reports the aspect the encode will declare, so the app can
    /// draw the processed frame at its own shape (issue #149).
    #[test]
    fn preview_info_reports_the_output_aspect() {
        let mut job = create_test_job("/tmp/out.mkv");
        job.input_sar = Some("16:15".to_string());
        assert_eq!(
            preview_info_line(&job, 7, &preview_out(), None),
            "PREVIEW_INFO:frame=7 sub_frame=0 sub_frames=2 generated=0 sar=16/15"
        );
        assert_eq!(
            preview_info_line(&job, 7, &preview_out(), Some(14)),
            "PREVIEW_INFO:frame=7 sub_frame=0 sub_frames=2 generated=0 output=14 sar=16/15"
        );

        // Squaring the pixels resamples the grid: nothing to declare.
        let mut pipeline = job.effective_pipeline();
        pipeline.crop_resize.enabled = true;
        pipeline.crop_resize.pixel_aspect = crate::models::PixelAspectMode::Square;
        job.processing_pipeline = Some(pipeline.clone());
        assert_eq!(
            preview_info_line(&job, 7, &preview_out(), None),
            "PREVIEW_INFO:frame=7 sub_frame=0 sub_frames=2 generated=0"
        );

        // A forced display aspect is reported as a DAR.
        pipeline.crop_resize.pixel_aspect = crate::models::PixelAspectMode::Preserve;
        pipeline.crop_resize.display_aspect = Some("16:9".to_string());
        job.processing_pipeline = Some(pipeline);
        assert!(preview_info_line(&job, 7, &preview_out(), None).ends_with(" dar=16/9"));

        // Square-pixel source, nothing changed: the line is what it always was.
        let job = create_test_job("/tmp/out.mkv");
        assert_eq!(
            preview_info_line(&job, 7, &preview_out(), None),
            "PREVIEW_INFO:frame=7 sub_frame=0 sub_frames=2 generated=0"
        );
    }

    fn create_test_job(output_path: &str) -> VideoJob {
        VideoJob {
            id: Uuid::new_v4(),
            input_path: "input.mp4".to_string(),
            output_path: output_path.to_string(),
            qtgmc_parameters: QTGMCParameters::default(),
            processing_pipeline: None,
            encoding_settings: EncodingSettings::default(),
            detected_field_order: None,
            total_frames: None,
            input_frame_rate: None,
            start_frame: None,
            end_frame: None,
            subtitle_settings: None,
            subtitle_only: false,
            input_sar: None,
            input_width: None,
            input_height: None,
            input_pixel_format: None,
            input_color_matrix: None,
            input_color_primaries: None,
            input_color_transfer: None,
            input_color_range: None,
            burn_in_subtitle_path: None,
            pitch_factors_path: None,
            stall_timeout_secs: None,
            video_start_offset: None,
            seek_plan: None,
            decoder_delay_frames: None,
            source_grid: None,
            continuity_checked: false,
            source_has_audio: None,
            source: None,
            preview_clip: false,
            preview_delivered_codec: None,
            dropped_audio_streams: vec![],
            dropped_subtitle_streams: vec![],
            audio_stream_modes: vec![],
            burn_in_track: None,
            drop_generated_subtitles: false,
            subtitle_plan: Default::default(),
        }
    }

    /// Task #97: the repeated column / row that put the picture on a chroma
    /// grid comes off first in the encoder's one `-vf`, and only when the
    /// encoder can store the picture's size; every other job has no crop.
    #[test]
    fn the_grid_crop_leads_the_encoders_filter_chain() {
        let job_at = |w: i32, h: i32, fmt: &str, codec: VideoCodec| {
            let mut job = create_test_job("out.mkv");
            job.input_width = Some(w);
            job.input_height = Some(h);
            job.input_pixel_format = Some(fmt.to_string());
            job.encoding_settings.codec = codec;
            job.encoding_settings.container = ContainerFormat::Mkv;
            job.detected_field_order = None;
            job
        };
        let vf = |job: &VideoJob| {
            let args = build_ffmpeg_args_for_test(job);
            args.iter().position(|a| a == "-vf").map(|i| args[i + 1].clone())
        };
        let job = job_at(1279, 719, "yuv420p", VideoCodec::FFV1);
        assert_eq!(grid_crop_filter(&job).as_deref(), Some("crop=1279:719:0:0:exact=1"));
        assert!(vf(&job).unwrap().starts_with("crop=1279:719:0:0:exact=1"), "{:?}", vf(&job));
        // H.264 can't store it: the padded size goes through, no crop.
        assert_eq!(grid_crop_filter(&job_at(1279, 719, "yuv420p", VideoCodec::H264)), None);
        // On the grid: nothing.
        for (w, h, fmt) in [(1280, 720, "yuv420p"), (720, 486, "yuv420p"), (63, 33, "yuv444p")] {
            let job = job_at(w, h, fmt, VideoCodec::FFV1);
            assert_eq!(grid_crop_filter(&job), None, "{w}x{h} {fmt}");
            assert!(!build_ffmpeg_args_for_test(&job).iter().any(|a| a.contains("crop=")), "{w}x{h} {fmt}");
        }
        // The real builder puts it first too (the test twin mirrors it).
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let body = &src[start..];
        let crop = body.find("vf.extend(grid_crop.clone());").expect("the grid crop");
        let delay = body.find("vf.extend(video_delay_filters(job));").expect("the delay");
        assert!(crop < delay, "the grid crop must lead the -vf");
    }

    /// Colour tags survive the pipe and reach the encoder.
    ///
    /// The Y4M pipe from vspipe strips colour metadata exactly as it strips
    /// SAR, so an output that is not explicitly re-tagged is read as BT.601
    /// limited by every player. Every file this app wrote was untagged until
    /// this landed, which silently shifted the colours of any BT.709 or
    /// full-range source.
    #[test]
    fn test_color_tags_are_declared_on_the_output() {
        let mut job = create_test_job("out.mkv");
        job.input_color_matrix = Some("bt709".to_string());
        job.input_color_primaries = Some("bt709".to_string());
        job.input_color_transfer = Some("bt709".to_string());
        job.input_color_range = Some("tv".to_string());

        let args = build_ffmpeg_args_for_test(&job);
        let pair = |flag: &str| {
            args.iter().position(|a| a == flag).map(|i| args[i + 1].clone())
        };
        assert_eq!(pair("-colorspace").as_deref(), Some("bt709"));
        assert_eq!(pair("-color_primaries").as_deref(), Some("bt709"));
        assert_eq!(pair("-color_trc").as_deref(), Some("bt709"));
        assert_eq!(pair("-color_range").as_deref(), Some("tv"));
    }

    /// The tags must also be declared on the Y4M *input*, identically.
    ///
    /// Output-only tags are not a relabelling: ffmpeg sees an untagged input,
    /// auto-inserts a scaler, reads "unknown" as BT.601 and re-matrixes every
    /// pixel to the output's tag. Measured on FFmpeg 9.0.1 (2026-09-26), a flat
    /// 10-bit frame at Y/U/V 565/236/756 came back 546/259/741 from a bt709
    /// source. Declaring the input as the same thing leaves nothing to convert.
    #[test]
    fn test_color_tags_are_declared_on_the_y4m_input_too() {
        let mut job = create_test_job("out.mkv");
        job.input_color_matrix = Some("bt709".to_string());
        job.input_color_primaries = Some("bt709".to_string());
        job.input_color_transfer = Some("bt709".to_string());
        job.input_color_range = Some("tv".to_string());

        let args = build_ffmpeg_args_for_test(&job);
        let pipe_input = args
            .windows(2)
            .position(|w| w[0] == "-i" && w[1] == "-")
            .expect("the Y4M pipe input");
        let y4m_format = args
            .windows(2)
            .position(|w| w[0] == "-f" && w[1] == "yuv4mpegpipe")
            .expect("-f yuv4mpegpipe");
        let second_input = pipe_input
            + 2
            + args[pipe_input + 2..].iter().position(|a| a == "-i").expect("audio input");

        // Input options apply to the next -i only, so they must sit between the
        // pipe's -f and its -i, not before the format or after the input.
        let input_side = &args[y4m_format + 2..pipe_input];
        let output_side: Vec<String> = {
            let tail = &args[second_input + 2..];
            let flags = ["-colorspace", "-color_primaries", "-color_trc", "-color_range"];
            tail.windows(2)
                .filter(|w| flags.contains(&w[0].as_str()))
                .flat_map(|w| [w[0].clone(), w[1].clone()])
                .collect()
        };
        let expected = job.output_color_metadata().to_ffmpeg_output_args();
        assert_eq!(input_side, expected.as_slice(), "input declaration");
        assert_eq!(output_side, expected, "output tags");
    }

    /// `build_ffmpeg_args_for_test` duplicates `build_ffmpeg_args` rather than
    /// calling it (the real one needs a located deps bundle), so the test above
    /// only proves the copy. Pin the real function to the same shape by its
    /// source: the input declaration must come before the pipe's `-i`.
    #[test]
    fn test_real_ffmpeg_builder_declares_colour_on_the_pipe_input() {
        // A Windows checkout gives this file CRLF, and the end-of-function
        // pattern below spans a line break.
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let body = &src[start..];
        let body = &body[..body.find("\n    }\n").expect("end of builder")];
        let declare = body.find("to_ffmpeg_input_args()").expect(
            "build_ffmpeg_args must declare the colour tags on the Y4M input",
        );
        let pipe_input = body
            .find(r#"args.extend(["-i".to_string(), "-".to_string()]);"#)
            .expect("pipe input");
        let y4m = body.find(r#""yuv4mpegpipe""#).expect("y4m format");
        assert!(
            y4m < declare && declare < pipe_input,
            "the input declaration must sit between -f yuv4mpegpipe and -i -"
        );
        assert!(
            body.contains("to_ffmpeg_output_args()"),
            "build_ffmpeg_args must still tag the output"
        );
        // Both sides describe what the SCRIPT delivers, which is not the
        // source's colour when it converts to BT.709.
        assert!(
            !body.contains("job.color_metadata().to_ffmpeg"),
            "the encoder must be told the output's colour, not the source's"
        );
    }

    /// A matrix FFmpeg's scaler can't convert gets the bridge as the last
    /// filter of the one `-vf`, with the true tag still declared identically
    /// on both sides; every other matrix's arguments are unchanged (task #76).
    #[test]
    fn test_unconvertible_matrix_bridges_the_encoder_conversion() {
        let mut job = create_test_job("out.mkv");
        job.encoding_settings.codec = VideoCodec::H264Amf; // the nv12 pin
        job.input_color_matrix = Some("ycgco".to_string());
        let args = build_ffmpeg_args_for_test(&job);
        let vf_at: Vec<usize> = args.iter().enumerate().filter(|(_, a)| *a == "-vf").map(|(i, _)| i).collect();
        assert_eq!(vf_at.len(), 1, "one -vf: {args:?}");
        assert!(
            args[vf_at[0] + 1].ends_with("setparams=colorspace=unknown,scale,setparams=colorspace=ycgco"),
            "{args:?}"
        );
        let tags: Vec<usize> = args.iter().enumerate().filter(|(_, a)| *a == "-colorspace").map(|(i, _)| i).collect();
        assert_eq!(tags.len(), 2);
        assert!(tags.iter().all(|&i| args[i + 1] == "ycgco"));

        for m in ["bt709", "fcc", "bt470bg", "smpte170m", "smpte240m", "bt2020nc", "rgb"] {
            for codec in [VideoCodec::H264Amf, VideoCodec::FFV1, VideoCodec::Huffyuv] {
                let mut job = create_test_job("out.mkv");
                job.encoding_settings.codec = codec;
                job.input_color_matrix = Some(m.to_string());
                let args = build_ffmpeg_args_for_test(&job);
                assert!(!args.iter().any(|a| a.contains("setparams")), "{m} {codec:?}: {args:?}");
            }
        }
    }

    /// The real builder takes the bridge, last in its chain (it mirrors the
    /// test builder, which the test above checks).
    #[test]
    fn test_real_ffmpeg_builder_ends_the_chain_with_the_matrix_bridge() {
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let body = &src[start..];
        let body = &body[..body.find("\n    }\n").expect("end of builder")];
        let bridge = body.find("encoder_matrix_bridge()").expect("the bridge");
        let subtitles = body.find("subtitles={}").expect("burn-in");
        let joined = body.find(r#"args.extend(["-vf".to_string(), vf.join(",")]);"#).expect("the -vf");
        assert!(subtitles < bridge && bridge < joined, "the bridge must be the chain's last filter");
    }

    /// An untagged source must stay untagged rather than being guessed at.
    #[test]
    fn test_untagged_source_declares_nothing() {
        let job = create_test_job("out.mkv");
        let args = build_ffmpeg_args_for_test(&job);
        for flag in ["-colorspace", "-color_primaries", "-color_trc", "-color_range"] {
            assert!(!args.iter().any(|a| a == flag), "{flag} should be absent");
        }
    }

    /// An SD BT.601 source resized to 1080 lines is converted to BT.709 by the
    /// script (app 1.7.0), so both sides of the encoder must say 709 — the
    /// source's 601 tags there would relabel the converted samples back.
    #[test]
    fn test_sd_to_hd_declares_the_converted_bt709_on_both_sides() {
        let mut job = create_test_job("out.mkv");
        job.input_width = Some(720);
        job.input_height = Some(576);
        job.input_color_matrix = Some("bt470bg".to_string());
        job.input_color_primaries = Some("bt470bg".to_string());
        job.input_color_range = Some("tv".to_string());
        let mut pipeline = crate::models::ProcessingPipeline::default();
        pipeline.deinterlace.enabled = false;
        pipeline.crop_resize.enabled = true;
        pipeline.crop_resize.resize_enabled = true;
        pipeline.crop_resize.target_width = Some(1920);
        pipeline.crop_resize.target_height = Some(1080);
        job.processing_pipeline = Some(pipeline.clone());
        let args = build_ffmpeg_args_for_test(&job);
        let pairs: Vec<(String, String)> = args
            .windows(2)
            .filter(|w| w[0] == "-colorspace" || w[0] == "-color_primaries" || w[0] == "-color_trc")
            .map(|w| (w[0].clone(), w[1].clone()))
            .collect();
        let expected = |flag: &str, v: &str| (flag.to_string(), v.to_string());
        assert_eq!(
            pairs,
            vec![
                expected("-colorspace", "bt709"),
                expected("-color_primaries", "bt470bg"),
                expected("-color_trc", "bt709"),
                expected("-colorspace", "bt709"),
                expected("-color_primaries", "bt470bg"),
                expected("-color_trc", "bt709"),
            ]
        );

        // Off: the source's tags, exactly as before the option existed.
        pipeline.crop_resize.convert_to_bt709 = crate::models::Bt709Conversion::Off;
        job.processing_pipeline = Some(pipeline);
        let args = build_ffmpeg_args_for_test(&job);
        assert_eq!(args.iter().filter(|a| *a == "bt470bg").count(), 4);
        assert!(!args.iter().any(|a| a == "bt709"));
    }

    /// ffprobe says "unknown" for an untagged stream; that must not be
    /// forwarded as if it were a value, or the encode fails on an argument the
    /// user can neither see nor fix.
    #[test]
    fn test_unknown_from_ffprobe_is_not_forwarded() {
        let mut job = create_test_job("out.mkv");
        job.input_color_matrix = Some("unknown".to_string());
        job.input_color_range = Some("unknown".to_string());
        let args = build_ffmpeg_args_for_test(&job);
        assert!(!args.iter().any(|a| a == "-colorspace"));
        assert!(!args.iter().any(|a| a == "-color_range"));
    }

    #[test]
    fn test_is_text_subtitle_excludes_image_based() {
        // Image-based subtitles (DVD/Blu-ray rips) must be excluded — these are
        // what made ffmpeg abort with exit -22 on MOV/MP4 output (issue #6).
        for codec in ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub"] {
            assert!(
                !PipelineExecutor::is_text_subtitle(codec),
                "{codec} is image-based and must not be mapped to mov_text"
            );
        }

        // Text-based subtitles can be transcoded to mov_text.
        for codec in ["subrip", "srt", "ass", "ssa", "mov_text", "webvtt"] {
            assert!(
                PipelineExecutor::is_text_subtitle(codec),
                "{codec} is text-based and should be mapped to mov_text"
            );
        }

        // Unknown codecs are excluded (allowlist) to avoid a hard encode failure.
        assert!(!PipelineExecutor::is_text_subtitle("some_future_codec"));
    }

    /// True if `args` contains the consecutive pair [flag, value].
    fn has_arg_pair(args: &[String], flag: &str, value: &str) -> bool {
        args.windows(2).any(|w| w[0] == flag && w[1] == value)
    }

    #[test]
    fn test_hevc_mp4_tagged_hvc1_for_quicktime() {
        // Issue #19: HEVC in MP4/MOV must use the hvc1 sample-entry tag or Apple
        // players (QuickTime) reject the file.
        let mut job = create_test_job("out.mp4");
        job.encoding_settings.codec = VideoCodec::H265;
        job.encoding_settings.container = ContainerFormat::Mp4;
        let args = build_ffmpeg_args_for_test(&job);
        assert!(has_arg_pair(&args, "-tag:v", "hvc1"), "HEVC/MP4 must set -tag:v hvc1: {args:?}");
        assert!(has_arg_pair(&args, "-movflags", "+faststart"), "MP4 should set +faststart");
    }

    #[test]
    fn test_hevc_mov_tagged_hvc1() {
        let mut job = create_test_job("out.mov");
        job.encoding_settings.codec = VideoCodec::H265Videotoolbox;
        job.encoding_settings.container = ContainerFormat::Mov;
        let args = build_ffmpeg_args_for_test(&job);
        assert!(has_arg_pair(&args, "-tag:v", "hvc1"), "HEVC/MOV must set -tag:v hvc1");
    }

    #[test]
    fn test_h264_mp4_not_tagged_hvc1() {
        let mut job = create_test_job("out.mp4");
        job.encoding_settings.codec = VideoCodec::H264;
        job.encoding_settings.container = ContainerFormat::Mp4;
        let args = build_ffmpeg_args_for_test(&job);
        assert!(!has_arg_pair(&args, "-tag:v", "hvc1"), "H.264 must not be tagged hvc1");
        assert!(has_arg_pair(&args, "-movflags", "+faststart"));
    }

    fn preview_clip_job() -> VideoJob {
        let mut job = create_test_job("preview.mkv");
        job.preview_clip = true;
        job.encoding_settings.codec = VideoCodec::ProRes422;
        job.encoding_settings.container = ContainerFormat::Mov;
        job.encoding_settings.custom_ffmpeg_args = "-c:v libx265".into();
        job.apply_preview_clip_settings();
        job.apply_preview_clip_format();
        job
    }

    /// Task #169: a timed preview is x264 in MKV whatever the output says,
    /// written in 500 ms clusters, with nothing of the Custom FFmpeg Arguments.
    #[test]
    fn a_preview_clip_encodes_x264_into_matroska_as_it_goes() {
        let job = preview_clip_job();
        let args = build_ffmpeg_args_for_test(&job);
        assert!(has_arg_pair(&args, "-c:v", "libx264"));
        assert!(has_arg_pair(&args, "-preset", "veryfast"));
        assert!(has_arg_pair(&args, "-x264-params", PREVIEW_CLIP_X264_PARAMS), "task #179");
        assert!(!args.iter().any(|a| a == "-tune"), "never zerolatency (task #179)");
        assert!(has_arg_pair(&args, "-cluster_time_limit", "500"));
        assert!(has_arg_pair(&args, "-flush_packets", "1"));
        assert!(!args.iter().any(|a| a == "libx265"), "custom arguments dropped");
        assert_eq!(job.encoding_settings.container, ContainerFormat::Mkv);
    }

    /// Every other job keeps its arguments: no Matroska options, and the
    /// grid crop and aspect untouched.
    #[test]
    fn a_preview_clip_changes_nothing_in_other_jobs() {
        let mut job = create_test_job("out.mkv");
        job.encoding_settings.container = ContainerFormat::Mkv;
        let args = build_ffmpeg_args_for_test(&job);
        assert!(!args.iter().any(|a| a == "-cluster_time_limit" || a == "-flush_packets"));
        assert!(preview_clip_muxer_args(&job).is_empty());
        assert!(!args.iter().any(|a| a == "-x264-params"));
        assert!(preview_clip_encoder_args(&job).is_empty());
        let dar = AspectDeclaration::Dar("16/9".into());
        assert_eq!(preview_clip_aspect(dar.clone(), false), dar);
        let sar = AspectDeclaration::Sar("16:15".into());
        assert_eq!(preview_clip_aspect(sar.clone(), true), sar, "each half keeps the SAR");
        assert_eq!(preview_clip_aspect(AspectDeclaration::None, true), AspectDeclaration::None);
    }

    /// The composite is two frames wide: a forced display aspect doubles.
    #[test]
    fn a_preview_clip_doubles_a_forced_display_aspect() {
        assert_eq!(
            preview_clip_aspect(AspectDeclaration::Dar("16/9".into()), true),
            AspectDeclaration::Dar("3.555556".into())
        );
        assert_eq!(
            preview_clip_aspect(AspectDeclaration::Dar("4:3".into()), true),
            AspectDeclaration::Dar("2.666667".into())
        );
    }

    /// The encoder's grid crop would cut the processed half's right edge.
    #[test]
    fn a_preview_clip_is_never_grid_cropped() {
        let mut job = create_test_job("preview.mkv");
        job.input_width = Some(1279);
        job.input_height = Some(719);
        job.input_pixel_format = Some("yuv420p".into());
        job.encoding_settings.codec = VideoCodec::FFV1;
        job.encoding_settings.container = ContainerFormat::Mkv;
        job.detected_field_order = None;
        assert!(grid_crop_filter(&job).is_some(), "an off-grid picture is cropped back");
        job.preview_clip = true;
        assert_eq!(grid_crop_filter(&job), None);
    }

    #[test]
    fn test_hevc_mkv_no_hvc1_or_faststart() {
        let mut job = create_test_job("out.mkv");
        job.encoding_settings.codec = VideoCodec::H265;
        job.encoding_settings.container = ContainerFormat::Mkv;
        let args = build_ffmpeg_args_for_test(&job);
        assert!(!has_arg_pair(&args, "-tag:v", "hvc1"), "MKV doesn't use hvc1");
        assert!(!has_arg_pair(&args, "-movflags", "+faststart"), "faststart is MP4/MOV-only");
    }

    // Intel-only: VideoToolbox uses an explicit target bitrate (no constant-quality
    // mode). On Apple Silicon the encoder uses -q:v, so this assertion is x86_64-only.
    #[cfg(not(target_arch = "aarch64"))]
    #[test]
    fn test_videotoolbox_intel_uses_explicit_bitrate() {
        let mut job = create_test_job("out.mp4");
        job.encoding_settings.codec = VideoCodec::H265Videotoolbox;
        job.encoding_settings.container = ContainerFormat::Mp4;
        job.encoding_settings.video_bitrate_kbps = Some(20000);
        let args = build_ffmpeg_args_for_test(&job);
        assert!(has_arg_pair(&args, "-b:v", "20000k"), "Intel VT must use the chosen bitrate: {args:?}");
    }

    #[test]
    fn test_default_encoding_settings_has_audio_passthrough() {
        let settings = EncodingSettings::default();
        assert_eq!(
            settings.audio_mode,
            AudioMode::Passthrough,
            "Default encoding settings should have audio_mode=Passthrough to preserve original audio"
        );
    }

    #[test]
    fn test_ffmpeg_args_audio_passthrough_produces_stream_copy() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.audio_mode = AudioMode::Passthrough;

        let args = build_ffmpeg_args_for_test(&job);

        // Find the audio codec argument
        let audio_codec_idx = args.iter().position(|a| a == "-c:a");
        assert!(audio_codec_idx.is_some(), "FFmpeg args should contain -c:a");

        let codec_value = &args[audio_codec_idx.unwrap() + 1];
        assert_eq!(
            codec_value, "copy",
            "When audio_mode=Passthrough, FFmpeg should use '-c:a copy' to passthrough audio unchanged"
        );

        // Ensure no bitrate argument is present (copy doesn't need bitrate)
        let has_audio_bitrate = args.iter().any(|a| a == "-b:a");
        assert!(
            !has_audio_bitrate,
            "When audio_mode=Passthrough, FFmpeg should not have -b:a (bitrate) argument"
        );
    }

    #[test]
    fn test_ffmpeg_args_audio_convert_uses_codec_and_bitrate() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.audio_mode = AudioMode::Convert;
        job.encoding_settings.audio_codec = AudioCodec::Aac;
        job.encoding_settings.audio_quality = AudioQuality::VeryHigh;

        let args = build_ffmpeg_args_for_test(&job);

        // Find the audio codec argument
        let audio_codec_idx = args.iter().position(|a| a == "-c:a");
        assert!(audio_codec_idx.is_some(), "FFmpeg args should contain -c:a");

        let codec_value = &args[audio_codec_idx.unwrap() + 1];
        assert_eq!(
            codec_value, "aac",
            "When audio_mode=Convert, FFmpeg should use the specified audio codec"
        );

        // Find the audio bitrate argument
        let audio_bitrate_idx = args.iter().position(|a| a == "-b:a");
        assert!(
            audio_bitrate_idx.is_some(),
            "When audio_mode=Convert, FFmpeg should have -b:a (bitrate) argument"
        );

        let bitrate_value = &args[audio_bitrate_idx.unwrap() + 1];
        assert_eq!(
            bitrate_value, "256k",
            "Audio bitrate should be formatted as '256k'"
        );
    }

    #[test]
    fn test_ffmpeg_args_audio_convert_flac_no_bitrate() {
        let mut job = create_test_job("output.mkv");
        job.encoding_settings.audio_mode = AudioMode::Convert;
        job.encoding_settings.audio_codec = AudioCodec::Flac;

        let args = build_ffmpeg_args_for_test(&job);

        // Find the audio codec argument
        let audio_codec_idx = args.iter().position(|a| a == "-c:a");
        assert!(audio_codec_idx.is_some(), "FFmpeg args should contain -c:a");

        let codec_value = &args[audio_codec_idx.unwrap() + 1];
        assert_eq!(
            codec_value, "flac",
            "When audio_codec=Flac, FFmpeg should use flac codec"
        );

        // Ensure no bitrate argument for lossless codec
        let has_audio_bitrate = args.iter().any(|a| a == "-b:a");
        assert!(
            !has_audio_bitrate,
            "Lossless codecs (FLAC) should not have -b:a (bitrate) argument"
        );
    }

    #[test]
    fn test_ffmpeg_args_audio_none_produces_no_audio() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.audio_mode = AudioMode::None;

        let args = build_ffmpeg_args_for_test(&job);

        // Should have -an flag
        assert!(
            args.contains(&"-an".to_string()),
            "When audio_mode=None, FFmpeg should have -an flag"
        );

        // Should not map audio stream
        assert!(
            !args.contains(&"1:a?".to_string()),
            "When audio_mode=None, FFmpeg should not map audio stream"
        );

        // Should not have audio codec argument
        let audio_codec_idx = args.iter().position(|a| a == "-c:a");
        assert!(
            audio_codec_idx.is_none(),
            "When audio_mode=None, FFmpeg should not have -c:a argument"
        );
    }

    #[test]
    fn test_ffmpeg_args_contains_input_and_output() {
        let job = create_test_job("output_test.mp4");
        let args = build_ffmpeg_args_for_test(&job);

        // Check for yuv4mpegpipe input (from vspipe)
        assert!(
            args.contains(&"-f".to_string()) && args.contains(&"yuv4mpegpipe".to_string()),
            "FFmpeg args should specify yuv4mpegpipe format for input from vspipe"
        );

        // Check for stdin input
        let stdin_idx = args.iter().position(|a| a == "-i");
        assert!(stdin_idx.is_some(), "FFmpeg args should have -i for input");
        assert_eq!(
            args[stdin_idx.unwrap() + 1], "-",
            "FFmpeg should read from stdin (pipe from vspipe)"
        );

        // Check for output file
        assert!(
            args.last() == Some(&"output_test.mp4".to_string()),
            "FFmpeg args should end with output file path"
        );

        // Check for overwrite flag
        assert!(
            args.contains(&"-y".to_string()),
            "FFmpeg args should contain -y to force overwrite"
        );
    }

    #[test]
    fn test_ffmpeg_args_video_codec_h264() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H264;
        job.encoding_settings.quality = 18;
        job.encoding_settings.encoder_preset = "medium".to_string();

        let args = build_ffmpeg_args_for_test(&job);

        // Check video codec
        let video_codec_idx = args.iter().position(|a| a == "-c:v");
        assert!(video_codec_idx.is_some(), "FFmpeg args should contain -c:v");
        assert_eq!(args[video_codec_idx.unwrap() + 1], "libx264");

        // Check CRF
        let crf_idx = args.iter().position(|a| a == "-crf");
        assert!(crf_idx.is_some(), "H.264 should use CRF");
        assert_eq!(args[crf_idx.unwrap() + 1], "18");

        // Check preset
        let preset_idx = args.iter().position(|a| a == "-preset");
        assert!(preset_idx.is_some(), "H.264 should have encoder preset");
        assert_eq!(args[preset_idx.unwrap() + 1], "medium");
    }

    #[test]
    fn test_ffmpeg_args_video_codec_ffv1_lossless() {
        let mut job = create_test_job("output.avi");
        job.encoding_settings.codec = VideoCodec::FFV1;

        let args = build_ffmpeg_args_for_test(&job);

        // Check video codec
        let video_codec_idx = args.iter().position(|a| a == "-c:v");
        assert!(video_codec_idx.is_some(), "FFmpeg args should contain -c:v");
        assert_eq!(
            args[video_codec_idx.unwrap() + 1], "ffv1",
            "FFV1 codec should be used for lossless encoding"
        );

        // FFV1 should not have CRF or preset
        assert!(!args.contains(&"-crf".to_string()), "FFV1 should not have -crf");
        assert!(!args.contains(&"-preset".to_string()), "FFV1 should not have -preset");
    }

    #[test]
    fn test_ffmpeg_args_video_codec_huffyuv_forces_yuv422p() {
        let mut job = create_test_job("output.avi");
        job.encoding_settings.codec = VideoCodec::Huffyuv;

        let args = build_ffmpeg_args_for_test(&job);

        let video_codec_idx = args.iter().position(|a| a == "-c:v").unwrap();
        assert_eq!(args[video_codec_idx + 1], "huffyuv");

        // Classic HuffYUV only supports yuv422p, so the pixel format must be forced
        let pix_fmt_idx = args.iter().position(|a| a == "-pix_fmt");
        assert!(pix_fmt_idx.is_some(), "HuffYUV should force -pix_fmt");
        assert_eq!(args[pix_fmt_idx.unwrap() + 1], "yuv422p");

        // Lossless: no CRF or preset
        assert!(!args.contains(&"-crf".to_string()), "HuffYUV should not have -crf");
        assert!(!args.contains(&"-preset".to_string()), "HuffYUV should not have -preset");
    }

    /// Issue #74, end to end: the reported job was a CineForm `yuv422p10le`
    /// source at the default "Match source" colour format, encoded with
    /// h264_nvenc. With nothing forced, ffmpeg negotiated `yuv422p` (which the
    /// encoder advertises) and the RTX 4070 Super rejected it at open, so the
    /// job produced zero frames.
    #[test]
    fn test_nvenc_422_source_gets_an_encodable_pix_fmt() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H264Nvenc;
        job.input_pixel_format = Some("yuv422p10le".to_string());
        assert_eq!(
            job.encoding_settings.chroma_subsampling,
            ChromaSubsampling::Original,
            "the reported job used the default colour format"
        );

        let args = build_ffmpeg_args_for_test(&job);
        let idx = args
            .iter()
            .position(|a| a == "-pix_fmt")
            .expect("NVENC must not be left to negotiate a 4:2:2 source");
        assert_eq!(args[idx + 1], "yuv420p");
    }

    /// The same source into HEVC keeps its 10 bits — only the chroma has to go.
    #[test]
    fn test_hevc_nvenc_422_source_keeps_10_bits() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H265Nvenc;
        job.input_pixel_format = Some("yuv422p10le".to_string());

        let args = build_ffmpeg_args_for_test(&job);
        let idx = args.iter().position(|a| a == "-pix_fmt").unwrap();
        assert_eq!(args[idx + 1], "p010le");
    }

    /// Choosing a 4:2:2 output format explicitly is the other route to the same
    /// failure: the conversion is done by the `.vpy`, so the source format never
    /// enters into it.
    #[test]
    fn test_nvenc_422_output_format_is_also_guarded() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H265Nvenc;
        job.encoding_settings.chroma_subsampling = ChromaSubsampling::Yuv422P10;
        // An 8-bit 4:2:0 source — the pipeline is what makes it 4:2:2.
        job.input_pixel_format = Some("yuv420p".to_string());

        assert_eq!(job.encoder_input_pix_fmt(), "yuv422p10le");
        let args = build_ffmpeg_args_for_test(&job);
        let idx = args.iter().position(|a| a == "-pix_fmt").unwrap();
        assert_eq!(args[idx + 1], "p010le");
    }

    /// The ProRes pin has to reach the actual argument list, not just
    /// `forced_pix_fmt` — that is the whole point of it.
    #[test]
    fn test_prores_pin_reaches_the_args() {
        for (codec, expected) in [
            (VideoCodec::ProResProxy, "yuv422p10le"),
            (VideoCodec::ProResHQ, "yuv422p10le"),
        ] {
            let mut job = create_test_job("output.mov");
            job.encoding_settings.codec = codec;
            job.encoding_settings.container = ContainerFormat::Mov;
            job.input_pixel_format = Some("yuv420p".to_string());

            let args = build_ffmpeg_args_for_test(&job);
            let idx = args
                .iter()
                .position(|a| a == "-pix_fmt")
                .unwrap_or_else(|| panic!("{codec:?} emitted no -pix_fmt"));
            assert_eq!(args[idx + 1], expected, "{codec:?}");

            // And the profile still goes out alongside it.
            let p = args.iter().position(|a| a == "-profile:v").unwrap();
            assert_eq!(args[p + 1], codec.prores_profile().unwrap().to_string());
        }
    }

    /// The three advanced ProRes options must be absent unless asked for, so a
    /// job that does not use them produces exactly the command line it always
    /// did — and must be clamped when they are, because ffmpeg rejects an
    /// out-of-range `bits_per_mb` and kills the encode.
    #[test]
    fn test_prores_advanced_flags_are_emitted_only_when_set() {
        let base = || {
            let mut job = create_test_job("output.mov");
            job.encoding_settings.codec = VideoCodec::ProResHQ;
            job.encoding_settings.container = ContainerFormat::Mov;
            job
        };

        // Default: the profile, and none of the three.
        let args = build_ffmpeg_args_for_test(&base());
        assert!(args.contains(&"-profile:v".to_string()));
        for flag in ["-vendor", "-bits_per_mb", "-quant_mat"] {
            assert!(
                !args.contains(&flag.to_string()),
                "{flag} must not appear unless set"
            );
        }

        // Vendor tag.
        let mut job = base();
        job.encoding_settings.prores_vendor_apl0 = true;
        let args = build_ffmpeg_args_for_test(&job);
        let i = args.iter().position(|a| a == "-vendor").expect("-vendor");
        assert_eq!(args[i + 1], "apl0");

        // Bits per macroblock, in range.
        let mut job = base();
        job.encoding_settings.prores_bits_per_mb = Some(8000);
        let args = build_ffmpeg_args_for_test(&job);
        let i = args.iter().position(|a| a == "-bits_per_mb").unwrap();
        assert_eq!(args[i + 1], "8000");

        // Zero is the plugin's "use the profile default", which is what
        // omitting the option already does — so emit nothing rather than a
        // value that reads as a deliberate choice.
        let mut job = base();
        job.encoding_settings.prores_bits_per_mb = Some(0);
        let args = build_ffmpeg_args_for_test(&job);
        assert!(!args.contains(&"-bits_per_mb".to_string()));

        // Out of range is clamped, not forwarded: ffmpeg would reject it and
        // the whole encode would fail on an option the user cannot see.
        let mut job = base();
        job.encoding_settings.prores_bits_per_mb = Some(99_999);
        let args = build_ffmpeg_args_for_test(&job);
        let i = args.iter().position(|a| a == "-bits_per_mb").unwrap();
        assert_eq!(args[i + 1], PRORES_MAX_BITS_PER_MB.to_string());

        // Quantisation matrix.
        let mut job = base();
        job.encoding_settings.prores_quant_mat = Some(ProResQuantMat::Hq);
        let args = build_ffmpeg_args_for_test(&job);
        let i = args.iter().position(|a| a == "-quant_mat").unwrap();
        assert_eq!(args[i + 1], "hq");
    }

    /// The options are ProRes-only. Emitting them beside another encoder would
    /// be an ffmpeg error at best and a silently ignored option at worst.
    #[test]
    fn test_prores_advanced_flags_never_reach_another_encoder() {
        for codec in [VideoCodec::H264, VideoCodec::H265Nvenc, VideoCodec::FFV1] {
            let mut job = create_test_job("output.mkv");
            job.encoding_settings.codec = codec;
            job.encoding_settings.container = ContainerFormat::Mkv;
            job.encoding_settings.prores_vendor_apl0 = true;
            job.encoding_settings.prores_bits_per_mb = Some(8000);
            job.encoding_settings.prores_quant_mat = Some(ProResQuantMat::Hq);

            let args = build_ffmpeg_args_for_test(&job);
            for flag in ["-vendor", "-bits_per_mb", "-quant_mat"] {
                assert!(
                    !args.contains(&flag.to_string()),
                    "{codec:?} must not be given {flag}"
                );
            }
        }
    }

    /// The job log must not tell a ProRes user their encoder "cannot encode"
    /// a format it simply stores differently — and must say nothing at all when
    /// the pin costs them nothing, which is the common case.
    #[test]
    fn test_prores_pin_message_does_not_claim_a_loss() {
        // Padding 4:2:0 up to 4:2:2 loses nothing: stay quiet.
        assert_eq!(
            PipelineExecutor::pix_fmt_change_note(
                VideoCodec::ProResHQ,
                "yuv420p",
                "yuv422p10le"
            ),
            None
        );
        // Same format in and out: nothing to report either.
        assert_eq!(
            PipelineExecutor::pix_fmt_change_note(
                VideoCodec::ProRes422,
                "yuv422p10le",
                "yuv422p10le"
            ),
            None
        );

        // Dropping 4:4:4 to 4:2:2 is a real loss and must be reported — but as
        // what ProRes stores, not as an encoder limitation.
        let note = PipelineExecutor::pix_fmt_change_note(
            VideoCodec::ProResHQ,
            "yuv444p10le",
            "yuv422p10le",
        )
        .expect("a chroma reduction must be logged");
        assert!(note.contains("4:2:2"), "note should name the layout: {note}");
        assert!(note.contains("yuv444p10le") && note.contains("yuv422p10le"));
        assert!(
            !note.contains("cannot encode"),
            "ProRes can encode it; the profile decides the layout: {note}"
        );

        // A hardware encoder keeps the original wording, which is accurate there.
        let hw = PipelineExecutor::pix_fmt_change_note(
            VideoCodec::H265Nvenc,
            "yuv422p10le",
            "p010le",
        )
        .expect("a hardware substitution must be logged");
        assert!(hw.contains("cannot encode"), "{hw}");
    }

    /// A 4:2:0 source into NVENC must emit no `-pix_fmt` at all, so the fix
    /// changes nothing for the jobs that already worked.
    #[test]
    fn test_nvenc_420_source_is_untouched() {
        for fmt in ["yuv420p", "yuv420p10le"] {
            let mut job = create_test_job("output.mp4");
            job.encoding_settings.codec = VideoCodec::H265Nvenc;
            job.input_pixel_format = Some(fmt.to_string());

            let args = build_ffmpeg_args_for_test(&job);
            assert!(
                !args.contains(&"-pix_fmt".to_string()),
                "{fmt} is encodable; NVENC should negotiate it"
            );
        }
    }

    /// x264 handles 4:2:2 natively. Forcing a format here would throw away
    /// chroma the encoder was perfectly able to keep.
    #[test]
    fn test_software_encoder_keeps_422() {
        let mut job = create_test_job("output.mkv");
        job.encoding_settings.codec = VideoCodec::H264;
        job.input_pixel_format = Some("yuv422p10le".to_string());

        let args = build_ffmpeg_args_for_test(&job);
        assert!(!args.contains(&"-pix_fmt".to_string()));
    }

    /// Custom FFmpeg Arguments are appended last, so a user who knows their
    /// card really does have 4:2:2 can still ask for it — ffmpeg takes the
    /// later `-pix_fmt`. That is the escape hatch this guard relies on.
    #[test]
    fn test_custom_args_can_override_the_forced_format() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H264Nvenc;
        job.input_pixel_format = Some("yuv422p10le".to_string());
        job.encoding_settings.custom_ffmpeg_args = "-pix_fmt yuv422p".to_string();

        let args = build_ffmpeg_args_for_test(&job);
        let last = args
            .iter()
            .rposition(|a| a == "-pix_fmt")
            .expect("both formats should be present");
        assert_eq!(args[last + 1], "yuv422p", "the user's choice must win");
    }

    #[test]
    fn test_ffmpeg_args_video_codec_ffvhuff_no_forced_pix_fmt() {
        let mut job = create_test_job("output.mkv");
        job.encoding_settings.codec = VideoCodec::Ffvhuff;

        let args = build_ffmpeg_args_for_test(&job);

        let video_codec_idx = args.iter().position(|a| a == "-c:v").unwrap();
        assert_eq!(args[video_codec_idx + 1], "ffvhuff");

        // ffvhuff accepts yuv420p natively — no forced pixel format
        assert!(!args.contains(&"-pix_fmt".to_string()), "ffvhuff should not force -pix_fmt");
        assert!(!args.contains(&"-crf".to_string()), "ffvhuff should not have -crf");
    }

    /// v210: the codec, its one pixel format, and nothing a quality family
    /// would add — the data rate is fixed by the frame size.
    #[test]
    fn test_ffmpeg_args_v210() {
        for container in [ContainerFormat::Mov, ContainerFormat::Mkv, ContainerFormat::Avi] {
            let mut job = create_test_job(&format!("output.{}", container.extension()));
            job.encoding_settings.codec = VideoCodec::V210;
            job.encoding_settings.container = container;
            job.input_pixel_format = Some("yuv420p".to_string());
            let args = build_ffmpeg_args_for_test(&job);

            let at = |flag: &str| args.iter().position(|a| a == flag);
            assert_eq!(args[at("-c:v").unwrap() + 1], "v210");
            assert_eq!(args[at("-pix_fmt").unwrap() + 1], "yuv422p10le");
            for absent in ["-crf", "-preset", "-profile:v", "-q:v", "-b:v", "-cq", "-qp_i", "-global_quality"] {
                assert!(at(absent).is_none(), "{container:?}: v210 must not get {absent}: {args:?}");
            }
            assert!(
                !args.iter().any(|a| a.contains("faststart")),
                "{container:?}: no faststart for v210 (a second full pass over a huge file)"
            );
        }
    }

    /// Faststart is skipped for the editing intermediates (ProRes, v210) and
    /// kept for every other codec in MP4/MOV.
    #[test]
    fn test_faststart_skipped_for_editing_intermediates() {
        for codec in VideoCodec::ALL.iter().copied() {
            assert_eq!(uses_faststart(codec), !codec.is_editing_intermediate(), "{codec:?}");
        }
        for codec in VideoCodec::ALL.iter().copied().filter(|c| c.is_prores()) {
            let mut job = create_test_job("output.mov");
            job.encoding_settings.codec = codec;
            job.encoding_settings.container = ContainerFormat::Mov;
            let args = build_ffmpeg_args_for_test(&job);
            assert!(!args.iter().any(|a| a.contains("faststart")), "{codec:?}: no faststart for ProRes: {args:?}");
        }
        for (codec, container) in [
            (VideoCodec::H264, ContainerFormat::Mp4),
            (VideoCodec::H264, ContainerFormat::Mov),
            (VideoCodec::H265, ContainerFormat::Mov),
        ] {
            let mut job = create_test_job(&format!("output.{}", container.extension()));
            job.encoding_settings.codec = codec;
            job.encoding_settings.container = container;
            let args = build_ffmpeg_args_for_test(&job);
            assert!(has_arg_pair(&args, "-movflags", "+faststart"), "{codec:?}/{container:?} keeps faststart");
        }
    }

    /// The pipe already delivers 10-bit 4:2:2 for v210 (the script converts,
    /// field-aware), so the job log says nothing about a conversion.
    #[test]
    fn test_v210_pix_fmt_note() {
        assert_eq!(
            PipelineExecutor::pix_fmt_change_note(VideoCodec::V210, "yuv422p10le", "yuv422p10le"),
            None
        );
        assert_eq!(
            PipelineExecutor::pix_fmt_change_note(VideoCodec::V210, "yuv420p", "yuv422p10le"),
            None,
            "padding up loses nothing"
        );
        let note = PipelineExecutor::pix_fmt_change_note(VideoCodec::V210, "yuv444p10le", "yuv422p10le")
            .expect("4:4:4 down to 4:2:2 is said");
        assert!(note.contains("stores"), "{note}");
        assert!(!note.contains("cannot encode"), "{note}");
    }

    fn field_order_job(codec: VideoCodec, container: ContainerFormat) -> VideoJob {
        let mut job = create_test_job(&format!("output.{}", container.extension()));
        job.encoding_settings.codec = codec;
        job.encoding_settings.container = container;
        let mut pipeline = crate::models::ProcessingPipeline::default();
        pipeline.deinterlace.enabled = false;
        job.processing_pipeline = Some(pipeline);
        job
    }

    /// What each codec is expected to emit for a still-interlaced picture,
    /// written out per codec rather than read from `field_order_signal`, so
    /// this test is not the function restated. Exhaustive: a new codec fails
    /// to compile here until it is decided
    /// (docs/reports/2026-11-field-order-other-codecs).
    #[derive(Debug, Clone, Copy, PartialEq)]
    enum ExpectFieldOrder {
        Nothing,
        TopOnly,
        ProResFields,
        X264Mbaff,
    }

    fn expected_field_order(codec: VideoCodec) -> ExpectFieldOrder {
        use ExpectFieldOrder::*;
        match codec {
            VideoCodec::V210 | VideoCodec::FFV1 | VideoCodec::Huffyuv | VideoCodec::Ffvhuff => TopOnly,
            VideoCodec::ProResProxy
            | VideoCodec::ProResLT
            | VideoCodec::ProRes422
            | VideoCodec::ProResHQ
            | VideoCodec::ProRes4444
            | VideoCodec::ProRes4444Xq => ProResFields,
            VideoCodec::H264 => X264Mbaff,
            // AV1 has no interlaced coding tools.
            VideoCodec::H265
            | VideoCodec::Av1
            | VideoCodec::H264Nvenc
            | VideoCodec::H265Nvenc
            | VideoCodec::H264Qsv
            | VideoCodec::H265Qsv
            | VideoCodec::H264Videotoolbox
            | VideoCodec::H265Videotoolbox
            | VideoCodec::H264Amf
            | VideoCodec::H265Amf => Nothing,
        }
    }

    /// Field order reaches the encoder only when the picture is still
    /// interlaced, on the pipe input (`-top`, ahead of `-i -`); ProRes and
    /// x264 alone code fields (`+ildct`), x264 names the order in
    /// `-x264-params`, and x265 / the hardware encoders get nothing. Every
    /// codec in every container.
    #[test]
    fn test_field_order_args_matrix() {
        use crate::models::FieldOrder;
        // (deinterlace on, detected order, stabilize pitch) -> expected top
        let cases: [(bool, Option<FieldOrder>, bool, Option<&str>); 6] = [
            (true, Some(FieldOrder::TopFieldFirst), false, None),
            (false, Some(FieldOrder::TopFieldFirst), false, Some("1")),
            (false, Some(FieldOrder::BottomFieldFirst), false, Some("0")),
            (false, Some(FieldOrder::Progressive), false, None),
            (false, None, false, None),
            (false, Some(FieldOrder::TopFieldFirst), true, None),
        ];
        let containers = [ContainerFormat::Mp4, ContainerFormat::Mov, ContainerFormat::Mkv, ContainerFormat::Avi];
        for codec in VideoCodec::ALL.iter().copied() {
            let kind = expected_field_order(codec);
            assert_eq!(codec.flags_field_order(), kind != ExpectFieldOrder::Nothing, "{codec:?}");
            for container in containers {
                for (deint, order, pitch, expected) in cases {
                    let mut job = field_order_job(codec, container);
                    job.detected_field_order = order;
                    let p = job.processing_pipeline.as_mut().unwrap();
                    p.deinterlace.enabled = deint;
                    if pitch {
                        p.stabilize.enabled = true;
                        p.stabilize.pitch_mode = crate::models::PitchMode::Auto;
                    }
                    let args = build_ffmpeg_args_for_test(&job);
                    let ctx = format!("{codec:?} {container:?} deint={deint} {order:?} pitch={pitch}: {args:?}");
                    let has = |a: &str| args.iter().any(|x| x == a);
                    let x264_params = args
                        .iter()
                        .position(|a| a == "-x264-params")
                        .map(|i| args[i + 1].clone());
                    let expected = if kind == ExpectFieldOrder::Nothing { None } else { expected };
                    match expected {
                        Some(v) => {
                            let top = args.iter().position(|a| a == "-top").expect(&ctx);
                            let pipe = args.windows(2).position(|w| w[0] == "-i" && w[1] == "-").unwrap();
                            assert_eq!(args[top + 1], v, "{ctx}");
                            assert!(top < pipe, "-top must be an input option of the pipe: {ctx}");
                            let fields = matches!(kind, ExpectFieldOrder::ProResFields | ExpectFieldOrder::X264Mbaff);
                            assert_eq!(has("+ildct"), fields, "{ctx}");
                            if fields {
                                let f = args.iter().position(|a| a == "+ildct").unwrap();
                                assert!(f > pipe && args[f - 1] == "-flags", "+ildct is an encoder option: {ctx}");
                            }
                            let want = (kind == ExpectFieldOrder::X264Mbaff)
                                .then(|| if v == "1" { "tff=1" } else { "bff=1" }.to_string());
                            assert_eq!(x264_params, want, "{ctx}");
                        }
                        None => {
                            assert!(!has("-top"), "{ctx}");
                            assert!(!has("+ildct"), "{ctx}");
                            assert_eq!(x264_params, None, "{ctx}");
                        }
                    }
                    // Never the inert output option, never x265's interlace
                    // mode (it declares each woven frame a single field).
                    assert!(!has("-field_order"), "{ctx}");
                    assert!(!args.iter().any(|a| a.contains("interlace")), "{ctx}");
                }
            }
        }
    }

    /// The job log says so when a still-interlaced picture goes out
    /// unflagged: x265, the hardware encoders, and the container-only codecs
    /// in AVI (FFV1's own bitstream carries it there). Never for a picture
    /// that is progressive.
    #[test]
    fn preview_scale_filter_interpolates_chroma_at_every_depth() {
        // Task #56 F8: the same flags whatever the input options are.
        assert_eq!(
            preview_scale_filter(&["in_range=tv".to_string()]),
            "scale=in_range=tv:out_range=pc:flags=accurate_rnd+full_chroma_int"
        );
        assert!(preview_scale_filter(&[]).ends_with(":flags=accurate_rnd+full_chroma_int"));
    }

    /// The shared table (`Tests/TestResources/preview_scale_cases.json`,
    /// task #73): `WorkerHarness.previewScaleFilter` checks the same rows, and
    /// `preview_scale_ffmpeg_test.dart` runs each through the bundled ffmpeg.
    #[test]
    fn preview_scale_filter_matches_the_shared_table() {
        let table: serde_json::Value = serde_json::from_str(include_str!(
            "../../Tests/TestResources/preview_scale_cases.json"
        ))
        .unwrap();
        let cases = table["cases"].as_array().unwrap();
        assert!(cases.len() > 20);
        for c in cases {
            let color = crate::models::ColorMetadata::from_raw(
                c["matrix"].as_str(),
                c["primaries"].as_str(),
                None,
                c["range"].as_str(),
            );
            assert_eq!(
                preview_scale_filter(&color.swscale_input_opts()),
                c["filter"].as_str().unwrap(),
                "{c}"
            );
        }
    }

    #[test]
    fn test_field_order_note() {
        use crate::models::FieldOrder;
        let containers = [ContainerFormat::Mp4, ContainerFormat::Mov, ContainerFormat::Mkv, ContainerFormat::Avi];
        for codec in VideoCodec::ALL.iter().copied() {
            let kind = expected_field_order(codec);
            for container in containers {
                for order in [FieldOrder::TopFieldFirst, FieldOrder::BottomFieldFirst] {
                    let mut job = field_order_job(codec, container);
                    job.detected_field_order = Some(order);
                    let note = field_order_note(&job);
                    let expect = kind == ExpectFieldOrder::Nothing
                        || (kind == ExpectFieldOrder::TopOnly
                            && container == ContainerFormat::Avi
                            && codec != VideoCodec::FFV1);
                    assert_eq!(note.is_some(), expect, "{codec:?} {container:?}: {note:?}");
                    if let Some(n) = note {
                        assert!(n.contains(codec.display_name()), "{n}");
                    }
                    // Deinterlaced, or never interlaced: nothing to say.
                    job.processing_pipeline.as_mut().unwrap().deinterlace.enabled = true;
                    assert_eq!(field_order_note(&job), None, "{codec:?} {container:?}");
                    job.processing_pipeline.as_mut().unwrap().deinterlace.enabled = false;
                    job.detected_field_order = Some(FieldOrder::Progressive);
                    assert_eq!(field_order_note(&job), None, "{codec:?} {container:?}");
                }
            }
        }
    }

    /// A still-interlaced job at `w`x`h` in `pix_fmt`, with Crop & Resize as
    /// given (task #92).
    fn sized_field_order_job(
        codec: VideoCodec,
        h: i32,
        pix_fmt: &str,
        chroma: ChromaSubsampling,
        crop_resize: Option<crate::models::CropResizeParameters>,
    ) -> VideoJob {
        let mut job = field_order_job(codec, ContainerFormat::Mkv);
        job.detected_field_order = Some(crate::models::FieldOrder::TopFieldFirst);
        job.input_width = Some(720);
        job.input_height = Some(h);
        job.input_pixel_format = Some(pix_fmt.to_string());
        job.encoding_settings.chroma_subsampling = chroma;
        if let Some(cr) = crop_resize {
            job.processing_pipeline.as_mut().unwrap().crop_resize = cr;
        }
        job
    }

    /// x264 codes a still-interlaced picture as fields only where H.264 can:
    /// a 4:2:0 OUTPUT whose height is a multiple of 4 (or any 4:2:2 / 4:4:4
    /// output). libx264 refuses the rest ("height not divisible by 4"), and an
    /// interlaced stream's crop unit is 4 rows, so it is coded progressive
    /// (docs/reports/task-92-x264-interlaced-height-2-mod-4).
    #[test]
    fn x264_codes_interlaced_only_where_4_2_0_fields_fit() {
        use crate::models::CropResizeParameters;
        use ChromaSubsampling::{Original, Yuv420, Yuv422};
        let crop = |bottom| CropResizeParameters { enabled: true, crop_enabled: true, crop_bottom: bottom, ..Default::default() };
        let resize_to = |height| CropResizeParameters {
            enabled: true,
            resize_enabled: true,
            target_width: Some(720),
            target_height: Some(height),
            maintain_aspect: false,
            ..Default::default()
        };
        let canvas = |height| CropResizeParameters {
            enabled: true,
            pad_enabled: true,
            pad_width: Some(720),
            pad_height: Some(height),
            ..Default::default()
        };
        // (source height, pipe format, Color Format, Crop & Resize, MBAFF expected, output size)
        let cases: Vec<(i32, &str, ChromaSubsampling, Option<CropResizeParameters>, bool, (i32, i32))> = vec![
            (486, "yuv420p", Original, None, false, (720, 486)),
            (486, "yuv420p10le", Original, None, false, (720, 486)),
            (486, "yuv422p", Original, None, true, (720, 486)),
            (486, "yuv444p", Original, None, true, (720, 486)),
            (486, "yuv422p", Yuv420, None, false, (720, 486)),
            (486, "yuv420p", Yuv422, None, true, (720, 486)),
            (486, "yuv420p", Original, Some(crop(2)), true, (720, 484)),
            (486, "yuv420p", Original, Some(crop(6)), true, (720, 480)),
            // A still-interlaced 4:2:0 resize rounds its height to 4 (task #56).
            (480, "yuv420p", Original, Some(resize_to(486)), true, (720, 484)),
            (480, "yuv420p", Original, Some(canvas(486)), false, (720, 486)),
            (480, "yuv420p", Original, None, true, (720, 480)),
            (576, "yuv420p", Original, None, true, (720, 576)),
        ];
        for (h, pix_fmt, chroma, cr, mbaff, size) in cases {
            let what = format!("{h} {pix_fmt} {chroma:?} {cr:?}");
            let job = sized_field_order_job(VideoCodec::H264, h, pix_fmt, chroma, cr);
            assert_eq!(job.estimated_output_size(), Some(size), "{what}");
            let expected = if mbaff { FieldOrderSignal::X264Interlaced } else { FieldOrderSignal::None };
            assert_eq!(job.field_order_signal(), expected, "{what}");
            assert_eq!(job.h264_cannot_code_fields_at().is_some(), !mbaff, "{what}");
            let args = field_order_args(&job);
            let note = field_order_note(&job);
            if mbaff {
                assert_eq!(args.input, ["-top", "1"], "{what}");
                assert!(args.encoder.contains(&"+ildct".to_string()), "{what}");
                assert_eq!(note, None, "{what}");
            } else {
                assert_eq!(args, FieldOrderArgs::default(), "{what}: coded progressive, unflagged");
                let note = note.expect("the job log says why");
                assert!(note.contains("multiple of 4"), "{note}");
                assert!(note.contains(&format!("{}x{}", size.0, size.1)), "{note}");
                assert!(note.contains("crop 2 lines"), "{note}");
            }
        }

        // Size unknown: as before task #92.
        let mut job = sized_field_order_job(VideoCodec::H264, 486, "yuv420p", Original, None);
        job.input_height = None;
        assert_eq!(job.field_order_signal(), FieldOrderSignal::X264Interlaced);

        // The other codecs keep their own signal at 720x486 4:2:0: each was
        // measured to encode it.
        for codec in VideoCodec::ALL.iter().copied().filter(|&c| c != VideoCodec::H264) {
            let job = sized_field_order_job(codec, 486, "yuv420p", Original, None);
            assert_eq!(job.field_order_signal(), codec.field_order_signal(), "{codec:?}");
        }
    }

    /// The unflagged codecs' note suggests H.264 only where H.264 could keep
    /// the fields (task #92).
    #[test]
    fn the_field_order_note_suggests_h264_only_where_it_can_code_fields() {
        for codec in [VideoCodec::H265, VideoCodec::Av1, VideoCodec::H264Videotoolbox] {
            let d1 = sized_field_order_job(codec, 486, "yuv420p", ChromaSubsampling::Original, None);
            let note = field_order_note(&d1).expect("unflagged");
            assert!(!note.contains("H.264,"), "{codec:?}: {note}");
            assert!(note.contains("ProRes, v210 or FFV1"), "{note}");
            let sd = sized_field_order_job(codec, 480, "yuv420p", ChromaSubsampling::Original, None);
            assert!(field_order_note(&sd).expect("unflagged").contains("H.264, ProRes"), "{codec:?}");
        }
    }

    /// The real builder takes field order from the same helper, on the pipe.
    #[test]
    fn test_real_ffmpeg_builder_declares_field_order_on_the_pipe() {
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let body = &src[start..];
        let body = &body[..body.find("\n    }\n").expect("end of builder")];
        let helper = body.find("field_order_args(job)").expect("field order helper");
        let input = body.find("field_order.input").expect("input args");
        let pipe = body
            .find(r#"args.extend(["-i".to_string(), "-".to_string()]);"#)
            .expect("pipe input");
        assert!(helper < input && input < pipe, "-top belongs before -i -");
        assert!(body.contains("field_order.encoder"), "ProRes/x264 +ildct");
        assert!(body.contains("field_order_note(job)"), "the job log says when it cannot");
        assert!(body.contains("uses_faststart(settings.codec)"));
    }

    #[test]
    fn test_ffmpeg_args_nvenc_h264_quality() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H264Nvenc;
        job.encoding_settings.quality = 20;
        job.encoding_settings.encoder_preset = "p4".to_string();

        let args = build_ffmpeg_args_for_test(&job);

        let video_codec_idx = args.iter().position(|a| a == "-c:v");
        assert_eq!(args[video_codec_idx.unwrap() + 1], "h264_nvenc");

        // VBR constant quality mode (not constqp)
        let rc_idx = args.iter().position(|a| a == "-rc");
        assert!(rc_idx.is_some(), "NVENC should use -rc");
        assert_eq!(args[rc_idx.unwrap() + 1], "vbr");

        let cq_idx = args.iter().position(|a| a == "-cq");
        assert!(cq_idx.is_some(), "NVENC should use -cq");
        assert_eq!(args[cq_idx.unwrap() + 1], "20");

        // No bitrate ceiling
        let bv_idx = args.iter().position(|a| a == "-b:v");
        assert!(bv_idx.is_some(), "NVENC should use -b:v 0");
        assert_eq!(args[bv_idx.unwrap() + 1], "0");

        let preset_idx = args.iter().position(|a| a == "-preset");
        assert!(preset_idx.is_some(), "NVENC should have -preset");
        assert_eq!(args[preset_idx.unwrap() + 1], "p4");

        // HQ tuning and quality options
        assert!(args.contains(&"-tune".to_string()), "NVENC should have -tune");
        assert!(args.contains(&"hq".to_string()), "NVENC should use -tune hq");
        assert!(args.contains(&"-multipass".to_string()), "NVENC should have -multipass");
        assert!(args.contains(&"-spatial-aq".to_string()), "NVENC should have -spatial-aq");
        assert!(args.contains(&"-b_ref_mode".to_string()), "NVENC should have -b_ref_mode");

        // H.264 should have high profile
        assert!(args.contains(&"-profile:v".to_string()), "NVENC H.264 should have -profile:v");
        assert!(args.contains(&"high".to_string()), "NVENC H.264 should use high profile");

        // Should NOT have -crf
        assert!(!args.contains(&"-crf".to_string()), "NVENC should not use -crf");
    }

    #[test]
    fn test_ffmpeg_args_nvenc_hevc_no_profile() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H265Nvenc;
        job.encoding_settings.quality = 24;
        job.encoding_settings.encoder_preset = "p7".to_string();

        let args = build_ffmpeg_args_for_test(&job);

        let video_codec_idx = args.iter().position(|a| a == "-c:v");
        assert_eq!(args[video_codec_idx.unwrap() + 1], "hevc_nvenc");

        // HEVC NVENC should NOT have -profile:v high (that's H.264-specific)
        assert!(!args.contains(&"-profile:v".to_string()), "NVENC HEVC should not have -profile:v");

        // Should still have VBR quality mode
        let rc_idx = args.iter().position(|a| a == "-rc");
        assert_eq!(args[rc_idx.unwrap() + 1], "vbr");
    }

    #[test]
    fn test_ffmpeg_args_qsv_quality() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H264Qsv;
        job.encoding_settings.quality = 22;
        job.encoding_settings.encoder_preset = "medium".to_string();

        let args = build_ffmpeg_args_for_test(&job);

        let video_codec_idx = args.iter().position(|a| a == "-c:v");
        assert_eq!(args[video_codec_idx.unwrap() + 1], "h264_qsv");

        let gq_idx = args.iter().position(|a| a == "-global_quality");
        assert!(gq_idx.is_some(), "QSV should use -global_quality");
        assert_eq!(args[gq_idx.unwrap() + 1], "22");

        assert!(!args.contains(&"-crf".to_string()), "QSV should not use -crf");
    }

    #[test]
    fn test_ffmpeg_args_videotoolbox_quality() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H264Videotoolbox;
        job.encoding_settings.quality = 18;

        let args = build_ffmpeg_args_for_test(&job);

        let video_codec_idx = args.iter().position(|a| a == "-c:v");
        assert_eq!(args[video_codec_idx.unwrap() + 1], "h264_videotoolbox");

        // VideoToolbox quality control is arch-specific: constant-quality (-q:v)
        // on Apple Silicon, average bitrate (-b:v) on Intel (which has no qscale).
        #[cfg(target_arch = "aarch64")]
        {
            let qv_idx = args.iter().position(|a| a == "-q:v");
            assert!(qv_idx.is_some(), "Apple Silicon VideoToolbox should use -q:v");
            // CRF 18 -> (51-18)*100/51 = 64.7 -> 65
            let qv_value: i32 = args[qv_idx.unwrap() + 1].parse().unwrap();
            assert!(qv_value > 0 && qv_value <= 100, "VideoToolbox q:v should be 1-100, got {}", qv_value);
        }
        #[cfg(not(target_arch = "aarch64"))]
        {
            assert!(!args.contains(&"-q:v".to_string()),
                "Intel VideoToolbox must not use -q:v (qscale unsupported)");
            let bv_idx = args.iter().position(|a| a == "-b:v");
            assert!(bv_idx.is_some(), "Intel VideoToolbox should use -b:v");
            assert!(args[bv_idx.unwrap() + 1].ends_with('k'),
                "Intel VideoToolbox -b:v should be a kbps value, got {}", args[bv_idx.unwrap() + 1]);
        }

        assert!(!args.contains(&"-crf".to_string()), "VideoToolbox should not use -crf");
        assert!(!args.contains(&"-preset".to_string()), "VideoToolbox should not use -preset");
    }

    #[test]
    fn test_ffmpeg_args_amf_quality() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H264Amf;
        job.encoding_settings.quality = 20;
        job.encoding_settings.encoder_preset = "balanced".to_string();

        let args = build_ffmpeg_args_for_test(&job);

        let video_codec_idx = args.iter().position(|a| a == "-c:v");
        assert_eq!(args[video_codec_idx.unwrap() + 1], "h264_amf");

        let rc_idx = args.iter().position(|a| a == "-rc");
        assert!(rc_idx.is_some(), "AMF should use -rc");
        assert_eq!(args[rc_idx.unwrap() + 1], "cqp");

        let qp_i_idx = args.iter().position(|a| a == "-qp_i");
        assert!(qp_i_idx.is_some(), "AMF should use -qp_i");
        assert_eq!(args[qp_i_idx.unwrap() + 1], "20");

        let qp_p_idx = args.iter().position(|a| a == "-qp_p");
        assert!(qp_p_idx.is_some(), "AMF should use -qp_p");
        assert_eq!(args[qp_p_idx.unwrap() + 1], "20");

        let qp_b_idx = args.iter().position(|a| a == "-qp_b");
        assert!(qp_b_idx.is_some(), "AMF should pin -qp_b too (issue #51)");
        assert_eq!(args[qp_b_idx.unwrap() + 1], "20");

        let quality_idx = args.iter().position(|a| a == "-quality");
        assert!(quality_idx.is_some(), "AMF should use -quality");
        assert_eq!(args[quality_idx.unwrap() + 1], "balanced");

        assert!(!args.contains(&"-crf".to_string()), "AMF should not use -crf");
    }

    /// Issue #51: left to negotiate, a >8-bit source reaches AMF as p010 and
    /// 10-bit HEVC encode only exists on some AMD ASICs — elsewhere the runtime
    /// faults rather than failing cleanly. Pin the format both encoders always
    /// support.
    #[test]
    fn test_ffmpeg_args_amf_forces_nv12() {
        for codec in [VideoCodec::H264Amf, VideoCodec::H265Amf] {
            let mut job = create_test_job("output.mp4");
            job.encoding_settings.codec = codec;

            let args = build_ffmpeg_args_for_test(&job);

            let idx = args.iter().position(|a| a == "-pix_fmt");
            assert!(idx.is_some(), "{:?} should force a pixel format", codec);
            assert_eq!(args[idx.unwrap() + 1], "nv12", "codec {:?}", codec);
        }
    }

    /// A preset from another encoder family (a saved preset carrying x264's
    /// "medium", say) must not reach ffmpeg — it rejects the option and the
    /// whole encode fails. Each family falls back to its own default instead.
    #[test]
    fn test_ffmpeg_args_foreign_preset_falls_back() {
        let cases = [
            (VideoCodec::H264Amf, "-quality", "balanced"),
            (VideoCodec::H264Nvenc, "-preset", "p4"),
            (VideoCodec::H264Qsv, "-preset", "medium"),
        ];

        for (codec, flag, expected) in cases {
            let mut job = create_test_job("output.mp4");
            job.encoding_settings.codec = codec;
            // "placebo" is x264-only — meaningless to every hardware family.
            job.encoding_settings.encoder_preset = "placebo".to_string();

            let args = build_ffmpeg_args_for_test(&job);
            let idx = args.iter().position(|a| a == flag);
            assert!(idx.is_some(), "{:?} should pass {}", codec, flag);
            assert_eq!(args[idx.unwrap() + 1], expected, "codec {:?}", codec);
        }
    }

    /// A preset the encoder *does* accept passes through untouched.
    #[test]
    fn test_ffmpeg_args_valid_preset_preserved() {
        let mut job = create_test_job("output.mp4");
        job.encoding_settings.codec = VideoCodec::H265Amf;
        job.encoding_settings.encoder_preset = "speed".to_string();

        let args = build_ffmpeg_args_for_test(&job);
        let idx = args.iter().position(|a| a == "-quality").unwrap();
        assert_eq!(args[idx + 1], "speed");

        // Software x264 keeps its own vocabulary.
        let mut sw = create_test_job("output.mp4");
        sw.encoding_settings.codec = VideoCodec::H264;
        sw.encoding_settings.encoder_preset = "veryslow".to_string();
        let sw_args = build_ffmpeg_args_for_test(&sw);
        let sw_idx = sw_args.iter().position(|a| a == "-preset").unwrap();
        assert_eq!(sw_args[sw_idx + 1], "veryslow");
    }

    fn codecs(c: &[&str]) -> Vec<String> {
        c.iter().map(|s| s.to_string()).collect()
    }

    /// Issue #266: a Matroska output takes a source's subtitles from an input
    /// of their own, never the sound's input 1.
    #[test]
    fn matroska_subtitles_come_from_their_own_input() {
        let c = codecs(&["subrip", "hdmv_pgs_subtitle"]);
        let m = subtitle_mapping(SubtitleForm::Copy, Some(&c), 4, &[]);
        assert!(m.own_input);
        assert_eq!(m.args, ["-map", "4:s?", "-c:s", "copy"]);
        // The index is whatever the caller counted: it moves with the
        // restored track, the sound copy and the sound cut.
        for input in [3, 5, 6] {
            assert_eq!(subtitle_mapping(SubtitleForm::Copy, Some(&c), input, &[]).args[1], format!("{input}:s?"));
        }
    }

    /// No subtitle stream adds no input: the source is read twice only when
    /// it has subtitles.
    #[test]
    fn a_source_without_subtitles_adds_no_input() {
        for form in [SubtitleForm::Copy, SubtitleForm::MovText, SubtitleForm::None] {
            let m = subtitle_mapping(form, Some(&[]), 3, &[]);
            assert_eq!(m, SubtitleMapping { own_input: false, args: vec![], tags: vec![], kept: vec![] }, "{form:?}");
        }
    }

    /// A failed probe keeps Matroska's old copy from input 1 (a probe must
    /// not cost the user their subtitles) and maps none into MP4/MOV.
    #[test]
    fn a_failed_subtitle_probe_keeps_the_old_mapping() {
        let mkv = subtitle_mapping(SubtitleForm::Copy, None, 3, &[]);
        assert_eq!(mkv, SubtitleMapping { own_input: false, args: codecs(&["-map", "1:s?", "-c:s", "copy"]), tags: vec![], kept: vec![] });
        assert_eq!(subtitle_mapping(SubtitleForm::MovText, None, 3, &[]).args, Vec::<String>::new());
    }

    /// MP4/MOV take text subtitles only, as mov_text, from their own input;
    /// image subtitles alone map nothing and add no input; AVI takes none. A
    /// transcript to embed later changes nothing (task #185: it used to map
    /// none, so the transcript replaced the source's subtitles).
    #[test]
    fn mov_text_subtitles_come_from_their_own_input() {
        let c = codecs(&["hdmv_pgs_subtitle", "subrip", "ass"]);
        let m = subtitle_mapping(SubtitleForm::MovText, Some(&c), 3, &[]);
        assert!(m.own_input);
        assert_eq!(m.args, ["-map", "3:s:1", "-map", "3:s:2", "-c:s", "mov_text"]);
        let images = codecs(&["dvd_subtitle"]);
        assert!(!subtitle_mapping(SubtitleForm::MovText, Some(&images), 3, &[]).own_input);
        assert!(subtitle_mapping_probes(SubtitleForm::MovText));
        assert!(!subtitle_mapping_probes(SubtitleForm::None));
        assert!(subtitle_mapping(SubtitleForm::None, Some(&c), 3, &[]).args.is_empty());
    }

    /// The subtitle input is seeked exactly as input 1, so every cue keeps
    /// its time against the sound in a trimmed encode.
    #[test]
    fn the_subtitle_input_is_seeked_as_the_sound_input() {
        let mut job = create_test_job("/tmp/out.mkv");
        job.input_frame_rate = Some(25.0);
        job.start_frame = Some(125);
        job.end_frame = Some(500);
        let seek = source_audio_input_seek(&job, None);
        assert_eq!(seek, ["-ss", "5.000000"]);
        assert_eq!(subtitle_input_args(&job, &seek), ["-ss", "5.000000", "-i", "input.mp4"]);
        let untrimmed = create_test_job("/tmp/out.mkv");
        let seek = source_audio_input_seek(&untrimmed, None);
        assert_eq!(subtitle_input_args(&untrimmed, &seek), ["-i", "input.mp4"]);
    }

    #[test]
    fn input_count_counts_inputs() {
        let args = codecs(&["-f", "yuv4mpegpipe", "-i", "-", "-ss", "1", "-i", "a.mkv", "-map", "0:v"]);
        assert_eq!(input_count(&args), 2);
    }

    /// The real builder adds the subtitle input last, after every other
    /// input and before any output option, with input 1's own seek, and maps
    /// subtitles only through `subtitle_mapping`. And never
    /// `-max_interleave_delta 0`, which buffers the sound instead.
    /// Task #185: a seeked subtitle input gets the cue fix; an untrimmed job,
    /// or one with no subtitles, gets nothing.
    #[test]
    fn seeked_subtitles_are_set_to_the_in_point() {
        assert_eq!(seeked_subtitle_args(true, true), ["-bsf:s", SEEKED_SUBTITLE_BSF]);
        assert!(seeked_subtitle_args(true, false).is_empty());
        assert!(seeked_subtitle_args(false, true).is_empty());
        // One argument, its commas escaped for the filter list's parser.
        assert_eq!(SEEKED_SUBTITLE_BSF.matches("\\,").count(), 4);
        assert_eq!(SEEKED_SUBTITLE_BSF.matches(',').count(), 5);
    }

    #[test]
    fn the_builder_wires_the_subtitle_input_last() {
        let src = include_str!("pipeline_executor.rs").replace("\r\n", "\n");
        let start = src.find("fn build_ffmpeg_args(\n").expect("real builder");
        let end = start + src[start..].find("\n    }\n").expect("builder end");
        let body = &src[start..end];
        let cut = body.find("sound_cut_input_args(job").expect("cut input");
        let sub = body.find("subtitle_input_args(job, &source_seek)").expect("subtitle input");
        let progress = body.find("\"-progress\"").expect("progress");
        assert!(cut < sub && sub < progress);
        assert!(body.contains("args.extend(source_seek.iter().cloned());"));
        assert!(body.contains("args.extend(subtitles.args);"));
        assert!(!body.contains(":s?\""), "subtitles mapped outside subtitle_mapping");
        assert!(!src.contains(concat!("\"-max_", "interleave_delta\"")));
    }
}
