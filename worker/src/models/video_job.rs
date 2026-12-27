//! Video job configuration and encoding settings.

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use super::{QTGMCParameters, ProcessingPipeline, ColorMetadata};

/// Represents a complete video processing job.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VideoJob {
    /// Unique job identifier
    pub id: Uuid,

    /// Input video file path
    pub input_path: String,

    /// Output video file path
    pub output_path: String,

    /// Legacy QTGMC deinterlacing parameters (for backwards compatibility)
    pub qtgmc_parameters: QTGMCParameters,

    /// Full processing pipeline (new multi-pass system)
    #[serde(skip_serializing_if = "Option::is_none")]
    pub processing_pipeline: Option<ProcessingPipeline>,

    /// FFmpeg encoding settings
    pub encoding_settings: EncodingSettings,

    /// Detected field order from input video
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detected_field_order: Option<FieldOrder>,

    /// Total frame count of input video
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_frames: Option<i32>,

    /// Input video frame rate
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_frame_rate: Option<f64>,

    /// Start frame for partial export (inclusive). None means start from beginning.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub start_frame: Option<i32>,

    /// End frame for partial export (inclusive). None means export to end.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub end_frame: Option<i32>,

    /// Subtitle generation settings (runs post-encode).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subtitle_settings: Option<SubtitleSettings>,

    /// When true, skip video processing and only generate subtitles from input.
    #[serde(default)]
    pub subtitle_only: bool,

    /// Input sample aspect ratio (e.g. "10:11"). None means 1:1 (square pixels).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_sar: Option<String>,

    /// Input video width in pixels (for pipe source).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_width: Option<i32>,

    /// Input video height in pixels (for pipe source).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_height: Option<i32>,

    /// Input pixel format string (e.g. "yuv420p", "yuv422p"). For pipe source.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_pixel_format: Option<String>,

    /// Source colour tags, read from ffprobe and re-declared on the output.
    /// The Y4M pipe strips them exactly as it strips SAR, so without these the
    /// output is untagged and every player reads it as BT.601 limited.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_color_matrix: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_color_primaries: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_color_transfer: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_color_range: Option<String>,

    /// A subtitle file to burn into the picture. Separate from the Whisper
    /// path: transcription currently runs *after* the encode, so its output
    /// cannot reach the encoder. A user-supplied file has no such problem.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub burn_in_subtitle_path: Option<String>,

    /// Per-video pitch factor file for the Stabilize pass in `file` mode
    /// (issue #150). Lives on the job, not in the pipeline, because pipelines
    /// are saved into presets that apply to every video in the queue, and a
    /// factor log belongs to exactly one film.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pitch_factors_path: Option<String>,

    /// How long the encode may make no frame progress before it is failed
    /// rather than left hanging (issue #314, Settings -> General -> Stalled
    /// Jobs). `None`: the worker's default (600 s); `Some(0)`: never give
    /// up; `Some(n)`: n seconds. Per machine, so on the job and never in
    /// `EncodingSettings` (which presets carry). `VAPOURBOX_STALL_TIMEOUT_SECS`
    /// overrides it (`pipeline_executor::resolve_stall_timeout`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stall_timeout_secs: Option<u64>,

    /// Seconds from the container's start to the video's first picture
    /// (`source_decode::video_start_from_probe`). Non-zero when the audio
    /// starts first, as on broadcast captures. Every seek adds it, and the
    /// output keeps the gap, except in AVI (see `output_video_delay`). Filled by the worker
    /// when the job omits it; `None` and 0 both mean "no gap".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_start_offset: Option<f64>,

    /// How the decoders seek an MPEG-TS/PS source, which has no keyframe
    /// index (`source_decode::seek_plan_from_probe`, issue #169): a GOP early,
    /// then a trim to the frame. `None` for every other format, which seeks
    /// as it always did. Filled by the worker when the job omits it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seek_plan: Option<crate::source_decode::SeekPlan>,

    /// The constant-rate grid every decoder places the source's frames on
    /// (`source_decode::grid_from_probe`, rule 8, issue #174): the stream's
    /// exact rate and its first picture. `None` (the decoders keep their old
    /// arguments) when the probe failed or the source's packets lack
    /// timestamps. Filled by the worker when the job omits it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_grid: Option<crate::source_decode::SourceGrid>,

    /// Frames late the decoder stamps every picture of an AVI that stores
    /// decode-order timestamps (`source_decode::decoder_delay_from_probe`,
    /// issue #173): 1 for MPEG-2 and MPEG-4 ASP, 2 for H.264 with B-frames.
    /// Every seek adds it; nothing else does. Filled by the worker when the
    /// job omits it; `None` and 0 both mean none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub decoder_delay_frames: Option<u32>,
    /// Whether the app has scanned `input_path` for timestamp resets
    /// (`source_continuity`, task #21) and, finding one, sent the continuous
    /// copy instead. A job without it (hand-written) is scanned by the worker,
    /// which only warns: its frame numbers were chosen against whatever
    /// timeline its author saw, so the worker never changes it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub continuity_checked: bool,

    /// Whether the source has an audio stream, probed by the worker only when
    /// the video starts late (from the source model's audio streams). `None` means
    /// unknown and is treated as yes. Not on the wire.
    #[serde(skip)]
    pub source_has_audio: Option<bool>,

    /// Everything probed about the source (`source_model`, task #50): sent
    /// by the app with every job, or given by file with `--source`. The
    /// worker probes it only when a job carries none, and fills the flat
    /// fields above from it ([`Self::apply_source_model`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<crate::source_model::SourceModel>,

    /// A timed preview (task #169): the app's Preview button encodes a few
    /// seconds through the real pipeline for its player window. The worker
    /// alone turns this into the overrides (`apply_preview_clip_settings`,
    /// `apply_preview_clip_format`): x264 in a Matroska file a player can read
    /// while it is written, AAC sound, no subtitles, and the original stacked
    /// to the left of the processed picture (`{{#PREVIEW_CLIP}}`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub preview_clip: bool,

    /// The codec the real output uses, kept by
    /// [`Self::apply_preview_clip_settings`] before it switches a preview
    /// clip to x264, so the clip's colour format is the one that codec would
    /// deliver (ProRes's and v210's fixed formats, AV1's 4:2:0).
    #[serde(skip)]
    pub preview_delivered_codec: Option<VideoCodec>,

    /// Source audio streams (type-relative, `a:N`) the output leaves out
    /// (Track selection, task #185). Per video, never per preset, like
    /// `pitch_factors_path`. Empty: every stream, as before.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub dropped_audio_streams: Vec<u32>,

    /// Source subtitle streams (`s:N`) the output leaves out (task #185).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub dropped_subtitle_streams: Vec<u32>,

    /// Per audio stream, Copy (`passthrough`) or Convert where it differs
    /// from `encoding_settings.audio_mode` (task #185, issue #293). After
    /// [`Self::apply_track_selection`] it is empty unless the carried streams
    /// really mix the two, so every uniform job keeps its arguments.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub audio_stream_modes: Vec<AudioStreamMode>,

    /// This video's burnt-in subtitles, where they differ from Output →
    /// Subtitles' choice (Track selection, task #185): `generated`, `s:N`
    /// (source subtitle stream N) or `none`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub burn_in_track: Option<String>,

    /// Track selection leaves the generated subtitles out of the output (as a
    /// track and as a file); they may still be burnt in (task #185).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub drop_generated_subtitles: bool,

    /// What happens to each subtitle track, decided once by
    /// [`Self::apply_subtitle_delivery`]. Never on the wire.
    #[serde(skip)]
    pub subtitle_plan: crate::subtitle_delivery::SubtitlePlan,
}

/// One audio stream's own mode (Track selection, task #185).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioStreamMode {
    /// The source audio stream (`a:N`).
    pub stream: u32,
    /// `passthrough` (copy) or `convert`; `none` is not a stream's mode
    /// (dropping is `dropped_audio_streams`) and is ignored.
    pub mode: AudioMode,
}

/// The preview clip's x264 preset and CRF (task #169). Quality matters more
/// than size: the file is temporary and played locally.
pub const PREVIEW_CLIP_PRESET: &str = "veryfast";
pub const PREVIEW_CLIP_CRF: i32 = 14;

impl VideoJob {
    /// How many audio streams the source has, from its model.
    pub fn source_audio_stream_count(&self) -> Option<u32> {
        self.source.as_ref().map(|m| m.audio_streams.len() as u32)
    }

    /// The source audio stream Audio Restoration renders, when it runs.
    pub fn restored_audio_stream(&self) -> Option<u32> {
        let audio = self.effective_pipeline().audio;
        (audio.enabled && audio.has_effect()).then_some(audio.stream_index)
    }

    /// Whether the output carries source audio stream `k` (Track selection).
    pub fn keeps_audio_stream(&self, k: u32) -> bool {
        self.encoding_settings.audio_mode != AudioMode::None && !self.dropped_audio_streams.contains(&k)
    }

    /// Whether the output carries source subtitle stream `k`.
    pub fn keeps_subtitle_stream(&self, k: u32) -> bool {
        !self.dropped_subtitle_streams.contains(&k)
    }

    /// Source audio stream `k`'s mode: its own (Track selection) or the
    /// job's. `None` when the job writes no audio.
    pub fn audio_mode_of(&self, k: u32) -> AudioMode {
        let global = self.encoding_settings.audio_mode;
        if global == AudioMode::None {
            return AudioMode::None;
        }
        self.audio_stream_modes
            .iter()
            .find(|m| m.stream == k && m.mode != AudioMode::None)
            .map_or(global, |m| m.mode)
    }

    /// Whether the carried audio streams mix Copy and Convert (task #185).
    /// Only after [`Self::apply_track_selection`]: it leaves overrides only
    /// in a job that really mixes them.
    pub fn mixes_audio_modes(&self) -> bool {
        self.encoding_settings.audio_mode != AudioMode::None && !self.audio_stream_modes.is_empty()
    }

    /// Whether any audio stream is converted (the job's mode, or a stream's).
    pub fn converts_audio(&self) -> bool {
        match self.encoding_settings.audio_mode {
            AudioMode::Convert => true,
            AudioMode::Passthrough => self.audio_stream_modes.iter().any(|m| m.mode == AudioMode::Convert),
            AudioMode::None => false,
        }
    }

    /// Whether Track selection leaves anything out or mixes modes, so the
    /// encoder must map audio stream by stream.
    pub fn selects_audio_streams(&self) -> bool {
        !self.dropped_audio_streams.is_empty() || self.mixes_audio_modes()
    }

    /// A Convert codec the container can't hold, when any stream converts
    /// (task #39; per stream since task #185).
    pub fn audio_container_problem(&self) -> Option<String> {
        if self.converts_audio() {
            self.encoding_settings.audio_codec.container_problem(self.encoding_settings.container)
        } else {
            None
        }
    }

    /// Normalise Track selection (task #185) once, before anything reads the
    /// audio mode, returning a note for the job log about each change:
    ///
    /// - With no source model the streams are unknown: the selection is
    ///   ignored (every stream, as before).
    /// - Indices past the source's streams, and the restored stream, are
    ///   never dropped (the rendered track replaces that stream).
    /// - Every audio stream dropped and none restored: the job is silent
    ///   (`AudioMode::None`), so every "no sound" rule applies.
    /// - Overrides equal to the job's mode, or for a stream not carried, go;
    ///   when every carried stream (the restored one included) has one mode,
    ///   that becomes the job's mode and no override is left, so a uniform
    ///   job's arguments are exactly as before.
    pub fn apply_track_selection(&mut self) -> Vec<String> {
        let mut notes = Vec::new();
        // An older app's Passthrough encoded a restored track with the
        // per-container codec (Automatic's), and any converted stream with
        // the chosen codec (task #185).
        let restored_auto = self.encoding_settings.audio_codec_auto
            || (self.encoding_settings.track_settings_version.is_none()
                && self.encoding_settings.audio_mode == AudioMode::Passthrough);
        let Some(source) = self.source.as_ref() else {
            if !(self.dropped_audio_streams.is_empty()
                && self.dropped_subtitle_streams.is_empty()
                && self.audio_stream_modes.is_empty())
            {
                notes.push("Track selection needs the source's track list, which this job has none of: every track is kept.".into());
            }
            self.dropped_audio_streams.clear();
            self.dropped_subtitle_streams.clear();
            self.audio_stream_modes.clear();
            // Every stream has one mode: Automatic is one codec for all.
            if self.encoding_settings.audio_codec_auto && self.encoding_settings.audio_mode == AudioMode::Convert {
                self.encoding_settings.audio_codec = self.auto_convert_codec();
            }
            return notes;
        };
        let audio_n = source.audio_streams.len() as u32;
        let subtitle_n = source.subtitle_streams.len() as u32;
        self.dropped_audio_streams.retain(|k| *k < audio_n);
        self.dropped_audio_streams.sort_unstable();
        self.dropped_audio_streams.dedup();
        self.dropped_subtitle_streams.retain(|k| *k < subtitle_n);
        self.dropped_subtitle_streams.sort_unstable();
        self.dropped_subtitle_streams.dedup();
        let restored = self.restored_audio_stream().filter(|k| *k < audio_n);
        if let Some(r) = restored {
            if self.dropped_audio_streams.contains(&r) {
                self.dropped_audio_streams.retain(|k| *k != r);
                notes.push(format!(
                    "Audio stream {r} is the one Audio Restoration restores, so it is kept although Track selection left it out."
                ));
            }
        }
        if self.encoding_settings.audio_mode != AudioMode::None
            && audio_n > 0
            && restored.is_none()
            && self.dropped_audio_streams.len() as u32 >= audio_n
        {
            self.encoding_settings.audio_mode = AudioMode::None;
            self.audio_stream_modes.clear();
            notes.push("Track selection leaves out every audio track: the output has no sound.".into());
            return notes;
        }
        let global = self.encoding_settings.audio_mode;
        if global == AudioMode::None {
            self.audio_stream_modes.clear();
            return notes;
        }
        let dropped = self.dropped_audio_streams.clone();
        let container = self.encoding_settings.container;
        let video = self.encoding_settings.codec;
        let auto = self.encoding_settings.audio_codec_auto;
        let converted = if auto { self.auto_convert_codec() } else { self.encoding_settings.audio_codec };
        // Copy when possible (task #185): a stream the container can't take
        // a copy of is converted, never refused.
        let codecs: Vec<Option<String>> = source.audio_streams.iter().map(|a| a.codec.clone()).collect();
        for k in (0..audio_n).filter(|k| !dropped.contains(k) && Some(*k) != restored) {
            let Some(codec) = codecs[k as usize].as_deref() else { continue };
            if self.audio_mode_of(k) == AudioMode::Passthrough
                && crate::models::audio_copy_problem(codec, container, Some(video)).is_some()
            {
                self.set_stream_mode(k, AudioMode::Convert);
                notes.push(format!(
                    "Audio track {} ({}) can't be copied into {}: it is converted to {}.",
                    k + 1,
                    codec.to_uppercase(),
                    container.extension().to_uppercase(),
                    converted.short_name()
                ));
            }
        }
        // The restored track is new sound: the codec for converted tracks,
        // or under Automatic the per-container one (`restored_passthrough_codec`,
        // the restored path of a copied stream).
        if let Some(r) = restored {
            self.set_stream_mode(r, if restored_auto { AudioMode::Passthrough } else { AudioMode::Convert });
        }
        if auto {
            self.encoding_settings.audio_codec = converted;
        }
        self.audio_stream_modes.retain(|m| {
            m.stream < audio_n && m.mode != AudioMode::None && m.mode != global && !dropped.contains(&m.stream)
        });
        self.audio_stream_modes.sort_by_key(|m| m.stream);
        self.audio_stream_modes.dedup_by_key(|m| m.stream);
        let carried: Vec<u32> = (0..audio_n).filter(|k| !dropped.contains(k)).collect();
        let modes: Vec<AudioMode> = carried.iter().map(|k| self.audio_mode_of(*k)).collect();
        if let Some(first) = modes.first().copied() {
            if modes.iter().all(|m| *m == first) {
                self.encoding_settings.audio_mode = first;
                self.audio_stream_modes.clear();
            }
        }
        notes
    }

    /// Stream `k`'s own mode, replacing any it had.
    fn set_stream_mode(&mut self, k: u32, mode: AudioMode) {
        self.audio_stream_modes.retain(|m| m.stream != k);
        self.audio_stream_modes.push(AudioStreamMode { stream: k, mode });
    }

    /// Automatic's codec for a converted source track (task #185): lossless
    /// where the container holds it (FLAC in MKV, 16-bit PCM in AVI and
    /// beside an editing intermediate), AAC in MP4/MOV. A restored track
    /// under Automatic is `restored_passthrough_codec` instead (24-bit).
    pub fn auto_convert_codec(&self) -> AudioCodec {
        let s = &self.encoding_settings;
        if s.codec.is_editing_intermediate() {
            return AudioCodec::Pcm;
        }
        match crate::audio_restoration::restored_passthrough_codec(s.container, s.codec) {
            crate::audio_restoration::RestoredTrackCodec::Flac => AudioCodec::Flac,
            crate::audio_restoration::RestoredTrackCodec::Pcm24 => AudioCodec::Pcm,
            crate::audio_restoration::RestoredTrackCodec::Aac => AudioCodec::Aac,
        }
    }

    /// Output → Subtitles (task #185), decided once after Track selection:
    /// an older app's subtitle settings read as Output → Subtitles, the
    /// plan stored on the job ([`crate::subtitle_delivery::plan`]), and the
    /// source tracks that go elsewhere left out of the video's mapping.
    /// Returns notes for the job log.
    pub fn apply_subtitle_delivery(&mut self) -> Vec<String> {
        if self.encoding_settings.track_settings_version.is_none() {
            let output = self.subtitle_settings.as_ref().filter(|s| s.enabled).map(|s| s.output);
            let (delivery, burn_generated, mut drop_generated) = crate::subtitle_delivery::legacy_delivery(output);
            let s = &mut self.encoding_settings;
            s.subtitle_delivery = delivery;
            // A file to burn in skipped transcription altogether.
            if let Some(path) = self.burn_in_subtitle_path.clone().filter(|p| !p.trim().is_empty()) {
                s.burn_in = BurnInChoice::File;
                s.burn_in_file = Some(path);
                drop_generated = true;
            } else {
                s.burn_in = if burn_generated { BurnInChoice::Generated } else { BurnInChoice::Off };
            }
            self.drop_generated_subtitles = drop_generated;
        }
        let (plan, not_in_video, notes) = crate::subtitle_delivery::plan(self);
        if let Some(crate::subtitle_delivery::BurnSource::File(path)) = &plan.burn {
            self.burn_in_subtitle_path = Some(path.clone());
        }
        self.dropped_subtitle_streams.extend(not_in_video);
        self.dropped_subtitle_streams.sort_unstable();
        self.dropped_subtitle_streams.dedup();
        self.subtitle_plan = plan;
        notes
    }

    /// The settings a timed preview encodes with (task #169), whatever the
    /// user chose for the real output: libx264 into MKV (Matroska writes as it
    /// goes, so the player window can read the file while it grows), the sound
    /// converted to AAC unless the job has none, no subtitles and no Custom
    /// FFmpeg Arguments (they could replace the codec). Custom VapourSynth code
    /// is processing, so it stays. Idempotent; does nothing without
    /// `preview_clip`. The colour format is decided after the source is
    /// resolved ([`Self::apply_preview_clip_format`]).
    pub fn apply_preview_clip_settings(&mut self) {
        if !self.preview_clip {
            return;
        }
        let s = &mut self.encoding_settings;
        // Kept once: a second call sees x264 already.
        self.preview_delivered_codec.get_or_insert(s.codec);
        s.codec = VideoCodec::H264;
        s.encoder_preset = PREVIEW_CLIP_PRESET.to_string();
        s.quality = PREVIEW_CLIP_CRF;
        s.video_bitrate_kbps = None;
        s.container = ContainerFormat::Mkv;
        s.custom_ffmpeg_args = String::new();
        if s.audio_mode != AudioMode::None {
            s.audio_mode = AudioMode::Convert;
            s.audio_codec = AudioCodec::Aac;
            s.audio_quality = AudioQuality::High;
        }
        s.audio_codec_auto = false;
        // Subtitles stay as tracks in the clip; nothing is written beside it
        // or burnt in.
        s.track_settings_version = Some(2);
        s.subtitle_delivery = SubtitleDelivery::InVideo;
        s.burn_in = BurnInChoice::Off;
        self.burn_in_track = None;
        // Every stream is converted to AAC; which ones are kept still holds.
        self.audio_stream_modes.clear();
        self.subtitle_settings = None;
        self.subtitle_only = false;
        self.burn_in_subtitle_path = None;
    }

