//! A cancelled encode's partial output whose sound runs past its picture
//! (task #157).
//!
//! On a cancel (task #148) the encoder is asked to stop (SIGINT; Ctrl+Break
//! on Windows) and the decoder and vspipe are killed. The picture input then
//! ends at once, and with no picture left to pace it ffmpeg's scheduler copies
//! a passthrough sound to the end of the source within milliseconds, before
//! its main loop acts on the signal. On Windows the worker has no console, so
//! Ctrl+Break never arrives at all. Either way the partial's sound can run
//! far past its picture (60 s of sound on 2 s of picture in the nightly).
//!
//! So after the encoder has finished the file, the worker measures each
//! stream's end and, when the sound outlasts the picture by more than
//! [`SOUND_OVERRUN_TOLERANCE`], copies every stream into a temporary file
//! that stops at the picture's end (`-t`) and renames it over the output. A
//! failure leaves the partial as it was, with a warning.

use std::collections::HashMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::Value;

/// How far the sound may end past the picture before the partial is remuxed:
/// more than a few audio packets, far less than the overrun a cancel causes.
pub const SOUND_OVERRUN_TOLERANCE: f64 = 0.5;

/// How long the probe of the partial may take.
pub const PROBE_LIMIT: Duration = Duration::from_secs(3);

/// How long the remux may take. With [`crate::pipeline_executor::PARTIAL_FINISH_GRACE`]
/// and [`PROBE_LIMIT`] it stays inside the app's cancel grace
/// (`_shutdownGrace`, 20 s; `cancel_shutdown_grace_test.dart`).
pub const REMUX_LIMIT: Duration = Duration::from_secs(5);

/// Where the picture and the sound of a file end, in seconds from the file's
/// start (the timeline a remux's output `-t` counts on).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct StreamEnds {
    pub picture: f64,
    pub sound: f64,
}

/// The ffprobe arguments [`stream_ends_from_probe`] reads.
pub fn probe_args(path: &str) -> Vec<String> {
    [
        "-v", "error",
        "-show_entries", "format=start_time:stream=codec_type,start_time,duration:stream_tags=DURATION",
        "-of", "json",
        path,
    ]
    .iter()
    .map(|s| s.to_string())
    .collect()
}

/// Each stream's end from ffprobe's answer to [`probe_args`]. A stream's
/// end is its start plus its duration (MP4, MOV, AVI), else its Matroska
/// `DURATION` tag, which is already an end on the file's timeline (a picture
/// delayed by 1 s and 5 s long says 6). `None` without a picture, a sound or
/// an end for either.
pub fn stream_ends_from_probe(json: &str) -> Option<StreamEnds> {
    let v: Value = serde_json::from_str(json).ok()?;
    let num = |x: Option<&Value>| x.and_then(|s| s.as_str()).and_then(|s| s.parse::<f64>().ok());
    let file_start = num(v.pointer("/format/start_time")).unwrap_or(0.0);
    let mut picture: Option<f64> = None;
    let mut sound: Option<f64> = None;
    for stream in v.get("streams")?.as_array()? {
        let start = num(stream.get("start_time"));
        let end = match (start, num(stream.get("duration"))) {
            (Some(s), Some(d)) => Some(s + d),
            _ => stream
                .pointer("/tags/DURATION")
                .and_then(|t| t.as_str())
                .and_then(parse_matroska_duration),
        };
        let Some(end) = end else { continue };
        let end = end - file_start;
        match stream.get("codec_type").and_then(|t| t.as_str()) {
            // The first picture is the encoded one; a cover image has no end.
            Some("video") if picture.is_none() => picture = Some(end),
            Some("audio") => sound = Some(sound.map_or(end, |s: f64| s.max(end))),
            _ => {}
        }
    }
    Some(StreamEnds { picture: picture?, sound: sound? })
}

/// Matroska's `DURATION` tag, `HH:MM:SS.nnnnnnnnn`, in seconds.
pub fn parse_matroska_duration(tag: &str) -> Option<f64> {
    let mut parts = tag.trim().split(':');
    let h: f64 = parts.next()?.parse().ok()?;
    let m: f64 = parts.next()?.parse().ok()?;
    let s: f64 = parts.next()?.parse().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some(h * 3600.0 + m * 60.0 + s)
}

