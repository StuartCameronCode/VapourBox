//! Subtitle generation using whisper.cpp CLI.

use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

use anyhow::{bail, Context, Result};

use crate::comment_metadata::{self, CommentFile};
use crate::dependency_locator::DependencyLocator;
use crate::models::{LogLevel, ProgressInfo, SubtitleOutput, SubtitleSettings};
use crate::progress_reporter::ProgressReporter;
use crate::source_decode::SoundSeek;

/// Generates subtitles from video audio using whisper.cpp.
pub struct SubtitleGenerator {
    reporter: ProgressReporter,
    deps: DependencyLocator,
}

impl SubtitleGenerator {
    pub fn new(reporter: ProgressReporter, deps: DependencyLocator) -> Self {
        Self { reporter, deps }
    }

    /// Generate subtitles for the given video file.
    ///
    /// When `output_path` is provided (subtitle-only mode), embedding creates
    /// a new file at that path instead of modifying the source video.
    /// The SRT file is also placed next to the output path.
    ///
    /// Returns the path to the generated .srt file, if any.
    pub fn generate<F>(
        &self,
        video_path: &str,
        settings: &SubtitleSettings,
        on_cancel: F,
        output_path: Option<&str>,
    ) -> Result<Option<PathBuf>>
    where
        F: Fn() -> bool,
    {
        let video = Path::new(video_path);
        if !video.exists() {
            bail!("Video file not found: {}", video_path);
        }

        // Check if video has an audio track
        if !self.has_audio_track(video_path)? {
            self.reporter.send_log(
                LogLevel::Warning,
                "No audio track found — skipping subtitle generation",
            );
            return Ok(None);
        }

        let whisper_path = self.deps.whisper_path()?;
        let model_path = self.deps.whisper_model_path(&settings.model)?;

        // 1. Extract audio to 16kHz mono WAV
        self.reporter
            .send_log(LogLevel::Info, "Extracting audio for subtitle generation...");
        let temp_wav = self.extract_audio(video_path, &on_cancel)?;
        if on_cancel() {
            let _ = std::fs::remove_file(&temp_wav);
            return Ok(None);
        }

        // Determine the target path for SRT and embed operations.
        // In subtitle-only mode (output_path provided), place outputs relative
        // to the output path to avoid modifying the user's source video.
        let target_video = output_path.unwrap_or(video_path);
        let target = Path::new(target_video);

        // 2. Run whisper-cli — SRT is written next to the target video
        self.reporter
            .send_log(LogLevel::Info, "Running Whisper speech recognition...");
        let srt_path = self.run_whisper(
            &whisper_path,
            &model_path,
            &temp_wav,
            &target.with_extension("srt"),
            settings,
            &on_cancel,
        );

        // 3. Clean up temp WAV
        let _ = std::fs::remove_file(&temp_wav);

        let srt_path = srt_path?;
        if on_cancel() {
            let _ = std::fs::remove_file(&srt_path);
            return Ok(None);
        }

        // Check if SRT is empty
        let srt_content =
            std::fs::read_to_string(&srt_path).unwrap_or_default();
        if srt_content.trim().is_empty() {
            self.reporter.send_log(
                LogLevel::Warning,
                "Whisper produced empty transcription — no subtitles generated",
            );
            let _ = std::fs::remove_file(&srt_path);
            return Ok(None);
        }

        // 4. Handle output mode
        match settings.output {
            // Whisper runs AFTER the encode, so its output cannot be burnt in
            // on this pass — the encoder has already finished. Burn-in is
            // therefore only offered for a user-supplied file, handled in
            // pipeline_executor; here these modes fall back to the sidecar so
            // the transcription is not thrown away.
            SubtitleOutput::BurnIn | SubtitleOutput::BurnInAndSrt => {
                self.reporter.send_log(
                    LogLevel::Info,
                    &format!(
                        "Subtitles saved to: {} (burn-in applies to a supplied \
                         subtitle file; transcription runs after the encode)",
                        srt_path.display()
                    ),
                );
                Ok(Some(srt_path))
            }
            SubtitleOutput::SrtFile => {
                self.reporter.send_log(
                    LogLevel::Info,
                    &format!("Subtitles saved to: {}", srt_path.display()),
                );
                Ok(Some(srt_path))
            }
            SubtitleOutput::Embed => {
                // In subtitle-only mode, remux input → output with subtitles.
                // In post-encode mode, modify the output file in place.
                self.embed_subtitles(video_path, &srt_path, target, &on_cancel)?;
                let _ = std::fs::remove_file(&srt_path);
                Ok(None)
            }
            SubtitleOutput::Both => {
                self.embed_subtitles(video_path, &srt_path, target, &on_cancel)?;
                self.reporter.send_log(
                    LogLevel::Info,
                    &format!("Subtitles saved to: {}", srt_path.display()),
                );
                Ok(Some(srt_path))
            }
        }
    }