    /// A preview clip's colour format (task #169): the output format the job
    /// would deliver with the codec the user chose (ProRes's and v210's fixed
    /// formats and AV1's 4:2:0 included: [`Self::output_chroma_subsampling_for`])
    /// when x264 can store it (8 or 10 bits, 4:2:0 / 4:2:2 / 4:4:4), else
    /// the 10-bit layout with the same subsampling, so a 12- or 16-bit
    /// source still plays. Needs the source's pixel format, so it runs
    /// after the source is resolved.
    pub fn apply_preview_clip_format(&mut self) {
        if !self.preview_clip {
            return;
        }
        self.encoding_settings.chroma_subsampling = self.preview_clip_chroma();
    }

    /// The decision behind [`Self::apply_preview_clip_format`].
    pub fn preview_clip_chroma(&self) -> ChromaSubsampling {
        use crate::pixel_format::ChromaClass;
        let codec = self
            .preview_delivered_codec
            .unwrap_or(self.encoding_settings.codec);
        let selected = self.output_chroma_subsampling_for(codec);
        let delivered = selected.ffmpeg_pix_fmt().map(str::to_string).unwrap_or_else(|| {
            crate::pixel_format::decode_pixel_format(self.input_pixel_format.as_deref()).name
        });
        // The pipe format is always planar YUV (an RGB or grey source is
        // decoded into it, pixel_format.rs), so the class and depth say it all.
        let (class, depth) = crate::pixel_format::chroma_and_depth(&delivered);
        if depth <= 10 {
            return selected;
        }
        match class {
            ChromaClass::C420 => ChromaSubsampling::Yuv420P10,
            ChromaClass::C422 => ChromaSubsampling::Yuv422P10,
            ChromaClass::C444 => ChromaSubsampling::Yuv444P10,
        }
    }

    /// Fill every source fact the job left unset from its [`SourceModel`]
    /// (task #50). A value the job carries is never touched, as the old
    /// `fill_*` probes never touched one: the projection only replaces them.
    /// `total_frames` is the model's count over the trim (task #54: the
    /// model counts what the decoders produce, so an MP4 edit list's discarded
    /// pre-roll is left out). `resolve_source` replaces it by a decoded count
    /// only where [`Self::counts_by_decoding`].
    ///
    /// [`SourceModel`]: crate::source_model::SourceModel
    pub fn apply_source_model(&mut self) {
        let Some(m) = self.source.clone() else { return };
        let v = &m.video;
        if self.input_width.is_none() || self.input_height.is_none() {
            if v.width > 0 && v.height > 0 {
                self.input_width = Some(v.width);
                self.input_height = Some(v.height);
            }
        }
        if self.input_frame_rate.is_none() && v.frame_rate > 0.0 {
            self.input_frame_rate = Some(v.frame_rate);
        }
        if self.input_pixel_format.is_none() {
            self.input_pixel_format = v.pixel_format.clone();
        }
        if self.input_sar.is_none() {
            self.input_sar = v.sar.clone();
        }
        if self.input_color_matrix.is_none()
            && self.input_color_primaries.is_none()
            && self.input_color_transfer.is_none()
            && self.input_color_range.is_none()
        {
            self.input_color_matrix = v.color_matrix.clone();
            self.input_color_primaries = v.color_primaries.clone();
            self.input_color_transfer = v.color_transfer.clone();
            self.input_color_range = v.color_range.clone();
        }
        if self.video_start_offset.is_none() {
            self.video_start_offset = Some(v.video_start_offset);
            if v.video_start_offset > 0.0 {
                self.source_has_audio = Some(!m.audio_streams.is_empty());
            }
        }
        if self.decoder_delay_frames.is_none() {
            self.decoder_delay_frames = Some(v.decoder_delay_frames);
        }
        if self.seek_plan.is_none() {
            self.seek_plan = v.seek_plan;
        }
        if self.source_grid.is_none() {
            // The grid is at the job's rate, as `grid_from_probe` makes it:
            // the probed rate's exact fraction when they agree, else the
            // job's own rate from the same first picture.
            self.source_grid = v.source_grid.and_then(|g| match self.input_frame_rate {
                Some(f)
                    if f > 0.0
                        && ((g.fps() - f) / f).abs() > crate::source_decode::GRID_RATE_TOLERANCE =>
                {
                    let (n, d) = crate::models::fps_to_rational(f);
                    let g = crate::source_decode::SourceGrid {
                        rate_num: u32::try_from(n.max(1)).ok()?,
                        rate_den: u32::try_from(d.max(1)).ok()?,
                        origin: g.origin,
                    };
                    g.is_valid().then_some(g)
                }
                _ => Some(g),
            });
        }
        if self.total_frames.is_none() && v.frame_count > 0 {
            let full = i32::try_from(v.frame_count).unwrap_or(i32::MAX);
            self.total_frames = Some(match (self.start_frame, self.end_frame) {
                (Some(s), Some(e)) => (e - s + 1).max(0),
                (None, Some(e)) => e + 1,
                (Some(s), None) => (full - s).max(0),
                (None, None) => full,
            });
        }
    }

    /// The source's whole length in frames from its model, `None` when there
    /// is no model or [`Self::counts_by_decoding`].
    pub fn model_frame_count(&self) -> Option<i32> {
        if self.counts_by_decoding() {
            return None;
        }
        self.source
            .as_ref()
            .map(|m| m.video.frame_count)
            .filter(|n| *n > 0)
            .map(|n| i32::try_from(n).unwrap_or(i32::MAX))
    }

    /// Whether the source's length must be counted by decoding it
    /// (`-count_frames`), not taken from its model: only when there is no
    /// model, or for an MPEG-PS/TS whose timestamps reset read directly (a
    /// job the app did not prepare, `continuity_checked` false). The model
    /// counts such a file's last segment, while the decoder plays through the
    /// reset (`seek_reset_h264.ts`: 150 vs 300). The app decodes the joined
    /// copy and sends that copy's model (task #21).
    pub fn counts_by_decoding(&self) -> bool {
        match &self.source {
            None => true,
            Some(m) => {
                !self.continuity_checked
                    && m.continuity.as_ref().is_some_and(|c| c.needs_copy())
            }
        }
    }

    /// The seek plan, when the source needs one and it is usable.
    pub fn seek_plan(&self) -> Option<&crate::source_decode::SeekPlan> {
        self.seek_plan.as_ref().filter(|p| p.is_valid())
    }

    /// The decoder delay in frames, 0 when unknown or out of range.
    pub fn decoder_delay(&self) -> u32 {
        self.decoder_delay_frames
            .filter(|d| *d <= crate::source_decode::MAX_DECODER_DELAY)
            .unwrap_or(0)
    }

    /// The source grid, when there is a usable one.
    pub fn source_grid(&self) -> Option<&crate::source_decode::SourceGrid> {
        self.source_grid.as_ref().filter(|g| g.is_valid())
    }

    /// How a constant-rate decoder of the source starts at source frame
    /// `frame` (`source_decode::decode_start`): on the source's grid when it
    /// has one, else [`Self::source_seek`]. Every such decoder (encode,
    /// preview, detectors) takes its start from here.
    pub fn decode_start(&self, frame: i64, fps: f64) -> crate::source_decode::DecodeStart {
        crate::source_decode::decode_start(
            frame,
            fps,
            self.video_start(),
            self.decoder_delay(),
            self.seek_plan(),
            self.source_grid(),
        )
    }

    /// How a decoder of the source starts at source frame `frame`
    /// (`source_decode::source_seek`): every decoder that targets a frame
    /// takes its seek from here.
    pub fn source_seek(&self, frame: i64, fps: f64) -> crate::source_decode::DecoderSeek {
        crate::source_decode::source_seek(
            frame,
            fps,
            self.video_start(),
            self.decoder_delay(),
            self.seek_plan(),
        )
    }

    /// How a decode of the source's sound reaches `start` seconds on the
    /// container timeline (`source_decode::sound_seek`, rule 9): a delayed
    /// AVI near its start skips after decoding instead of seeking.
    pub fn sound_seek(&self, start: f64) -> crate::source_decode::SoundSeek {
        crate::source_decode::sound_seek(start, self.decoder_delay())
    }

    /// The video start offset in seconds, 0 when unknown or invalid.
    pub fn video_start(&self) -> f64 {
        self.video_start_offset.filter(|o| o.is_finite() && *o > 0.0).unwrap_or(0.0)
    }

    /// The in-point in seconds on the video's own timeline (0 untrimmed).
    fn in_point_secs(&self) -> f64 {
        let fps = self.input_frame_rate.filter(|f| *f > 0.0).unwrap_or(29.97);
        self.start_frame.filter(|s| *s > 0).map_or(0.0, |s| s as f64 / fps)
    }

    /// Seconds the output's picture starts after its sound: the one decision
    /// for how a source whose video starts after its audio is laid out.
    ///
    /// By default the output keeps the source's own layout, sound first, the
    /// picture joining `video_start` later: the encoder delays the video by
    /// this much and the sound is copied (or rendered) from the container's
    /// start. That is in sync and loses nothing. It is 0 when there is no gap,
    /// when the job is trimmed (both then start at the in-point), when the
    /// output or the source has no audio, and when Audio Restoration's "start
    /// the sound with the picture" drops the sound before the first picture
    /// instead. It is also 0 for a container that cannot store where a stream
    /// starts ([`ContainerFormat::stores_stream_start`], AVI): avienc wrote
    /// such a delay as null frames at a 1/600 time base, the first picture
    /// held from 0, so both start with the picture there and the sound before
    /// it is left out ([`Self::lead_sound_left_out`], task #30).
    pub fn output_video_delay(&self) -> f64 {
        if self.encoding_settings.container.stores_stream_start() {
            self.sound_first_gap()
        } else {
            0.0
        }
    }

    /// The seconds of sound before the first picture that the output would
    /// keep by delaying the picture, whatever the container: the video start
    /// offset, or 0 when trimmed, without audio, or with "start the sound with
    /// the picture".
    fn sound_first_gap(&self) -> f64 {
        let offset = self.video_start();
        if offset <= 0.0
            || self.in_point_secs() > 0.0
            || self.encoding_settings.audio_mode == AudioMode::None
            || self.source_has_audio == Some(false)
        {
            return 0.0;
        }
        let audio = self.effective_pipeline().audio;
        if audio.enabled && audio.start_with_picture {
            return 0.0;
        }
        offset
    }

    /// The sound before the first picture that the output leaves out only
    /// because its container cannot store a later video start (AVI), seconds;
    /// `None` when the output keeps it or there is none.
    pub fn lead_sound_left_out(&self) -> Option<f64> {
        let gap = self.sound_first_gap();
        (gap > 0.0 && !self.encoding_settings.container.stores_stream_start()).then_some(gap)
    }

    /// The job-log note for [`Self::lead_sound_left_out`].
    pub fn lead_sound_note(&self) -> Option<String> {
        self.lead_sound_left_out().map(|gap| {
            format!(
                "AVI cannot store a picture that starts after its sound: both start with the picture, \
                 and the {gap:.3} s of sound before it is left out. MKV, MP4 and MOV keep it, in sync."
            )
        })
    }

    /// The span of the source's sound the output carries, as `(start,
    /// duration)` on the container timeline, for reading the source's audio
    /// directly (transcription without Audio Restoration): what the encoder's
    /// audio input covers. `None` for the whole track, which is what an
    /// untrimmed job whose streams start together carries.
    pub fn source_audio_window(&self) -> Option<(f64, Option<f64>)> {
        let fps = self.input_frame_rate.filter(|f| *f > 0.0).unwrap_or(29.97);
        let start = self.source_audio_start();
        let delay = self.output_video_delay();
        let picture = match (self.start_frame, self.end_frame) {
            (Some(s), Some(e)) if e >= s => Some((e - s + 1) as f64 / fps),
            (None, Some(e)) | (Some(0), Some(e)) => Some((e + 1) as f64 / fps),
            _ => None,
        };
        if start <= 0.0 && picture.is_none() {
            return None;
        }
        Some((start, picture.map(|p| p + delay)))
    }

    /// Where the output's sound starts on the source's container timeline (what
    /// an input `-ss` on the source counts from): the container's start when
    /// the picture is delayed, else the in-point's picture.
    pub fn source_audio_start(&self) -> f64 {
        if self.output_video_delay() > 0.0 {
            0.0
        } else {
            self.video_start() + self.in_point_secs()
        }
    }

    /// How far each source audio stream starts after the output's first
    /// picture, seconds, in stream order (task #162): its `start_time` on the
    /// container timeline, less [`Self::source_audio_start`] (which folds in
    /// the video start and the in-point). 0 for a stream that starts with or
    /// before it, by no more than
    /// [`crate::audio_restoration::LATE_SOUND_MIN_SECS`], or whose start is
    /// unknown. Empty without a source model.
    ///
    /// A container that cannot store where a stream starts (AVI) plays such a
    /// sound from the picture's start, early by this much, unless the encode
    /// pads it; a transcription of it hears it early by this much in every
    /// container unless the extraction pads it.
    pub fn late_sound_secs(&self) -> Vec<f64> {
        let Some(m) = self.source.as_ref() else { return Vec::new() };
        let container = m.container_start.filter(|c| c.is_finite()).unwrap_or(0.0);
        let start = self.source_audio_start();
        m.audio_streams
            .iter()
            .map(|a| {
                a.start_time.filter(|t| t.is_finite()).map_or(0.0, |t| {
                    let lead = t - container - start;
                    if lead > crate::audio_restoration::LATE_SOUND_MIN_SECS { lead } else { 0.0 }
                })
            })
            .collect()
    }

    /// The source's colour tags, validated. Empty when the source was untagged.
    pub fn color_metadata(&self) -> ColorMetadata {
        ColorMetadata::from_raw(
            self.input_color_matrix.as_deref(),
            self.input_color_primaries.as_deref(),
            self.input_color_transfer.as_deref(),
            self.input_color_range.as_deref(),
        )
    }

    /// The `setparams` every decode of the source puts first in its `-vf`, or
    /// `None` when the source's tags are all usable. Read from the job's RAW
    /// tags: the app forwards ffprobe's strings (`reserved` included) for
    /// exactly this, since the decoder reads the tag from the stream itself.
    /// See `color_metadata::decode_tag_neutraliser`.
    pub fn decode_tag_neutraliser(&self) -> Option<String> {
        super::color_metadata::decode_tag_neutraliser(
            self.input_color_matrix.as_deref(),
            self.input_color_primaries.as_deref(),
            self.input_color_transfer.as_deref(),
        )
    }

    /// The frame size the pipeline delivers, as far as the worker can tell
    /// before the script runs: the source, turned by Rotate / Flip, then
    /// Crop & Resize (`CropResizeParameters::output_size`). `None` when the
    /// source size is unknown.
    pub fn estimated_output_size(&self) -> Option<(i32, i32)> {
        let (w, h) = match (self.input_width, self.input_height) {
            (Some(w), Some(h)) if w > 0 && h > 0 => (w, h),
            _ => return None,
        };
        let pipeline = self.effective_pipeline();
        let (w, h) = if pipeline.geometry.swaps_axes() { (h, w) } else { (w, h) };
        let sar = pipeline
            .geometry
            .adjusted_sar(self.input_sar.as_deref())
            .as_deref()
            .and_then(super::parse_ratio)
            .unwrap_or(1.0);
        let step = crate::script_generator::ScriptGenerator::framing_steps(self, &pipeline).1;
        Some(pipeline.crop_resize.output_size_stepped(w, h, sar, step))
    }

    /// Whether the script converts the samples from BT.601 to BT.709 (Crop &
    /// Resize's "Convert colour to BT.709", app 1.7.0). The ONE decision: the
    /// script's `COLOR_709` block, the tags declared on both sides of the
    /// encoder and the preview's display conversion all follow it, through
    /// [`Self::output_color_metadata`].
    pub fn converts_to_bt709(&self) -> bool {
        let Some(size) = self.estimated_output_size() else {
            return false;
        };
        let source_is_601 = self.color_metadata().is_bt601_family(self.input_height);
        self.effective_pipeline().crop_resize.converts_to_bt709(source_is_601, size)
    }

    /// The colour tags of the samples the script delivers: the source's, or
    /// BT.709's after the conversion above. Everything that describes the
    /// pipeline's OUTPUT — the encoder's input and output flags, the preview's
    /// YUV-to-RGB step, and the passes that run after Crop & Resize (Face
    /// Restoration, RIFE, the border fill) — must use this, never
    /// [`Self::color_metadata`], or the conversion is undone as a relabel.
    pub fn output_color_metadata(&self) -> ColorMetadata {
        let source = self.color_metadata();
        if self.converts_to_bt709() {
            source.bt709_converted(self.input_height)
        } else {
            source
        }
    }

    /// The pixel format the encoder ffmpeg is handed on stdin.
    ///
    /// The output conversion is the last thing the `.vpy` does, so when one is
    /// selected it decides the format outright. With `Original` nothing
    /// converts and the pipe carries the format the decoder was asked for —
    /// which is the *pipe* format, not necessarily the source's own (see
    /// `pixel_format`, where an unreadable source is normalised on the way in).
    ///
    /// A pass that changes format mid-graph always restores it (Turn90,
    /// DeScratch, LUTDeCrawl all convert back), so the graph's output format is
    /// its input format. Custom VapourSynth could break that assumption, and
    /// like everything else about custom code, it is the user's to get right.
    pub fn encoder_input_pix_fmt(&self) -> String {
        self.output_chroma_subsampling()
            .ffmpeg_pix_fmt()
            .map(str::to_string)
            .unwrap_or_else(|| {
                crate::pixel_format::decode_pixel_format(self.input_pixel_format.as_deref()).name
            })
    }

    /// The output frame size when H.264 could not code it as fields: a 4:2:0
    /// output ([`encoder_input_pix_fmt`](Self::encoder_input_pix_fmt)) whose
    /// height ([`estimated_output_size`](Self::estimated_output_size)) is not
    /// a multiple of 4, such as NTSC D1's 720x486. `None` when it could, or
    /// when the size is unknown. Whatever the codec: the job log uses it to
    /// avoid suggesting H.264 for a picture H.264 can't keep interlaced.
    ///
    /// Interlaced 4:2:0 needs whole chroma rows in each field, so libx264
    /// refuses such a height ("height not divisible by 4"), and an interlaced
    /// H.264 stream crops in units of 4 rows, so padding 2 rows and declaring
    /// a crop can't express it either (task #92,
    /// docs/reports/task-92-x264-interlaced-height-2-mod-4).
    pub fn h264_cannot_code_fields_at(&self) -> Option<(i32, i32)> {
        let (class, _) = crate::pixel_format::chroma_and_depth(&self.encoder_input_pix_fmt());
        if class != crate::pixel_format::ChromaClass::C420 {
            return None;
        }
        // A picture off its chroma grid reaches the encoder at the size it can
        // store (task #97), not at the source's.
        self.grid_output()
            .map(|g| g.encoded)
            .or_else(|| self.estimated_output_size())
            .filter(|&(_, h)| h % 4 != 0)
    }

    /// How this job's encode declares a still-interlaced picture's field
    /// order: the codec's own ([`VideoCodec::field_order_signal`]), except
    /// that x264 codes a picture it can't code as fields
    /// ([`h264_cannot_code_fields_at`](Self::h264_cannot_code_fields_at)) as
    /// progressive, unflagged, as x265 is (task #92). The ONE decision read by
    /// `pipeline_executor::field_order_args` and `field_order_note`.
    ///
    /// Not cropped or padded to fit: the user's Crop controls are the only
    /// thing that changes the frame size, and the job log says how to keep the
    /// fields (crop 2 lines, Color Format 4:2:2, or ProRes / v210 / FFV1).
    pub fn field_order_signal(&self) -> FieldOrderSignal {
        let signal = self.encoding_settings.codec.field_order_signal();
        if signal == FieldOrderSignal::X264Interlaced && self.h264_cannot_code_fields_at().is_some() {
            return FieldOrderSignal::None;
        }
        signal
    }

    /// The columns and rows `pipe_source` repeats to bring the stored frame
    /// to its pipe format's chroma grid (task #97): `(0, 0)` for every source
    /// VapourSynth can hold as it is. A 4:2:0 frame with an odd width or
    /// height, or 4:2:2 / 4:1:1 with a width off its grid, is stored and
    /// decoded by FFmpeg (VP9, AV1, MJPEG, FFV1, ProRes, …) but refused by
    /// VapourSynth, so the reader pads it, copying every stored sample.
    pub fn source_grid_pad(&self) -> (i32, i32) {
        match (self.input_width, self.input_height) {
            (Some(w), Some(h)) if w > 0 && h > 0 => {
                let pipe = crate::pixel_format::decode_pixel_format(self.input_pixel_format.as_deref());
                crate::pixel_format::grid_pad(&pipe.name, w, h)
            }
            _ => (0, 0),
        }
    }

    /// The pixel format the encoder itself is given: the pipeline's output
    /// ([`encoder_input_pix_fmt`](Self::encoder_input_pix_fmt)), or the one
    /// the codec pins (`VideoCodec::forced_pix_fmt`).
    pub fn encoder_pix_fmt(&self) -> String {
        let input = self.encoder_input_pix_fmt();
        self.encoding_settings
            .codec
            .forced_pix_fmt(&input)
            .map(str::to_string)
            .unwrap_or(input)
    }