/// Where to cut the partial's sound: the picture's end, when the sound runs
/// past it by more than [`SOUND_OVERRUN_TOLERANCE`]; else nothing to do.
pub fn sound_cut_at(ends: StreamEnds) -> Option<f64> {
    (ends.picture > 0.0 && ends.sound > ends.picture + SOUND_OVERRUN_TOLERANCE).then_some(ends.picture)
}

/// The remux: every stream copied, with the file's metadata and chapters,
/// stopped at `cut` (seconds from the file's start, rounded up to the
/// microsecond like a seek so the last picture stays), `+faststart` where the
/// encode used it.
pub fn remux_args(input: &str, output: &str, cut: f64, faststart: bool) -> Vec<String> {
    let mut args: Vec<String> = [
        "-v", "error", "-nostdin", "-i", input,
        "-map", "0", "-c", "copy", "-map_metadata", "0", "-map_chapters", "0",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    if faststart {
        args.extend(["-movflags".to_string(), "+faststart".to_string()]);
    }
    args.extend(["-t".to_string(), crate::source_decode::seek_arg(cut), "-y".to_string(), output.to_string()]);
    args
}

/// The temporary file the remux writes, beside the output (so the rename
/// stays on one volume) with the output's extension (so ffmpeg picks the
/// same muxer).
pub fn remux_temp_path(output: &Path) -> PathBuf {
    let stem = output.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    let name = match output.extension() {
        Some(ext) => format!(".{stem}.vapourbox-trim.{}", ext.to_string_lossy()),
        None => format!(".{stem}.vapourbox-trim"),
    };
    output.with_file_name(name)
}

/// What the trim did, for the job log.
#[derive(Debug, Clone, PartialEq)]
pub enum TrimOutcome {
    /// The sound ends with the picture already (or there is none).
    NotNeeded,
    /// The sound was cut at the picture's end (seconds); it ran to `sound`.
    Trimmed { picture: f64, sound: f64 },
    /// Something failed; the partial is as the encoder left it.
    Failed(String),
}

/// Cut a partial output's sound at its picture's end, if it runs past it.
pub fn trim_sound_to_picture(
    ffprobe: &Path,
    ffmpeg: &Path,
    env: &HashMap<String, String>,
    output: &Path,
    faststart: bool,
) -> TrimOutcome {
    let path = output.to_string_lossy().into_owned();
    let mut probe = Command::new(ffprobe);
    probe.args(probe_args(&path)).envs(env);
    let json = match run_bounded(probe, PROBE_LIMIT) {
        Ok((true, out)) => out,
        Ok((false, _)) => return TrimOutcome::Failed("ffprobe could not read it".to_string()),
        Err(e) => return TrimOutcome::Failed(e),
    };
    let Some(ends) = stream_ends_from_probe(&json) else {
        return TrimOutcome::NotNeeded;
    };
    let Some(cut) = sound_cut_at(ends) else {
        return TrimOutcome::NotNeeded;
    };
    let temp = remux_temp_path(output);
    let mut remux = Command::new(ffmpeg);
    remux.args(remux_args(&path, &temp.to_string_lossy(), cut, faststart)).envs(env);
    let failed = |why: String| {
        let _ = std::fs::remove_file(&temp);
        TrimOutcome::Failed(why)
    };
    match run_bounded(remux, REMUX_LIMIT) {
        Ok((true, _)) => {}
        Ok((false, _)) => return failed("ffmpeg could not copy it".to_string()),
        Err(e) => return failed(e),
    }
    if let Err(e) = std::fs::rename(&temp, output) {
        return failed(format!("could not replace it: {e}"));
    }
    TrimOutcome::Trimmed { picture: ends.picture, sound: ends.sound }
}

/// Run `command` for at most `limit`: whether it exited 0, and its stdout.
fn run_bounded(mut command: Command, limit: Duration) -> Result<(bool, String), String> {
    let mut child: Child = command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("could not start: {e}"))?;
    let mut stdout = child.stdout.take().ok_or("no stdout")?;
    let reader = thread::spawn(move || {
        let mut s = String::new();
        let _ = stdout.read_to_string(&mut s);
        s
    });
    let deadline = Instant::now() + limit;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("it took longer than {} s", limit.as_secs()));
            }
        }
    };
    let out = reader.join().unwrap_or_default();
    Ok((status.success(), out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ends_are_start_plus_duration_or_matroskas_end_tag() {
        // Measured on FFmpeg 9 outputs: a picture delayed 1 s, 5 s long, and
        // 20 s of sound.
        let mp4 = r#"{"streams":[{"codec_type":"video","start_time":"1.000000","duration":"5.000000"},
            {"codec_type":"audio","start_time":"0.000000","duration":"20.000000"}],
            "format":{"start_time":"0.000000"}}"#;
        assert_eq!(stream_ends_from_probe(mp4), Some(StreamEnds { picture: 6.0, sound: 20.0 }));
        let mkv = r#"{"streams":[{"codec_type":"video","start_time":"1.000000","tags":{"DURATION":"00:00:06.000000000"}},
            {"codec_type":"audio","start_time":"0.000000","tags":{"DURATION":"00:00:20.023000000"}}],
            "format":{"start_time":"0.000000"}}"#;
        assert_eq!(stream_ends_from_probe(mkv), Some(StreamEnds { picture: 6.0, sound: 20.023 }));
        // Measured from the file's start; the longest sound counts.
        let late = r#"{"streams":[{"codec_type":"video","start_time":"1.5","duration":"2"},
            {"codec_type":"audio","start_time":"1.0","duration":"3"},
            {"codec_type":"audio","start_time":"1.0","duration":"9"}],
            "format":{"start_time":"1.0"}}"#;
        assert_eq!(stream_ends_from_probe(late), Some(StreamEnds { picture: 2.5, sound: 9.0 }));
    }

    #[test]
    fn no_picture_no_sound_or_no_end_is_nothing_to_measure() {
        let silent = r#"{"streams":[{"codec_type":"video","start_time":"0","duration":"5"}],"format":{}}"#;
        assert_eq!(stream_ends_from_probe(silent), None);
        let unknown = r#"{"streams":[{"codec_type":"video","start_time":"0"},
            {"codec_type":"audio","start_time":"0","duration":"5"}],"format":{}}"#;
        assert_eq!(stream_ends_from_probe(unknown), None);
        assert_eq!(stream_ends_from_probe("not json"), None);
    }

    #[test]
    fn matroska_duration_tags_parse() {
        assert_eq!(parse_matroska_duration("00:00:06.000000000"), Some(6.0));
        assert_eq!(parse_matroska_duration("01:02:03.500000000"), Some(3723.5));
        assert_eq!(parse_matroska_duration("6.0"), None);
    }

    #[test]
    fn only_a_sound_past_the_tolerance_is_cut() {
        assert_eq!(sound_cut_at(StreamEnds { picture: 2.0, sound: 60.0 }), Some(2.0));
        assert_eq!(sound_cut_at(StreamEnds { picture: 2.0, sound: 2.0 + SOUND_OVERRUN_TOLERANCE }), None);
        assert_eq!(sound_cut_at(StreamEnds { picture: 2.0, sound: 1.0 }), None);
        assert_eq!(sound_cut_at(StreamEnds { picture: 0.0, sound: 60.0 }), None, "no picture: keep the file");
    }

    #[test]
    fn the_remux_copies_every_stream_to_the_picture_end() {
        let args = remux_args("/o/a.mp4", "/o/.a.vapourbox-trim.mp4", 2.0, true).join(" ");
        assert_eq!(
            args,
            "-v error -nostdin -i /o/a.mp4 -map 0 -c copy -map_metadata 0 -map_chapters 0 \
             -movflags +faststart -t 2.000000 -y /o/.a.vapourbox-trim.mp4"
        );
        let mkv = remux_args("/o/a.mkv", "/o/t.mkv", 1.0 / 3.0, false).join(" ");
        assert!(mkv.ends_with("-map_chapters 0 -t 0.333334 -y /o/t.mkv"), "{mkv}");
        assert!(!mkv.contains("faststart"));
    }

    #[test]
    fn the_temp_file_sits_beside_the_output_with_its_extension() {
        assert_eq!(remux_temp_path(Path::new("/o/clip.mov")), PathBuf::from("/o/.clip.vapourbox-trim.mov"));
        assert_eq!(remux_temp_path(Path::new("/o/clip")), PathBuf::from("/o/.clip.vapourbox-trim"));
    }

    #[test]
    fn the_partial_finishes_inside_the_apps_cancel_grace() {
        // _shutdownGrace in worker_manager.dart (cancel_shutdown_grace_test.dart).
        const APP_GRACE: Duration = Duration::from_secs(20);
        let worst = crate::pipeline_executor::PARTIAL_FINISH_GRACE + PROBE_LIMIT + REMUX_LIMIT;
        assert!(worst < APP_GRACE, "{worst:?}");
    }
}
