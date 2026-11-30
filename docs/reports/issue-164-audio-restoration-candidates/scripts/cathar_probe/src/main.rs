//! Issue #164 probe driver: run one cathar 0.8.0 library function over a
//! float WAV and write a float WAV, the way a worker integration would call
//! it (the library, not the cathar CLI, which decodes the source itself).
//!
//!   cathar_probe <in.wav> <out.wav> [--chunk S --overlap S] <op> [args...]
//!
//! Ops (arguments in order, all required):
//!   declip <threshold> <spade|cubic>
//!   declick <threshold> <window> <ar|cubic>
//!   dehum <base_hz> <harmonics>                  fixed IIR notches
//!   dehum_adaptive <base_hz|0> <harmonics>       tracking, gated
//!   denoise <alpha> <beta> <plain|coherent|qw>   qw = vhs-chain quiet-window print
//!   decrackle <sensitivity>
//!   dewow
//!   azimuth <max_ms> <corr|gcc>
//!   inpaint <max_gap_ms>
//!   vhs                                          vhs_restore with defaults
//!
//! `--chunk` processes each channel in pieces of S seconds that overlap by
//! `--overlap` seconds, cross-faded linearly (per-channel ops only), to test
//! whether a bounded-memory integration would give the same result.
//!
//! Prints one JSON line: {"op":..,"secs":..,"frames":..}. Peak memory is read
//! by the caller (getrusage of the child).

use cathar::{
    AudioData, DeclickMethod, DeclipMethod, Denoiser, LagMethod, SpectralDenoiser, VhsOptions,
};
use std::time::Instant;

fn read_wav(path: &str) -> AudioData {
    let mut r = hound::WavReader::open(path).expect("open wav");
    let spec = r.spec();
    assert_eq!(spec.sample_format, hound::SampleFormat::Float, "expects f32 WAV");
    let ch = spec.channels as usize;
    let mut channels = vec![Vec::new(); ch];
    for (i, s) in r.samples::<f32>().enumerate() {
        channels[i % ch].push(s.expect("sample"));
    }
    AudioData { sample_rate: spec.sample_rate, channels }
}

fn write_wav(path: &str, a: &AudioData) {
    let spec = hound::WavSpec {
        channels: a.channels.len() as u16,
        sample_rate: a.sample_rate,
        bits_per_sample: 32,
        sample_format: hound::SampleFormat::Float,
    };
    let mut w = hound::WavWriter::create(path, spec).expect("create wav");
    let n = a.channels.iter().map(|c| c.len()).min().unwrap_or(0);
    for i in 0..n {
        for c in &a.channels {
            w.write_sample(c[i]).expect("write");
        }
    }
    w.finalize().expect("finalize");
}

/// Run `f` over overlapping chunks of `x` and cross-fade the seams.
fn chunked(x: &[f32], sr: u32, chunk_s: f64, overlap_s: f64, f: &dyn Fn(&[f32]) -> Vec<f32>) -> Vec<f32> {
    let chunk = (chunk_s * sr as f64) as usize;
    let ov = (overlap_s * sr as f64) as usize;
    assert!(chunk > 2 * ov, "chunk must exceed twice the overlap");
    let n = x.len();
    let mut out = vec![0.0f32; n];
    let mut start = 0usize;
    let mut first = true;
    while start < n {
        let end = (start + chunk).min(n);
        let y = f(&x[start..end]);
        for (k, &v) in y.iter().enumerate().take(end - start) {
            let i = start + k;
            if !first && k < ov {
                let w = (k as f32 + 0.5) / ov as f32;
                out[i] = out[i] * (1.0 - w) + v * w;
            } else {
                out[i] = v;
            }
        }
        if end == n {
            break;
        }
        start = end - ov;
        first = false;
    }
    out
}