    /// What the script and the encoder do about a picture whose size is off
    /// a chroma grid on its way out (task #97): the source's (padded by
    /// `pipe_source`), the output format's, or the encoder's
    /// (`VideoCodec::size_step`). The ONE decision, read by the script
    /// generator (`GRID_PAD_TO`), the encoder's and the preview's `crop`, and
    /// the job log ([`grid_note`](Self::grid_note)).
    ///
    /// Only for a pipeline that leaves the frame's geometry alone (no Rotate
    /// / Flip, resize, upscale, square-pixel resample or borders; a crop is
    /// fine), whose picture size the worker knows exactly. `None` when there
    /// is nothing to do, which is every job whose sizes are all on their
    /// grids (its script and arguments are unchanged), and every reshaping
    /// pipeline (the reshaping pass decides the size, as before).
    pub fn grid_output(&self) -> Option<GridOutput> {
        let (picture, script_in) = self.grid_picture()?;
        use crate::pixel_format::{ceil_to, chroma_grid, lcm};
        let pipe = crate::pixel_format::decode_pixel_format(self.input_pixel_format.as_deref());
        let g_pipe = chroma_grid(&pipe.name);
        let g_out = chroma_grid(&self.encoder_input_pix_fmt());
        let g_enc = self.encoding_settings.codec.size_step(&self.encoder_pix_fmt());
        let step = (
            lcm(lcm(g_pipe.0, g_out.0), g_enc.0),
            lcm(lcm(g_pipe.1, g_out.1), g_enc.1),
        );
        let script = (ceil_to(picture.0, step.0), ceil_to(picture.1, step.1));
        let encoded = (ceil_to(picture.0, g_enc.0), ceil_to(picture.1, g_enc.1));
        if script_in == picture && script == picture {
            return None;
        }
        Some(GridOutput { picture, script_in, script, encoded })
    }

    /// The picture's size and the clip's size after the crop, for a
    /// pipeline that keeps the frame's geometry ([`grid_output`](Self::grid_output));
    /// `None` for a reshaping one or an unknown size.
    fn grid_picture(&self) -> Option<((i32, i32), (i32, i32))> {
        let (w, h) = match (self.input_width, self.input_height) {
            (Some(w), Some(h)) if w > 0 && h > 0 => (w, h),
            _ => return None,
        };
        let pipeline = self.effective_pipeline();
        let cr = &pipeline.crop_resize;
        if pipeline.geometry.has_effect()
            || (cr.enabled && (cr.resize_enabled || cr.use_integer_upscale || cr.squares_pixels()))
            || cr.adds_borders()
        {
            return None;
        }
        let (l, r, t, b) = self.grid_crop();
        let (pw, ph) = self.source_grid_pad();
        // What the script holds after the crop: the padded frame less the
        // crop. A crop on the right (bottom) takes the repeated column (row)
        // with it, so the picture keeps one more real line than asked.
        let script_in = (w + pw - l - r, h + ph - t - b);
        let picture = (
            if r > 0 { script_in.0 } else { w - l },
            if b > 0 { script_in.1 } else { h - t },
        );
        (picture.0 > 0 && picture.1 > 0).then_some((picture, script_in))
    }

    /// The crop the script applies (left, right, top, bottom).
    fn grid_crop(&self) -> (i32, i32, i32, i32) {
        let pipeline = self.effective_pipeline();
        let cr = &pipeline.crop_resize;
        if cr.enabled && cr.crop_enabled {
            (cr.crop_left.max(0), cr.crop_right.max(0), cr.crop_top.max(0), cr.crop_bottom.max(0))
        } else {
            (0, 0, 0, 0)
        }
    }

    /// The job log's account of an off-grid size (task #97), or `None` when
    /// the source and the output are on their grids. Said, never refused.
    pub fn grid_note(&self) -> Option<String> {
        let (pw, ph) = self.source_grid_pad();
        let lines = |cols: i32, rows: i32| match (cols > 0, rows > 0) {
            (true, true) => "last column and row",
            (true, false) => "last column",
            _ => "last row",
        };
        let mut note = String::new();
        if pw > 0 || ph > 0 {
            let (w, h) = (self.input_width.unwrap_or(0), self.input_height.unwrap_or(0));
            let pipe = crate::pixel_format::decode_pixel_format(self.input_pixel_format.as_deref());
            note.push_str(&format!(
                "This video is stored at {w}x{h} in {}, which isn't a whole number of chroma samples. \
                 VapourSynth can't hold that size, so it is processed at {}x{} with its {} repeated.",
                pipe.name, w + pw, h + ph, lines(pw, ph),
            ));
            match self.grid_picture() {
                None => {
                    let p = self.effective_pipeline();
                    let cr = &p.crop_resize;
                    note.push(' ');
                    note.push_str(if p.geometry.has_effect() {
                        "Rotate / Flip moves the repeated line to another edge, so it stays in the picture."
                    } else if cr.adds_borders() {
                        "The borders are added around it, so the repeated line stays in the picture."
                    } else if cr.enabled && (cr.resize_enabled || cr.squares_pixels()) {
                        "The resize reads only the real picture, so the repeated line is left out."
                    } else {
                        "Upscaling enlarges the repeated line with the picture."
                    });
                }
                Some((picture, _)) => {
                    let (l, r, t, b) = self.grid_crop();
                    let asked = (w - l - r, h - t - b);
                    if asked != picture {
                        note.push_str(&format!(
                            " The crop takes the repeated line with it, so the picture is {}x{}, \
                             one real line more than the crop's {}x{}.",
                            picture.0, picture.1, asked.0, asked.1,
                        ));
                    }
                }
            }
        }
        if let Some(g) = self.grid_output() {
            let extra = (g.encoded.0 - g.picture.0, g.encoded.1 - g.picture.1);
            if extra == (0, 0) {
                if g.script != g.picture {
                    if !note.is_empty() {
                        note.push(' ');
                    }
                    note.push_str(&format!("The encoder crops it back to {}x{}.", g.picture.0, g.picture.1));
                }
            } else {
                if !note.is_empty() {
                    note.push(' ');
                }
                note.push_str(&format!(
                    "{} can't store {}x{} in {}, so the output is {}x{}, with the {} repeated. \
                     FFV1, ProRes or AV1 keep {}x{}.",
                    self.encoding_settings.codec.display_name(),
                    g.picture.0, g.picture.1, self.encoder_pix_fmt(), g.encoded.0, g.encoded.1,
                    lines(extra.0, extra.1), g.picture.0, g.picture.1,
                ));
            }
        }
        (!note.is_empty()).then_some(note)
    }

    /// The output colour format the script converts to: the one decision,
    /// read by the script generator (`CHROMA_CONVERT`, encode and preview) and
    /// by [`encoder_input_pix_fmt`](Self::encoder_input_pix_fmt).
    ///
    /// [`EncodingSettings::effective_chroma_subsampling`] first (the user's
    /// choice, or the one format ProRes/v210 store). Then, for a codec limited
    /// to 4:2:0 at 8 or 10 bits ([`VideoCodec::limits_to_420_10`], AV1), the
    /// format that choice delivers (the pipe format under `Original`) is kept
    /// when it already fits, else becomes `Yuv420` for 8-bit content and
    /// `Yuv420P10` for anything deeper — converted in the script, field-aware
    /// and dithered, not by ffmpeg's `-pix_fmt`. `av1ChromaWarning` in
    /// `app/lib/utils/pixel_format.dart` is pinned to
    /// `av1_stores_420_up_to_10_bits`.
    pub fn output_chroma_subsampling(&self) -> ChromaSubsampling {
        self.output_chroma_subsampling_for(self.encoding_settings.codec)
    }

    /// [`Self::output_chroma_subsampling`] as if the job encoded with
    /// [`codec`]: a timed preview asks it for the codec it replaced.
    pub fn output_chroma_subsampling_for(&self, codec: VideoCodec) -> ChromaSubsampling {
        let selected = codec
            .fixed_output_format()
            .unwrap_or(self.encoding_settings.chroma_subsampling);
        if !codec.limits_to_420_10() {
            return selected;
        }
        let delivered = selected.ffmpeg_pix_fmt().map(str::to_string).unwrap_or_else(|| {
            crate::pixel_format::decode_pixel_format(self.input_pixel_format.as_deref()).name
        });
        let (class, depth) = crate::pixel_format::chroma_and_depth(&delivered);
        if class == crate::pixel_format::ChromaClass::C420 && depth <= 10 {
            selected
        } else if depth > 8 {
            ChromaSubsampling::Yuv420P10
        } else {
            ChromaSubsampling::Yuv420
        }
    }

    /// Get the effective processing pipeline.
    /// Uses processing_pipeline if set, otherwise creates one from legacy qtgmc_parameters.
    ///
    /// The frame rate pass needs the source rate to know its retime ratio, and
    /// the pipeline cannot see the job, so it is filled in here from the same
    /// rate the script declares for the clip. Without it the pass maps as the
    /// identity: the progress total stays at the source count while RIFE or
    /// FlowFPS emit more frames, so progress pins at 100% with no ETA for the
    /// rest of the encode (issue #134), and the preview seeks the wrong frame.
    pub fn effective_pipeline(&self) -> ProcessingPipeline {
        let mut pipeline = self
            .processing_pipeline
            .clone()
            .unwrap_or_else(|| ProcessingPipeline::from_legacy(&self.qtgmc_parameters));
        let fr = &mut pipeline.frame_rate;
        if fr.source_fps_num.is_none() || fr.source_fps_den.is_none() {
            let (num, den) = self.input_fps_rational();
            fr.source_fps_num = Some(num);
            fr.source_fps_den = Some(den);
        }
        // Unblend's ratio is taken against the same rate.
        let ub = &mut pipeline.unblend;
        if ub.source_fps_num.is_none() || ub.source_fps_den.is_none() {
            let (num, den) = self.input_fps_rational();
            ub.source_fps_num = Some(num);
            ub.source_fps_den = Some(den);
        }
        pipeline
    }

    /// The source rate as the script declares it to VapourSynth, 29.97 when
    /// the job does not say.
    pub fn input_fps_rational(&self) -> (u32, u32) {
        let (num, den) = fps_to_rational(self.input_frame_rate.unwrap_or(29.97));
        (num.max(1) as u32, den.max(1) as u32)
    }
}

/// Convert a floating-point frame rate to a rational number (num/den).
pub fn fps_to_rational(fps: f64) -> (i32, i32) {
    // Common frame rates
    let common = [
        (23.976, 24000, 1001),
        (24.0, 24, 1),
        (25.0, 25, 1),
        (29.97, 30000, 1001),
        (30.0, 30, 1),
        (50.0, 50, 1),
        (59.94, 60000, 1001),
        (60.0, 60, 1),
    ];

    for (rate, num, den) in common {
        if (fps - rate).abs() < 0.01 {
            return (num, den);
        }
    }

    // Fallback: multiply by 1000 and simplify
    let num = (fps * 1000.0).round() as i32;
    (num, 1000)
}

/// Subtitle generation settings using Whisper AI.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubtitleSettings {
    pub enabled: bool,

    #[serde(default = "default_whisper_model")]
    pub model: String,

    #[serde(default)]
    pub output: SubtitleOutput,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
}

fn default_whisper_model() -> String {
    "medium".to_string()
}

/// Where the output's subtitle tracks go (Output → Subtitles, task #185):
/// every kept source track and the generated one alike.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum SubtitleDelivery {
    /// Tracks in the video (an .srt file in a container that holds none).
    #[default]
    InVideo,
    /// An .srt file beside the video for each text track.
    SrtFiles,
    Both,
    None,
}

impl SubtitleDelivery {
    pub fn is_default(&self) -> bool {
        *self == Self::default()
    }
    pub fn in_video(self) -> bool {
        matches!(self, Self::InVideo | Self::Both)
    }
    pub fn srt_files(self) -> bool {
        matches!(self, Self::SrtFiles | Self::Both)
    }
}

/// Which subtitles are drawn into the picture (task #185).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum BurnInChoice {
    #[default]
    Off,
    /// What Subtitle generation transcribes.
    Generated,
    /// The source's text track in `burn_in_language`: its forced track
    /// first, else its first.
    SourceLanguage,
    /// `burn_in_file`.
    File,
}

impl BurnInChoice {
    pub fn is_default(&self) -> bool {
        *self == Self::default()
    }
}

/// Subtitle output mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum SubtitleOutput {
    #[default]
    SrtFile,
    Embed,
    Both,
    /// Draw the subtitles into the picture itself.
    BurnIn,
    /// Draw them in AND keep the sidecar file.
    BurnInAndSrt,
}

impl SubtitleOutput {
    /// The subtitles are drawn into the picture during the encode, so the
    /// transcript has to exist before it starts.
    pub fn burns_in(self) -> bool {
        matches!(self, SubtitleOutput::BurnIn | SubtitleOutput::BurnInAndSrt)
    }

    /// The transcript is multiplexed into the finished file as a selectable
    /// track — a post-pass, because the file has to exist first.
    pub fn muxes(self) -> bool {
        matches!(self, SubtitleOutput::Embed | SubtitleOutput::Both)
    }

    /// The `.srt` is left beside the video rather than cleaned up.
    pub fn keeps_srt_file(self) -> bool {
        matches!(
            self,
            SubtitleOutput::SrtFile | SubtitleOutput::Both | SubtitleOutput::BurnInAndSrt
        )
    }
}

#[cfg(test)]
mod subtitle_output_tests {
    use super::SubtitleOutput;

    /// Every mode must do at least one of the three things, or choosing it
    /// silently produces nothing.
    #[test]
    fn every_mode_does_something() {
        for mode in [
            SubtitleOutput::SrtFile,
            SubtitleOutput::Embed,
            SubtitleOutput::Both,
            SubtitleOutput::BurnIn,
            SubtitleOutput::BurnInAndSrt,
        ] {
            assert!(
                mode.burns_in() || mode.muxes() || mode.keeps_srt_file(),
                "{mode:?} would produce no subtitles at all"
            );
        }
    }

    #[test]
    fn burning_in_and_muxing_are_independent() {
        // Burn-in draws pixels; muxing adds a track the player can switch off.
        // A mode may do either, and "both" here means sidecar + track.
        assert!(SubtitleOutput::BurnIn.burns_in());
        assert!(!SubtitleOutput::BurnIn.muxes());
        assert!(!SubtitleOutput::BurnIn.keeps_srt_file());

        assert!(SubtitleOutput::Both.muxes());
        assert!(SubtitleOutput::Both.keeps_srt_file());
        assert!(!SubtitleOutput::Both.burns_in());

        assert!(SubtitleOutput::BurnInAndSrt.burns_in());
        assert!(SubtitleOutput::BurnInAndSrt.keeps_srt_file());
    }

    /// Embed must not also leave a stray sidecar — that was the old behaviour
    /// and it is why the file is deleted after muxing.
    #[test]
    fn embed_alone_leaves_no_sidecar() {
        assert!(SubtitleOutput::Embed.muxes());
        assert!(!SubtitleOutput::Embed.keeps_srt_file());
    }
}

/// Video encoding settings for FFmpeg output.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EncodingSettings {
    /// Output video codec
    #[serde(default)]
    pub codec: VideoCodec,

    /// Encoder preset (speed/quality tradeoff)
    #[serde(default = "default_encoder_preset")]
    pub encoder_preset: String,

    /// Quality setting (CRF for H.264/H.265, quality level for ProRes)
    #[serde(default = "default_quality")]
    pub quality: i32,

    /// Audio handling mode
    #[serde(default)]
    pub audio_mode: AudioMode,

    /// Audio codec for re-encoding (when audio_mode == Convert)
    #[serde(default)]
    pub audio_codec: AudioCodec,

    /// The codec for converted tracks is Automatic (task #185): a restored
    /// track gets `restored_passthrough_codec` (lossless where the container
    /// allows), any other converted track `auto_convert_codec`. Resolved by
    /// [`VideoJob::apply_track_selection`].
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub audio_codec_auto: bool,

    /// 2 from task #185: Passthrough means "copy when possible", the restored
    /// track uses the codec for converted tracks, and subtitles are delivered
    /// by `subtitle_delivery` / `burn_in`. Absent: an older app's settings,
    /// which [`VideoJob::apply_track_selection`] and
    /// [`VideoJob::apply_subtitle_delivery`] read as they always meant.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub track_settings_version: Option<u32>,

    /// Where every kept subtitle track goes (task #185).
    #[serde(default, skip_serializing_if = "SubtitleDelivery::is_default")]
    pub subtitle_delivery: SubtitleDelivery,

    /// Which subtitles are drawn into the picture (task #185).
    #[serde(default, skip_serializing_if = "BurnInChoice::is_default")]
    pub burn_in: BurnInChoice,

    /// [`BurnInChoice::SourceLanguage`]'s language, as the source tags it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub burn_in_language: Option<String>,

    /// [`BurnInChoice::File`]'s subtitle file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub burn_in_file: Option<String>,

    /// Audio quality preset (when audio_mode == Convert and codec is lossy)
    #[serde(default)]
    pub audio_quality: AudioQuality,

    /// Output chroma subsampling format
    #[serde(default)]
    pub chroma_subsampling: ChromaSubsampling,

    /// Additional FFmpeg arguments
    #[serde(default)]
    pub custom_ffmpeg_args: String,

    /// User-supplied VapourSynth, injected after every built-in pass. Same
    /// footing as custom_ffmpeg_args: an escape hatch for someone who knows
    /// what they are doing, gated behind advanced mode in the UI.
    #[serde(default)]
    pub custom_vapoursynth: String,

    /// Override for VapourSynth's frame cache limit (`core.max_cache_size`),
    /// in MB. `None` leaves VapourSynth on its own default, which it sizes
    /// from the machine's memory — the right answer almost always.
    #[serde(default)]
    pub max_cache_size_mb: Option<u32>,

    /// Output container format
    #[serde(default)]
    pub container: ContainerFormat,

    /// Target video bitrate in kbps. Used by Intel-Mac VideoToolbox (which has no
    /// constant-quality mode), where the UI exposes a native bitrate control
    /// instead of the CRF slider. `None` falls back to a resolution-derived
    /// estimate; ignored by all other encoder families.
    #[serde(default)]
    pub video_bitrate_kbps: Option<u32>,

    /// Write `apl0` as the ProRes vendor tag instead of ffmpeg's `Lavc`.
    ///
    /// A compatibility flag, not a quality one — some Avid and Apple tooling
    /// reads this field. Measured: it changes four bytes per frame header and
    /// nothing else, the decoded frames being bit-identical either way.
    /// Defaults off so existing output is unchanged.
    #[serde(default)]
    pub prores_vendor_apl0: bool,

    /// ProRes `-bits_per_mb`: the ceiling the encoder may spend per macroblock.
    ///
    /// Only worth setting on the low profiles. Measured on pal-sd-25.mov at
    /// profile 0, `8000` bought +3.6 dB for 2.8% more size; at profile 2 and
    /// above the encoder is already below the cap and the output is
    /// byte-identical. `None` (and `Some(0)`, which is the plugin's "use the
    /// profile default") emit nothing.
    #[serde(default)]
    pub prores_bits_per_mb: Option<u32>,

    /// ProRes `-quant_mat`: which quantisation matrix to use.
    ///
    /// `None` means don't pass the option, which leaves the encoder on `auto`
    /// — it then picks the matrix matching the profile. Choosing `Hq` on a
    /// Proxy or LT encode measured +5.5 dB for 19% more size.
    #[serde(default)]
    pub prores_quant_mat: Option<ProResQuantMat>,
}

/// The quantisation matrices `prores_ks` accepts by name.
///
/// An enum rather than a free string on purpose: ffmpeg rejects an unknown
/// value outright ("Undefined constant") and kills the encode, so a preset or
/// imported job config carrying a typo would fail the whole job on an option
/// the user cannot see. Same reasoning as `ColorMetadata::from_raw` and
/// `parse_ratio` — validate, never forward.
///
/// The plugin also offers `default` (the flat matrix), deliberately not exposed:
/// it is not what anyone reaching for this wants, and every option in a curated
/// dropdown has to earn its place.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ProResQuantMat {
    /// Match the profile — what the encoder does with no option at all.
    Auto,
    Proxy,
    Lt,
    Standard,
    Hq,
}

impl ProResQuantMat {
    /// The name to pass to `-quant_mat`. All five verified accepted by the
    /// bundled encoder.
    pub fn ffmpeg_name(&self) -> &'static str {
        match self {
            ProResQuantMat::Auto => "auto",
            ProResQuantMat::Proxy => "proxy",
            ProResQuantMat::Lt => "lt",
            ProResQuantMat::Standard => "standard",
            ProResQuantMat::Hq => "hq",
        }
    }
}

