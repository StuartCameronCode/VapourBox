//! Output → Subtitles (task #185): where each subtitle track goes.
//!
//! Track selection decides which source subtitle tracks are kept (and may
//! leave the generated one out); Output → Subtitles decides how every kept
//! track is delivered (in the video, as .srt files beside it, both, or not
//! at all) and which subtitles are burnt into the picture. Subtitle
//! generation only makes a track. [`plan`] is the one decision;
//! `VideoJob::apply_subtitle_delivery` stores it on the job, and the encode,
//! the transcription and the post-encode mux read it.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use anyhow::{bail, Context, Result};

use crate::dependency_locator::DependencyLocator;
use crate::models::{BurnInChoice, SubtitleDelivery, SubtitleForm, SubtitleOutput, VideoJob};
use crate::pipeline_executor::{source_audio_input_seek, PipelineExecutor, SEEKED_SUBTITLE_BSF};

/// What happens to every subtitle track of a job.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct SubtitlePlan {
    /// The generated (transcribed) track's fate; all false without
    /// Subtitle generation.
    pub generated: GeneratedFate,
    /// Source text tracks written as .srt files beside the output.
    pub srt_files: Vec<SourceSrt>,
    /// What is drawn into the picture.
    pub burn: Option<BurnSource>,
}

/// What happens to the generated subtitles.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct GeneratedFate {
    /// Added to the finished file as a track (a post-pass).
    pub track: bool,
    /// The .srt file is kept beside the output.
    pub srt: bool,
    /// Drawn into the picture during the encode.
    pub burn: bool,
}

impl GeneratedFate {
    /// Whether anything needs the transcript.
    pub fn transcribes(&self) -> bool {
        self.track || self.srt || self.burn
    }

    /// The output mode that does the same, for subtitle-only mode, which
    /// writes no picture (so nothing is burnt in there).
    pub fn as_output(&self) -> SubtitleOutput {
        match (self.track, self.srt) {
            (true, true) => SubtitleOutput::Both,
            (true, false) => SubtitleOutput::Embed,
            _ => SubtitleOutput::SrtFile,
        }
    }
}

/// A source text track written as an .srt file.
#[derive(Debug, Clone, PartialEq)]
pub struct SourceSrt {
    /// The source subtitle stream (`s:N`).
    pub stream: u32,
    pub path: PathBuf,
}

/// What is burnt into the picture.
#[derive(Debug, Clone, PartialEq)]
pub enum BurnSource {
    Generated,
    /// A source text track, extracted to a timed .srt before the encode.
    Stream(u32),
    /// A subtitle file the user chose.
    File(String),
}

/// An older app's subtitle settings (no `trackSettingsVersion`) as Output →
/// Subtitles: `(delivery, burn the generated track, leave it out)`. The
/// source's tracks stayed in the video in every old mode, so every mode keeps
/// them there: a generated .srt alone becomes Both.
pub fn legacy_delivery(output: Option<SubtitleOutput>) -> (SubtitleDelivery, bool, bool) {
    match output {
        None | Some(SubtitleOutput::Embed) => (SubtitleDelivery::InVideo, false, false),
        Some(SubtitleOutput::SrtFile) | Some(SubtitleOutput::Both) => (SubtitleDelivery::Both, false, false),
        Some(SubtitleOutput::BurnIn) => (SubtitleDelivery::InVideo, true, true),
        Some(SubtitleOutput::BurnInAndSrt) => (SubtitleDelivery::Both, true, false),
    }
}

/// ISO 639-2 bibliographic and terminology codes of one language.
const B_T_PAIRS: [(&str, &str); 20] = [
    ("alb", "sqi"), ("arm", "hye"), ("baq", "eus"), ("bur", "mya"), ("chi", "zho"),
    ("cze", "ces"), ("dut", "nld"), ("fre", "fra"), ("geo", "kat"), ("ger", "deu"),
    ("gre", "ell"), ("ice", "isl"), ("mac", "mkd"), ("mao", "mri"), ("may", "msa"),
    ("per", "fas"), ("rum", "ron"), ("slo", "slk"), ("tib", "bod"), ("wel", "cym"),
];