    /// Transcribe to an SRT and stop there — no muxing, no output-mode
    /// handling.
    ///
    /// This is what runs *before* the encode, so burn-in has something to draw.
    /// `window` is the span of the source's sound the encode carries.
    pub fn transcribe<F>(
        &self,
        video_path: &str,
        settings: &SubtitleSettings,
        window: Option<AudioWindow>,
        srt_path: &Path,
        on_cancel: F,
    ) -> Result<Option<PathBuf>>
    where
        F: Fn() -> bool,
    {
        if !Path::new(video_path).exists() {
            bail!("Video file not found: {}", video_path);
        }
        if !self.has_audio_track(video_path)? {
            self.reporter.send_log(
                LogLevel::Warning,
                "No audio track found — skipping subtitle generation",
            );
            return Ok(None);
        }

        let whisper_path = self.deps.whisper_path()?;
        let model_path = self.deps.whisper_model_path(&settings.model)?;

        self.reporter
            .send_log(LogLevel::Info, "Extracting audio for subtitle generation...");
        let temp_wav = self.extract_audio_range(video_path, window, &on_cancel)?;
        if on_cancel() {
            let _ = std::fs::remove_file(&temp_wav);
            return Ok(None);
        }

        let result = self.run_whisper(
            &whisper_path,
            &model_path,
            &temp_wav,
            srt_path,
            settings,
            &on_cancel,
        );
        let _ = std::fs::remove_file(&temp_wav);
        result?;

        if !srt_path.exists() {
            bail!("whisper produced no subtitle file at {}", srt_path.display());
        }
        Ok(Some(srt_path.to_path_buf()))
    }

    /// Multiplex an existing SRT into a finished video as a subtitle track.
    pub fn mux<F>(&self, video: &Path, srt_path: &Path, on_cancel: F) -> Result<()>
    where
        F: Fn() -> bool,
    {
        self.embed_subtitles(&video.to_string_lossy(), srt_path, video, &on_cancel)
    }

    /// How many subtitle streams `video_path` has; `None` when ffprobe fails.
    fn subtitle_stream_count(&self, video_path: &str) -> Option<u32> {
        let ffprobe_path = self.deps.ffprobe_path().ok()?;
        let output = Command::new(&ffprobe_path)
            .args(["-v", "quiet", "-select_streams", "s", "-show_entries", "stream=index", "-of", "csv=p=0", video_path])
            .envs(self.deps.build_environment())
            .output()
            .ok()?;
        output
            .status
            .success()
            .then(|| String::from_utf8_lossy(&output.stdout).lines().filter(|l| !l.trim().is_empty()).count() as u32)
    }

    fn has_audio_track(&self, video_path: &str) -> Result<bool> {
        let ffprobe_path = self.deps.ffprobe_path()?;
        let env = self.deps.build_environment();

        let output = Command::new(&ffprobe_path)
            .args([
                "-v",
                "quiet",
                "-select_streams",
                "a",
                "-show_entries",
                "stream=codec_type",
                "-of",
                "csv=p=0",
                video_path,
            ])
            .envs(&env)
            .output()
            .context("Failed to run ffprobe")?;

        Ok(!output.stdout.is_empty())
    }