fn default_encoder_preset() -> String {
    "medium".to_string()
}

fn default_quality() -> i32 {
    18
}

/// SVT-AV1's default preset in VapourBox (docs/reports/task-40-av1-svtav1).
/// Mirrors `VideoCodec.defaultPreset` in `app/lib/models/video_job.dart`.
pub const SVT_AV1_DEFAULT_PRESET: &str = "6";

/// Audio handling mode for output.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum AudioMode {
    /// Copy audio stream without re-encoding.
    #[default]
    Passthrough,
    /// Re-encode audio with selected codec and quality.
    Convert,
    /// No audio in output.
    None,
}

/// Audio codecs for re-encoding.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub enum AudioCodec {
    #[default]
    #[serde(rename = "aac")]
    Aac,
    #[serde(rename = "libmp3lame")]
    Mp3,
    #[serde(rename = "ac3")]
    Ac3,
    #[serde(rename = "flac")]
    Flac,
    #[serde(rename = "libopus")]
    Opus,
    #[serde(rename = "pcm_s16le")]
    Pcm,
}

impl AudioCodec {
    /// Get the FFmpeg codec name.
    pub fn ffmpeg_name(&self) -> &'static str {
        match self {
            AudioCodec::Aac => "aac",
            AudioCodec::Mp3 => "libmp3lame",
            AudioCodec::Ac3 => "ac3",
            AudioCodec::Flac => "flac",
            AudioCodec::Opus => "libopus",
            AudioCodec::Pcm => "pcm_s16le",
        }
    }

    /// Whether this is a lossless codec (no bitrate needed).
    pub fn is_lossless(&self) -> bool {
        matches!(self, AudioCodec::Flac | AudioCodec::Pcm)
    }

    /// Every codec, in the app's dropdown order. Kept complete by
    /// `every_audio_codec_is_listed`.
    pub const ALL: &'static [AudioCodec] = &[
        AudioCodec::Aac,
        AudioCodec::Mp3,
        AudioCodec::Ac3,
        AudioCodec::Flac,
        AudioCodec::Opus,
        AudioCodec::Pcm,
    ];

    /// The codec's short name, as messages print it. Twin of Dart's
    /// `AudioCodec.shortName`.
    pub fn short_name(&self) -> &'static str {
        match self {
            AudioCodec::Aac => "AAC",
            AudioCodec::Mp3 => "MP3",
            AudioCodec::Ac3 => "AC-3",
            AudioCodec::Flac => "FLAC",
            AudioCodec::Opus => "Opus",
            AudioCodec::Pcm => "PCM",
        }
    }

}

/// "A", "A or B", "A, B or C".
pub(crate) fn join_or(items: &[&str]) -> String {
    match items {
        [] => String::new(),
        [one] => (*one).to_string(),
        [rest @ .., last] => format!("{} or {}", rest.join(", "), last),
    }
}

/// Audio quality presets (bitrate in kbps).
/// Serializes as integers to match Dart's json_serializable output.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AudioQuality {
    Low,
    Medium,
    #[default]
    High,
    VeryHigh,
}

impl AudioQuality {
    /// Get the bitrate in kbps.
    pub fn bitrate(&self) -> i32 {
        match self {
            AudioQuality::Low => 96,
            AudioQuality::Medium => 128,
            AudioQuality::High => 192,
            AudioQuality::VeryHigh => 256,
        }
    }

    fn from_int(value: i64) -> Option<Self> {
        match value {
            96 => Some(AudioQuality::Low),
            128 => Some(AudioQuality::Medium),
            192 => Some(AudioQuality::High),
            256 => Some(AudioQuality::VeryHigh),
            _ => None,
        }
    }
}

impl serde::Serialize for AudioQuality {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: serde::Serializer,
    {
        serializer.serialize_i32(self.bitrate())
    }
}

impl<'de> serde::Deserialize<'de> for AudioQuality {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct AudioQualityVisitor;

        impl<'de> serde::de::Visitor<'de> for AudioQualityVisitor {
            type Value = AudioQuality;

            fn expecting(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
                formatter.write_str("an integer (96, 128, 192, or 256)")
            }

            fn visit_i64<E>(self, value: i64) -> Result<AudioQuality, E>
            where
                E: serde::de::Error,
            {
                AudioQuality::from_int(value)
                    .ok_or_else(|| E::custom(format!("unknown audio quality: {}", value)))
            }

            fn visit_u64<E>(self, value: u64) -> Result<AudioQuality, E>
            where
                E: serde::de::Error,
            {
                self.visit_i64(value as i64)
            }
        }

        deserializer.deserialize_any(AudioQualityVisitor)
    }
}

/// Output chroma subsampling format.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
/// Mirrors `ChromaSubsampling` in `app/lib/models/encoding_settings.dart` — the
/// serde names here must match that enum's `value` strings.
pub enum ChromaSubsampling {
    /// Keep original format (no conversion), bit depth included.
    #[default]
    Original,
    /// Convert to 8-bit YUV420 for maximum compatibility.
    Yuv420,
    /// Convert to 10-bit YUV420 — the only 10-bit layout NVENC, QSV and AMF can
    /// encode, so it keeps a 10-bit source's grading where 4:2:2 fails outright
    /// on most GPUs (issue #74).
    Yuv420P10,
    /// Convert to 8-bit YUV422 for higher chroma quality.
    Yuv422,
    /// Convert to 10-bit YUV422 — keeps a 10-bit source's precision while
    /// normalizing chroma, and gives an 8-bit source headroom for gradients.
    Yuv422P10,
    /// Convert to 10-bit YUV444 — full chroma resolution. Needed by ProRes 4444
    /// and 4444 XQ, which store 4:4:4; no hardware encoder in this app takes it.
    ///
    /// Verified end to end before shipping, because a format the Y4M pipe
    /// cannot name is a hard job failure rather than an error (the `Turn90`
    /// 4:4:0 trap): vspipe emits the header `C444p10` and ffmpeg's demuxer
    /// accepts it. Note ffmpeg's Y4M *muxer* calls both this and the
    /// already-shipping `yuv422p10le` "not an official yuv4mpegpipe pixel
    /// format" — irrelevant here, because vspipe is the muxer, not ffmpeg.
    Yuv444P10,
}

impl ChromaSubsampling {
    /// Every variant, so tests can sweep them instead of hand-listing.
    ///
    /// The hand-written list this replaces had gone stale without failing —
    /// `Yuv420P10` was missing from it, so that variant was never checked at
    /// all. `every_chroma_subsampling_is_listed` keeps this honest from both
    /// ends: a match with no catch-all makes a new variant a compile error, and
    /// the length assertion then fails until it is added here too.
    ///
    /// Only tests read it, and `#[cfg(test)]` would not do — the integration
    /// tests in `worker/tests/` are a separate crate linking this library
    /// normally, so it has to exist in an ordinary build. `impl VideoCodec`
    /// carries the same attribute across its whole block for the same reason.
    #[allow(dead_code)]
    pub const ALL: &'static [ChromaSubsampling] = &[
        ChromaSubsampling::Original,
        ChromaSubsampling::Yuv420,
        ChromaSubsampling::Yuv420P10,
        ChromaSubsampling::Yuv422,
        ChromaSubsampling::Yuv422P10,
        ChromaSubsampling::Yuv444P10,
    ];

    /// The VapourSynth format constant the pipeline converts to, or `None` for
    /// `Original` (no conversion at all).
    pub fn vapoursynth_format(&self) -> Option<&'static str> {
        match self {
            ChromaSubsampling::Original => None,
            ChromaSubsampling::Yuv420 => Some("vs.YUV420P8"),
            ChromaSubsampling::Yuv420P10 => Some("vs.YUV420P10"),
            ChromaSubsampling::Yuv422 => Some("vs.YUV422P8"),
            ChromaSubsampling::Yuv422P10 => Some("vs.YUV422P10"),
            ChromaSubsampling::Yuv444P10 => Some("vs.YUV444P10"),
        }
    }

    /// The same format as an FFmpeg pixel-format name — what actually comes out
    /// of the Y4M pipe once the conversion above has run. `None` for `Original`,
    /// where the format is the source's and only the pipe knows it.
    ///
    /// Keep in step with [`vapoursynth_format`](Self::vapoursynth_format): the
    /// two describe the same conversion, and
    /// `chroma_subsampling_names_agree` fails if a variant gains one and not
    /// the other.
    pub fn ffmpeg_pix_fmt(&self) -> Option<&'static str> {
        match self {
            ChromaSubsampling::Original => None,
            ChromaSubsampling::Yuv420 => Some("yuv420p"),
            ChromaSubsampling::Yuv420P10 => Some("yuv420p10le"),
            ChromaSubsampling::Yuv422 => Some("yuv422p"),
            ChromaSubsampling::Yuv422P10 => Some("yuv422p10le"),
            ChromaSubsampling::Yuv444P10 => Some("yuv444p10le"),
        }
    }
}

impl EncodingSettings {
    /// Why this job's audio can't be written, or `None` (task #39). Only
    /// Convert can ask for a pair the container can't hold: Passthrough's
    /// restored track is `restored_passthrough_codec`, chosen per container,
    /// and its copies are checked by the app before the job starts. Under
    /// Convert the chosen codec encodes every audio stream, the restored
    /// track included, so one check covers them all. Refused whether or not
    /// the source has sound: the settings describe an output that can't exist.
    pub fn audio_container_problem(&self) -> Option<String> {
        // A job's own check (`VideoJob::audio_container_problem`) also asks
        // when only some streams convert (Track selection, task #185).
        match self.audio_mode {
            AudioMode::Convert => self.audio_codec.container_problem(self.container),
            AudioMode::Passthrough | AudioMode::None => None,
        }
    }

    /// The cache override to write into the script, if any. Zero is not a
    /// usable limit — VapourSynth would flush on every frame — so it means
    /// "no override", the same as leaving it unset.
    pub fn effective_max_cache_size_mb(&self) -> Option<u32> {
        self.max_cache_size_mb.filter(|mb| *mb > 0)
    }

    /// The output colour format the script actually converts to: the user's
    /// choice, except where the codec stores one format and only one
    /// ([`VideoCodec::fixed_output_format`]: v210, and every ProRes profile).
    ///
    /// The conversion is done here, in the script, where `_FieldBased` makes
    /// zimg field-aware. Left to ffmpeg's `-pix_fmt`, an interlaced 4:2:0
    /// source would have its two fields' chroma blended together (measured:
    /// rows of 64/192 came out 84/172; docs/reports/2026-11-prores-script-chroma),
    /// and a user-selected 8-bit format would be reduced first and padded
    /// back up, losing depth for nothing. `v210ChromaPinWarning` and
    /// `proresChromaPinWarning` in `app/lib/utils/pixel_format.dart` tell the
    /// user, pinned to `v210_stores_422_10_whatever_is_selected` and
    /// `prores_converts_to_its_profile_format_whatever_is_selected`.
    pub fn effective_chroma_subsampling(&self) -> ChromaSubsampling {
        self.codec
            .fixed_output_format()
            .unwrap_or(self.chroma_subsampling)
    }
}

impl Default for EncodingSettings {
    fn default() -> Self {
        Self {
            codec: VideoCodec::default(),
            encoder_preset: default_encoder_preset(),
            quality: default_quality(),
            audio_mode: AudioMode::default(),
            audio_codec: AudioCodec::default(),
            audio_codec_auto: false,
            track_settings_version: None,
            subtitle_delivery: SubtitleDelivery::default(),
            burn_in: BurnInChoice::default(),
            burn_in_language: None,
            burn_in_file: None,
            audio_quality: AudioQuality::default(),
            chroma_subsampling: ChromaSubsampling::default(),
            custom_ffmpeg_args: String::new(),
            custom_vapoursynth: String::new(),
            max_cache_size_mb: None,
            container: ContainerFormat::default(),
            video_bitrate_kbps: None,
            prores_vendor_apl0: false,
            prores_bits_per_mb: None,
            prores_quant_mat: None,
        }
    }
}

/// Supported video codecs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub enum VideoCodec {
    // Software encoders
    #[default]
    #[serde(rename = "libx264")]
    H264,

    #[serde(rename = "libx265")]
    H265,

    /// AV1 through SVT-AV1 (task #40). 8- or 10-bit 4:2:0 only, in MP4 or
    /// MKV; the script converts anything else (`VideoJob::output_chroma_subsampling`).
    /// Every bundled FFmpeg has `libsvtav1` from deps 1.17.0-rc2 (task #45);
    /// the app still checks for it (`HardwareEncoderDetector`), as an FFmpeg
    /// without it shows AV1 unavailable rather than failing the encode.
    #[serde(rename = "libsvtav1")]
    Av1,

    // NVIDIA NVENC
    #[serde(rename = "h264_nvenc")]
    H264Nvenc,

    #[serde(rename = "hevc_nvenc")]
    H265Nvenc,

    // Intel QSV
    #[serde(rename = "h264_qsv")]
    H264Qsv,

    #[serde(rename = "hevc_qsv")]
    H265Qsv,

    // Apple VideoToolbox
    #[serde(rename = "h264_videotoolbox")]
    H264Videotoolbox,

    #[serde(rename = "hevc_videotoolbox")]
    H265Videotoolbox,

    // AMD AMF
    #[serde(rename = "h264_amf")]
    H264Amf,

    #[serde(rename = "hevc_amf")]
    H265Amf,

    // Lossless / ProRes
    #[serde(rename = "ffv1")]
    FFV1,

    #[serde(rename = "huffyuv")]
    Huffyuv,

    #[serde(rename = "ffvhuff")]
    Ffvhuff,

    #[serde(rename = "prores_ks -profile:v 0")]
    ProResProxy,

    #[serde(rename = "prores_ks -profile:v 1")]
    ProResLT,

    #[serde(rename = "prores_ks -profile:v 2")]
    ProRes422,

    #[serde(rename = "prores_ks -profile:v 3")]
    ProResHQ,

    #[serde(rename = "prores_ks -profile:v 4")]
    ProRes4444,

    #[serde(rename = "prores_ks -profile:v 5")]
    ProRes4444Xq,

    // Uncompressed
    /// Uncompressed 10-bit 4:2:2 (`v210`), the editing intermediate Premiere
    /// and Resolve take natively. Always stored as `yuv422p10le`, which the
    /// script produces itself (see `EncodingSettings::effective_chroma_subsampling`).
    #[serde(rename = "v210")]
    V210,
}

/// [`VideoJob::grid_output`]: the sizes of a picture off a chroma grid on
/// its way out (task #97), each (width, height).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GridOutput {
    /// The picture: the stored size less the crop (one more real line on a
    /// side the crop took the repeated line from).
    pub picture: (i32, i32),
    /// The clip's size where the script reaches `GRID_PAD_TO` (just before
    /// the output format conversion): the padded source less the crop.
    pub script_in: (i32, i32),
    /// The size the script delivers: the picture rounded up to every grid
    /// it must sit on (the pipe's, the output format's, the encoder's).
    pub script: (i32, i32),
    /// The size the encoder is given: the picture rounded up to the
    /// encoder's own steps. The encoder's `crop` takes `script` to this.
    pub encoded: (i32, i32),
}

/// How a codec declares a still-interlaced picture's field order
/// (`VideoCodec::field_order_signal`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FieldOrderSignal {
    /// Not declared: the file says progressive (or nothing).
    None,
    /// `-top 1|0` on the pipe input; the container (and FFV1's bitstream)
    /// records it. Pixels unchanged.
    Container,
    /// `-top`, and ProRes codes the frame as fields (`-flags +ildct`), which
    /// sets its own frame header's field flag.
    ProResFields,
    /// `-top`, `-flags +ildct` and `-x264-params tff=1|bff=1`: libx264 codes
    /// the picture interlaced (MBAFF). Not at a 4:2:0 height that isn't a
    /// multiple of 4: see `VideoJob::field_order_signal` (task #92).
    X264Interlaced,
}

/// Encoder family for grouping quality/preset logic.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EncoderFamily {
    Software,
    Nvenc,
    Qsv,
    Videotoolbox,
    Amf,
    ProRes,
    Lossless,
    /// v210: no quality, no preset, a data rate fixed by the frame size.
    Uncompressed,
    /// SVT-AV1: CRF 0-63 and numeric presets, so not `Software`, whose
    /// presets are x264's words.
    SvtAv1,
}