/// Whether two language tags name one language (case and B/T spelling aside).
pub fn same_language(a: &str, b: &str) -> bool {
    let (a, b) = (a.trim().to_ascii_lowercase(), b.trim().to_ascii_lowercase());
    a == b || B_T_PAIRS.iter().any(|(x, y)| (a == *x && b == *y) || (a == *y && b == *x))
}

/// The output path without its extension: `Film.mkv` → `Film`.
fn stem(output: &str) -> PathBuf {
    Path::new(output).with_extension("")
}

/// The .srt file of source track `k`: `<stem>.<language>[.forced].srt`,
/// `<stem>.track<N>.srt` without a language, made unique with `.<N>`. The
/// generated track keeps `<stem>.srt`, as it always has.
fn srt_path(job: &VideoJob, k: u32, taken: &mut Vec<PathBuf>) -> PathBuf {
    let facts = job.source.as_ref().and_then(|m| m.subtitle_streams.get(k as usize));
    let lang = facts.and_then(|f| f.language.as_deref()).filter(|l| !l.is_empty() && *l != "und");
    let mut name = stem(&job.output_path).to_string_lossy().to_string();
    match lang {
        Some(l) => name.push_str(&format!(".{l}")),
        None => name.push_str(&format!(".track{}", k + 1)),
    }
    if facts.is_some_and(|f| f.forced) {
        name.push_str(".forced");
    }
    let mut path = PathBuf::from(format!("{name}.srt"));
    if taken.contains(&path) {
        path = PathBuf::from(format!("{name}.{}.srt", k + 1));
    }
    taken.push(path.clone());
    path
}

