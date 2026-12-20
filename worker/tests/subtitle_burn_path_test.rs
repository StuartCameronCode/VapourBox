//! The burn-in filter's file name, through the bundled FFmpeg (task #191).
//!
//! `subtitles_filename_arg` once escaped a colon as `\\:`, which ended the
//! file name at a Windows path's drive letter (`C`) and handed the rest to
//! `original_size`: every burn-in failed on Windows. These files have the
//! characters each parsing level treats specially in their names, and ffmpeg
//! must open each one and draw its cue.

use std::process::Command;

use vapourbox_worker::dependency_locator::DependencyLocator;
use vapourbox_worker::pipeline_executor::subtitles_filename_arg;

#[test]
fn the_burn_in_filter_opens_a_file_whatever_its_name() {
    let deps = DependencyLocator::new().expect("locate dependencies");
    let ffmpeg = deps.ffmpeg_path().expect("locate ffmpeg");
    let dir = std::env::temp_dir().join(format!("vb_burn_path_{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    // Windows forbids ':' in a name, so the drive colon is covered there by
    // the temp path itself and elsewhere by the name.
    let mut names = vec!["plain.srt", "it's.srt", "a,b;c.srt", "[x] y=z.srt", "back\\slash.srt"];
    if cfg!(windows) {
        names.retain(|n| !n.contains('\\'));
    } else {
        names.push("C:colon.srt");
    }
    for name in names {
        let path = dir.join(name);
        std::fs::write(&path, "1\n00:00:00,000 --> 00:00:01,000\nHello\n").unwrap();
        let vf = format!("subtitles={}", subtitles_filename_arg(&path.to_string_lossy()));
        let out = Command::new(&ffmpeg)
            .args(["-hide_banner", "-v", "error", "-f", "lavfi", "-i", "color=s=96x64:d=0.2", "-vf", &vf, "-f", "null", "-"])
            .output()
            .expect("run ffmpeg");
        assert!(
            out.status.success(),
            "{name}: {vf}\n{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_drive_colon_reaches_the_option_parser_escaped_once() {
    assert_eq!(subtitles_filename_arg("C:/Temp/burn.srt"), r"filename=C\\:/Temp/burn.srt");
    if cfg!(windows) {
        assert_eq!(
            subtitles_filename_arg(r"C:\Users\RUNNER~1\Temp\burn.srt"),
            r"filename=C\\:/Users/RUNNER~1/Temp/burn.srt"
        );
    }
}