#[allow(dead_code)]
impl VideoCodec {
    /// Get the FFmpeg codec string.
    pub fn ffmpeg_codec(&self) -> &'static str {
        match self {
            VideoCodec::H264 => "libx264",
            VideoCodec::H265 => "libx265",
            VideoCodec::Av1 => "libsvtav1",
            VideoCodec::H264Nvenc => "h264_nvenc",
            VideoCodec::H265Nvenc => "hevc_nvenc",
            VideoCodec::H264Qsv => "h264_qsv",
            VideoCodec::H265Qsv => "hevc_qsv",
            VideoCodec::H264Videotoolbox => "h264_videotoolbox",
            VideoCodec::H265Videotoolbox => "hevc_videotoolbox",
            VideoCodec::H264Amf => "h264_amf",
            VideoCodec::H265Amf => "hevc_amf",
            VideoCodec::FFV1 => "ffv1",
            VideoCodec::Huffyuv => "huffyuv",
            VideoCodec::Ffvhuff => "ffvhuff",
            VideoCodec::ProResProxy => "prores_ks",
            VideoCodec::ProResLT => "prores_ks",
            VideoCodec::ProRes422 => "prores_ks",
            VideoCodec::ProResHQ => "prores_ks",
            VideoCodec::ProRes4444 => "prores_ks",
            VideoCodec::ProRes4444Xq => "prores_ks",
            VideoCodec::V210 => "v210",
        }
    }

    /// Every variant, so tests can sweep them instead of hand-listing.
    /// Kept complete by `every_video_codec_is_listed`.
    pub const ALL: &'static [VideoCodec] = &[
        VideoCodec::H264,
        VideoCodec::H265,
        VideoCodec::Av1,
        VideoCodec::H264Nvenc,
        VideoCodec::H265Nvenc,
        VideoCodec::H264Qsv,
        VideoCodec::H265Qsv,
        VideoCodec::H264Videotoolbox,
        VideoCodec::H265Videotoolbox,
        VideoCodec::H264Amf,
        VideoCodec::H265Amf,
        VideoCodec::FFV1,
        VideoCodec::Huffyuv,
        VideoCodec::Ffvhuff,
        VideoCodec::ProResProxy,
        VideoCodec::ProResLT,
        VideoCodec::ProRes422,
        VideoCodec::ProResHQ,
        VideoCodec::ProRes4444,
        VideoCodec::ProRes4444Xq,
        VideoCodec::V210,
    ];

    /// Get the ProRes profile value, if applicable.
    ///
    /// Deliberately exhaustive — no catch-all arm. `build_encoder_quality_args`
    /// dispatches on this while its fallthrough dispatches on
    /// `encoder_family()`, so a new ProRes variant that reached the family but
    /// not this table would emit no `-profile:v` at all and `prores_ks` would
    /// silently default to profile 2. A compile error is the right way to find
    /// that out.
    pub fn prores_profile(&self) -> Option<i32> {
        match self {
            VideoCodec::ProResProxy => Some(0),
            VideoCodec::ProResLT => Some(1),
            VideoCodec::ProRes422 => Some(2),
            VideoCodec::ProResHQ => Some(3),
            VideoCodec::ProRes4444 => Some(4),
            VideoCodec::ProRes4444Xq => Some(5),
            VideoCodec::H264
            | VideoCodec::H265
            | VideoCodec::Av1
            | VideoCodec::H264Nvenc
            | VideoCodec::H265Nvenc
            | VideoCodec::H264Qsv
            | VideoCodec::H265Qsv
            | VideoCodec::H264Videotoolbox
            | VideoCodec::H265Videotoolbox
            | VideoCodec::H264Amf
            | VideoCodec::H265Amf
            | VideoCodec::FFV1
            | VideoCodec::Huffyuv
            | VideoCodec::Ffvhuff
            | VideoCodec::V210 => None,
        }
    }

    /// Check if this is a ProRes codec.
    pub fn is_prores(&self) -> bool {
        self.prores_profile().is_some()
    }

    /// Check if this is FFV1 codec.
    pub fn is_ffv1(&self) -> bool {
        matches!(self, VideoCodec::FFV1)
    }

    /// Check if this is a lossless codec (FFV1, HuffYUV, FFVHuff).
    pub fn is_lossless(&self) -> bool {
        matches!(self.encoder_family(), EncoderFamily::Lossless)
    }

    /// Whether this is an uncompressed codec (v210). Deliberately not part of
    /// `is_lossless`: that family defaults to AVI and is grouped as "Lossless"
    /// in the UI, while v210 is an editing intermediate that belongs in MOV.
    pub fn is_uncompressed(&self) -> bool {
        matches!(self.encoder_family(), EncoderFamily::Uncompressed)
    }

    /// Whether this is an editing intermediate (ProRes, v210): a file made to
    /// be cut in an NLE, not delivered. It gets no `+faststart`
    /// (`pipeline_executor::uses_faststart`) and 24-bit PCM for a restored audio
    /// track under Passthrough in every container (AVI gives it to every codec;
    /// `audio_restoration::restored_passthrough_codec`).
    /// Field-order flagging is decided separately (`field_order_signal`).
    pub fn is_editing_intermediate(&self) -> bool {
        self.is_prores() || self.is_uncompressed()
    }

    /// How this codec declares a still-interlaced picture's field order (see
    /// `ScriptGenerator::output_field_order`, `pipeline_executor::field_order_args`).
    /// Measured in docs/reports/2026-11-field-order-other-codecs.
    ///
    /// Deliberately exhaustive — no catch-all arm — so a new codec cannot be
    /// added without deciding this.
    pub fn field_order_signal(&self) -> FieldOrderSignal {
        match self {
            // Metadata only, and lossless either way: MKV's FieldOrder, MOV's
            // `fiel`. FFV1 also writes it in its own bitstream, so it survives
            // even in AVI. The decoded pixels are bit-identical.
            VideoCodec::V210 | VideoCodec::FFV1 | VideoCodec::Huffyuv | VideoCodec::Ffvhuff => {
                FieldOrderSignal::Container
            }
            VideoCodec::ProResProxy
            | VideoCodec::ProResLT
            | VideoCodec::ProRes422
            | VideoCodec::ProResHQ
            | VideoCodec::ProRes4444
            | VideoCodec::ProRes4444Xq => FieldOrderSignal::ProResFields,
            // Real interlaced coding (MBAFF). At equal bitrate it beat coding
            // the woven frame as progressive on every fixture. A 4:2:0 picture
            // whose height isn't a multiple of 4 can't be coded so, and the job
            // downgrades it (`VideoJob::field_order_signal`, task #92).
            VideoCodec::H264 => FieldOrderSignal::X264Interlaced,
            // x265 has no interlaced coding: its `interlace` mode declares
            // every woven frame to be a single field (`field_seq_flag=1`), and
            // a container-only flag is read by AVFoundation but not by
            // FFmpeg-based players, so the two would disagree about one file.
            // The hardware encoders can't code fields either (VideoToolbox
            // ignores `+ildct`) or can't be verified (NVENC, QSV, AMF).
            // AV1 has no interlaced coding tools at all.
            VideoCodec::H265
            | VideoCodec::Av1
            | VideoCodec::H264Nvenc
            | VideoCodec::H265Nvenc
            | VideoCodec::H264Qsv
            | VideoCodec::H265Qsv
            | VideoCodec::H264Videotoolbox
            | VideoCodec::H265Videotoolbox
            | VideoCodec::H264Amf
            | VideoCodec::H265Amf => FieldOrderSignal::None,
        }
    }

    /// Whether the encoder writes HDR10's mastering display and content light
    /// level into the video stream itself (SEI messages, AV1 metadata OBUs)
    /// when its input carries them, so they survive outside the container's
    /// own copy. Read by the job log only: every codec's input is given them
    /// (`HdrMetadata::input_args`). x264, x265, SVT-AV1 and VideoToolbox are
    /// measured; NVENC, QSV and AMF are read from FFmpeg 9.0's source
    /// (docs/reports/task-198-hdr10-static-metadata).
    pub fn writes_hdr_metadata_in_stream(&self) -> bool {
        match self {
            VideoCodec::H264
            | VideoCodec::H265
            | VideoCodec::Av1
            | VideoCodec::H265Nvenc
            | VideoCodec::H265Qsv
            | VideoCodec::H264Amf
            | VideoCodec::H265Amf => true,
            VideoCodec::H264Nvenc
            | VideoCodec::H264Qsv
            | VideoCodec::H264Videotoolbox
            | VideoCodec::H265Videotoolbox
            | VideoCodec::FFV1
            | VideoCodec::Huffyuv
            | VideoCodec::Ffvhuff
            | VideoCodec::V210
            | VideoCodec::ProResProxy
            | VideoCodec::ProResLT
            | VideoCodec::ProRes422
            | VideoCodec::ProResHQ
            | VideoCodec::ProRes4444
            | VideoCodec::ProRes4444Xq => false,
        }
    }

    /// Whether the output is flagged with the picture's field order when it is
    /// still interlaced. See [`Self::field_order_signal`].
    pub fn flags_field_order(&self) -> bool {
        self.field_order_signal() != FieldOrderSignal::None
    }

    /// The one output format this codec stores, whatever Color Format is
    /// selected, or `None` when the selection applies. The script converts to
    /// it itself (see [`EncodingSettings::effective_chroma_subsampling`]), and
    /// [`forced_pix_fmt`](Self::forced_pix_fmt) pins the same format as a
    /// guard (`fixed_output_format_agrees_with_the_pin`).
    ///
    /// ProRes is derived from the profile number, as the pin is, so a profile
    /// added later cannot be missed: 4 and above store 4:4:4, the rest 4:2:2,
    /// all at 10 bits (`prores_ks` has no other depth).
    pub fn fixed_output_format(&self) -> Option<ChromaSubsampling> {
        if self.is_uncompressed() {
            return Some(ChromaSubsampling::Yuv422P10);
        }
        self.prores_profile().map(|profile| {
            if profile >= 4 {
                ChromaSubsampling::Yuv444P10
            } else {
                ChromaSubsampling::Yuv422P10
            }
        })
    }

    /// Whether this codec limits the output to 4:2:0 at 8 or 10 bits (SVT-AV1's
    /// main profile: `libsvtav1` takes `yuv420p` and `yuv420p10le` and nothing
    /// else). Unlike [`fixed_output_format`](Self::fixed_output_format) the
    /// result depends on the source, so it is resolved by
    /// [`VideoJob::output_chroma_subsampling`]. Left to ffmpeg, a 4:2:2 or
    /// 12-bit picture is converted by swscale, which is neither field-aware
    /// nor the script's dither (docs/reports/task-40-av1-svtav1).
    pub fn limits_to_420_10(&self) -> bool {
        matches!(self, VideoCodec::Av1)
    }

    /// FFmpeg output pixel format to force for this codec, given the format the
    /// pipeline will actually hand it (`encoder_input`, from
    /// [`VideoJob::encoder_input_pix_fmt`]). `None` leaves the choice to
    /// ffmpeg's own negotiation.
    ///
    /// Two of these are unconditional, because the encoder takes one format
    /// whatever the source was. The NVENC/QSV arm is not: it must only fire
    /// when the pipeline's format is genuinely unencodable, or it would drag a
    /// perfectly good 10-bit 4:2:0 source down to 8-bit for no reason.
    ///
    /// **Do not assume ffmpeg's negotiation handles this.** An encoder's
    /// declared pix_fmt list is static, but NVENC's real capabilities are
    /// queried from the driver at `avcodec_open2`. A recent ffmpeg built
    /// against NVENC SDK 13 advertises `yuv422p` on `h264_nvenc` for
    /// Blackwell's 4:2:2 support, so negotiation happily picks it for a 4:2:2
    /// source — and every pre-Blackwell card then fails the job outright with
    /// "YUV422P not supported / No capable devices found" (issue #74, on an
    /// RTX 4070 Super). Negotiation cannot avoid this, because the list it
    /// negotiates against is wrong for the hardware in the machine.
    ///
    /// Custom FFmpeg Arguments still wins in every case: they are appended
    /// last, so a later `-pix_fmt` overrides this one. That is the escape hatch
    /// for someone whose card really does have the mode we refuse to assume.
    pub fn forced_pix_fmt(&self, encoder_input: &str) -> Option<&'static str> {
        // ProRes: the profile decides the chroma, and ffmpeg's negotiation does
        // not know that. Measured against the bundled build — `prores_ks` with
        // `-profile:v 4` auto-selects `yuv422p10le` from a yuv420p input,
        // exactly as `-profile:v 2` does, because format negotiation never
        // looks at the profile. Left alone, ProRes 4444 therefore writes a file
        // stamped 4444 that carries 4:2:2, which is the profile's whole point
        // discarded silently.
        //
        // The 4:2:2 profiles are pinned for symmetry rather than necessity:
        // `yuv422p10le` is the only 4:2:2 format the encoder has, so it is what
        // negotiation already picks. Verified on pal-sd-25.mov at all four
        // profiles — identical `framemd5` with and without the flag, so this
        // changes nothing for anyone already encoding ProRes.
        //
        // Since the script converts to the profile's format itself
        // (`fixed_output_format`), field-aware, this is a guard rather than a
        // conversion: ffmpeg's own 4:2:0 -> 4:2:2 conversion blends the two
        // fields' chroma of an interlaced picture.
        if let Some(profile) = self.prores_profile() {
            return Some(if profile >= 4 {
                "yuv444p10le" // 4444 and 4444 XQ. Alpha is never carried here,
                              // so the plain 444 format, not yuva444p10le.
            } else {
                "yuv422p10le" // Proxy, LT, 422, 422 HQ.
            });
        }

        match self {
            // Classic HuffYUV only supports yuv422p (not yuv420p); ffvhuff and
            // the others accept yuv420p.
            VideoCodec::Huffyuv => return Some("yuv422p"),
            // v210 stores 10-bit 4:2:2 and nothing else. The script already
            // delivers exactly that (`effective_chroma_subsampling`), field-
            // aware, so this is a guard rather than a conversion: ffmpeg's own
            // 4:2:0 -> 4:2:2 conversion blends the two fields' chroma.
            VideoCodec::V210 => return Some("yuv422p10le"),
            // AMF takes nv12 natively. Left to negotiate, ffmpeg will hand a
            // >8-bit source to the encoder as p010, and 10-bit HEVC encode is
            // only supported on some AMD ASICs — where it isn't, the AMF
            // runtime faults (0xC0000005) instead of failing cleanly, which is
            // one candidate for the crashes in issue #51. h264_amf has no
            // 10-bit mode at all. Pinning nv12 makes the conversion explicit
            // and identical on every card.
            VideoCodec::H264Amf | VideoCodec::H265Amf => return Some("nv12"),
            // SVT-AV1 takes 4:2:0 at 8 or 10 bits. The script already delivers
            // one of them (`VideoJob::output_chroma_subsampling`), field-aware,
            // so this is a guard that keeps the pipeline's depth.
            VideoCodec::Av1 => {
                let (_, depth) = crate::pixel_format::chroma_and_depth(encoder_input);
                return Some(if depth > 8 { "yuv420p10le" } else { "yuv420p" });
            }
            _ => {}
        }

        let family = self.encoder_family();
        if !matches!(family, EncoderFamily::Nvenc | EncoderFamily::Qsv) {
            return None;
        }

        let (class, depth) = crate::pixel_format::chroma_and_depth(encoder_input);

        // 4:2:0 is the only chroma layout every NVENC and QSV part encodes.
        // 4:2:2 is Blackwell-only on NVENC and needs a recent VDENC on QSV;
        // 4:4:4 needs a profile this pipeline never selects (`build_encoder_
        // quality_args` pins h264_nvenc to `-profile:v high`, which is 4:2:0).
        let chroma_unsupported = class != crate::pixel_format::ChromaClass::C420;
        // Neither family has a 10-bit H.264 mode at all.
        let depth_unsupported = depth > 8 && self.is_h264();

        if !chroma_unsupported && !depth_unsupported {
            return None;
        }

        // NVENC names planar 4:2:0 `yuv420p`; QSV's native format is the
        // semi-planar `nv12`. Both are 8-bit 4:2:0 and either encoder accepts
        // either, but each family's own name is the one that avoids a
        // needless swscale hop.
        let planar = matches!(family, EncoderFamily::Nvenc);
        Some(if self.is_h264() {
            // H.264: 8-bit 4:2:0 is the only option on either family.
            if planar { "yuv420p" } else { "nv12" }
        } else if depth > 8 {
            // HEVC: drop the chroma, but keep the source's precision. Every
            // NVENC from Pascal on, and every QSV with an HEVC VDENC, takes
            // 10-bit 4:2:0.
            "p010le"
        } else if planar {
            "yuv420p"
        } else {
            "nv12"
        })
    }

    /// The size steps (across, down) this encoder can store a picture of
    /// `pix_fmt` at: `(1, 1)` when it takes any size. Measured against the
    /// bundled FFmpeg 9.0.2 (task #97, docs/reports/task-97-off-grid-sources):
    /// FFV1, SVT-AV1 and ProRes store a 63x33 picture as it is; x264 and x265
    /// refuse a size off the format's chroma grid; HuffYUV and v210 refuse an
    /// odd width in any format, FFVHuff in an 8-bit subsampled one; VideoToolbox
    /// takes the frame and silently drops the odd row and column, so it is
    /// held to even sizes, as are NVENC, QSV and AMF (4:2:0 / nv12 encoders
    /// nobody can check here). `encoder_size_step_test.rs` holds the software
    /// rows to the bundle. Exhaustive on purpose: a new codec must say.
    pub fn size_step(&self, pix_fmt: &str) -> (i32, i32) {
        let grid = crate::pixel_format::chroma_grid(pix_fmt);
        match self {
            VideoCodec::FFV1
            | VideoCodec::Av1
            | VideoCodec::ProResProxy
            | VideoCodec::ProResLT
            | VideoCodec::ProRes422
            | VideoCodec::ProResHQ
            | VideoCodec::ProRes4444
            | VideoCodec::ProRes4444Xq => (1, 1),
            VideoCodec::H264 | VideoCodec::H265 => grid,
            // FFVHuff refuses an odd width only for 8-bit subsampled formats
            // ("Width must be even for this colorspace"); deeper ones store it.
            VideoCodec::Ffvhuff => {
                let (_, depth) = crate::pixel_format::chroma_and_depth(pix_fmt);
                if grid.0 > 1 && depth <= 8 { (2, 1) } else { (1, 1) }
            }
            VideoCodec::Huffyuv | VideoCodec::V210 => (2, 1),
            VideoCodec::H264Videotoolbox
            | VideoCodec::H265Videotoolbox
            | VideoCodec::H264Nvenc
            | VideoCodec::H265Nvenc
            | VideoCodec::H264Qsv
            | VideoCodec::H265Qsv
            | VideoCodec::H264Amf
            | VideoCodec::H265Amf => (2, 2),
        }
    }

    /// Encoder presets this codec accepts. Mirrors `availablePresets` in
    /// `app/lib/models/video_job.dart` — keep the two in step.
    pub fn available_presets(&self) -> &'static [&'static str] {
        match self.encoder_family() {
            EncoderFamily::Software => &[
                "ultrafast", "superfast", "veryfast", "faster", "fast", "medium",
                "slow", "slower", "veryslow", "placebo",
            ],
            EncoderFamily::Nvenc => &["p1", "p2", "p3", "p4", "p5", "p6", "p7"],
            EncoderFamily::Qsv => &[
                "veryfast", "faster", "fast", "medium", "slow", "slower", "veryslow",
            ],
            EncoderFamily::Amf => &["speed", "balanced", "quality"],
            // SVT-AV1's presets run -2..13; 0 and below are hours a minute,
            // and SVT itself warns that 11 and up are for automation only
            // ("visual artifacts may occur").
            EncoderFamily::SvtAv1 => &["1", "2", "3", "4", "5", "6", "7", "8", "9", "10"],
            // VideoToolbox, ProRes, the lossless codecs and v210 take no preset.
            _ => &[],
        }
    }

    /// The preset to fall back on when the configured one isn't accepted.
    pub fn default_preset(&self) -> &'static str {
        match self.encoder_family() {
            EncoderFamily::Nvenc => "p4",
            EncoderFamily::Amf => "balanced",
            EncoderFamily::SvtAv1 => SVT_AV1_DEFAULT_PRESET,
            _ => "medium",
        }
    }

    /// The configured preset if this encoder accepts it, else its default.
    ///
    /// Preset vocabularies are per-family and don't overlap — x264's "medium"
    /// means nothing to AMF, which wants speed/balanced/quality. A saved preset
    /// or an imported job config can pair a codec with another family's preset,
    /// and passing that through makes ffmpeg reject the option and fail the
    /// whole encode. Falling back keeps the job running with a sane setting.
    pub fn normalized_preset(&self, configured: &str) -> String {
        let allowed = self.available_presets();
        if allowed.is_empty() || allowed.contains(&configured) {
            configured.to_string()
        } else {
            self.default_preset().to_string()
        }
    }

    /// Whether this codec produces H.264 output.
    pub fn is_h264(&self) -> bool {
        matches!(self, VideoCodec::H264 | VideoCodec::H264Nvenc | VideoCodec::H264Qsv |
                       VideoCodec::H264Videotoolbox | VideoCodec::H264Amf)
    }

    /// Whether this codec produces H.265 output.
    pub fn is_h265(&self) -> bool {
        matches!(self, VideoCodec::H265 | VideoCodec::H265Nvenc | VideoCodec::H265Qsv |
                       VideoCodec::H265Videotoolbox | VideoCodec::H265Amf)
    }

    /// Whether this codec produces AV1 output.
    pub fn is_av1(&self) -> bool {
        matches!(self, VideoCodec::Av1)
    }

    /// The quality (`-crf`) range this codec accepts. A saved preset or an
    /// imported job can carry any number, so the executor clamps to it.
    pub fn crf_range(&self) -> (i32, i32) {
        if self.is_av1() {
            (0, 63)
        } else {
            (0, 51)
        }
    }

    /// Whether this is a hardware-accelerated encoder.
    pub fn is_hardware(&self) -> bool {
        !matches!(
            self.encoder_family(),
            EncoderFamily::Software
                | EncoderFamily::SvtAv1
                | EncoderFamily::ProRes
                | EncoderFamily::Lossless
                | EncoderFamily::Uncompressed
        )
    }

    /// Get the encoder family for this codec.
    pub fn encoder_family(&self) -> EncoderFamily {
        match self {
            VideoCodec::H264 | VideoCodec::H265 => EncoderFamily::Software,
            VideoCodec::Av1 => EncoderFamily::SvtAv1,
            VideoCodec::H264Nvenc | VideoCodec::H265Nvenc => EncoderFamily::Nvenc,
            VideoCodec::H264Qsv | VideoCodec::H265Qsv => EncoderFamily::Qsv,
            VideoCodec::H264Videotoolbox | VideoCodec::H265Videotoolbox => EncoderFamily::Videotoolbox,
            VideoCodec::H264Amf | VideoCodec::H265Amf => EncoderFamily::Amf,
            VideoCodec::FFV1 | VideoCodec::Huffyuv | VideoCodec::Ffvhuff => EncoderFamily::Lossless,
            VideoCodec::V210 => EncoderFamily::Uncompressed,
            // Exhaustive, not a catch-all: a non-ProRes variant added later
            // would otherwise be silently classified as ProRes and take the
            // `-profile:v` branch in `build_encoder_quality_args`.
            VideoCodec::ProResProxy
            | VideoCodec::ProResLT
            | VideoCodec::ProRes422
            | VideoCodec::ProResHQ
            | VideoCodec::ProRes4444
            | VideoCodec::ProRes4444Xq => EncoderFamily::ProRes,
        }
    }

    /// Get the preferred container format for this codec.
    pub fn preferred_container(&self) -> ContainerFormat {
        if self.is_prores() || self.is_uncompressed() {
            ContainerFormat::Mov
        } else if self.is_lossless() {
            ContainerFormat::Avi
        } else {
            ContainerFormat::Mp4
        }
    }

    /// Human-readable display name.
    pub fn display_name(&self) -> &'static str {
        match self {
            VideoCodec::H264 => "H.264",
            VideoCodec::H265 => "H.265 (HEVC)",
            VideoCodec::Av1 => "AV1 (SVT-AV1)",
            VideoCodec::H264Nvenc => "H.264 (NVENC)",
            VideoCodec::H265Nvenc => "H.265 (NVENC)",
            VideoCodec::H264Qsv => "H.264 (Intel QSV)",
            VideoCodec::H265Qsv => "H.265 (Intel QSV)",
            VideoCodec::H264Videotoolbox => "H.264 (VideoToolbox)",
            VideoCodec::H265Videotoolbox => "H.265 (VideoToolbox)",
            VideoCodec::H264Amf => "H.264 (AMD AMF)",
            VideoCodec::H265Amf => "H.265 (AMD AMF)",
            VideoCodec::FFV1 => "FFV1 (Lossless)",
            VideoCodec::Huffyuv => "HuffYUV (Lossless)",
            VideoCodec::Ffvhuff => "FFVHuff (Lossless)",
            VideoCodec::ProResProxy => "ProRes Proxy",
            VideoCodec::ProResLT => "ProRes LT",
            VideoCodec::ProRes422 => "ProRes 422",
            VideoCodec::ProResHQ => "ProRes 422 HQ",
            VideoCodec::ProRes4444 => "ProRes 4444",
            VideoCodec::ProRes4444Xq => "ProRes 4444 XQ",
            VideoCodec::V210 => "Uncompressed 10-bit 4:2:2 (v210)",
        }
    }
}