    /// Extract audio from video to 16kHz mono WAV.
    fn extract_audio<F>(&self, video_path: &str, on_cancel: &F) -> Result<PathBuf>
    where
        F: Fn() -> bool,
    {
        self.extract_audio_range(video_path, None, on_cancel)
    }

    /// Extract 16 kHz mono WAV, optionally only a `(start, duration)` window.
    ///
    /// The window matters when transcribing the *source* rather than the
    /// finished file. The encoder seeks the audio input to the trim point, so
    /// the output's audio starts there — a transcript of the whole source would
    /// be offset by exactly the trimmed-off head, and every cue would land
    /// early. Nothing else in the pipeline retimes audio: IVTC and frame-rate
    /// conversion change the video timeline only, and the audio keeps its
    /// original duration, so trim is the one correction needed.
    fn extract_audio_range<F>(
        &self,
        video_path: &str,
        window: Option<AudioWindow>,
        on_cancel: &F,
    ) -> Result<PathBuf>
    where
        F: Fn() -> bool,
    {
        let ffmpeg_path = self.deps.ffmpeg_path()?;
        let env = self.deps.build_environment();

        let video = Path::new(video_path);
        let temp_wav = video.with_extension("whisper.wav");
        let args = extract_audio_args(video_path, window, &temp_wav);

        let mut child = Command::new(&ffmpeg_path)
            .args(&args)
            .envs(&env)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .context("Failed to start ffmpeg for audio extraction")?;

        // Wait with cancellation polling
        loop {
            if on_cancel() {
                let _ = child.kill();
                let _ = std::fs::remove_file(&temp_wav);
                bail!("Cancelled during audio extraction");
            }
            match child.try_wait()? {
                Some(status) => {
                    if !status.success() {
                        bail!("ffmpeg audio extraction failed with exit code: {}", status);
                    }
                    break;
                }
                None => thread::sleep(Duration::from_millis(500)),
            }
        }

        Ok(temp_wav)
    }

    /// Run whisper-cli and produce an SRT file.
    fn run_whisper<F>(
        &self,
        whisper_path: &Path,
        model_path: &Path,
        wav_path: &Path,
        srt_path: &Path,
        settings: &SubtitleSettings,
        on_cancel: &F,
    ) -> Result<PathBuf>
    where
        F: Fn() -> bool,
    {
        let srt_path = srt_path.to_path_buf();

        // whisper-cli appends .srt to -of when --output-srt is used, so the
        // base is the target with its extension stripped.
        let output_base = srt_path.with_extension("");

        let mut args = vec![
            "-m".to_string(),
            model_path.to_string_lossy().to_string(),
            "-f".to_string(),
            wav_path.to_string_lossy().to_string(),
            "--output-srt".to_string(),
            "--print-progress".to_string(),
            "-of".to_string(),
            output_base.to_string_lossy().to_string(),
        ];

        // Add language hint
        if let Some(ref lang) = settings.language {
            if lang != "auto" {
                args.push("-l".to_string());
                args.push(lang.clone());
            }
        }

        let mut child = Command::new(whisper_path)
            .args(&args)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .context("Failed to start whisper-cli")?;

        // Parse stderr for progress updates
        if let Some(stderr) = child.stderr.take() {
            let reporter = self.reporter.clone();
            thread::spawn(move || {
                let reader = BufReader::new(stderr);
                for line in reader.lines().map_while(Result::ok) {
                    // whisper.cpp outputs "whisper_full_with_state: progress = XX%"
                    if line.contains("progress =") {
                        if let Some(pct_str) = line.split("progress =").nth(1) {
                            let pct_str = pct_str.trim().trim_end_matches('%').trim();
                            reporter.send_log(
                                LogLevel::Info,
                                &format!("Whisper progress: {}%", pct_str),
                            );
                            if let Ok(pct) = pct_str.parse::<i32>() {
                                reporter.send_progress_phase(
                                    &ProgressInfo::new(pct, 100, 0.0, 0.0),
                                    "subtitles",
                                );
                            }
                        }
                    }
                }
            });
        }

        // Wait with cancellation polling
        loop {
            if on_cancel() {
                let _ = child.kill();
                let _ = std::fs::remove_file(&srt_path);
                bail!("Cancelled during subtitle generation");
            }
            match child.try_wait()? {
                Some(status) => {
                    if !status.success() {
                        bail!("whisper-cli failed with exit code: {}", status);
                    }
                    break;
                }
                None => thread::sleep(Duration::from_millis(500)),
            }
        }

        if !srt_path.exists() {
            bail!("whisper-cli did not produce SRT output at {}", srt_path.display());
        }

        Ok(srt_path)
    }