/// The plan for `job`, the source subtitle streams that must not be mapped
/// into the video (left out by Track selection, or delivered elsewhere), and
/// notes for the job log. Reads the job's settings as they are after
/// `VideoJob::apply_subtitle_delivery` mapped an older app's.
pub fn plan(job: &VideoJob) -> (SubtitlePlan, Vec<u32>, Vec<String>) {
    let settings = &job.encoding_settings;
    let delivery = settings.subtitle_delivery;
    let form = settings.container.traits().subtitles;
    let container = settings.container.extension().to_uppercase();
    let mut notes = Vec::new();
    let mut not_in_video = Vec::new();
    let mut srt_files = Vec::new();
    let mut taken = vec![stem(&job.output_path).with_extension("srt")];

    let streams = job.source.as_ref().map(|m| m.subtitle_streams.as_slice()).unwrap_or(&[]);
    let text = |k: u32| {
        streams.get(k as usize).and_then(|s| s.codec.as_deref()).is_some_and(PipelineExecutor::is_text_subtitle)
    };
    for k in 0..streams.len() as u32 {
        let kept = job.keeps_subtitle_stream(k);
        let is_text = text(k);
        let in_video = kept
            && match delivery {
                SubtitleDelivery::InVideo | SubtitleDelivery::Both => match form {
                    SubtitleForm::Copy => true,
                    SubtitleForm::MovText => is_text,
                    SubtitleForm::None => false,
                },
                // An image track can't become an .srt file; it stays in a
                // container that copies it.
                SubtitleDelivery::SrtFiles => !is_text && form == SubtitleForm::Copy,
                SubtitleDelivery::None => false,
            };
        let as_srt = kept
            && is_text
            && match delivery {
                SubtitleDelivery::SrtFiles | SubtitleDelivery::Both => true,
                SubtitleDelivery::InVideo => form == SubtitleForm::None,
                SubtitleDelivery::None => false,
            };
        if !in_video {
            not_in_video.push(k);
        }
        if as_srt {
            srt_files.push(SourceSrt { stream: k, path: srt_path(job, k, &mut taken) });
        }
        if kept && !is_text && !in_video && delivery != SubtitleDelivery::None {
            notes.push(format!(
                "Subtitle track {} is an image track: it can't become an .srt file and {container} can't hold it, so it is left out.",
                k + 1
            ));
        }
    }
    if job.source.is_none() && matches!(delivery, SubtitleDelivery::SrtFiles | SubtitleDelivery::None) {
        notes.push("Output → Subtitles needs the source's track list, which this job has none of: subtitle tracks are not changed.".into());
    }

    let generating = job.subtitle_settings.as_ref().is_some_and(|s| s.enabled);
    let burn = match job.burn_in_track.as_deref() {
        Some("none") => None,
        Some("generated") if generating => Some(BurnSource::Generated),
        Some(t) => match t.strip_prefix("s:").and_then(|n| n.parse::<u32>().ok()) {
            Some(k) if text(k) => Some(BurnSource::Stream(k)),
            _ => {
                notes.push(format!("This video's burn-in choice ({t}) is not a text subtitle track it has: nothing is burnt in."));
                None
            }
        },
        None => match settings.burn_in {
            BurnInChoice::Off => None,
            BurnInChoice::Generated if generating => Some(BurnSource::Generated),
            BurnInChoice::Generated => {
                notes.push("Burn in is set to the generated subtitles, but Subtitle generation is off: nothing is burnt in.".into());
                None
            }
            BurnInChoice::SourceLanguage => {
                let lang = settings.burn_in_language.as_deref().unwrap_or("");
                let matching: Vec<u32> = (0..streams.len() as u32)
                    .filter(|k| text(*k))
                    .filter(|k| streams[*k as usize].language.as_deref().is_some_and(|l| same_language(l, lang)))
                    .collect();
                let pick = matching
                    .iter()
                    .copied()
                    .find(|k| streams[*k as usize].forced)
                    .or_else(|| matching.first().copied());
                if pick.is_none() {
                    notes.push(format!("This video has no text subtitle track in '{lang}': nothing is burnt in."));
                }
                pick.map(BurnSource::Stream)
            }
            BurnInChoice::File => match settings.burn_in_file.as_deref().filter(|f| !f.trim().is_empty()) {
                Some(f) => Some(BurnSource::File(f.to_string())),
                None => {
                    notes.push("Burn in is set to a subtitle file, but none is chosen: nothing is burnt in.".into());
                    None
                }
            },
        },
    };

    let generated = if generating {
        let kept = !job.drop_generated_subtitles;
        let fate = GeneratedFate {
            track: kept && delivery.in_video() && form != SubtitleForm::None,
            srt: kept && (delivery.srt_files() || (delivery == SubtitleDelivery::InVideo && form == SubtitleForm::None)),
            burn: burn == Some(BurnSource::Generated),
        };
        if !fate.transcribes() {
            notes.push("Subtitle generation is on, but its subtitles are neither kept nor burnt in: nothing is transcribed.".into());
        }
        fate
    } else {
        GeneratedFate::default()
    };
    (SubtitlePlan { generated, srt_files, burn }, not_in_video, notes)
}

/// ffmpeg's arguments to write source subtitle stream `k` as an .srt file
/// timed as the encode times it: the same seek as the encode's subtitle
/// input (its sound's, without an encoder priming), the same cue fix after
/// a seek, and the window's length when trimmed.
pub fn extract_args(job: &VideoJob, stream: u32, out: &Path) -> Vec<String> {
    let seek = source_audio_input_seek(job, None);
    let mut args = vec!["-y".to_string(), "-v".into(), "error".into()];
    args.extend(seek.iter().cloned());
    args.extend(["-i".to_string(), job.input_path.clone(), "-map".into(), format!("0:s:{stream}")]);
    if !seek.is_empty() {
        args.extend(["-bsf:s".to_string(), SEEKED_SUBTITLE_BSF.to_string()]);
    }
    if let Some((_, Some(duration))) = job.source_audio_window() {
        args.extend(["-t".to_string(), format!("{duration:.6}")]);
    }
    args.extend(["-c:s".to_string(), "srt".into(), "-f".into(), "srt".into(), out.to_string_lossy().to_string()]);
    args
}

