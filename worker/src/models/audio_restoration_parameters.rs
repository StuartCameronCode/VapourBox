//! Audio restoration — the one pass that works on the soundtrack.
//!
//! Everything here is applied by ffmpeg (and, for speech, the DeepFilterNet
//! add-on) in `audio_restoration.rs`, which renders the output's audio track
//! before the video encode; nothing reaches the VapourSynth script. See that
//! module for the order of the steps and why each sits where it does.

use serde::{Deserialize, Serialize};

/// What to do about the two channels of a stereo source.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum ChannelFix {
    /// Leave the channels alone.
    #[default]
    Off,
    /// Measure both channels; if one is silent, copy the other into it.
    /// Otherwise leave them alone.
    Auto,
    /// Both outputs from the left channel.
    LeftOnly,
    /// Both outputs from the right channel.
    RightOnly,
    /// Both outputs from the average of the two.
    Mix,
}

/// Which mains frequency to notch out.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub enum HumFrequency {
    /// Measure the audio for a 50 or 60 Hz hum and notch whichever is there;
    /// nothing when neither is.
    #[default]
    #[serde(rename = "auto")]
    Auto,
    #[serde(rename = "50")]
    Hz50,
    #[serde(rename = "60")]
    Hz60,
}

/// How mains hum is removed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum HumMethod {
    /// Three fixed `bandreject` notches at f, 2f and 3f (q = 8).
    #[default]
    Notch,
    /// cathar's adaptive de-hum (`hum_tracking`): up to 8 harmonics, each
    /// gated on standing out, followed as tape speed wanders; decided on the
    /// whole track. Sound without hum is left byte-identical.
    Tracking,
}

/// Parameters for the audio restoration pass. Off by default, and every step
/// inside it is off by default too: switching the pass on changes nothing until
/// a step is chosen.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct AudioRestorationParameters {
    #[serde(default)]
    pub enabled: bool,

    /// Which of the source's audio streams to restore, counted among its audio
    /// streams from 0. The others are kept as they are.
    #[serde(default)]
    pub stream_index: u32,

    #[serde(default)]
    pub channel_fix: ChannelFix,

    /// Move the right channel into step with the left when the two carry one
    /// mono recording a fraction of a millisecond apart (VHS linear audio,
    /// a mono transfer to stereo): measured once per file, applied before
    /// the channel fix (`stereo_align`, task #151). Opt-in only: real stereo
    /// from spaced microphones has a delay that belongs to the sound.
    #[serde(default)]
    pub stereo_align: bool,

    /// Move the sound against the picture, in milliseconds. Positive delays
    /// the sound (it plays later), negative advances it.
    #[serde(default)]
    pub offset_ms: i32,

    /// Drop the sound that plays before the video's first picture, so the
    /// output starts with both. Only does anything on a source whose video
    /// starts after its audio (`VideoJob::video_start_offset`); without it the
    /// output keeps the source's layout, sound first. The cut is exact, which
    /// is why it is a step here: copied audio can only be cut on a packet.
    #[serde(default)]
    pub start_with_picture: bool,

    /// Stretch or squeeze the sound to the picture's length when the two were
    /// recorded on clocks that disagreed.
    #[serde(default)]
    pub drift_correction: bool,

    /// The largest drift corrected, as a percentage of the length. A bigger
    /// mismatch is a different problem (the wrong track, a missing stretch of
    /// audio), which a stretch would only disguise.
    #[serde(default = "default_drift_max_percent")]
    pub drift_max_percent: f64,

    /// Rebuild waveform peaks the recording flattened (`adeclip`).
    #[serde(default)]
    pub declip: bool,

    /// Remove clicks and crackle (`adeclick`).
    #[serde(default)]
    pub declick: bool,

    /// `adeclick`'s threshold: lower removes more (and risks transients).
    #[serde(default = "default_declick_threshold")]
    pub declick_threshold: f64,

    /// Notch out mains hum and its first two harmonics.
    #[serde(default)]
    pub hum_removal: bool,

    #[serde(default)]
    pub hum_frequency: HumFrequency,

    /// Fixed notches (the default, and what a pipeline saved before this
    /// existed means) or tracking (task #150).
    #[serde(default)]
    pub hum_method: HumMethod,

    /// High-pass out rumble (turntable, handling and wind noise).
    #[serde(default)]
    pub rumble_filter: bool,

    #[serde(default = "default_rumble_cutoff_hz")]
    pub rumble_cutoff_hz: u32,

    /// Broadband noise reduction (`afftdn`): tape hiss, fan noise.
    #[serde(default)]
    pub denoise: bool,

    /// How much noise to remove, in dB.
    #[serde(default = "default_denoise_strength")]
    pub denoise_strength: f64,

    /// Speech enhancement with DeepFilterNet (an add-on).
    #[serde(default)]
    pub deep_filter: bool,

    /// DeepFilterNet's attenuation limit in dB: how far it may turn noise
    /// down. 100 is no limit; lower keeps a little of the room.
    #[serde(default = "default_deep_filter_attenuation")]
    pub deep_filter_attenuation: u32,

    /// Soundtrack noise removal with UVR-DeNoise-Lite (an add-on, on the AI
    /// runtime): hiss and steady noise under speech and music.
    #[serde(default)]
    pub uvr_denoise: bool,

    /// How far UVR-DeNoise-Lite may turn the sound down where it finds only
    /// noise, in dB (the dry/wet mix `1 - 10^(-A/20)`): the meaning of
    /// DeepFilterNet's limit beside it. 100 is no limit.
    #[serde(default = "default_uvr_denoise_attenuation")]
    pub uvr_denoise_attenuation: u32,

    /// Normalise loudness to a target (EBU R128, two passes).
    #[serde(default)]
    pub loudness_normalize: bool,

    /// Integrated loudness target in LUFS.
    #[serde(default = "default_loudness_target")]
    pub loudness_target: f64,

    /// Keep peaks under a ceiling (`alimiter`).
    #[serde(default)]
    pub limiter: bool,

    /// The ceiling in dBFS.
    #[serde(default = "default_limiter_ceiling_db")]
    pub limiter_ceiling_db: f64,
}