    /// Embed subtitles into video container via ffmpeg remux.
    ///
    /// `source_video` is the video to read from.
    /// `target_video` is where the result is written. When source == target,
    /// a temp file is used and the original is replaced (post-encode mode).
    /// When they differ (subtitle-only mode), the result is written directly
    /// to the target without modifying the source.
    fn embed_subtitles<F>(
        &self,
        source_video: &str,
        srt_path: &Path,
        target_video: &Path,
        on_cancel: &F,
    ) -> Result<()>
    where
        F: Fn() -> bool,
    {
        let ffmpeg_path = self.deps.ffmpeg_path()?;
        let env = self.deps.build_environment();

        // Determine subtitle codec based on target container
        let extension = target_video
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_lowercase();

        let sub_codec = match extension.as_str() {
            "mp4" | "mov" | "m4v" => "mov_text",
            "mkv" | "mka" | "webm" => "srt",
            _ => {
                self.reporter.send_log(
                    LogLevel::Warning,
                    &format!(
                        "Container '{}' may not support embedded subtitles — falling back to SRT file",
                        extension
                    ),
                );
                return Ok(());
            }
        };

        self.reporter.send_log(LogLevel::Info, "Embedding subtitles into video...");
        // Signal indeterminate embedding phase (totalFrames=0 means indeterminate)
        self.reporter.send_progress_phase(
            &ProgressInfo::new(0, 0, 0.0, 0.0),
            "embedding",
        );

        let source = Path::new(source_video);
        let in_place = source == target_video;

        // When modifying in place, write to a temp file then rename.
        // When writing to a new file, write directly to the target.
        let output_path = if in_place {
            let orig_ext = target_video.extension().unwrap_or_default().to_string_lossy();
            target_video.with_extension(format!("tmp_sub_embed.{}", orig_ext))
        } else {
            target_video.to_path_buf()
        };
        let output_str = output_path.to_string_lossy().to_string();

        // Build comment metadata, preserving any existing comment from source.
        // It goes in a file, input 2: as an argument a long comment overflows
        // Windows' command line (issue #138). Its mapping comes first, so the
        // source's other global tags (input 0) fill in around the comment.
        let existing_comment = self.deps.ffprobe_path().ok().and_then(|ffprobe| {
            comment_metadata::probe(&ffprobe, &env, source_video)
        });
        let comment_file = CommentFile::write(
            &format!("subs_{}", std::process::id()),
            &comment_metadata::output_comment(existing_comment.as_deref()),
        )?;

        // Every stream the video has is kept (task #185): without maps ffmpeg
        // kept one audio and one subtitle stream.
        let existing = self.subtitle_stream_count(source_video);
        let mut child = Command::new(&ffmpeg_path)
            .args(["-i", source_video, "-i", &srt_path.to_string_lossy()])
            .args(comment_file.input_args())
            .args(CommentFile::map_args(2))
            .args(["-map_metadata:g", "0"])
            .args(mux_stream_args(existing, sub_codec))
            .args(["-y", &output_str])
            .envs(&env)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .context("Failed to start ffmpeg for subtitle embedding")?;

        // Wait with cancellation polling, sending periodic heartbeats
        let mut heartbeat_counter = 0u32;
        loop {
            if on_cancel() {
                let _ = child.kill();
                let _ = std::fs::remove_file(&output_path);
                bail!("Cancelled during subtitle embedding");
            }
            match child.try_wait()? {
                Some(status) => {
                    if !status.success() {
                        let _ = std::fs::remove_file(&output_path);
                        bail!("ffmpeg subtitle embedding failed with exit code: {}", status);
                    }
                    break;
                }
                None => {
                    thread::sleep(Duration::from_millis(500));
                    heartbeat_counter += 1;
                    // Send heartbeat every ~2s to keep UI alive
                    if heartbeat_counter % 4 == 0 {
                        self.reporter.send_progress_phase(
                            &ProgressInfo::new(0, 0, 0.0, 0.0),
                            "embedding",
                        );
                    }
                }
            }
        }

        // If in-place, replace original with embedded version
        if in_place {
            std::fs::rename(&output_path, target_video)
                .context("Failed to replace video with subtitle-embedded version")?;
        }

        self.reporter
            .send_log(LogLevel::Info, "Subtitles embedded into video");
        Ok(())
    }
}