fn main() {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let mut chunk: Option<(f64, f64)> = None;
    if let Some(p) = args.iter().position(|a| a == "--chunk") {
        let c: f64 = args[p + 1].parse().unwrap();
        let q = args.iter().position(|a| a == "--overlap").expect("--overlap");
        let o: f64 = args[q + 1].parse().unwrap();
        chunk = Some((c, o));
        // Remove the higher index first.
        let (hi, lo) = if q > p { (q, p) } else { (p, q) };
        args.drain(hi..hi + 2);
        args.drain(lo..lo + 2);
    }
    let input = &args[0];
    let output = &args[1];
    let op = args[2].as_str();
    let a = &args[3..];
    let num = |i: usize| -> f32 { a[i].parse().expect("number") };

    let audio = read_wav(input);
    let sr = audio.sample_rate;
    let frames = audio.channels[0].len();
    let t0 = Instant::now();

    let per_channel: Option<Box<dyn Fn(&[f32]) -> Vec<f32>>> = match op {
        "declip" => {
            let thr = num(0);
            let m = if a[1] == "cubic" { DeclipMethod::Cubic } else { DeclipMethod::Spade };
            Some(Box::new(move |c| cathar::declip_with_method(c, thr, m)))
        }
        "declick" => {
            let thr = num(0);
            let win = num(1) as usize;
            let m = if a[2] == "cubic" { DeclickMethod::Cubic } else { DeclickMethod::Ar };
            Some(Box::new(move |c| cathar::declick_with_method(c, thr, win, m)))
        }
        "dehum" => {
            let (f, h) = (num(0), num(1) as usize);
            Some(Box::new(move |c| cathar::dehum(c, sr, f, h)))
        }
        "dehum_adaptive" => {
            let (f, h) = (num(0), num(1) as usize);
            Some(Box::new(move |c| cathar::dehum_adaptive(c, sr, f, h)))
        }
        "decrackle" => {
            let s = num(0);
            Some(Box::new(move |c| cathar::decrackle(c, sr, s)))
        }
        "dewow" => Some(Box::new(move |c| cathar::dewow(c, sr))),
        "inpaint" => {
            let g = num(0);
            Some(Box::new(move |c| cathar::inpaint_auto(c, sr, g)))
        }
        _ => None,
    };

    let out = if let Some(f) = per_channel {
        let channels = audio
            .channels
            .iter()
            .map(|c| match chunk {
                Some((cs, os)) => chunked(c, sr, cs, os, &*f),
                None => f(c),
            })
            .collect();
        AudioData { sample_rate: sr, channels }
    } else {
        assert!(chunk.is_none(), "--chunk applies to per-channel ops only");
        match op {
            "denoise" => {
                let (alpha, beta) = (num(0), num(1));
                match a[2].as_str() {
                    "qw" => {
                        // The vhs chain's own print: 8 x 0.75 s over the quietest 20 %.
                        let np = cathar::learn_noise_print_quiet_windows(&audio, 0.75, 8, 0.20, 0.010)
                            .expect("noise print");
                        let d = SpectralDenoiser::with_noise_print(np, alpha, beta);
                        if audio.channels.len() > 1 {
                            d.denoise_coherent(&audio).unwrap()
                        } else {
                            d.denoise(&audio).unwrap()
                        }
                    }
                    mode => {
                        let d = SpectralDenoiser { alpha, beta, ..Default::default() };
                        if mode == "coherent" {
                            d.denoise_coherent(&audio).unwrap()
                        } else {
                            d.denoise(&audio).unwrap()
                        }
                    }
                }
            }
            "azimuth" => {
                let m = if a[1] == "gcc" { LagMethod::GccPhat } else { LagMethod::Correlation };
                let (l, r) = cathar::azimuth_correct_with_method(
                    &audio.channels[0],
                    &audio.channels[1],
                    sr,
                    num(0),
                    m,
                );
                AudioData { sample_rate: sr, channels: vec![l, r] }
            }
            "vhs" => cathar::vhs_restore(&audio, &VhsOptions::default()).unwrap(),
            other => panic!("unknown op {other}"),
        }
    };
    let secs = t0.elapsed().as_secs_f64();
    write_wav(output, &out);
    println!(
        "{{\"op\":\"{op}\",\"secs\":{secs:.4},\"frames\":{frames},\"out_frames\":{}}}",
        out.channels[0].len()
    );
}
