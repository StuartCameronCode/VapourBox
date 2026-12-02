//! Task #152 probe: zero-run dropout detection + cathar 0.8.0's inpaint_gap.
//!
//!   inpaint_probe scan  <in.wav>           <min_ms> <max_ms> <border_ms> <border_db>
//!   inpaint_probe fill  <in.wav> <out.wav> <min_ms> <max_ms> <border_ms> <border_db> [--chunk N]
//!   inpaint_probe auto  <in.wav> <out.wav> <max_ms>          cathar's own inpaint_auto
//!
//! Input: float WAV (pcm_f32le). Each channel is judged and filled on its own.
//! `scan` writes nothing and lists every interior zero run of 2+ samples with
//! its verdict; `fill` writes the filled WAV, whole-file or streamed in chunks
//! of N samples. Prints one JSON line.

mod fill;

use fill::{Rules, Run};
use std::time::Instant;

fn read_wav(path: &str) -> (u32, Vec<Vec<f32>>) {
    let mut r = hound::WavReader::open(path).expect("open wav");
    let spec = r.spec();
    assert_eq!(spec.sample_format, hound::SampleFormat::Float, "expects f32 WAV");
    let ch = spec.channels as usize;
    let mut channels = vec![Vec::new(); ch];
    for (i, s) in r.samples::<f32>().enumerate() {
        channels[i % ch].push(s.expect("sample"));
    }
    (spec.sample_rate, channels)
}

fn write_wav(path: &str, rate: u32, chans: &[Vec<f32>]) {
    let spec = hound::WavSpec {
        channels: chans.len() as u16,
        sample_rate: rate,
        bits_per_sample: 32,
        sample_format: hound::SampleFormat::Float,
    };
    let mut w = hound::WavWriter::create(path, spec).expect("create wav");
    let n = chans.iter().map(|c| c.len()).min().unwrap_or(0);
    for i in 0..n {
        for c in chans {
            w.write_sample(c[i]).expect("write");
        }
    }
    w.finalize().expect("finalize");
}

fn num(x: f64) -> String {
    if x.is_finite() {
        format!("{x:.2}")
    } else {
        "null".into()
    }
}

fn runs_json(runs: &[Run]) -> String {
    let items: Vec<String> = runs
        .iter()
        .filter(|r| r.len >= 2)
        .map(|r| format!("[{},{},{},{},\"{}\"]", r.start, r.len, num(r.before_db), num(r.after_db), r.verdict.name()))
        .collect();
    format!("[{}]", items.join(","))
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let f = |i: usize| a[i].parse::<f64>().expect("number");
    let op = a[1].as_str();
    let (rate, chans) = read_wav(&a[2]);
    let frames = chans.first().map_or(0, |c| c.len());
    match op {
        "scan" => {
            let r = Rules::for_rate(rate, f(3), f(4), f(5), f(6));
            let t0 = Instant::now();
            let per: Vec<String> = chans
                .iter()
                .map(|c| {
                    let mut x = c.clone();
                    let runs = fill::fill_whole(&mut x, &r);
                    let ones = runs.iter().filter(|r| r.len == 1).count();
                    format!("{{\"ones\":{ones},\"runs\":{}}}", runs_json(&runs))
                })
                .collect();
            println!(
                "{{\"op\":\"scan\",\"rate\":{rate},\"frames\":{frames},\"rules\":[{},{},{},{}],\"secs\":{:.4},\"channels\":[{}]}}",
                r.min, r.max, r.border, r.border_db, t0.elapsed().as_secs_f64(), per.join(",")
            );
        }
        "fill" => {
            let r = Rules::for_rate(rate, f(4), f(5), f(6), f(7));
            let chunk = a.iter().position(|s| s == "--chunk").map(|i| a[i + 1].parse::<usize>().unwrap());
            let t0 = Instant::now();
            let mut out = Vec::new();
            let mut per = Vec::new();
            let mut peak = 0usize;
            for c in &chans {
                let (y, runs) = match chunk {
                    Some(n) => {
                        let (y, runs, p) = fill::fill_streamed(c, &r, n);
                        peak = peak.max(p);
                        (y, runs)
                    }
                    None => {
                        let mut y = c.clone();
                        let runs = fill::fill_whole(&mut y, &r);
                        (y, runs)
                    }
                };
                let filled = runs.iter().filter(|r| r.verdict == fill::Verdict::Filled).count();
                per.push(format!("{{\"filled\":{filled},\"runs\":{}}}", runs_json(&runs)));
                out.push(y);
            }
            let secs = t0.elapsed().as_secs_f64();
            write_wav(&a[3], rate, &out);
            println!(
                "{{\"op\":\"fill\",\"chunk\":{},\"frames\":{frames},\"secs\":{secs:.4},\"peak_buf\":{peak},\"channels\":[{}]}}",
                chunk.map_or("null".into(), |n| n.to_string()),
                per.join(",")
            );
        }
        "auto" => {
            let max_ms = f(4) as f32;
            let t0 = Instant::now();
            let out: Vec<Vec<f32>> = chans.iter().map(|c| fill::cathar_auto(c, rate, max_ms)).collect();
            let secs = t0.elapsed().as_secs_f64();
            write_wav(&a[3], rate, &out);
            println!("{{\"op\":\"auto\",\"frames\":{frames},\"secs\":{secs:.4}}}");
        }
        _ => panic!("unknown op {op}"),
    }
}