/// The subtitle mux's maps and codecs: every video, audio and subtitle
/// stream of the video (input 0) copied, then the transcript (input 1) as
/// `sub_codec` after the `existing` subtitle streams, so a copied PGS track
/// is never re-encoded as text and no track is lost (task #185: without
/// maps, ffmpeg kept one audio and one subtitle stream). When the count is
/// unknown (a failed probe), every subtitle stream gets `sub_codec`, as
/// before.
pub fn mux_stream_args(existing: Option<u32>, sub_codec: &str) -> Vec<String> {
    let mut args: Vec<String> = ["-map", "0:v", "-map", "0:a?", "-map", "0:s?", "-map", "1:0", "-c", "copy"]
        .iter()
        .map(|a| a.to_string())
        .collect();
    match existing {
        Some(n) => args.extend([format!("-c:s:{n}"), sub_codec.to_string()]),
        None => args.extend(["-c:s".to_string(), sub_codec.to_string()]),
    }
    args
}

/// The span of the source's sound to transcribe: where it starts and how a
/// decode reaches it (`VideoJob::sound_seek`), and how long it is (`None` to
/// the end).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AudioWindow {
    pub seek: SoundSeek,
    pub duration: Option<f64>,
    /// The sound starts after the window's start (`VideoJob::late_sound_secs`,
    /// task #162): the WAV, which has no timestamps, is padded with silence
    /// to its place ([`LATE_START_PAD`]), or every cue would come early by
    /// the gap.
    pub pad_late_start: bool,
    /// The source audio stream to hear (`a:N`), when Track selection leaves
    /// one out (task #185): the first one the output keeps. `None`: ffmpeg's
    /// own choice, as before.
    pub stream: Option<u32>,
}

/// The extraction's filter for [`AudioWindow::pad_late_start`]: the sound's
/// first sample put at the window's start, silence before it. After an input
/// seek the timestamps count from the seek; after a skip (an output `-ss`,
/// applied after the filter) from the container's start: either way the pad
/// lands the sound where the output has it.
pub const LATE_START_PAD: &str = "aresample=first_pts=0";