fn default_drift_max_percent() -> f64 { 0.5 }
fn default_declick_threshold() -> f64 { 2.0 }
fn default_rumble_cutoff_hz() -> u32 { 40 }
fn default_denoise_strength() -> f64 { 12.0 }
fn default_deep_filter_attenuation() -> u32 { 100 }
/// Chosen by measurement (docs/reports/issue-164-uvr-denoise-addon, §6): the
/// largest step that leaves no quiet speech more than 10 dB down while still
/// removing at least 6 dB in the pauses, under hiss and room noise.
pub const UVR_DENOISE_DEFAULT_ATTENUATION: u32 = 9;
fn default_uvr_denoise_attenuation() -> u32 { UVR_DENOISE_DEFAULT_ATTENUATION }
fn default_loudness_target() -> f64 { -16.0 }
fn default_limiter_ceiling_db() -> f64 { -1.0 }

impl Default for AudioRestorationParameters {
    fn default() -> Self {
        Self {
            enabled: false,
            stream_index: 0,
            channel_fix: ChannelFix::Off,
            stereo_align: false,
            offset_ms: 0,
            start_with_picture: false,
            drift_correction: false,
            drift_max_percent: default_drift_max_percent(),
            declip: false,
            declick: false,
            declick_threshold: default_declick_threshold(),
            hum_removal: false,
            hum_frequency: HumFrequency::Auto,
            hum_method: HumMethod::Notch,
            rumble_filter: false,
            rumble_cutoff_hz: default_rumble_cutoff_hz(),
            denoise: false,
            denoise_strength: default_denoise_strength(),
            deep_filter: false,
            deep_filter_attenuation: default_deep_filter_attenuation(),
            uvr_denoise: false,
            uvr_denoise_attenuation: default_uvr_denoise_attenuation(),
            loudness_normalize: false,
            loudness_target: default_loudness_target(),
            limiter: false,
            limiter_ceiling_db: default_limiter_ceiling_db(),
        }
    }
}

impl AudioRestorationParameters {
    /// Whether the pass changes anything: on, with at least one step chosen.
    /// A pass switched on with nothing in it leaves the audio exactly as
    /// before — copied or converted by the encoder, not rendered.
    pub fn has_effect(&self) -> bool {
        self.enabled
            && (self.channel_fix != ChannelFix::Off
                || self.stereo_align
                || self.offset_ms != 0
                || self.start_with_picture
                || self.drift_correction
                || self.declip
                || self.declick
                || self.hum_removal
                || self.rumble_filter
                || self.denoise
                || self.deep_filter
                || self.uvr_denoise
                || self.loudness_normalize
                || self.limiter)
    }

    /// Whether "start the sound with the picture" is the only step chosen: then
    /// the pass has nothing to do on a source whose video starts with its
    /// audio, and the audio is left to the encoder as it would be without it.
    pub fn only_starts_with_picture(&self) -> bool {
        self.start_with_picture
            && !Self { start_with_picture: false, ..self.clone() }.has_effect()
    }

    /// Whether hum is removed by the tracking stage (`hum_tracking`) rather
    /// than by the notches in the first ffmpeg run.
    pub fn tracks_hum(&self) -> bool {
        self.enabled && self.hum_removal && self.hum_method == HumMethod::Tracking
    }

    /// Whether the job needs the DeepFilterNet add-on.
    pub fn uses_deep_filter(&self) -> bool {
        self.enabled && self.deep_filter
    }