/// Output container formats.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum ContainerFormat {
    #[default]
    Mp4,
    Mov,
    Mkv,
    Avi,
}

#[allow(dead_code)]
impl ContainerFormat {
    /// Every container, in the app's order. Kept complete by
    /// `every_container_is_listed`.
    pub const ALL: &'static [ContainerFormat] = &[
        ContainerFormat::Mp4,
        ContainerFormat::Mov,
        ContainerFormat::Mkv,
        ContainerFormat::Avi,
    ];

    /// The upper-case extension, as messages print it.
    pub fn short_name(&self) -> &'static str {
        match self {
            ContainerFormat::Mp4 => "MP4",
            ContainerFormat::Mov => "MOV",
            ContainerFormat::Mkv => "MKV",
            ContainerFormat::Avi => "AVI",
        }
    }

    /// File extension for this container.
    pub fn extension(&self) -> &'static str {
        match self {
            ContainerFormat::Mp4 => "mp4",
            ContainerFormat::Mov => "mov",
            ContainerFormat::Mkv => "mkv",
            ContainerFormat::Avi => "avi",
        }
    }

    /// Human-readable display name.
    pub fn display_name(&self) -> &'static str {
        match self {
            ContainerFormat::Mp4 => "MP4",
            ContainerFormat::Mov => "QuickTime MOV",
            ContainerFormat::Mkv => "Matroska MKV",
            ContainerFormat::Avi => "AVI",
        }
    }
}

/// Video field order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FieldOrder {
    #[serde(rename = "tff")]
    TopFieldFirst,

    #[serde(rename = "bff")]
    BottomFieldFirst,

    Progressive,
    Unknown,
}

#[allow(dead_code)]
impl FieldOrder {
    /// Human-readable display name.
    pub fn display_name(&self) -> &'static str {
        match self {
            FieldOrder::TopFieldFirst => "Top Field First (TFF)",
            FieldOrder::BottomFieldFirst => "Bottom Field First (BFF)",
            FieldOrder::Progressive => "Progressive",
            FieldOrder::Unknown => "Unknown",
        }
    }

    /// Convert to QTGMC TFF parameter value.
    pub fn tff_value(&self) -> Option<bool> {
        match self {
            FieldOrder::TopFieldFirst => Some(true),
            FieldOrder::BottomFieldFirst => Some(false),
            _ => None,
        }
    }
}

#[cfg(test)]
mod frame_rate_progress_tests {
    use super::*;
    use crate::models::{DeinterlaceMethod, FrameRateMethod, FrameRateParameters, FrameRateTarget};

    fn job(fps: f64, deinterlace: bool, frame_rate: FrameRateParameters) -> VideoJob {
        let mut job: VideoJob = serde_json::from_value(serde_json::json!({
            "id": "00000000-0000-0000-0000-000000000000",
            "inputPath": "in.mkv",
            "outputPath": "out.mkv",
            "qtgmcParameters": {},
            "encodingSettings": {},
        }))
        .unwrap();
        job.input_frame_rate = Some(fps);
        let mut pipeline = ProcessingPipeline::default();
        pipeline.deinterlace.enabled = deinterlace;
        pipeline.deinterlace.method = DeinterlaceMethod::Qtgmc;
        pipeline.frame_rate = frame_rate;
        job.processing_pipeline = Some(pipeline);
        job
    }

    fn rife_to(target: FrameRateTarget) -> FrameRateParameters {
        FrameRateParameters {
            enabled: true,
            target,
            method: FrameRateMethod::Rife,
            ..Default::default()
        }
    }

    /// Issue #134: the app never sends the frame rate pass its source rate, so
    /// the progress total used to stay at the source count while RIFE doubled
    /// it — 100% at the halfway point and no ETA for the rest.
    #[test]
    fn the_progress_total_counts_the_retimed_frames_without_an_app_supplied_rate() {
        let j = job(23.976, false, rife_to(FrameRateTarget::Ntsc5994));
        // 24000/1001 -> 60000/1001 is exactly 5/2.
        assert_eq!(j.effective_pipeline().output_count(1775), 1775 * 5 / 2);
    }

    #[test]
    fn a_rate_the_app_did_supply_is_kept() {
        let mut fr = rife_to(FrameRateTarget::Pal50);
        fr.source_fps_num = Some(25);
        fr.source_fps_den = Some(1);
        // The job claims 29.97; the carried rate wins.
        assert_eq!(job(29.97, false, fr).effective_pipeline().output_count(100), 200);
    }

    /// The target is absolute, so it converts from the rate deinterlacing
    /// hands it, not the source's: 25i double-rate is 50p, and 50p -> 25 halves.
    #[test]
    fn the_ratio_is_taken_after_double_rate_deinterlacing() {
        let j = job(25.0, true, rife_to(FrameRateTarget::Pal25));
        assert_eq!(j.effective_pipeline().output_count(100), 100);
        let j = job(25.0, true, rife_to(FrameRateTarget::Ntsc5994));
        // 50 -> 59.94 is 1200/1001.
        assert_eq!(j.effective_pipeline().output_count(100), 200 * 1200 / 1001);
    }

