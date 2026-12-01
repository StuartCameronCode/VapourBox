//! Task #150 report driver: the worker's tracking hum stage, as `render`
//! runs it, over a raw interleaved f32le track.
//!
//!   hum_probe <in.f32> <out.f32|-> <channels> <rate> <base_hz>
//!
//! `base_hz` 0 is Automatic. The decision is printed as one JSON line on
//! stdout; with `-` as the output only the decision is made. Peak memory is
//! read by the caller.

use std::fs::File;
use std::io::{BufReader, BufWriter, Read};
use std::time::Instant;

use vapourbox_worker::hum_tracking::{cancel_blocks, Blocks, HumAnalyser, HARMONICS};

fn main() {
    let a: Vec<String> = std::env::args().collect();
    assert!(a.len() == 6, "usage: hum_probe <in.f32> <out.f32|-> <channels> <rate> <base_hz>");
    let (input, output) = (&a[1], &a[2]);
    let ch: usize = a[3].parse().unwrap();
    let rate: u32 = a[4].parse().unwrap();
    let base: f32 = a[5].parse().unwrap();
    let frames = std::fs::metadata(input).unwrap().len() as usize / (4 * ch);

    let t0 = Instant::now();
    let mut analyser = HumAnalyser::new(ch, rate, frames);
    let mut file = BufReader::new(File::open(input).unwrap());
    let mut buf = vec![0u8; 4 * ch * rate as usize];
    let mut done = 0;
    while done < frames {
        let take = (frames - done).min(rate as usize) * 4 * ch;
        file.read_exact(&mut buf[..take]).unwrap();
        let s: Vec<f32> = buf[..take].chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])).collect();
        analyser.push_interleaved(&s);
        done += take / (4 * ch);
    }
    let d = analyser.finish(base, HARMONICS);
    let decide_secs = t0.elapsed().as_secs_f64();

    let t1 = Instant::now();
    if output != "-" {
        let mut inp = File::open(input).unwrap();
        let mut out = BufWriter::new(File::create(output).unwrap());
        cancel_blocks(&mut inp, frames, ch, rate, &d, Blocks::for_rate(rate), &mut out, |_| {}, || false).unwrap();
    }
    let cancel_secs = t1.elapsed().as_secs_f64();

    let channels: Vec<_> = d
        .channels
        .iter()
        .map(|c| {
            serde_json::json!({
                "mains": c.mains_hz,
                "lines": c.lines.iter().map(|l| serde_json::json!({
                    "harmonic": l.harmonic, "hz": l.freq_hz, "bandwidth": l.bandwidth_hz,
                })).collect::<Vec<_>>(),
            })
        })
        .collect();
    println!(
        "{}",
        serde_json::json!({
            "frames": frames, "channels": channels, "describe": d.describe(),
            "decideSecs": decide_secs, "cancelSecs": cancel_secs,
        })
    );
}