    /// Whether the job needs the UVR-DeNoise-Lite add-on (and the AI runtime).
    pub fn uses_uvr_denoise(&self) -> bool {
        self.enabled && self.uvr_denoise
    }

    /// UVR-DeNoise-Lite's dry/wet mix for the attenuation limit (3–99 dB),
    /// or 1 at 100 (no limit), as the panel's slider reads.
    pub fn uvr_denoise_mix(&self) -> f64 {
        match self.uvr_denoise_attenuation {
            a if a >= 100 => 1.0,
            a => 1.0 - 10f64.powf(-(a.max(3) as f64) / 20.0),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_names_match_the_app() {
        let json = r#"{"enabled":true,"streamIndex":1,"channelFix":"leftOnly","stereoAlign":true,"offsetMs":-120,
            "startWithPicture":true,"driftCorrection":true,"driftMaxPercent":0.3,"declip":true,"declick":true,
            "declickThreshold":3,"humRemoval":true,"humFrequency":"60","humMethod":"tracking","rumbleFilter":true,
            "rumbleCutoffHz":60,"denoise":true,"denoiseStrength":18,"deepFilter":true,
            "deepFilterAttenuation":30,"uvrDenoise":true,"uvrDenoiseAttenuation":18,"loudnessNormalize":true,"loudnessTarget":-23,
            "limiter":true,"limiterCeilingDb":-2}"#;
        let p: AudioRestorationParameters = serde_json::from_str(json).unwrap();
        assert_eq!(p.stream_index, 1);
        assert_eq!(p.channel_fix, ChannelFix::LeftOnly);
        assert_eq!(p.offset_ms, -120);
        assert!(p.start_with_picture);
        assert_eq!(p.hum_frequency, HumFrequency::Hz60);
        assert_eq!(p.hum_method, HumMethod::Tracking);
        assert!(p.tracks_hum());
        assert_eq!(p.deep_filter_attenuation, 30);
        assert!(p.uses_uvr_denoise());
        assert_eq!(p.uvr_denoise_attenuation, 18);
        assert_eq!(p.loudness_target, -23.0);
        let back = serde_json::to_value(&p).unwrap();
        assert_eq!(back["channelFix"], "leftOnly");
        assert_eq!(back["humFrequency"], "60");
        assert_eq!(back["humMethod"], "tracking");
        assert!(p.stereo_align);
        assert_eq!(back["stereoAlign"], true);
        for m in ["notch", "tracking"] {
            let v: HumMethod = serde_json::from_str(&format!("\"{m}\"")).unwrap();
            assert_eq!(serde_json::to_value(v).unwrap(), m);
        }
        for fix in ["off", "auto", "leftOnly", "rightOnly", "mix"] {
            let v: ChannelFix = serde_json::from_str(&format!("\"{fix}\"")).unwrap();
            assert_eq!(serde_json::to_value(v).unwrap(), fix);
        }
    }

    #[test]
    fn an_empty_object_is_the_default_and_does_nothing() {
        let p: AudioRestorationParameters = serde_json::from_str("{}").unwrap();
        assert_eq!(p, AudioRestorationParameters::default());
        // A pipeline saved before the hum method existed keeps the notches.
        assert_eq!(p.hum_method, HumMethod::Notch);
        assert!(!p.has_effect());
        // On, with nothing chosen, still does nothing.
        let on = AudioRestorationParameters { enabled: true, ..Default::default() };
        assert!(!on.has_effect());
        assert!(AudioRestorationParameters { enabled: true, offset_ms: 10, ..Default::default() }.has_effect());
        // Saved before alignment existed: off. Alone, it is a step.
        assert!(!p.stereo_align);
        assert!(AudioRestorationParameters { enabled: true, stereo_align: true, ..Default::default() }.has_effect());
        assert!(!AudioRestorationParameters { enabled: false, denoise: true, ..Default::default() }.has_effect());
        // Saved before UVR-DeNoise existed: off. Alone, it is a step.
        assert!(!p.uvr_denoise);
        assert!(AudioRestorationParameters { enabled: true, uvr_denoise: true, ..Default::default() }.has_effect());
    }

    #[test]
    fn uvr_denoise_mix_limits_the_gain_by_its_attenuation() {
        let mix = |a| AudioRestorationParameters { uvr_denoise_attenuation: a, ..Default::default() }.uvr_denoise_mix();
        assert_eq!(mix(100), 1.0);
        assert_eq!(mix(250), 1.0);
        // Where the model removes everything, x + m(0 - x) = (1 - m) x: A dB down.
        for a in [3, 12, 40, 99] {
            assert!((20.0 * (1.0 - mix(a)).log10() + a as f64).abs() < 1e-6, "{a}");
        }
        // At least 3 dB.
        assert_eq!(mix(1), mix(3));
    }
}