/// The ffmpeg arguments that write `window` of `video_path`'s sound to
/// `wav` as 16 kHz mono. An input seek goes before `-i`, so the discarded
/// head is not decoded; rule 9's skip (a delayed AVI near its start, where an
/// input seek fails) goes after it, decoding under half a second more.
fn extract_audio_args(video_path: &str, window: Option<AudioWindow>, wav: &Path) -> Vec<String> {
    let mut args: Vec<String> = Vec::new();
    let seek = window.map_or(SoundSeek::None, |w| w.seek);
    if let SoundSeek::Input(start) = seek {
        args.extend(["-ss".to_string(), format!("{start:.6}")]);
    }
    args.extend(["-i".to_string(), video_path.to_string()]);
    if let SoundSeek::Skip(start) = seek {
        args.extend(["-ss".to_string(), format!("{start:.6}")]);
    }
    if let Some(k) = window.and_then(|w| w.stream) {
        args.extend(["-map".to_string(), format!("0:a:{k}")]);
    }
    if window.is_some_and(|w| w.pad_late_start) {
        args.extend(["-af".to_string(), LATE_START_PAD.to_string()]);
    }
    if let Some(duration) = window.and_then(|w| w.duration).filter(|d| *d > 0.0) {
        args.extend(["-t".to_string(), format!("{duration:.6}")]);
    }
    args.extend([
        "-ar".to_string(),
        "16000".to_string(),
        "-ac".to_string(),
        "1".to_string(),
        "-vn".to_string(),
        "-y".to_string(),
        wav.to_string_lossy().to_string(),
    ]);
    args
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Task #185: the transcript hears the first kept stream.
    #[test]
    fn a_chosen_stream_is_mapped() {
        let a = args(Some(AudioWindow { seek: SoundSeek::None, duration: None, pad_late_start: false, stream: Some(2) }));
        assert_eq!(a[..4], ["-i", "in.avi", "-map", "0:a:2"]);
    }

    /// Task #185: the mux keeps every stream and names the codec of the new
    /// subtitle stream only.
    #[test]
    fn the_mux_keeps_every_stream() {
        let a = mux_stream_args(Some(2), "srt").join(" ");
        assert_eq!(a, "-map 0:v -map 0:a? -map 0:s? -map 1:0 -c copy -c:s:2 srt");
        assert_eq!(mux_stream_args(Some(0), "mov_text").last().unwrap(), "mov_text");
        assert!(mux_stream_args(Some(0), "mov_text").contains(&"-c:s:0".to_string()));
        assert!(mux_stream_args(None, "srt").join(" ").ends_with("-c copy -c:s srt"));
    }

    fn args(window: Option<AudioWindow>) -> Vec<String> {
        extract_audio_args("in.avi", window, Path::new("out.wav"))
    }

    #[test]
    fn the_whole_track_has_no_seek() {
        assert_eq!(args(None)[..2], ["-i", "in.avi"]);
        assert!(!args(None).contains(&"-ss".to_string()));
    }

    #[test]
    fn an_input_seek_goes_before_the_input() {
        let a = args(Some(AudioWindow { seek: SoundSeek::Input(1.5), duration: Some(2.0), pad_late_start: false, stream: None }));
        assert!(!a.contains(&"-map".to_string()), "no map unless Track selection picks a stream");
        assert_eq!(a[..6], ["-ss", "1.500000", "-i", "in.avi", "-t", "2.000000"]);
    }

    #[test]
    fn a_skip_goes_after_the_input() {
        // Rule 9: a delayed AVI trimmed at frame 2.
        let a = args(Some(AudioWindow { seek: SoundSeek::Skip(0.066733), duration: Some(2.0), pad_late_start: false, stream: None }));
        assert_eq!(a[..6], ["-i", "in.avi", "-ss", "0.066733", "-t", "2.000000"]);
    }

    /// Task #162: a sound that starts after the window is padded to its
    /// place, after any seek; nothing else gets a filter.
    #[test]
    fn a_late_sound_is_padded_to_its_place() {
        let a = args(Some(AudioWindow { seek: SoundSeek::None, duration: None, pad_late_start: true, stream: None }));
        assert_eq!(a[..4], ["-i", "in.avi", "-af", LATE_START_PAD]);
        let a = args(Some(AudioWindow { seek: SoundSeek::Input(0.08), duration: Some(2.0), pad_late_start: true, stream: None }));
        assert_eq!(a[..8], ["-ss", "0.080000", "-i", "in.avi", "-af", LATE_START_PAD, "-t", "2.000000"]);
        for seek in [SoundSeek::None, SoundSeek::Input(1.5), SoundSeek::Skip(0.06)] {
            let a = args(Some(AudioWindow { seek, duration: Some(2.0), pad_late_start: false, stream: None }));
            assert!(!a.contains(&"-af".to_string()), "{a:?}");
        }
    }
}