/// Writes source subtitle stream `k` to `out` ([`extract_args`]).
pub fn extract(deps: &DependencyLocator, job: &VideoJob, stream: u32, out: &Path) -> Result<()> {
    let output = Command::new(deps.ffmpeg_path()?)
        .args(extract_args(job, stream, out))
        .envs(deps.build_environment())
        .stdin(Stdio::null())
        .output()
        .context("Failed to start ffmpeg for a subtitle track")?;
    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr);
        bail!("{}", err.lines().last().unwrap_or("ffmpeg failed").trim());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{ContainerFormat, SubtitleSettings};
    use crate::source_model::SubtitleStreamFacts;

    fn sub(codec: &str, lang: Option<&str>, forced: bool) -> SubtitleStreamFacts {
        SubtitleStreamFacts {
            index: 0,
            codec: Some(codec.into()),
            language: lang.map(Into::into),
            title: None,
            default: false,
            forced,
            hearing_impaired: false,
        }
    }

    fn job(container: ContainerFormat, delivery: SubtitleDelivery) -> VideoJob {
        let mut job: VideoJob = serde_json::from_value(serde_json::json!({
            "id": "00000000-0000-0000-0000-000000000001", "inputPath": "in.mkv", "outputPath": "/out/Film.mkv",
            "qtgmcParameters": {}, "encodingSettings": {}
        }))
        .unwrap();
        job.encoding_settings.container = container;
        job.encoding_settings.track_settings_version = Some(2);
        job.encoding_settings.subtitle_delivery = delivery;
        let mut model = crate::source_model::sample_model();
        model.subtitle_streams = vec![
            sub("subrip", Some("eng"), false),
            sub("subrip", Some("eng"), true),
            sub("hdmv_pgs_subtitle", Some("fre"), false),
        ];
        job.source = Some(model);
        job
    }

    fn generating(job: &mut VideoJob) {
        job.subtitle_settings =
            Some(SubtitleSettings { enabled: true, model: "small".into(), output: SubtitleOutput::Embed, language: None });
    }

    #[test]
    fn in_video_keeps_every_track_in_matroska() {
        let (plan, out, notes) = plan(&job(ContainerFormat::Mkv, SubtitleDelivery::InVideo));
        assert!(out.is_empty());
        assert!(plan.srt_files.is_empty());
        assert!(notes.is_empty(), "{notes:?}");
    }

    #[test]
    fn srt_files_take_text_tracks_out_and_keep_images_in_matroska() {
        let (plan, out, _) = plan(&job(ContainerFormat::Mkv, SubtitleDelivery::SrtFiles));
        assert_eq!(out, vec![0, 1]);
        let paths: Vec<_> = plan.srt_files.iter().map(|s| s.path.to_string_lossy().to_string()).collect();
        assert_eq!(paths, ["/out/Film.eng.srt", "/out/Film.eng.forced.srt"]);
    }

    #[test]
    fn avi_writes_text_tracks_as_files_and_says_images_are_left_out() {
        let (plan, out, notes) = plan(&job(ContainerFormat::Avi, SubtitleDelivery::InVideo));
        assert_eq!(out, vec![0, 1, 2]);
        assert_eq!(plan.srt_files.len(), 2);
        assert_eq!(notes.len(), 1, "{notes:?}");
    }

    #[test]
    fn mp4_both_maps_text_and_files_it_too() {
        let (plan, out, notes) = plan(&job(ContainerFormat::Mp4, SubtitleDelivery::Both));
        assert_eq!(out, vec![2]);
        assert_eq!(plan.srt_files.len(), 2);
        assert_eq!(notes.len(), 1);
    }

    #[test]
    fn a_left_out_track_goes_nowhere() {
        let mut j = job(ContainerFormat::Mkv, SubtitleDelivery::Both);
        j.dropped_subtitle_streams = vec![0];
        let (plan, out, _) = plan(&j);
        assert_eq!(out, vec![0]);
        assert_eq!(plan.srt_files.iter().map(|s| s.stream).collect::<Vec<_>>(), [1]);
    }

    #[test]
    fn burning_a_language_takes_its_forced_track_first() {
        let mut j = job(ContainerFormat::Mkv, SubtitleDelivery::InVideo);
        j.encoding_settings.burn_in = BurnInChoice::SourceLanguage;
        j.encoding_settings.burn_in_language = Some("eng".into());
        assert_eq!(plan(&j).0.burn, Some(BurnSource::Stream(1)));
        // An image track is never picked; a missing language is said.
        j.encoding_settings.burn_in_language = Some("fra".into());
        let (p, _, notes) = plan(&j);
        assert_eq!(p.burn, None);
        assert_eq!(notes.len(), 1);
        // A video's own choice wins.
        j.burn_in_track = Some("s:0".into());
        assert_eq!(plan(&j).0.burn, Some(BurnSource::Stream(0)));
        j.burn_in_track = Some("none".into());
        assert_eq!(plan(&j).0.burn, None);
    }

    #[test]
    fn the_generated_track_follows_the_delivery() {
        for (container, delivery, track, srt) in [
            (ContainerFormat::Mkv, SubtitleDelivery::InVideo, true, false),
            (ContainerFormat::Mkv, SubtitleDelivery::SrtFiles, false, true),
            (ContainerFormat::Mp4, SubtitleDelivery::Both, true, true),
            (ContainerFormat::Avi, SubtitleDelivery::InVideo, false, true),
            (ContainerFormat::Mov, SubtitleDelivery::None, false, false),
        ] {
            let mut j = job(container, delivery);
            generating(&mut j);
            let g = plan(&j).0.generated;
            assert_eq!((g.track, g.srt, g.burn), (track, srt, false), "{container:?} {delivery:?}");
        }
    }

    #[test]
    fn a_left_out_generated_track_can_still_be_burnt_in() {
        let mut j = job(ContainerFormat::Mkv, SubtitleDelivery::Both);
        generating(&mut j);
        j.drop_generated_subtitles = true;
        j.encoding_settings.burn_in = BurnInChoice::Generated;
        let (p, _, _) = plan(&j);
        assert_eq!(p.generated, GeneratedFate { track: false, srt: false, burn: true });
        assert_eq!(p.burn, Some(BurnSource::Generated));
    }

    #[test]
    fn every_old_output_mode_keeps_the_source_tracks_in_the_video() {
        for output in [
            None,
            Some(SubtitleOutput::SrtFile),
            Some(SubtitleOutput::Embed),
            Some(SubtitleOutput::Both),
            Some(SubtitleOutput::BurnIn),
            Some(SubtitleOutput::BurnInAndSrt),
        ] {
            let (delivery, burn, dropped) = legacy_delivery(output);
            assert!(delivery.in_video(), "{output:?}");
            assert_eq!(burn, output.is_some_and(|o| o.burns_in()), "{output:?}");
            if let Some(o) = output {
                // What the generated track did before is still done.
                assert!(!o.muxes() || (delivery.in_video() && !dropped), "{o:?}");
                assert!(!o.keeps_srt_file() || (delivery.srt_files() && !dropped), "{o:?}");
            }
        }
    }

    #[test]
    fn languages_match_in_either_spelling() {
        assert!(same_language("fre", "fra"));
        assert!(same_language("GER", "deu"));
        assert!(same_language("eng", "eng"));
        assert!(!same_language("eng", "fra"));
    }

    #[test]
    fn extraction_is_timed_as_the_encode() {
        let mut j = job(ContainerFormat::Mkv, SubtitleDelivery::SrtFiles);
        assert_eq!(
            extract_args(&j, 1, Path::new("o.srt")),
            ["-y", "-v", "error", "-i", "in.mkv", "-map", "0:s:1", "-c:s", "srt", "-f", "srt", "o.srt"]
        );
        j.start_frame = Some(25);
        j.end_frame = Some(74);
        j.input_frame_rate = Some(25.0);
        let args = extract_args(&j, 0, Path::new("o.srt"));
        assert_eq!(args[3], "-ss");
        assert!(args.contains(&SEEKED_SUBTITLE_BSF.to_string()));
        let t = args.iter().position(|a| a == "-t").expect("-t");
        assert_eq!(args[t + 1], "2.000000");
    }

    /// The shared case file the app's twins (`subtitleTrackFate`,
    /// `generatedSubtitleFate`, `burntInTrack`) are checked against:
    /// every container × delivery × which tracks are kept, and the burn-in
    /// choices. `VAPOURBOX_UPDATE_VECTORS=1` rewrites it.
    #[test]
    fn subtitle_delivery_cases_match_the_shared_table() {
        let where_ = |video: bool, srt: bool| match (video, srt) {
            (true, true) => "both",
            (true, false) => "video",
            (false, true) => "srt",
            (false, false) => "none",
        };
        let mut rows = Vec::new();
        for &container in ContainerFormat::ALL {
            for delivery in [SubtitleDelivery::InVideo, SubtitleDelivery::SrtFiles, SubtitleDelivery::Both, SubtitleDelivery::None] {
                for (dropped, drop_generated) in [(vec![], false), (vec![0u32, 2], true)] {
                    let mut j = job(container, delivery);
                    generating(&mut j);
                    j.dropped_subtitle_streams = dropped.clone();
                    j.drop_generated_subtitles = drop_generated;
                    let (p, out, _) = plan(&j);
                    let tracks: Vec<&str> = (0..3u32)
                        .map(|k| where_(!out.contains(&k), p.srt_files.iter().any(|s| s.stream == k)))
                        .collect();
                    rows.push(serde_json::json!({
                        "container": container, "delivery": delivery,
                        "dropped": dropped, "dropGenerated": drop_generated,
                        "tracks": tracks, "generated": where_(p.generated.track, p.generated.srt),
                    }).to_string());
                }
            }
        }
        let mut burns = Vec::new();
        for (choice, language, file, own) in [
            (BurnInChoice::Off, None, None, None),
            (BurnInChoice::Generated, None, None, None),
            (BurnInChoice::SourceLanguage, Some("eng"), None, None),
            (BurnInChoice::SourceLanguage, Some("fre"), None, None),
            (BurnInChoice::SourceLanguage, Some("fra"), None, None),
            (BurnInChoice::SourceLanguage, Some("ger"), None, None),
            (BurnInChoice::File, None, Some("/x.srt"), None),
            (BurnInChoice::File, None, Some(""), None),
            (BurnInChoice::SourceLanguage, Some("eng"), None, Some("s:0")),
            (BurnInChoice::Generated, None, None, Some("none")),
            (BurnInChoice::Off, None, None, Some("generated")),
            (BurnInChoice::Off, None, None, Some("s:2")),
        ] {
            let mut j = job(ContainerFormat::Mkv, SubtitleDelivery::InVideo);
            generating(&mut j);
            j.encoding_settings.burn_in = choice;
            j.encoding_settings.burn_in_language = language.map(Into::into);
            j.encoding_settings.burn_in_file = file.map(Into::into);
            j.burn_in_track = own.map(Into::into);
            let burnt = match plan(&j).0.burn {
                None => serde_json::Value::Null,
                Some(BurnSource::Generated) => "generated".into(),
                Some(BurnSource::Stream(k)) => format!("s:{k}").into(),
                Some(BurnSource::File(_)) => "file".into(),
            };
            burns.push(serde_json::json!({
                "burnIn": choice, "language": language, "file": file, "own": own, "burnt": burnt,
            }).to_string());
        }
        let text = format!(
            "{{\n  \"tracks\": [\n    {{\"codec\": \"subrip\", \"language\": \"eng\", \"forced\": false}},\n    {{\"codec\": \"subrip\", \"language\": \"eng\", \"forced\": true}},\n    {{\"codec\": \"hdmv_pgs_subtitle\", \"language\": \"fre\", \"forced\": false}}\n  ],\n  \"delivery\": [\n    {}\n  ],\n  \"burn\": [\n    {}\n  ]\n}}\n",
            rows.join(",\n    "),
            burns.join(",\n    ")
        );
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../Tests/TestResources/subtitle_delivery_cases.json");
        if std::env::var("VAPOURBOX_UPDATE_VECTORS").is_ok() {
            std::fs::write(&path, &text).unwrap();
        }
        let on_disk = std::fs::read_to_string(&path).unwrap_or_default().replace("\r\n", "\n");
        assert_eq!(on_disk, text, "run with VAPOURBOX_UPDATE_VECTORS=1 to regenerate {}", path.display());
    }
}