    #[test]
    fn the_preview_inverse_uses_the_same_ratio() {
        let j = job(25.0, false, rife_to(FrameRateTarget::Pal50));
        let span = j.effective_pipeline().invert(10);
        assert_eq!(span.start, 5);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The app's fallback (AAC for lossy, PCM for lossless) needs both to fit
    /// every container.
    #[test]
    fn every_container_holds_aac_and_pcm() {
        for &k in ContainerFormat::ALL {
            assert!(AudioCodec::Aac.supports_container(k), "{k:?}");
            assert!(AudioCodec::Pcm.supports_container(k), "{k:?}");
        }
    }

    #[test]
    fn every_audio_codec_and_container_is_listed() {
        for c in AudioCodec::ALL {
            match c {
                AudioCodec::Aac
                | AudioCodec::Mp3
                | AudioCodec::Ac3
                | AudioCodec::Flac
                | AudioCodec::Opus
                | AudioCodec::Pcm => {}
            }
        }
        assert_eq!(AudioCodec::ALL.len(), 6, "an AudioCodec was added without listing it in ALL");
        for k in ContainerFormat::ALL {
            match k {
                ContainerFormat::Mp4
                | ContainerFormat::Mov
                | ContainerFormat::Mkv
                | ContainerFormat::Avi => {}
            }
        }
        assert_eq!(ContainerFormat::ALL.len(), 4, "a ContainerFormat was added without listing it in ALL");
    }

    #[test]
    fn test_video_codec_serialization() {
        assert_eq!(
            serde_json::to_string(&VideoCodec::H264).unwrap(),
            "\"libx264\""
        );
        assert_eq!(
            serde_json::to_string(&VideoCodec::ProResHQ).unwrap(),
            "\"prores_ks -profile:v 3\""
        );
        assert_eq!(
            serde_json::to_string(&VideoCodec::ProRes4444).unwrap(),
            "\"prores_ks -profile:v 4\""
        );
        assert_eq!(
            serde_json::to_string(&VideoCodec::ProRes4444Xq).unwrap(),
            "\"prores_ks -profile:v 5\""
        );
        assert_eq!(
            serde_json::to_string(&VideoCodec::H264Nvenc).unwrap(),
            "\"h264_nvenc\""
        );
        assert_eq!(
            serde_json::to_string(&VideoCodec::H265Nvenc).unwrap(),
            "\"hevc_nvenc\""
        );
        assert_eq!(
            serde_json::to_string(&VideoCodec::H264Qsv).unwrap(),
            "\"h264_qsv\""
        );
        assert_eq!(
            serde_json::to_string(&VideoCodec::H264Videotoolbox).unwrap(),
            "\"h264_videotoolbox\""
        );
        assert_eq!(
            serde_json::to_string(&VideoCodec::H264Amf).unwrap(),
            "\"h264_amf\""
        );
    }

    #[test]
    fn test_video_codec_encoder_family() {
        assert_eq!(VideoCodec::H264.encoder_family(), EncoderFamily::Software);
        assert_eq!(VideoCodec::H265.encoder_family(), EncoderFamily::Software);
        assert_eq!(VideoCodec::H264Nvenc.encoder_family(), EncoderFamily::Nvenc);
        assert_eq!(VideoCodec::H265Nvenc.encoder_family(), EncoderFamily::Nvenc);
        assert_eq!(VideoCodec::H264Qsv.encoder_family(), EncoderFamily::Qsv);
        assert_eq!(VideoCodec::H264Videotoolbox.encoder_family(), EncoderFamily::Videotoolbox);
        assert_eq!(VideoCodec::H264Amf.encoder_family(), EncoderFamily::Amf);
        assert_eq!(VideoCodec::FFV1.encoder_family(), EncoderFamily::Lossless);
        assert_eq!(VideoCodec::ProResHQ.encoder_family(), EncoderFamily::ProRes);
    }

    #[test]
    fn test_video_codec_is_hardware() {
        assert!(!VideoCodec::H264.is_hardware());
        assert!(!VideoCodec::H265.is_hardware());
        assert!(VideoCodec::H264Nvenc.is_hardware());
        assert!(VideoCodec::H265Nvenc.is_hardware());
        assert!(VideoCodec::H264Qsv.is_hardware());
        assert!(VideoCodec::H264Videotoolbox.is_hardware());
        assert!(VideoCodec::H264Amf.is_hardware());
        assert!(!VideoCodec::FFV1.is_hardware());
        assert!(!VideoCodec::ProResHQ.is_hardware());
    }

    /// Issue #74: a 4:2:2 source killed every NVENC job on pre-Blackwell
    /// hardware, because a recent ffmpeg advertises `yuv422p` on `h264_nvenc`
    /// and only the driver knows the card can't do it. The pipeline must pick
    /// the format itself rather than leaving it to negotiation.
    #[test]
    fn test_nvenc_cannot_be_handed_422() {
        // The exact case reported: CineForm yuv422p10le -> h264_nvenc.
        assert_eq!(
            VideoCodec::H264Nvenc.forced_pix_fmt("yuv422p10le"),
            Some("yuv420p")
        );
        // HEVC drops the chroma but keeps the 10 bits.
        assert_eq!(
            VideoCodec::H265Nvenc.forced_pix_fmt("yuv422p10le"),
            Some("p010le")
        );
        // 8-bit 4:2:2 needs no depth change, only the chroma.
        assert_eq!(
            VideoCodec::H265Nvenc.forced_pix_fmt("yuv422p"),
            Some("yuv420p")
        );
        // 4:4:4 is equally unencodable: `build_encoder_quality_args` pins
        // h264_nvenc to `-profile:v high`, which is a 4:2:0 profile.
        assert_eq!(
            VideoCodec::H264Nvenc.forced_pix_fmt("yuv444p"),
            Some("yuv420p")
        );
        // A 4:4:0 camera source reaches the encoder as 4:4:4 under Original
        // (task #100), and is pinned the same way.
        let job =
            fixed_format_job(VideoCodec::H264Nvenc, ChromaSubsampling::Original, "yuvj440p");
        assert_eq!(job.encoder_input_pix_fmt(), "yuv444p");
        assert_eq!(
            VideoCodec::H264Nvenc.forced_pix_fmt(&job.encoder_input_pix_fmt()),
            Some("yuv420p")
        );
    }

    /// The guard must stay off for what already worked. Pinning NVENC
    /// unconditionally (as AMF is pinned) would silently flatten a 10-bit
    /// 4:2:0 source to 8-bit for everyone it currently serves correctly.
    #[test]
    fn test_nvenc_leaves_encodable_formats_alone() {
        assert_eq!(VideoCodec::H264Nvenc.forced_pix_fmt("yuv420p"), None);
        assert_eq!(VideoCodec::H265Nvenc.forced_pix_fmt("yuv420p"), None);
        // 10-bit 4:2:0 into HEVC is exactly what NVENC is good at — untouched.
        assert_eq!(VideoCodec::H265Nvenc.forced_pix_fmt("yuv420p10le"), None);
        assert_eq!(VideoCodec::H265Nvenc.forced_pix_fmt("p010le"), None);
    }

    /// H.264 has no 10-bit mode on either hardware family, so depth alone is
    /// enough to force a conversion even when the chroma is already fine.
    #[test]
    fn test_h264_hardware_has_no_10_bit_mode() {
        assert_eq!(
            VideoCodec::H264Nvenc.forced_pix_fmt("yuv420p10le"),
            Some("yuv420p")
        );
        assert_eq!(
            VideoCodec::H264Qsv.forced_pix_fmt("yuv420p10le"),
            Some("nv12")
        );
    }

    /// QSV is the same class of trap — `hevc_qsv` advertises 4:2:2 (`y210le`)
    /// on builds where the hardware may not have it. Not reported, guarded on
    /// the same reasoning. QSV's native layout is semi-planar, so it gets
    /// nv12 where NVENC gets yuv420p.
    #[test]
    fn test_qsv_takes_its_own_native_formats() {
        assert_eq!(VideoCodec::H264Qsv.forced_pix_fmt("yuv422p"), Some("nv12"));
        assert_eq!(
            VideoCodec::H265Qsv.forced_pix_fmt("yuv422p10le"),
            Some("p010le")
        );
        assert_eq!(VideoCodec::H265Qsv.forced_pix_fmt("yuv422p"), Some("nv12"));
        assert_eq!(VideoCodec::H264Qsv.forced_pix_fmt("yuv420p"), None);
    }

    /// The two unconditional pins predate this and must not become conditional:
    /// they hold whatever the pipeline's format is.
    #[test]
    fn test_unconditional_pins_ignore_the_input_format() {
        for fmt in ["yuv420p", "yuv422p10le", "yuv444p16le", "nv12"] {
            assert_eq!(VideoCodec::Huffyuv.forced_pix_fmt(fmt), Some("yuv422p"));
            assert_eq!(VideoCodec::H264Amf.forced_pix_fmt(fmt), Some("nv12"));
            assert_eq!(VideoCodec::H265Amf.forced_pix_fmt(fmt), Some("nv12"));
        }
    }

    /// Software, lossless and VideoToolbox negotiate correctly on their own —
    /// VideoToolbox never advertises a mode it lacks, which is the whole
    /// difference from NVENC. Forcing a format on them would only throw away
    /// chroma they can keep.
    ///
    /// ProRes used to be in this list and is deliberately no longer. It does
    /// negotiate a format successfully; it just negotiates one that contradicts
    /// the profile number stamped into the container, because ffmpeg's format
    /// selection never looks at `-profile:v`. See
    /// `prores_profile_decides_the_chroma`.
    #[test]
    fn test_negotiating_encoders_are_left_alone() {
        for codec in [
            VideoCodec::H264,
            VideoCodec::H265,
            VideoCodec::H264Videotoolbox,
            VideoCodec::H265Videotoolbox,
            VideoCodec::FFV1,
            VideoCodec::Ffvhuff,
        ] {
            for fmt in ["yuv420p", "yuv422p10le", "yuv444p16le"] {
                assert_eq!(
                    codec.forced_pix_fmt(fmt),
                    None,
                    "{codec:?} should negotiate {fmt} itself"
                );
            }
        }
    }

    /// v210 is the uncompressed family, alone: no quality, no preset, MOV by
    /// default, never hardware, and its serde name is the wire format.
    #[test]
    fn v210_is_uncompressed() {
        let c = VideoCodec::V210;
        assert_eq!(serde_json::to_string(&c).unwrap(), "\"v210\"");
        assert_eq!(serde_json::from_str::<VideoCodec>("\"v210\"").unwrap(), c);
        assert_eq!(c.ffmpeg_codec(), "v210");
        assert_eq!(c.encoder_family(), EncoderFamily::Uncompressed);
        assert!(c.is_uncompressed() && !c.is_lossless() && !c.is_prores());
        assert!(!c.is_hardware());
        assert!(c.available_presets().is_empty());
        assert_eq!(c.preferred_container(), ContainerFormat::Mov);
        assert!(c.flags_field_order());
        for codec in VideoCodec::ALL.iter().copied() {
            assert_eq!(codec.is_uncompressed(), codec == VideoCodec::V210, "{codec:?}");
        }
        for fmt in ["yuv420p", "yuv422p", "yuv420p10le", "yuv422p10le", "yuv444p10le", "yuv422p16le"] {
            assert_eq!(c.forced_pix_fmt(fmt), Some("yuv422p10le"), "{fmt}");
        }
    }

    /// A job with `codec`, `selection` and source `src`, for the tables below.
    fn fixed_format_job(codec: VideoCodec, selection: ChromaSubsampling, src: &str) -> VideoJob {
        let mut job: VideoJob = serde_json::from_value(serde_json::json!({
            "id": "00000000-0000-0000-0000-000000000000",
            "inputPath": "in.mov",
            "outputPath": "out.mov",
            "qtgmcParameters": {},
            "encodingSettings": {},
        }))
        .unwrap();
        job.input_pixel_format = Some(src.to_string());
        job.encoding_settings.codec = codec;
        job.encoding_settings.chroma_subsampling = selection;
        job
    }

    /// The sources both pin-warning tables run over: every chroma layout, and
    /// depths below, at and above ProRes/v210's 10 bits (`yuv444p12le` is what
    /// the decoder reports for every ProRes 4444 source). `yuv440p` (JPEG
    /// cameras) has full horizontal chroma, so it counts as 4:4:4 (task #100).
    const FIXED_FORMAT_SOURCES: [&str; 8] = [
        "yuv420p", "yuv411p", "yuv422p", "yuv422p10le", "yuv444p10le", "yuv444p12le", "yuv422p16le",
        "yuv440p",
    ];

    /// Whether a source of `FIXED_FORMAT_SOURCES` has 4:4:4's horizontal
    /// chroma, stated from the names rather than from `chroma_and_depth`.
    fn full_horizontal_chroma(src: &str) -> bool {
        src.starts_with("yuv444") || src.starts_with("yuv440")
    }

    /// What a pin warning reports for a codec that stores `stored` whatever is
    /// selected: (selection ignored, source chroma lost, padded up to 4:4:4).
    /// Derived from the facts; the tables check it against hand-written rows.
    fn fixed_format_facts(
        stored: ChromaSubsampling,
        selection: ChromaSubsampling,
        src: &str,
    ) -> (bool, bool, bool) {
        use crate::pixel_format::{chroma_and_depth, ChromaClass};
        let (src_chroma, _) = chroma_and_depth(src);
        let stores_444 = stored == ChromaSubsampling::Yuv444P10;
        let ignored = !(selection == ChromaSubsampling::Original || selection == stored);
        // The selection is not applied, so what is lost or padded depends on
        // the source alone.
        let lost = !stores_444 && src_chroma == ChromaClass::C444;
        let padded = stores_444 && src_chroma != ChromaClass::C444;
        (ignored, lost, padded)
    }

    /// Task #100: under Original a 4:4:0 source comes out 4:4:4 at its own
    /// depth, since that is what its pipe carries; it used to come out 4:2:2,
    /// its horizontal chroma halved.
    #[test]
    fn a_440_source_is_output_as_444_under_original() {
        for (src, out) in [
            ("yuv440p", "yuv444p"),
            ("yuvj440p", "yuv444p"),
            ("yuv440p10le", "yuv444p10le"),
            ("yuv440p12le", "yuv444p12le"),
        ] {
            let job = fixed_format_job(VideoCodec::FFV1, ChromaSubsampling::Original, src);
            assert_eq!(job.encoder_input_pix_fmt(), out, "{src}");
        }
    }

    /// Which codecs declare a still-interlaced picture's field order, stated
    /// from the families rather than the table itself
    /// (docs/reports/2026-11-field-order-other-codecs).
    #[test]
    fn field_order_signal_per_codec() {
        for codec in VideoCodec::ALL.iter().copied() {
            let expected = if codec.is_prores() {
                FieldOrderSignal::ProResFields
            } else if codec.is_lossless() || codec.is_uncompressed() {
                FieldOrderSignal::Container
            } else if codec == VideoCodec::H264 {
                FieldOrderSignal::X264Interlaced
            } else {
                // x265, AV1 and every hardware encoder.
                assert!(codec.is_h265() || codec.is_av1() || codec.is_hardware(), "{codec:?}");
                FieldOrderSignal::None
            };
            assert_eq!(codec.field_order_signal(), expected, "{codec:?}");
            assert_eq!(codec.flags_field_order(), expected != FieldOrderSignal::None, "{codec:?}");
        }
    }

    /// The table `v210ChromaPinWarning` (app/lib/utils/pixel_format.dart) is
    /// pinned to, in `app/test/v210_test.dart`. Change one, change both.
    ///
    /// Whatever Color Format is selected, the script converts to 10-bit 4:2:2
    /// for v210. Each row: (selection ignored, source chroma lost, padded).
    #[test]
    fn v210_stores_422_10_whatever_is_selected() {
        use ChromaSubsampling as C;
        for &cs in ChromaSubsampling::ALL {
            for src in FIXED_FORMAT_SOURCES {
                let job = fixed_format_job(VideoCodec::V210, cs, src);
                assert_eq!(job.encoding_settings.effective_chroma_subsampling(), C::Yuv422P10);
                assert_eq!(job.encoder_input_pix_fmt(), "yuv422p10le", "{cs:?} {src}");

                let src_444 = full_horizontal_chroma(src);
                let expected = match cs {
                    C::Original | C::Yuv422P10 => (false, src_444, false),
                    C::Yuv420 | C::Yuv420P10 | C::Yuv422 | C::Yuv444P10 => (true, src_444, false),
                };
                assert_eq!(
                    fixed_format_facts(C::Yuv422P10, cs, src),
                    expected,
                    "{cs:?} from {src}"
                );
            }
        }
        // A codec without a fixed format keeps the selection.
        let mut s = EncodingSettings::default();
        s.chroma_subsampling = C::Yuv420;
        assert_eq!(s.effective_chroma_subsampling(), C::Yuv420);
    }

    /// The table `proresChromaPinWarning` (app/lib/utils/pixel_format.dart) is
    /// pinned to, in `app/test/prores_chroma_pin_warning_test.dart`. Change one,
    /// change both.
    ///
    /// The script converts straight to the profile's format (field-aware),
    /// whatever Color Format is selected, and nothing is left for ffmpeg's
    /// `-pix_fmt` to convert. Each row: (selection ignored, source chroma lost,
    /// padded up to 4:4:4).
    #[test]
    fn prores_converts_to_its_profile_format_whatever_is_selected() {
        use ChromaSubsampling as C;
        let prores: Vec<VideoCodec> =
            VideoCodec::ALL.iter().copied().filter(|c| c.is_prores()).collect();
        assert_eq!(prores.len(), 6);
        for codec in prores {
            let stores_444 = codec.prores_profile().unwrap() >= 4;
            let (stored, pix) = if stores_444 {
                (C::Yuv444P10, "yuv444p10le")
            } else {
                (C::Yuv422P10, "yuv422p10le")
            };
            for &cs in ChromaSubsampling::ALL {
                for src in FIXED_FORMAT_SOURCES {
                    let job = fixed_format_job(codec, cs, src);
                    assert_eq!(job.encoding_settings.effective_chroma_subsampling(), stored);
                    assert_eq!(job.encoder_input_pix_fmt(), pix, "{codec:?} {cs:?} {src}");
                    // The pin asks for exactly what the script delivers, so
                    // ffmpeg inserts no scaler of its own.
                    assert_eq!(codec.forced_pix_fmt(&job.encoder_input_pix_fmt()), Some(pix));

                    let src_444 = full_horizontal_chroma(src);
                    let expected = match (stores_444, cs) {
                        (false, C::Original | C::Yuv422P10) => (false, src_444, false),
                        (false, C::Yuv420 | C::Yuv420P10 | C::Yuv422 | C::Yuv444P10) => {
                            (true, src_444, false)
                        }
                        (true, C::Original | C::Yuv444P10) => (false, false, !src_444),
                        (true, C::Yuv420 | C::Yuv420P10 | C::Yuv422 | C::Yuv422P10) => {
                            (true, false, !src_444)
                        }
                    };
                    assert_eq!(
                        fixed_format_facts(stored, cs, src),
                        expected,
                        "{codec:?} {cs:?} from {src}"
                    );
                }
            }
        }
    }

    /// The table `av1ChromaWarning` (app/lib/utils/pixel_format.dart) is pinned
    /// to, in `app/test/av1_test.dart`. Change one, change both.
    ///
    /// AV1 keeps a selection (or, under Original, a source) that is already
    /// 4:2:0 at 8 or 10 bits; anything else is converted in the script to
    /// 4:2:0 at 8 bits (8-bit content) or 10 bits (deeper). Each row:
    /// (selection, source pipe format, stored format).
    #[test]
    fn av1_stores_420_up_to_10_bits() {
        use ChromaSubsampling as C;
        let rows: &[(C, &str, C)] = &[
            (C::Original, "yuv420p", C::Original),
            (C::Original, "yuvj420p", C::Original),
            (C::Original, "yuv420p10le", C::Original),
            (C::Original, "yuv411p", C::Yuv420),
            (C::Original, "yuv422p", C::Yuv420),
            (C::Original, "yuv444p", C::Yuv420),
            (C::Original, "yuv420p12le", C::Yuv420P10),
            (C::Original, "yuv422p10le", C::Yuv420P10),
            (C::Original, "yuv444p12le", C::Yuv420P10),
            (C::Original, "yuv422p16le", C::Yuv420P10),
            (C::Original, "yuv440p", C::Yuv420),
            (C::Original, "yuvj440p", C::Yuv420),
            (C::Original, "yuv440p10le", C::Yuv420P10),
            (C::Yuv420, "yuv422p10le", C::Yuv420),
            (C::Yuv420P10, "yuv420p", C::Yuv420P10),
            (C::Yuv422, "yuv420p", C::Yuv420),
            (C::Yuv422P10, "yuv420p", C::Yuv420P10),
            (C::Yuv444P10, "yuv444p12le", C::Yuv420P10),
        ];
        for &(selection, src, stored) in rows {
            let job = fixed_format_job(VideoCodec::Av1, selection, src);
            assert_eq!(job.output_chroma_subsampling(), stored, "{selection:?} from {src}");
            let input = job.encoder_input_pix_fmt();
            let (class, depth) = crate::pixel_format::chroma_and_depth(&input);
            assert_eq!(class, crate::pixel_format::ChromaClass::C420, "{selection:?} {src}");
            assert!(depth <= 10, "{selection:?} {src}");
            // The guard asks for exactly what the script delivers (the
            // full-range yuvj420p is the same layout as yuv420p).
            let pin = VideoCodec::Av1.forced_pix_fmt(&input).unwrap();
            assert_eq!(pin, if depth > 8 { "yuv420p10le" } else { "yuv420p" });
        }
        // Every selection x source lands on 4:2:0 <= 10 bits.
        for &cs in ChromaSubsampling::ALL {
            for src in FIXED_FORMAT_SOURCES {
                let job = fixed_format_job(VideoCodec::Av1, cs, src);
                let (class, depth) =
                    crate::pixel_format::chroma_and_depth(&job.encoder_input_pix_fmt());
                assert!(class == crate::pixel_format::ChromaClass::C420 && depth <= 10);
            }
        }
        // Other codecs keep the selection untouched.
        for codec in VideoCodec::ALL.iter().copied().filter(|c| !c.limits_to_420_10()) {
            for &cs in ChromaSubsampling::ALL {
                let job = fixed_format_job(codec, cs, "yuv422p10le");
                assert_eq!(
                    job.output_chroma_subsampling(),
                    job.encoding_settings.effective_chroma_subsampling()
                );
            }
        }
    }

    #[test]
    fn av1_presets_quality_and_containers() {
        let c = VideoCodec::Av1;
        assert_eq!(c.encoder_family(), EncoderFamily::SvtAv1);
        assert!(!c.is_hardware() && !c.is_editing_intermediate());
        assert_eq!(c.ffmpeg_codec(), "libsvtav1");
        assert_eq!(c.default_preset(), "6");
        assert!(c.available_presets().contains(&"6"));
        assert_eq!(c.normalized_preset("medium"), "6");
        assert_eq!(c.normalized_preset("p4"), "6");
        assert_eq!(c.normalized_preset("3"), "3");
        assert_eq!(c.normalized_preset("13"), "6");
        assert_eq!(c.crf_range(), (0, 63));
        assert_eq!(VideoCodec::H264.crf_range(), (0, 51));
        assert_eq!(c.preferred_container(), ContainerFormat::Mp4);
        assert!(c.allows_container(ContainerFormat::Mp4));
        assert!(c.allows_container(ContainerFormat::Mkv));
        assert!(!c.allows_container(ContainerFormat::Mov));
        assert!(!c.allows_container(ContainerFormat::Avi));
        for codec in VideoCodec::ALL.iter().copied().filter(|c| c.is_prores() || c.is_uncompressed()) {
            assert!(codec.allows_container(ContainerFormat::Mov), "{codec:?}");
        }
        let json = serde_json::to_string(&c).unwrap();
        assert_eq!(json, "\"libsvtav1\"");
    }

    /// The codecs that store one format pin ffmpeg to that same format, from
    /// any input, and every other codec keeps the user's selection.
    #[test]
    fn fixed_output_format_agrees_with_the_pin() {
        for codec in VideoCodec::ALL.iter().copied() {
            let mut s = EncodingSettings::default();
            s.codec = codec;
            s.chroma_subsampling = ChromaSubsampling::Yuv420;
            match codec.fixed_output_format() {
                Some(fixed) => {
                    assert_eq!(s.effective_chroma_subsampling(), fixed, "{codec:?}");
                    for input in ["yuv420p", "yuv422p", "yuv420p10le", "yuv444p12le"] {
                        assert_eq!(
                            codec.forced_pix_fmt(input),
                            fixed.ffmpeg_pix_fmt(),
                            "{codec:?} from {input}"
                        );
                    }
                }
                None => assert_eq!(
                    s.effective_chroma_subsampling(),
                    ChromaSubsampling::Yuv420,
                    "{codec:?}"
                ),
            }
            assert_eq!(
                codec.fixed_output_format().is_some(),
                codec.is_prores() || codec.is_uncompressed(),
                "{codec:?}"
            );
        }
    }

    /// ProRes stores a chroma layout fixed by its profile, and ffmpeg's format
    /// negotiation does not know that — measured against the bundled build,
    /// `prores_ks -profile:v 4` auto-selects `yuv422p10le` from a yuv420p input
    /// exactly as `-profile:v 2` does. Unpinned, ProRes 4444 therefore writes a
    /// file stamped 4444 carrying 4:2:2.
    ///
    /// Like the HuffYUV and AMF pins, this holds whatever the pipeline produced
    /// — the profile is the whole input to the decision.
    #[test]
    fn prores_profile_decides_the_chroma() {
        for fmt in [
            "yuv420p",
            "yuv422p",
            "yuv422p10le",
            "yuv444p16le",
            "yuva444p10le",
            "rgb24",
        ] {
            for codec in [
                VideoCodec::ProResProxy,
                VideoCodec::ProResLT,
                VideoCodec::ProRes422,
                VideoCodec::ProResHQ,
            ] {
                assert_eq!(
                    codec.forced_pix_fmt(fmt),
                    Some("yuv422p10le"),
                    "{codec:?} stores 4:2:2 whatever {fmt} was"
                );
            }
            for codec in [VideoCodec::ProRes4444, VideoCodec::ProRes4444Xq] {
                assert_eq!(
                    codec.forced_pix_fmt(fmt),
                    Some("yuv444p10le"),
                    "{codec:?} stores 4:4:4 whatever {fmt} was — unpinned, \
                     ffmpeg hands it 4:2:2 and the 4444 stamp becomes a lie"
                );
            }
        }
    }

    /// The pin and the profile have to agree, or the container says one thing
    /// and the samples are another. Derived from the profile number rather than
    /// listed per codec, so a profile added later cannot be missed.
    #[test]
    fn prores_pin_matches_the_profile_it_claims() {
        for codec in VideoCodec::ALL.iter().copied() {
            let Some(profile) = codec.prores_profile() else {
                continue;
            };
            let expected = if profile >= 4 {
                "yuv444p10le"
            } else {
                "yuv422p10le"
            };
            assert_eq!(
                codec.forced_pix_fmt("yuv420p"),
                Some(expected),
                "{codec:?} is profile {profile}"
            );
        }
    }

    /// Every ProRes codec must declare a profile, or `build_encoder_quality_args`
    /// takes the wrong branch: it dispatches on `prores_profile()` while the
    /// fallthrough dispatches on `encoder_family()`, which produces `ProRes` via
    /// a catch-all. A variant that has the family but no profile emits no
    /// `-profile:v` at all, and `prores_ks` then silently defaults to profile 2
    /// (standard) — a "ProRes 4444" file that is really 422.
    #[test]
    fn every_prores_codec_declares_a_profile() {
        for codec in VideoCodec::ALL.iter().copied() {
            assert_eq!(
                codec.is_prores(),
                codec.encoder_family() == EncoderFamily::ProRes,
                "{codec:?}: is_prores() and encoder_family() disagree, so the \
                 quality-args branch and the fallthrough branch disagree too"
            );
            if codec.is_prores() {
                assert!(
                    codec.prores_profile().is_some(),
                    "{codec:?} would emit no -profile:v and encode as standard"
                );
                assert!(
                    codec.forced_pix_fmt("yuv420p").is_some(),
                    "{codec:?} would let ffmpeg negotiate a chroma layout that \
                     contradicts its profile"
                );
            }
        }
    }

    /// Keeps `VideoCodec::ALL` complete, so the sweeps driven from it really do
    /// cover the enum rather than the subset someone remembered.
    #[test]
    fn every_video_codec_is_listed() {
        // `ffmpeg_codec()` is already exhaustive with no catch-all, so a new
        // variant cannot compile without an arm there; this pins that it also
        // reaches ALL. Names are unique, so the count is enough.
        let mut names: Vec<&str> = VideoCodec::ALL.iter().map(|c| c.display_name()).collect();
        names.sort_unstable();
        names.dedup();
        assert_eq!(
            names.len(),
            VideoCodec::ALL.len(),
            "VideoCodec::ALL lists the same codec twice"
        );
        assert_eq!(
            VideoCodec::ALL.len(),
            21,
            "a VideoCodec variant was added without listing it in ALL"
        );
    }

    /// The two names for the output conversion describe the same thing, so a
    /// variant gaining one and not the other is a bug — the ffmpeg name is what
    /// decides whether a hardware encoder can take it.
    #[test]
    fn chroma_subsampling_names_agree() {
        for cs in ChromaSubsampling::ALL {
            assert_eq!(
                cs.vapoursynth_format().is_some(),
                cs.ffmpeg_pix_fmt().is_some(),
                "{cs:?} declares one output format name but not the other"
            );
        }
    }

    /// Keeps `ChromaSubsampling::ALL` complete, so every table driven from it
    /// really does cover the enum. The previous hand-written list had silently
    /// lost `Yuv420P10`, which is the failure mode this closes: a skipped row
    /// looks exactly like a passing one.
    #[test]
    fn every_chroma_subsampling_is_listed() {
        // No catch-all arm: a new variant stops compiling here until it is
        // handled, at which point the length assertion below demands it be
        // added to ALL as well.
        for cs in ChromaSubsampling::ALL {
            match cs {
                ChromaSubsampling::Original
                | ChromaSubsampling::Yuv420
                | ChromaSubsampling::Yuv420P10
                | ChromaSubsampling::Yuv422
                | ChromaSubsampling::Yuv422P10
                | ChromaSubsampling::Yuv444P10 => {}
            }
        }
        assert_eq!(
            ChromaSubsampling::ALL.len(),
            6,
            "a ChromaSubsampling variant was added without listing it in ALL"
        );
    }

    /// The 4:4:4 option exists for ProRes 4444, and both of its names have to
    /// be right or the conversion silently does nothing useful.
    #[test]
    fn yuv444p10_declares_both_names() {
        assert_eq!(
            ChromaSubsampling::Yuv444P10.vapoursynth_format(),
            Some("vs.YUV444P10")
        );
        assert_eq!(
            ChromaSubsampling::Yuv444P10.ffmpeg_pix_fmt(),
            Some("yuv444p10le")
        );
        // The wire name the Dart enum's `value` string must match.
        assert_eq!(
            serde_json::to_string(&ChromaSubsampling::Yuv444P10).unwrap(),
            "\"yuv444p10\""
        );
    }

    #[test]
    fn test_container_format_serialization() {
        assert_eq!(
            serde_json::to_string(&ContainerFormat::Mp4).unwrap(),
            "\"mp4\""
        );
    }

    #[test]
    fn test_field_order_serialization() {
        assert_eq!(
            serde_json::to_string(&FieldOrder::TopFieldFirst).unwrap(),
            "\"tff\""
        );
    }

    /// A job for the chroma-grid tables (task #97): `src` stored at `w`x`h`.
    fn grid_job(src: &str, w: i32, h: i32, codec: VideoCodec, pipeline: serde_json::Value) -> VideoJob {
        let mut job = fixed_format_job(codec, ChromaSubsampling::Original, src);
        job.input_width = Some(w);
        job.input_height = Some(h);
        let mut p = serde_json::json!({"deinterlace": {"enabled": false}});
        if let (Some(dst), Some(extra)) = (p.as_object_mut(), pipeline.as_object()) {
            for (k, v) in extra {
                dst.insert(k.clone(), v.clone());
            }
        }
        job.processing_pipeline = Some(serde_json::from_value(p).unwrap());
        job
    }

    fn none() -> serde_json::Value {
        serde_json::json!({})
    }

    /// The measured encoder steps (docs/reports/task-97-off-grid-sources),
    /// row by row. `encoder_size_step_test.rs` holds the software rows to
    /// the bundled FFmpeg.
    #[test]
    fn size_step_rows() {
        use VideoCodec::*;
        let rows: &[(VideoCodec, &str, (i32, i32))] = &[
            (FFV1, "yuv420p", (1, 1)), (FFV1, "yuv422p10le", (1, 1)),
            (Av1, "yuv420p", (1, 1)), (Av1, "yuv420p10le", (1, 1)),
            (ProRes422, "yuv422p10le", (1, 1)), (ProRes4444, "yuv444p10le", (1, 1)),
            (H264, "yuv420p", (2, 2)), (H264, "yuv422p", (2, 1)), (H264, "yuv444p", (1, 1)),
            (H265, "yuv420p10le", (2, 2)), (H265, "yuv444p10le", (1, 1)),
            (Ffvhuff, "yuv420p", (2, 1)), (Ffvhuff, "yuv422p", (2, 1)),
            (Ffvhuff, "yuv422p10le", (1, 1)), (Ffvhuff, "yuv444p", (1, 1)),
            (Huffyuv, "yuv422p", (2, 1)), (V210, "yuv422p10le", (2, 1)),
            (H264Videotoolbox, "yuv444p", (2, 2)), (H265Videotoolbox, "yuv420p", (2, 2)),
            (H264Nvenc, "yuv420p", (2, 2)), (H265Qsv, "nv12", (2, 2)), (H264Amf, "nv12", (2, 2)),
        ];
        for (codec, fmt, step) in rows {
            assert_eq!(codec.size_step(fmt), *step, "{codec:?} {fmt}");
        }
    }

    /// A source on its grid into an encoder that takes it has nothing to do,
    /// so its script and arguments are unchanged.
    #[test]
    fn grid_output_is_none_on_every_grid() {
        for (src, w, h) in [("yuv420p", 720, 480), ("yuv420p", 720, 486), ("yuv422p10le", 1920, 1081),
                            ("yuv444p", 63, 33), ("yuv420p10le", 3840, 2160)] {
            for codec in [VideoCodec::FFV1, VideoCodec::H264, VideoCodec::ProRes422, VideoCodec::Av1] {
                let job = grid_job(src, w, h, codec, none());
                if codec == VideoCodec::ProRes422 && src == "yuv444p" {
                    continue; // 4:4:4 -> 4:2:2 at an odd width: the output grid, below
                }
                if codec == VideoCodec::Av1 && (src == "yuv444p" || h % 2 == 1) {
                    continue; // AV1 stores 4:2:0: an odd height is off its grid
                }
                assert_eq!(job.source_grid_pad(), (0, 0), "{src} {w}x{h}");
                assert_eq!(job.grid_output(), None, "{src} {w}x{h} {codec:?}");
                assert_eq!(job.grid_note(), None, "{src} {w}x{h} {codec:?}");
            }
        }
    }

    #[test]
    fn an_off_grid_source_is_padded_and_cropped_back_where_the_encoder_can() {
        let job = grid_job("yuv420p", 1279, 719, VideoCodec::FFV1, none());
        assert_eq!(job.source_grid_pad(), (1, 1));
        let g = job.grid_output().unwrap();
        assert_eq!(g, GridOutput { picture: (1279, 719), script_in: (1280, 720), script: (1280, 720), encoded: (1279, 719) });
        let note = job.grid_note().unwrap();
        assert!(note.contains("stored at 1279x719 in yuv420p"), "{note}");
        assert!(note.contains("processed at 1280x720 with its last column and row repeated"), "{note}");
        assert!(note.contains("The encoder crops it back to 1279x719."), "{note}");

        // Decision A: an encoder that can't store it gets the next size up.
        let job = grid_job("yuv420p", 1279, 719, VideoCodec::H264, none());
        let g = job.grid_output().unwrap();
        assert_eq!((g.script, g.encoded), ((1280, 720), (1280, 720)));
        let note = job.grid_note().unwrap();
        assert!(note.contains("H.264 can't store 1279x719 in yuv420p, so the output is 1280x720"), "{note}");

        // 4:2:2, odd width only.
        let job = grid_job("yuv422p10le", 63, 33, VideoCodec::ProRes422, none());
        assert_eq!(job.source_grid_pad(), (1, 0));
        let g = job.grid_output().unwrap();
        assert_eq!((g.script_in, g.script, g.encoded), ((64, 33), (64, 33), (63, 33)));
        assert!(job.grid_note().unwrap().contains("last column repeated"));

        // 4:1:1: up to three columns.
        let job = grid_job("yuv411p", 62, 32, VideoCodec::FFV1, none());
        assert_eq!(job.source_grid_pad(), (2, 0));
        assert_eq!(job.grid_output().unwrap().encoded, (62, 32));
    }

    /// The output format's grid and the encoder's, for a source VapourSynth
    /// holds as it is (an odd-sized 4:4:4 picture).
    #[test]
    fn the_output_and_encoder_grids_pad_an_on_grid_source() {
        let mut job = grid_job("yuv444p", 63, 33, VideoCodec::FFV1, none());
        job.encoding_settings.chroma_subsampling = ChromaSubsampling::Yuv420;
        let g = job.grid_output().unwrap();
        assert_eq!(g, GridOutput { picture: (63, 33), script_in: (63, 33), script: (64, 34), encoded: (63, 33) });
        assert_eq!(job.grid_note().unwrap(), "The encoder crops it back to 63x33.");

        // VideoToolbox drops an odd row and column silently: it gets an even size.
        let job = grid_job("yuv444p", 63, 33, VideoCodec::H264Videotoolbox, none());
        let g = job.grid_output().unwrap();
        assert_eq!((g.script, g.encoded), ((64, 34), (64, 34)));
        assert!(job.grid_note().unwrap().starts_with("H.264 (VideoToolbox) can't store 63x33"));

        // AV1 stores 4:2:0, so a 1081-line 4:2:2 source gets a row, cropped back.
        let g = grid_job("yuv422p10le", 1920, 1081, VideoCodec::Av1, none()).grid_output().unwrap();
        assert_eq!((g.script, g.encoded), ((1920, 1082), (1920, 1081)));

        // x264 takes any size in 4:4:4.
        assert_eq!(grid_job("yuv444p", 63, 33, VideoCodec::H264, none()).grid_output(), None);
    }

    #[test]
    fn a_crop_keeps_or_takes_the_repeated_line() {
        // Left / top: the pad stays at the right / bottom, and is cropped back.
        let crop = |l: i32, r: i32, t: i32, b: i32| serde_json::json!({"cropResize": {
            "enabled": true, "cropEnabled": true, "cropLeft": l, "cropRight": r, "cropTop": t, "cropBottom": b}});
        let job = grid_job("yuv420p", 1279, 719, VideoCodec::FFV1, crop(8, 0, 4, 0));
        let g = job.grid_output().unwrap();
        assert_eq!(g, GridOutput { picture: (1271, 715), script_in: (1272, 716), script: (1272, 716), encoded: (1271, 715) });
        // Right / bottom: the crop takes it, one real line more than asked.
        let job = grid_job("yuv420p", 1279, 719, VideoCodec::FFV1, crop(0, 8, 0, 4));
        assert_eq!(job.grid_output(), None, "the picture is on the grid: nothing to do at the end");
        let note = job.grid_note().unwrap();
        assert!(note.contains("the picture is 1272x716, one real line more than the crop's 1271x715"), "{note}");
    }

    /// A reshaping pass decides the size; the note says what became of the
    /// repeated line.
    #[test]
    fn a_reshaping_pipeline_has_no_grid_output() {
        let cases = [
            (serde_json::json!({"geometry": {"enabled": true, "rotation": "cw90"}}), "Rotate / Flip"),
            (serde_json::json!({"cropResize": {"enabled": true, "resizeEnabled": true, "targetWidth": 640}}),
             "The resize reads only the real picture"),
            (serde_json::json!({"cropResize": {"enabled": true, "useIntegerUpscale": true, "upscaleFactor": 2}}),
             "Upscaling enlarges"),
            (serde_json::json!({"cropResize": {"enabled": true, "padEnabled": true, "padWidth": 1920, "padHeight": 1080}}),
             "The borders"),
        ];
        for (pipeline, says) in cases {
            let job = grid_job("yuv420p", 1279, 719, VideoCodec::FFV1, pipeline.clone());
            assert_eq!(job.grid_output(), None, "{pipeline}");
            let note = job.grid_note().unwrap();
            assert!(note.contains(says), "{pipeline}: {note}");
        }
    }

    /// x264's field decision sees the height the encoder is given.
    #[test]
    fn h264_field_coding_reads_the_encoded_height() {
        // 176x121 4:2:0 reaches x264 at 176x122, 2 mod 4: progressive.
        let job = grid_job("yuv420p", 176, 121, VideoCodec::H264, none());
        assert_eq!(job.h264_cannot_code_fields_at(), Some((176, 122)));
        let job = grid_job("yuv420p", 176, 119, VideoCodec::H264, none());
        assert_eq!(job.h264_cannot_code_fields_at(), None, "120 lines code as fields");
    }

}

#[cfg(test)]
mod video_start_tests {
    use super::*;

