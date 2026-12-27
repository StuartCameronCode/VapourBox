//! `HdrMetadata::input_args` through the bundled FFmpeg (task #198).
//!
//! The worker declares HDR10's mastering display and content light level on
//! the encoder's piped input with ffmpeg's `-mastering_display` and
//! `-content_light`. This pipes a few PQ frames in with the worker's own
//! arguments and reads the values back, on every platform's FFmpeg: from x265
//! (container and stream) and from ProRes / FFV1, which write nothing in the
//! stream, so the container's copy alone has to hold them. That is also
//! VideoToolbox HEVC's case, which `integration_hdr_test.dart` (heavy) runs.
//! See docs/reports/task-198-hdr10-static-metadata.
//! Run with: cargo test --test hdr_metadata_ffmpeg_test -- --nocapture

use std::io::Write;
use std::process::{Command, Stdio};

use vapourbox_worker::dependency_locator::DependencyLocator;
use vapourbox_worker::hdr_metadata::{ContentLight, HdrMetadata, MasteringDisplay};

const W: usize = 128;
const H: usize = 96;
const FRAMES: usize = 4;

/// Mid-grey 10-bit 4:2:0, as vspipe pipes it.
fn y4m() -> Vec<u8> {
    let mut out = format!("YUV4MPEG2 W{W} H{H} F24:1 Ip A1:1 C420p10 XYSCSS=420P10\n").into_bytes();
    for _ in 0..FRAMES {
        out.extend_from_slice(b"FRAME\n");
        for _ in 0..W * H * 3 / 2 {
            out.extend_from_slice(&512u16.to_le_bytes());
        }
    }
    out
}

#[test]
fn every_container_with_a_place_for_it_keeps_the_metadata() {
    let deps = DependencyLocator::new().expect("locate dependencies");
    let ffmpeg = deps.ffmpeg_path().expect("locate ffmpeg");
    let ffprobe = deps.ffprobe_path().expect("locate ffprobe");
    let env = deps.build_environment();
    let dir = std::env::temp_dir().join(format!("vapourbox_hdr_metadata_{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();

    let full = HdrMetadata {
        mastering_display: Some(MasteringDisplay {
            red: (34000, 16000),
            green: (13250, 34500),
            blue: (7500, 3000),
            white_point: (15635, 16450),
            max_luminance: 10_000_000,
            min_luminance: 50,
        }),
        content_light: Some(ContentLight { max_cll: 1000, max_fall: 400 }),
        dolby_vision: None,
    };
    let only_light = HdrMetadata { mastering_display: None, ..full.clone() };
    let only_display = HdrMetadata { content_light: None, ..full.clone() };

    let mut failures = Vec::new();
    for (codec, container) in [
        ("libx265", "mkv"),
        ("libx265", "mp4"),
        ("libx265", "mov"),
        ("ffv1", "mkv"),
        ("prores_ks", "mov"),
    ] {
        for (name, hdr) in [
            ("both", full.clone()),
            ("light", only_light.clone()),
            ("display", only_display.clone()),
            ("none", HdrMetadata::default()),
        ] {
            let out = dir.join(format!("{codec}_{name}.{container}"));
            let tags = ["-colorspace", "bt2020nc", "-color_primaries", "bt2020", "-color_trc", "smpte2084"];
            let mut cmd = Command::new(&ffmpeg);
            cmd.args(["-v", "error", "-y", "-f", "yuv4mpegpipe"])
                .args(tags)
                .args(hdr.input_args(true, ""))
                .args(["-i", "-", "-c:v", codec])
                .args(tags)
                .arg(&out)
                .envs(&env)
                .stdin(Stdio::piped())
                .stderr(Stdio::piped());
            let mut child = cmd.spawn().expect("start ffmpeg");
            // The whole clip is read whatever happens to it; a refused option
            // closes the pipe early, and the status below says so.
            let _ = child.stdin.take().unwrap().write_all(&y4m());
            let run = child.wait_with_output().unwrap();
            if !run.status.success() {
                failures.push(format!("{codec}/{container}/{name}: {}", String::from_utf8_lossy(&run.stderr)));
                continue;
            }
            let read = HdrMetadata::probe(&ffprobe, &env, &out.to_string_lossy());
            if read != hdr {
                failures.push(format!("{codec}/{container}/{name}: {read:?}, expected {hdr:?}"));
            }
        }
    }
    let _ = std::fs::remove_dir_all(&dir);
    assert!(failures.is_empty(), "\n{}", failures.join("\n"));
}