    /// 125 frames at 25 fps whose video starts `offset` s after its sound.
    fn job(offset: Option<f64>) -> VideoJob {
        let mut job: VideoJob = serde_json::from_value(serde_json::json!({
            "id": "00000000-0000-0000-0000-000000000000",
            "inputPath": "in.ts",
            "outputPath": "out.mkv",
            "qtgmcParameters": {},
            "encodingSettings": {},
            "totalFrames": 125,
            "inputFrameRate": 25.0,
        }))
        .unwrap();
        let mut pipeline = ProcessingPipeline::default();
        pipeline.deinterlace.enabled = false;
        job.processing_pipeline = Some(pipeline);
        job.video_start_offset = offset;
        job
    }

    fn start_with_picture(job: &mut VideoJob) {
        let mut p = job.effective_pipeline();
        p.audio.enabled = true;
        p.audio.start_with_picture = true;
        job.processing_pipeline = Some(p);
    }

    #[test]
    fn stall_timeout_secs_is_optional_on_the_wire() {
        // Issue #314: a job from an older app, or from a user who never set
        // the limit, carries no field and means the worker's default.
        let mut j = job(None);
        assert_eq!(j.stall_timeout_secs, None);
        assert!(!serde_json::to_string(&j).unwrap().contains("stallTimeoutSecs"));
        for secs in [0u64, 1800] {
            j.stall_timeout_secs = Some(secs);
            let text = serde_json::to_string(&j).unwrap();
            assert!(text.contains(&format!("\"stallTimeoutSecs\":{secs}")), "{text}");
            let back: VideoJob = serde_json::from_str(&text).unwrap();
            assert_eq!(back.stall_timeout_secs, Some(secs));
        }
        // The app writes an unset value as null.
        let mut value = serde_json::to_value(&j).unwrap();
        value["stallTimeoutSecs"] = serde_json::Value::Null;
        let back: VideoJob = serde_json::from_value(value).unwrap();
        assert_eq!(back.stall_timeout_secs, None);
    }

    #[test]
    fn continuity_checked_is_optional_on_the_wire() {
        let mut j = job(None);
        assert!(!j.continuity_checked);
        assert!(!serde_json::to_string(&j).unwrap().contains("continuityChecked"));
        j.continuity_checked = true;
        let s = serde_json::to_string(&j).unwrap();
        assert!(s.contains("\"continuityChecked\":true"), "{s}");
        let back: VideoJob = serde_json::from_str(&s).unwrap();
        assert!(back.continuity_checked);
    }

    #[test]
    fn the_field_is_optional_on_the_wire() {
        let j = job(None);
        assert!(!serde_json::to_string(&j).unwrap().contains("videoStartOffset"));
        let mut j = job(Some(1.25));
        let back: VideoJob = serde_json::from_str(&serde_json::to_string(&j).unwrap()).unwrap();
        assert_eq!(back.video_start_offset, Some(1.25));
        j.video_start_offset = Some(f64::NAN);
        assert_eq!(j.video_start(), 0.0);
        assert_eq!(job(Some(-0.5)).video_start(), 0.0);
    }

    #[test]
    fn the_seek_plan_is_optional_on_the_wire() {
        use crate::source_decode::SeekPlan;
        let mut j = job(None);
        assert!(!serde_json::to_string(&j).unwrap().contains("seekPlan"));
        assert!(j.seek_plan().is_none());
        let plan = SeekPlan { preroll: 1.82, container_start: 1.4 };
        j.seek_plan = Some(plan);
        let back: VideoJob = serde_json::from_str(&serde_json::to_string(&j).unwrap()).unwrap();
        assert_eq!(back.seek_plan, Some(plan));
        // An unusable plan is no plan.
        j.seek_plan = Some(SeekPlan { preroll: 0.0, container_start: 1.4 });
        assert!(j.seek_plan().is_none());
    }

    #[test]
    fn the_decoder_delay_is_optional_on_the_wire_and_moves_seeks_only() {
        let mut j = job(None);
        assert!(!serde_json::to_string(&j).unwrap().contains("decoderDelayFrames"));
        assert_eq!(j.decoder_delay(), 0);
        let before_delay = j.output_video_delay();
        j.decoder_delay_frames = Some(1);
        let back: VideoJob = serde_json::from_str(&serde_json::to_string(&j).unwrap()).unwrap();
        assert_eq!(back.decoder_delay_frames, Some(1));
        assert_eq!(j.decoder_delay(), 1);
        // Seeks move by a frame; the picture's place against the sound does not.
        assert_eq!(j.source_seek(41, 25.0).ss, crate::source_decode::seek_time(42, 25.0, 0.0));
        assert_eq!(j.output_video_delay(), before_delay);
        assert_eq!(j.video_start(), 0.0);
        j.decoder_delay_frames = Some(9);
        assert_eq!(j.decoder_delay(), 0, "an implausible delay is no delay");
    }

    #[test]
    fn untrimmed_output_keeps_the_sound_first_layout() {
        let j = job(Some(1.322));
        assert_eq!(j.output_video_delay(), 1.322);
        assert_eq!(j.source_audio_start(), 0.0);
        assert_eq!(j.source_audio_window(), None, "the whole track");

        // No gap: nothing changes.
        for offset in [None, Some(0.0)] {
            let j = job(offset);
            assert_eq!(j.output_video_delay(), 0.0);
            assert_eq!(j.source_audio_start(), 0.0);
            assert_eq!(j.source_audio_window(), None);
        }
    }

    #[test]
    fn a_trim_starts_sound_and_picture_together_at_the_in_point() {
        let mut j = job(Some(1.322));
        j.start_frame = Some(40);
        j.end_frame = Some(89);
        assert_eq!(j.output_video_delay(), 0.0);
        assert!((j.source_audio_start() - (1.322 + 1.6)).abs() < 1e-9);
        let (s, d) = j.source_audio_window().unwrap();
        assert!((s - 2.922).abs() < 1e-9 && (d.unwrap() - 2.0).abs() < 1e-9);

        // Without a gap it is exactly the old trim window.
        j.video_start_offset = None;
        assert_eq!(j.source_audio_window(), Some((1.6, Some(2.0))));

        // An out-point alone keeps the delay, so the sound runs that much longer.
        let mut j = job(Some(1.0));
        j.end_frame = Some(49);
        assert_eq!(j.output_video_delay(), 1.0);
        assert_eq!(j.source_audio_window(), Some((0.0, Some(3.0))));
    }

    #[test]
    fn start_with_picture_or_no_audio_drops_the_delay() {
        let mut j = job(Some(1.322));
        start_with_picture(&mut j);
        assert_eq!(j.output_video_delay(), 0.0);
        assert_eq!(j.source_audio_start(), 1.322);

        // The step does nothing while the pass is off.
        let mut p = j.effective_pipeline();
        p.audio.enabled = false;
        j.processing_pipeline = Some(p);
        assert_eq!(j.output_video_delay(), 1.322);

        let mut j = job(Some(1.322));
        j.encoding_settings.audio_mode = AudioMode::None;
        assert_eq!(j.output_video_delay(), 0.0, "no sound to keep in sync");

        // A source with no audio stream at all (an earlier data stream made
        // the gap): seeks still need the offset, the output needs no delay.
        let mut j = job(Some(1.322));
        j.source_has_audio = Some(false);
        assert_eq!(j.output_video_delay(), 0.0);
        assert_eq!(j.video_start(), 1.322);
    }

    /// Task 30: AVI cannot store where a stream starts, so a late video's
    /// delay is 0 there and the sound before the first picture is left out
    /// (and said). Every other container keeps the delay exactly as before.
    #[test]
    fn avi_starts_sound_and_picture_together_at_the_first_picture() {
        for container in [ContainerFormat::Mp4, ContainerFormat::Mov, ContainerFormat::Mkv, ContainerFormat::Avi] {
            for mode in [AudioMode::Passthrough, AudioMode::Convert] {
                let mut j = job(Some(1.322));
                j.encoding_settings.container = container;
                j.encoding_settings.audio_mode = mode;
                if container.stores_stream_start() {
                    assert_eq!(j.output_video_delay(), 1.322, "{container:?}");
                    assert_eq!(j.source_audio_start(), 0.0);
                    assert_eq!(j.lead_sound_left_out(), None);
                    assert!(j.lead_sound_note().is_none());
                } else {
                    assert_eq!(j.output_video_delay(), 0.0);
                    assert_eq!(j.source_audio_start(), 1.322);
                    assert_eq!(j.source_audio_window(), Some((1.322, None)));
                    assert_eq!(j.lead_sound_left_out(), Some(1.322));
                    let note = j.lead_sound_note().unwrap();
                    assert!(note.contains("AVI") && note.contains("1.322 s"), "{note}");
                }
            }
        }

        // Nothing is left out where nothing would have been kept.
        let avi = |offset| {
            let mut j = job(offset);
            j.encoding_settings.container = ContainerFormat::Avi;
            j
        };
        assert_eq!(avi(None).lead_sound_left_out(), None);
        let mut j = avi(Some(1.322));
        j.start_frame = Some(40);
        assert_eq!(j.lead_sound_left_out(), None, "trimmed: both start at the in-point anyway");
        let mut j = avi(Some(1.322));
        j.encoding_settings.audio_mode = AudioMode::None;
        assert_eq!(j.lead_sound_left_out(), None);
        let mut j = avi(Some(1.322));
        j.source_has_audio = Some(false);
        assert_eq!(j.lead_sound_left_out(), None);
        let mut j = avi(Some(1.322));
        start_with_picture(&mut j);
        assert_eq!(j.lead_sound_left_out(), None, "the user chose it");
        assert_eq!(j.source_audio_start(), 1.322);
    }

}

#[cfg(test)]
mod preview_clip_tests {
    use super::*;

    fn job(pix: &str, selected: ChromaSubsampling) -> VideoJob {
        let mut job: VideoJob = serde_json::from_value(serde_json::json!({
            "id": "00000000-0000-0000-0000-000000000000",
            "inputPath": "in.mov",
            "outputPath": "out.mov",
            "qtgmcParameters": {},
            "encodingSettings": {},
            "previewClip": true,
        }))
        .unwrap();
        job.input_pixel_format = Some(pix.to_string());
        job.encoding_settings.chroma_subsampling = selected;
        job
    }

    /// Task #169: the flag is on the wire as `previewClip`, absent when false.
    #[test]
    fn the_flag_is_camel_case_and_omitted_when_false() {
        let mut j = job("yuv420p", ChromaSubsampling::Original);
        assert!(j.preview_clip);
        j.preview_clip = false;
        let v = serde_json::to_value(&j).unwrap();
        assert!(v.get("previewClip").is_none());
    }

    /// The overrides: x264 veryfast CRF 14 in MKV, AAC unless there is no
    /// sound, no subtitles, no custom FFmpeg arguments; custom VapourSynth kept.
    #[test]
    fn the_overrides() {
        let mut j = job("yuv420p", ChromaSubsampling::Original);
        let s = &mut j.encoding_settings;
        s.codec = VideoCodec::ProRes4444;
        s.container = ContainerFormat::Mov;
        s.audio_mode = AudioMode::Passthrough;
        s.audio_codec = AudioCodec::Flac;
        s.custom_ffmpeg_args = "-tune film".into();
        s.custom_vapoursynth = "clip = clip".into();
        s.video_bitrate_kbps = Some(5000);
        j.burn_in_subtitle_path = Some("x.srt".into());
        j.apply_preview_clip_settings();
        let s = &j.encoding_settings;
        assert_eq!(s.codec, VideoCodec::H264);
        assert_eq!(s.encoder_preset, PREVIEW_CLIP_PRESET);
        assert_eq!(s.quality, PREVIEW_CLIP_CRF);
        assert_eq!(s.container, ContainerFormat::Mkv);
        assert_eq!(s.audio_mode, AudioMode::Convert);
        assert_eq!(s.audio_codec, AudioCodec::Aac);
        assert_eq!(s.video_bitrate_kbps, None);
        assert!(s.custom_ffmpeg_args.is_empty());
        assert_eq!(s.custom_vapoursynth, "clip = clip");
        assert_eq!(j.burn_in_subtitle_path, None);
        assert!(j.subtitle_settings.is_none());

        let mut silent = job("yuv420p", ChromaSubsampling::Original);
        silent.encoding_settings.audio_mode = AudioMode::None;
        silent.apply_preview_clip_settings();
        assert_eq!(silent.encoding_settings.audio_mode, AudioMode::None);
    }

    /// Without the flag nothing changes.
    #[test]
    fn nothing_changes_without_the_flag() {
        let mut j = job("yuv444p16le", ChromaSubsampling::Original);
        j.preview_clip = false;
        j.encoding_settings.codec = VideoCodec::FFV1;
        let before = serde_json::to_value(&j).unwrap();
        j.apply_preview_clip_settings();
        j.apply_preview_clip_format();
        assert_eq!(serde_json::to_value(&j).unwrap(), before);
    }

    /// The clip shows the format the chosen codec delivers, not the Color
    /// Format selection it overrides: ProRes and v210 have fixed formats,
    /// AV1 stores 4:2:0 only.
    #[test]
    fn the_colour_format_is_the_chosen_codecs() {
        use ChromaSubsampling as C;
        for (codec, pix, selected, want) in [
            (VideoCodec::V210, "yuv420p", C::Original, C::Yuv422P10),
            (VideoCodec::V210, "yuv444p", C::Yuv420, C::Yuv422P10),
            (VideoCodec::Av1, "yuv422p", C::Original, C::Yuv420),
            (VideoCodec::Av1, "yuv422p10le", C::Original, C::Yuv420P10),
            (VideoCodec::Av1, "yuv444p12le", C::Original, C::Yuv420P10),
            (VideoCodec::Av1, "yuv420p", C::Original, C::Original),
            (VideoCodec::H264, "yuv422p", C::Original, C::Original),
        ] {
            let mut j = job(pix, selected);
            j.encoding_settings.codec = codec;
            let delivered = j.output_chroma_subsampling();
            j.apply_preview_clip_settings();
            j.apply_preview_clip_settings(); // idempotent
            assert_eq!(j.encoding_settings.codec, VideoCodec::H264);
            j.apply_preview_clip_format();
            assert_eq!(j.encoding_settings.chroma_subsampling, want, "{codec:?} {pix} {selected:?}");
            if !matches!(codec, VideoCodec::H264) {
                assert_eq!(want, delivered, "{codec:?}: the clip's format is the output's");
            }
        }
        // ProRes: the profile's format (422 HQ: 10-bit 4:2:2; 4444: 10-bit 4:4:4).
        for (codec, want) in [
            (VideoCodec::ProResHQ, C::Yuv422P10),
            (VideoCodec::ProRes4444, C::Yuv444P10),
        ] {
            let mut j = job("yuv420p", C::Yuv420);
            j.encoding_settings.codec = codec;
            j.apply_preview_clip_settings();
            j.apply_preview_clip_format();
            assert_eq!(j.encoding_settings.chroma_subsampling, want);
        }
    }

    /// x264 stores 8 and 10 bits; anything deeper goes out at 10 bits with
    /// the same subsampling.
    #[test]
    fn the_colour_format_is_one_x264_stores() {
        use ChromaSubsampling as C;
        for (pix, selected, want) in [
            ("yuv420p", C::Original, C::Original),
            ("yuv422p10le", C::Original, C::Original),
            ("yuv444p", C::Original, C::Original),
            ("yuv420p12le", C::Original, C::Yuv420P10),
            ("yuv422p16le", C::Original, C::Yuv422P10),
            ("yuv444p12le", C::Original, C::Yuv444P10),
            ("gbrp16le", C::Original, C::Yuv444P10),
            ("yuv444p16le", C::Yuv420, C::Yuv420),
            ("yuv420p12le", C::Yuv422P10, C::Yuv422P10),
        ] {
            let mut j = job(pix, selected);
            j.apply_preview_clip_format();
            assert_eq!(j.encoding_settings.chroma_subsampling, want, "{pix} {selected:?}");
        }
    }
}
