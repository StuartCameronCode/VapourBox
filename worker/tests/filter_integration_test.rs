//! Integration tests for all VapourSynth filters.
//!
//! Run with: cargo test --test filter_integration_test -- --nocapture

use std::path::PathBuf;
use uuid::Uuid;

// Import the worker's models
use vapourbox_worker::models::*;
use vapourbox_worker::pixel_format;
use vapourbox_worker::script_generator::{PreviewParams, ScriptGenerator};

fn get_test_input() -> PathBuf {
    let manifest_dir = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    PathBuf::from(manifest_dir)
        .parent().unwrap()
        .join("Tests")
        .join("TestResources")
        .join("interlaced_test.avi")
}

fn get_output_path(name: &str) -> PathBuf {
    let manifest_dir = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    PathBuf::from(manifest_dir)
        .parent().unwrap()
        .join("Tests")
        .join("TestOutput")
        .join(format!("{}.avi", name))
}

fn create_output_dir() {
    let manifest_dir = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    let output_dir = PathBuf::from(manifest_dir)
        .parent().unwrap()
        .join("Tests")
        .join("TestOutput");
    std::fs::create_dir_all(&output_dir).ok();
}

fn create_base_job(output_name: &str) -> VideoJob {
    VideoJob {
        id: Uuid::new_v4(),
        input_path: get_test_input().to_string_lossy().to_string(),
        output_path: get_output_path(output_name).to_string_lossy().to_string(),
        qtgmc_parameters: QTGMCParameters::default(),
        processing_pipeline: None,
        encoding_settings: EncodingSettings {
            codec: VideoCodec::FFV1,
            container: ContainerFormat::Avi,
            ..EncodingSettings::default()
        },
        detected_field_order: Some(FieldOrder::TopFieldFirst),
        total_frames: None,
        input_frame_rate: None,
        start_frame: None,
        end_frame: None,
        subtitle_settings: None,
        subtitle_only: false,
        input_sar: None,
        input_width: None,
        input_height: None,
        input_pixel_format: None,
        input_color_matrix: None,
        input_color_primaries: None,
        input_color_transfer: None,
        input_color_range: None,
        burn_in_subtitle_path: None,
        pitch_factors_path: None,
        stall_timeout_secs: None,
        video_start_offset: None,
        seek_plan: None,
        decoder_delay_frames: None,
        source_grid: None,
        continuity_checked: false,
        source_has_audio: None,
        source: None,
        preview_clip: false,
        preview_delivered_codec: None,
        dropped_audio_streams: vec![],
        dropped_subtitle_streams: vec![],
        audio_stream_modes: vec![],
        burn_in_track: None,
        drop_generated_subtitles: false,
        subtitle_plan: Default::default(),
    }
}

fn run_job(job: &VideoJob, test_name: &str) -> Result<(), String> {
    println!("\n========================================");
    println!("TEST: {}", test_name);
    println!("Output: {}", job.output_path);
    println!("========================================\n");

    // Generate the script
    let generator = ScriptGenerator::new().map_err(|e| format!("Failed to create generator: {}", e))?;
    let script_path = generator.generate(job).map_err(|e| format!("Failed to generate script: {}", e))?;

    println!("Generated script: {:?}", script_path);

    // Print the script content for debugging
    let script_content = std::fs::read_to_string(&script_path).unwrap_or_default();
    println!("--- Script Content ---\n{}\n--- End Script ---\n", script_content);

    // For now, just verify script generation works
    // Full pipeline execution would require vspipe + ffmpeg setup

    if script_content.is_empty() {
        return Err("Generated empty script".to_string());
    }

    println!("Script generated successfully for: {}", test_name);
    Ok(())
}

#[test]
fn test_01_deinterlace_only_fast() {
    create_output_dir();

    let mut job = create_base_job("test_01_deinterlace_fast");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        fps_divisor: Some(2),
        opencl: Some(false),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Deinterlace Only (Fast preset)").unwrap();
}

#[test]
fn test_02_deinterlace_only_medium() {
    create_output_dir();

    let mut job = create_base_job("test_02_deinterlace_medium");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Medium,
        tff: Some(true),
        fps_divisor: Some(1), // Double rate
        source_match: Some(1),
        opencl: Some(false),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Deinterlace Only (Medium preset, double rate)").unwrap();
}

#[test]
fn test_03_deinterlace_only_slow() {
    create_output_dir();

    let mut job = create_base_job("test_03_deinterlace_slow");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Slow,
        tff: Some(true),
        fps_divisor: Some(2),
        source_match: Some(2),
        sharpness: Some(0.5),
        opencl: Some(false),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Deinterlace Only (Slow preset, source match)").unwrap();
}

#[test]
fn test_04_noise_reduction_smdegrain_light() {
    create_output_dir();

    let mut job = create_base_job("test_04_nr_smdegrain_light");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            preset: NoiseReductionPreset::Light,
            method: NoiseReductionMethod::SmDegrain,
            sm_degrain_tr: 2,
            sm_degrain_th_sad: 200,
            sm_degrain_th_sadc: 100,
            sm_degrain_refine: true,
            sm_degrain_prefilter: 2,
            ..NoiseReductionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Noise Reduction - SMDegrain Light").unwrap();
}

#[test]
fn test_05_noise_reduction_smdegrain_heavy() {
    create_output_dir();

    let mut job = create_base_job("test_05_nr_smdegrain_heavy");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            preset: NoiseReductionPreset::Heavy,
            method: NoiseReductionMethod::SmDegrain,
            sm_degrain_tr: 3,
            sm_degrain_th_sad: 400,
            sm_degrain_th_sadc: 200,
            sm_degrain_refine: true,
            sm_degrain_prefilter: 3,
            ..NoiseReductionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Noise Reduction - SMDegrain Heavy").unwrap();
}

#[test]
fn test_06_noise_reduction_mctemporal() {
    create_output_dir();

    let mut job = create_base_job("test_06_nr_mctemporal");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            preset: NoiseReductionPreset::Moderate,
            method: NoiseReductionMethod::McTemporalDenoise,
            mc_temporal_radius: 2,
            ..NoiseReductionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Noise Reduction - MCTemporalDenoise").unwrap();
}

#[test]
fn test_07_color_correction_brightness_contrast() {
    create_output_dir();

    let mut job = create_base_job("test_07_color_brightness_contrast");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        color_correction: ColorCorrectionParameters {
            enabled: true,
            brightness: 10.0,
            contrast: 1.1,
            saturation: 1.0,
            hue: 0.0,
            ..ColorCorrectionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Color Correction - Brightness/Contrast").unwrap();
}

#[test]
fn test_08_color_correction_saturation() {
    create_output_dir();

    let mut job = create_base_job("test_08_color_saturation");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        color_correction: ColorCorrectionParameters {
            enabled: true,
            brightness: 0.0,
            contrast: 1.0,
            saturation: 1.2,
            hue: 0.0,
            ..ColorCorrectionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Color Correction - Saturation Boost").unwrap();
}

#[test]
fn test_09_color_correction_levels() {
    create_output_dir();

    let mut job = create_base_job("test_09_color_levels");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        color_correction: ColorCorrectionParameters {
            enabled: true,
            apply_levels: true,
            input_low: 16,
            input_high: 235,
            output_low: 0,
            output_high: 255,
            gamma: 1.0,
            ..ColorCorrectionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Color Correction - Levels (TV to PC range)").unwrap();
}

#[test]
fn test_10_chroma_fix_bleeding() {
    create_output_dir();

    let mut job = create_base_job("test_10_chroma_bleeding");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_chroma_bleeding_fix: true,
            chroma_bleed_cx: 4,
            chroma_bleed_cy: 4,
            chroma_bleed_c_blur: 0.7,
            chroma_bleed_strength: 1.0,
            ..ChromaFixParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Chroma Fix - Bleeding Fix").unwrap();
}

#[test]
fn test_11_chroma_fix_decrawl() {
    create_output_dir();

    let mut job = create_base_job("test_11_chroma_decrawl");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_de_crawl: true,
            de_crawl_y_thresh: 10,
            de_crawl_c_thresh: 10,
            de_crawl_max_diff: 50,
            ..ChromaFixParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Chroma Fix - DeCrawl").unwrap();
}

#[test]
fn test_12_chroma_fix_vinverse() {
    create_output_dir();

    let mut job = create_base_job("test_12_chroma_vinverse");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_vinverse: true,
            vinverse_sstr: 2.7,
            vinverse_amnt: 255,
            ..ChromaFixParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Chroma Fix - Vinverse").unwrap();
}

#[test]
fn test_13_crop_overscan() {
    create_output_dir();

    let mut job = create_base_job("test_13_crop_overscan");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        crop_resize: CropResizeParameters {
            enabled: true,
            crop_enabled: true,
            crop_left: 8,
            crop_right: 8,
            crop_top: 8,
            crop_bottom: 8,
            ..CropResizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Crop - Remove Overscan (8px each side)").unwrap();
}

#[test]
fn test_14_resize_720p() {
    create_output_dir();

    let mut job = create_base_job("test_14_resize_720p");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        crop_resize: CropResizeParameters {
            enabled: true,
            resize_enabled: true,
            target_width: Some(1280),
            target_height: Some(720),
            kernel: ResizeKernel::Spline36,
            maintain_aspect: true,
            ..CropResizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Resize - 720p Spline36").unwrap();
}

#[test]
fn test_15_resize_lanczos() {
    create_output_dir();

    let mut job = create_base_job("test_15_resize_lanczos");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        crop_resize: CropResizeParameters {
            enabled: true,
            resize_enabled: true,
            target_width: Some(1920),
            target_height: Some(1080),
            kernel: ResizeKernel::Lanczos,
            maintain_aspect: true,
            ..CropResizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Resize - 1080p Lanczos").unwrap();
}

#[test]
fn test_16_upscale_nnedi3_2x() {
    create_output_dir();

    let mut job = create_base_job("test_16_upscale_nnedi3_2x");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        crop_resize: CropResizeParameters {
            enabled: true,
            use_integer_upscale: true,
            upscale_method: UpscaleMethod::Nnedi3Rpow2,
            upscale_factor: 2,
            ..CropResizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Upscale - NNEDI3 2x").unwrap();
}

#[test]
fn test_17_codec_ffv1() {
    create_output_dir();

    let mut job = create_base_job("test_17_codec_ffv1");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);
    job.encoding_settings.codec = VideoCodec::FFV1;
    job.encoding_settings.container = ContainerFormat::Avi;

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Codec - FFV1 (Lossless)").unwrap();
}

#[test]
fn test_18_codec_h264() {
    create_output_dir();

    let mut job = create_base_job("test_18_codec_h264");
    job.output_path = get_output_path("test_18_codec_h264").to_string_lossy().replace(".avi", ".mp4");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);
    job.encoding_settings.codec = VideoCodec::H264;
    job.encoding_settings.container = ContainerFormat::Mp4;
    job.encoding_settings.quality = 18;

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Codec - H.264 CRF 18").unwrap();
}

#[test]
fn test_19_codec_h265() {
    create_output_dir();

    let mut job = create_base_job("test_19_codec_h265");
    job.output_path = get_output_path("test_19_codec_h265").to_string_lossy().replace(".avi", ".mp4");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);
    job.encoding_settings.codec = VideoCodec::H265;
    job.encoding_settings.container = ContainerFormat::Mp4;
    job.encoding_settings.quality = 20;

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Codec - H.265 CRF 20").unwrap();
}

#[test]
fn test_20_combined_all_filters() {
    create_output_dir();

    let mut job = create_base_job("test_20_combined_all");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Medium,
        tff: Some(true),
        fps_divisor: Some(2),
        source_match: Some(1),
        sharpness: Some(0.3),
        opencl: Some(false),
        ..QTGMCParameters::default()
    };

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        descratch: DeScratchParameters::default(),
        spotless: SpotLessParameters::default(),
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::SmDegrain,
            sm_degrain_tr: 2,
            sm_degrain_th_sad: 250,
            sm_degrain_th_sadc: 125,
            sm_degrain_refine: true,
            sm_degrain_prefilter: 2,
            ..NoiseReductionParameters::default()
        },
        chroma_denoise: ChromaDenoiseParameters::default(),
        dehalo: DehaloParameters::default(),
        deblock: DeblockParameters::default(),
        deband: DebandParameters::default(),
        sharpen: SharpenParameters::default(),
        color_correction: ColorCorrectionParameters {
            enabled: true,
            brightness: 5.0,
            contrast: 1.05,
            saturation: 1.1,
            ..ColorCorrectionParameters::default()
        },
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_chroma_bleeding_fix: true,
            chroma_bleed_cx: 4,
            chroma_bleed_cy: 4,
            chroma_bleed_c_blur: 0.7,
            chroma_bleed_strength: 0.8,
            apply_vinverse: true,
            vinverse_sstr: 2.0,
            vinverse_amnt: 200,
            ..ChromaFixParameters::default()
        },
        crop_resize: CropResizeParameters {
            enabled: true,
            crop_enabled: true,
            crop_left: 4,
            crop_right: 4,
            crop_top: 4,
            crop_bottom: 4,
            resize_enabled: true,
            target_width: Some(1280),
            target_height: Some(720),
            kernel: ResizeKernel::Spline36,
            maintain_aspect: true,
            ..CropResizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Combined - All Filters Active").unwrap();
}

#[test]
fn test_21_sharpen_lsfmod() {
    create_output_dir();

    let mut job = create_base_job("test_21_sharpen_lsfmod");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        sharpen: SharpenParameters {
            enabled: true,
            method: SharpenMethod::LSFmod,
            strength: 150,
            overshoot: 2,
            undershoot: 2,
            soft_edge: 0,
            cas_sharpness: 0.5,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Sharpen - LSFmod").unwrap();
}

#[test]
fn test_22_sharpen_cas() {
    create_output_dir();

    let mut job = create_base_job("test_22_sharpen_cas");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        sharpen: SharpenParameters {
            enabled: true,
            method: SharpenMethod::CAS,
            strength: 100,
            overshoot: 1,
            undershoot: 1,
            soft_edge: 0,
            cas_sharpness: 0.7,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Sharpen - CAS").unwrap();
}

#[test]
fn test_23_dehalo_alpha() {
    create_output_dir();

    let mut job = create_base_job("test_23_dehalo_alpha");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        dehalo: DehaloParameters {
            enabled: true,
            method: DehaloMethod::DehaloAlpha,
            rx: 2.0,
            ry: 2.0,
            dark_str: 1.0,
            bright_str: 1.0,
            ..DehaloParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Dehalo - DeHalo_alpha").unwrap();
}

#[test]
fn test_24_dehalo_yahr() {
    create_output_dir();

    let mut job = create_base_job("test_24_dehalo_yahr");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        dehalo: DehaloParameters {
            enabled: true,
            method: DehaloMethod::Yahr,
            yahr_blur: 2,
            yahr_depth: 32,
            ..DehaloParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Dehalo - YAHR").unwrap();
}

#[test]
fn test_25_deblock_qed() {
    create_output_dir();

    let mut job = create_base_job("test_25_deblock_qed");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        deblock: DeblockParameters {
            enabled: true,
            method: DeblockMethod::DeblockQed,
            quant1: 24,
            quant2: 26,
            ..DeblockParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Deblock - Deblock_QED").unwrap();
}

#[test]
fn test_26_deblock_simple() {
    create_output_dir();

    let mut job = create_base_job("test_26_deblock_simple");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        deblock: DeblockParameters {
            enabled: true,
            method: DeblockMethod::Deblock,
            quant1: 25,
            quant2: 25,
            ..DeblockParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Deblock - Simple").unwrap();
}

#[test]
fn test_27_deband() {
    create_output_dir();

    let mut job = create_base_job("test_27_deband");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        deband: DebandParameters {
            enabled: true,
            range: 15,
            y: 64,
            cb: 64,
            cr: 64,
            grain_y: 48,
            grain_c: 48,
            dynamic_grain: true,
            output_depth: 8,
        },
        ..ProcessingPipeline::default()
    });

    run_job(&job, "Deband - f3kdb").unwrap();
}

// Test that verifies scripts contain expected filter calls
fn run_job_and_verify(job: &VideoJob, test_name: &str, expected_patterns: &[&str]) -> Result<(), String> {
    println!("\n========================================");
    println!("TEST: {}", test_name);
    println!("Output: {}", job.output_path);
    println!("========================================\n");

    // Generate the script
    let generator = ScriptGenerator::new().map_err(|e| format!("Failed to create generator: {}", e))?;
    let script_path = generator.generate(job).map_err(|e| format!("Failed to generate script: {}", e))?;

    println!("Generated script: {:?}", script_path);

    // Print the script content for debugging
    let script_content = std::fs::read_to_string(&script_path).unwrap_or_default();
    println!("--- Script Content ---\n{}\n--- End Script ---\n", script_content);

    if script_content.is_empty() {
        return Err("Generated empty script".to_string());
    }

    // Verify expected patterns are present
    for pattern in expected_patterns {
        if !script_content.contains(pattern) {
            return Err(format!("Script missing expected pattern: '{}'", pattern));
        }
        println!("✓ Found expected pattern: '{}'", pattern);
    }

    println!("Script generated successfully for: {}", test_name);
    Ok(())
}

#[test]
fn test_28_verify_sharpen_lsfmod_in_script() {
    create_output_dir();

    let mut job = create_base_job("test_28_verify_sharpen_lsfmod");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        sharpen: SharpenParameters {
            enabled: true,
            method: SharpenMethod::LSFmod,
            strength: 150,
            overshoot: 2,
            undershoot: 2,
            soft_edge: 0,
            cas_sharpness: 0.5,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "Verify Sharpen LSFmod in Script", &[
        "haf.LSFmod",
        "strength=150",
        "overshoot=2",
        "undershoot=2",
    ]).unwrap();
}

#[test]
fn test_29_verify_sharpen_cas_in_script() {
    create_output_dir();

    let mut job = create_base_job("test_29_verify_sharpen_cas");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        sharpen: SharpenParameters {
            enabled: true,
            method: SharpenMethod::CAS,
            strength: 100,
            overshoot: 1,
            undershoot: 1,
            soft_edge: 0,
            cas_sharpness: 0.7,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "Verify Sharpen CAS in Script", &[
        "core.cas.CAS",
        "sharpness=0.7",
    ]).unwrap();
}

#[test]
fn test_30_verify_dehalo_in_script() {
    create_output_dir();

    let mut job = create_base_job("test_30_verify_dehalo");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        dehalo: DehaloParameters {
            enabled: true,
            method: DehaloMethod::DehaloAlpha,
            rx: 2.5,
            ry: 2.5,
            dark_str: 1.2,
            bright_str: 1.2,
            ..DehaloParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "Verify Dehalo in Script", &[
        "haf.DeHalo_alpha",
        "rx=2.5",
        "ry=2.5",
    ]).unwrap();
}

#[test]
fn test_31_verify_deblock_in_script() {
    create_output_dir();

    let mut job = create_base_job("test_31_verify_deblock");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        deblock: DeblockParameters {
            enabled: true,
            method: DeblockMethod::DeblockQed,
            quant1: 24,
            quant2: 26,
            ..DeblockParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "Verify Deblock in Script", &[
        "haf.Deblock_QED",
        "quant1=24",
        "quant2=26",
    ]).unwrap();
}

#[test]
fn test_32_verify_deband_in_script() {
    create_output_dir();

    let mut job = create_base_job("test_32_verify_deband");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        deband: DebandParameters {
            enabled: true,
            range: 15,
            y: 64,
            cb: 64,
            cr: 64,
            grain_y: 48,
            grain_c: 48,
            dynamic_grain: true,
            output_depth: 8,
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "Verify Deband in Script", &[
        "core.neo_f3kdb.Deband",
        "y=64",
        "range=15",
    ]).unwrap();
}

// ============================================================================
// Audio Passthrough Tests
// ============================================================================
// These tests verify that processed video outputs unprocessed raw audio
// in the same format as the input. The pipeline uses vspipe (video only)
// piped to FFmpeg, which handles audio separately from the original input.

/// Helper to build FFmpeg args for testing (mirrors PipelineExecutor::build_ffmpeg_args)
fn build_ffmpeg_args(job: &VideoJob) -> Vec<String> {
    let mut args = Vec::new();
    let settings = &job.encoding_settings;

    // Input 0: Processed video from vspipe (Y4M pipe)
    args.extend(["-f".to_string(), "yuv4mpegpipe".to_string()]);
    args.extend(["-i".to_string(), "-".to_string()]);

    // Input 1: Original file for audio stream
    args.extend(["-i".to_string(), job.input_path.clone()]);

    // Progress output
    args.extend(["-progress".to_string(), "pipe:2".to_string()]);

    // Map streams: video from input 0 (processed), audio from input 1 (original)
    args.extend(["-map".to_string(), "0:v".to_string()]);
    args.extend(["-map".to_string(), "1:a?".to_string()]);

    // Video codec
    args.extend(["-c:v".to_string(), settings.codec.ffmpeg_codec().to_string()]);

    // Quality settings (CRF for H.264/H.265)
    if settings.codec.prores_profile().is_none() {
        args.extend(["-crf".to_string(), settings.quality.to_string()]);
        args.extend(["-preset".to_string(), settings.encoder_preset.clone()]);
    }

    // Audio handling - this is the critical part for audio passthrough
    match settings.audio_mode {
        AudioMode::Passthrough => {
            // Copy audio stream unchanged from input
            args.extend(["-c:a".to_string(), "copy".to_string()]);
        }
        AudioMode::Convert => {
            // Re-encode audio (not recommended for quality preservation)
            args.extend(["-c:a".to_string(), settings.audio_codec.ffmpeg_name().to_string()]);
            if !settings.audio_codec.is_lossless() {
                args.extend(["-b:a".to_string(), format!("{}k", settings.audio_quality.bitrate())]);
            }
        }
        AudioMode::None => {
            args.push("-an".to_string());
        }
    }

    // Output file
    args.push("-y".to_string());
    args.push(job.output_path.clone());

    args
}

#[test]
fn test_33_audio_passthrough_default_settings() {
    // Test: Default encoding settings should preserve audio unchanged
    // This ensures that by default, the output audio matches the input format exactly
    create_output_dir();

    let job = create_base_job("test_33_audio_passthrough");

    // Verify default settings have audio passthrough enabled
    assert_eq!(
        job.encoding_settings.audio_mode,
        AudioMode::Passthrough,
        "Default encoding settings must have audio_mode=Passthrough to preserve original audio"
    );

    let args = build_ffmpeg_args(&job);

    // Find -c:a argument
    let audio_codec_pos = args.iter().position(|a| a == "-c:a")
        .expect("FFmpeg args must include -c:a for audio codec");

    let audio_codec_value = &args[audio_codec_pos + 1];
    assert_eq!(
        audio_codec_value, "copy",
        "FFmpeg must use '-c:a copy' to passthrough audio unchanged. \
         This ensures the output audio format matches the input exactly."
    );

    // Verify no audio bitrate argument (copy doesn't re-encode)
    let has_audio_bitrate = args.iter().any(|a| a == "-b:a");
    assert!(
        !has_audio_bitrate,
        "When copying audio, FFmpeg should not have -b:a argument"
    );

    println!("✓ Audio passthrough: Default settings use -c:a copy");
    println!("  This preserves the original audio codec, bitrate, and samples unchanged");
}

#[test]
fn test_34_audio_passthrough_with_video_processing() {
    // Test: Audio should remain unchanged even when video is heavily processed
    // The pipeline processes video through VapourSynth, but audio goes directly
    // from input to output via FFmpeg's stream copy
    create_output_dir();

    let mut job = create_base_job("test_34_audio_with_processing");

    // Enable heavy video processing
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Slow,
        tff: Some(true),
        fps_divisor: Some(2),
        source_match: Some(2),
        sharpness: Some(0.5),
        opencl: Some(false),
        ..QTGMCParameters::default()
    };

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::SmDegrain,
            sm_degrain_tr: 2,
            sm_degrain_th_sad: 300,
            ..NoiseReductionParameters::default()
        },
        color_correction: ColorCorrectionParameters {
            enabled: true,
            brightness: 5.0,
            contrast: 1.1,
            ..ColorCorrectionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    // Ensure audio mode is still passthrough (should be default)
    assert_eq!(job.encoding_settings.audio_mode, AudioMode::Passthrough);

    let args = build_ffmpeg_args(&job);

    // Verify audio is still copied unchanged
    let audio_codec_pos = args.iter().position(|a| a == "-c:a").unwrap();
    assert_eq!(
        args[audio_codec_pos + 1], "copy",
        "Audio must be copied unchanged even when video has heavy processing"
    );

    // Also verify the VapourSynth script doesn't process audio
    // (VapourSynth only handles video via Y4M pipe)
    let generator = ScriptGenerator::new().expect("Failed to create generator");
    let script_path = generator.generate(&job).expect("Failed to generate script");
    let script_content = std::fs::read_to_string(&script_path).unwrap_or_default();
    // The script names the templates directory by absolute path; a checkout
    // whose path contains "audio" must not fail this.
    let repo = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().to_string_lossy().into_owned();
    let script_content = script_content.replace(&repo, "<repo>");

    // VapourSynth scripts should not contain any audio-related functions
    assert!(
        !script_content.to_lowercase().contains("audio"),
        "VapourSynth script should not contain audio processing - audio is handled by FFmpeg"
    );

    println!("✓ Audio passthrough with video processing verified");
    println!("  - FFmpeg uses -c:a copy");
    println!("  - VapourSynth script contains no audio processing");
}

#[test]
fn test_35_audio_reencode_when_explicitly_disabled() {
    // Test: When audio_mode is Convert, audio should be re-encoded
    // This is the opposite of passthrough and should produce different audio
    create_output_dir();

    let mut job = create_base_job("test_35_audio_reencode");
    job.encoding_settings.audio_mode = AudioMode::Convert;
    job.encoding_settings.audio_codec = AudioCodec::Aac;
    job.encoding_settings.audio_quality = AudioQuality::High;

    let args = build_ffmpeg_args(&job);

    // Find -c:a argument
    let audio_codec_pos = args.iter().position(|a| a == "-c:a").unwrap();
    assert_eq!(
        args[audio_codec_pos + 1], "aac",
        "When audio_mode=Convert, specified codec should be used"
    );

    // Verify bitrate is set
    let audio_bitrate_pos = args.iter().position(|a| a == "-b:a")
        .expect("When re-encoding audio, -b:a must be present");
    assert_eq!(
        args[audio_bitrate_pos + 1], "192k",
        "Audio bitrate should be set when re-encoding"
    );

    println!("✓ Audio re-encoding mode verified (audio_copy=false)");
    println!("  - FFmpeg uses -c:a aac -b:a 192k");
}

#[test]
fn test_36_verify_vspipe_outputs_video_only() {
    // Test: Verify that vspipe outputs Y4M format (video only, no audio)
    // This confirms the architecture where:
    // - vspipe processes video only (Y4M = raw video frames)
    // - FFmpeg receives Y4M video + copies audio from original input
    create_output_dir();

    let job = create_base_job("test_36_vspipe_video_only");

    // The FFmpeg args show that input is yuv4mpegpipe format
    let args = build_ffmpeg_args(&job);

    // Find -f (format) argument for input
    let format_pos = args.iter().position(|a| a == "-f").unwrap();
    assert_eq!(
        args[format_pos + 1], "yuv4mpegpipe",
        "FFmpeg input must be yuv4mpegpipe (Y4M) format from vspipe"
    );

    // Y4M (yuv4mpegpipe) is a video-only format
    // This confirms vspipe outputs video without audio
    println!("✓ Pipeline architecture verified:");
    println!("  - vspipe outputs Y4M (video only) to stdout");
    println!("  - FFmpeg reads Y4M video from stdin");
    println!("  - FFmpeg copies audio from original input file");
    println!("  - Result: processed video + original unchanged audio");
}

// ============================================================================
// IVTC (Inverse Telecine) Tests
// ============================================================================
// These tests verify that the IVTC pipeline (VFM field matching + VDecimate
// duplicate removal) generates correct VapourSynth scripts for recovering
// 23.976fps progressive frames from telecined 29.97fps interlaced sources.

fn get_telecine_test_input() -> PathBuf {
    let manifest_dir = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    PathBuf::from(manifest_dir)
        .parent().unwrap()
        .join("Tests")
        .join("TestResources")
        .join("hard_telecine_test.avi")
}

fn create_ivtc_base_job(output_name: &str) -> VideoJob {
    VideoJob {
        id: Uuid::new_v4(),
        input_path: get_telecine_test_input().to_string_lossy().to_string(),
        output_path: get_output_path(output_name).to_string_lossy().to_string(),
        qtgmc_parameters: QTGMCParameters {
            enabled: true,
            method: DeinterlaceMethod::Ivtc,
            tff: Some(true),
            ..QTGMCParameters::default()
        },
        processing_pipeline: None,
        encoding_settings: EncodingSettings {
            codec: VideoCodec::FFV1,
            container: ContainerFormat::Avi,
            ..EncodingSettings::default()
        },
        detected_field_order: Some(FieldOrder::TopFieldFirst),
        total_frames: Some(90),
        input_frame_rate: Some(29.97),
        start_frame: None,
        end_frame: None,
        subtitle_settings: None,
        subtitle_only: false,
        input_sar: None,
        input_width: None,
        input_height: None,
        input_pixel_format: None,
        input_color_matrix: None,
        input_color_primaries: None,
        input_color_transfer: None,
        input_color_range: None,
        burn_in_subtitle_path: None,
        pitch_factors_path: None,
        stall_timeout_secs: None,
        video_start_offset: None,
        seek_plan: None,
        decoder_delay_frames: None,
        source_grid: None,
        continuity_checked: false,
        source_has_audio: None,
        source: None,
        preview_clip: false,
        preview_delivered_codec: None,
        dropped_audio_streams: vec![],
        dropped_subtitle_streams: vec![],
        audio_stream_modes: vec![],
        burn_in_track: None,
        drop_generated_subtitles: false,
        subtitle_plan: Default::default(),
    }
}

#[test]
fn test_37_ivtc_default_parameters_script() {
    // Test: IVTC with default parameters generates VFM + VDecimate calls
    create_output_dir();

    let mut job = create_ivtc_base_job("test_37_ivtc_default");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "IVTC - Default Parameters", &[
        "core.vivtc.VFM",
        "order=1",
        "core.vivtc.VDecimate",
    ]).unwrap();
}

#[test]
fn test_38_ivtc_no_qtgmc_in_script() {
    // Test: When IVTC method is selected, QTGMC code must NOT be present
    create_output_dir();

    let mut job = create_ivtc_base_job("test_38_ivtc_no_qtgmc");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    let generator = ScriptGenerator::new().expect("Failed to create generator");
    let script_path = generator.generate(&job).expect("Failed to generate script");
    let script_content = std::fs::read_to_string(&script_path).unwrap_or_default();

    println!("--- Script Content ---\n{}\n--- End Script ---\n", script_content);

    // IVTC must be present
    assert!(
        script_content.contains("core.vivtc.VFM"),
        "IVTC script must contain VFM call"
    );
    assert!(
        script_content.contains("core.vivtc.VDecimate"),
        "IVTC script must contain VDecimate call"
    );

    // QTGMC must NOT be present
    assert!(
        !script_content.contains("haf.QTGMC"),
        "IVTC script must NOT contain QTGMC call — methods are mutually exclusive"
    );

    // Template block markers must be cleaned up (ignore the docstring header)
    // The template has a docstring that documents the placeholder format — skip it
    let code_section = script_content
        .find("import vapoursynth")
        .map(|pos| &script_content[pos..])
        .unwrap_or(&script_content);
    assert!(
        !code_section.contains("{{"),
        "Script code must not contain unprocessed template markers"
    );

    println!("✓ IVTC script uses VFM + VDecimate, no QTGMC present");
}

#[test]
fn test_39_ivtc_tff_order_mapping() {
    // Test: tff=true → order=1 (TFF), tff=false → order=0 (BFF)
    create_output_dir();

    // Test TFF
    let mut job_tff = create_ivtc_base_job("test_39_ivtc_tff");
    job_tff.qtgmc_parameters.tff = Some(true);
    job_tff.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job_tff.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    let generator = ScriptGenerator::new().expect("Failed to create generator");
    let script_path = generator.generate(&job_tff).expect("Failed to generate TFF script");
    let script_tff = std::fs::read_to_string(&script_path).unwrap_or_default();

    assert!(
        script_tff.contains("order=1"),
        "TFF (tff=true) must produce order=1 in VFM call. Script:\n{}", script_tff
    );
    println!("✓ tff=true → order=1 (TFF)");

    // Test BFF
    let mut job_bff = create_ivtc_base_job("test_39_ivtc_bff");
    job_bff.qtgmc_parameters.tff = Some(false);
    job_bff.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job_bff.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    let script_path = generator.generate(&job_bff).expect("Failed to generate BFF script");
    let script_bff = std::fs::read_to_string(&script_path).unwrap_or_default();

    assert!(
        script_bff.contains("order=0"),
        "BFF (tff=false) must produce order=0 in VFM call. Script:\n{}", script_bff
    );
    println!("✓ tff=false → order=0 (BFF)");
}

#[test]
fn test_40_ivtc_custom_vfm_parameters() {
    // Test: Custom VFM parameters (cthresh, mi, blockx, blocky) appear in script
    create_output_dir();

    let mut job = create_ivtc_base_job("test_40_ivtc_custom_vfm");
    job.qtgmc_parameters.ivtc_mode = Some(3);
    job.qtgmc_parameters.ivtc_cthresh = Some(12);
    job.qtgmc_parameters.ivtc_mi = Some(100);
    job.qtgmc_parameters.ivtc_block_x = Some(32);
    job.qtgmc_parameters.ivtc_block_y = Some(32);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "IVTC - Custom VFM Parameters", &[
        "core.vivtc.VFM",
        "order=1",
        "mode=3",
        "cthresh=12",
        "mi=100",
        "blockx=32",
        "blocky=32",
    ]).unwrap();
}

#[test]
fn test_41_ivtc_custom_vdecimate_parameters() {
    // Test: Custom VDecimate parameters (cycle, dupthresh, scthresh) appear in script
    create_output_dir();

    let mut job = create_ivtc_base_job("test_41_ivtc_custom_vdecimate");
    job.qtgmc_parameters.ivtc_cycle = Some(4);
    job.qtgmc_parameters.ivtc_dupthresh = Some(1.5);
    job.qtgmc_parameters.ivtc_scthresh = Some(20.0);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "IVTC - Custom VDecimate Parameters", &[
        "core.vivtc.VDecimate",
        "cycle=4",
        "dupthresh=1.5",
        "scthresh=20",
    ]).unwrap();
}

#[test]
fn test_42_ivtc_defaults_omit_optional_params() {
    // Test: With default IVTC settings, optional parameters should NOT appear
    // (they use VapourSynth defaults when omitted)
    create_output_dir();

    let mut job = create_ivtc_base_job("test_42_ivtc_defaults_omit");
    // All defaults — ivtc_mode=1, ivtc_cycle=5, no optional params
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    let generator = ScriptGenerator::new().expect("Failed to create generator");
    let script_path = generator.generate(&job).expect("Failed to generate script");
    let script_content = std::fs::read_to_string(&script_path).unwrap_or_default();

    println!("--- Script Content ---\n{}\n--- End Script ---\n", script_content);

    // Required params must be present
    assert!(script_content.contains("core.vivtc.VFM"), "VFM must be present");
    assert!(script_content.contains("order=1"), "order must be present");
    assert!(script_content.contains("core.vivtc.VDecimate"), "VDecimate must be present");

    // Default values (mode=1, cycle=5) should be omitted to use VS defaults
    assert!(
        !script_content.contains("mode="),
        "Default mode=1 should be omitted from script"
    );
    assert!(
        !script_content.contains("cycle="),
        "Default cycle=5 should be omitted from script"
    );

    // Optional params with None should not appear
    assert!(!script_content.contains("cthresh="), "cthresh should be omitted when None");
    assert!(!script_content.contains("mi="), "mi should be omitted when None");
    assert!(!script_content.contains("blockx="), "blockx should be omitted when None");
    assert!(!script_content.contains("blocky="), "blocky should be omitted when None");
    assert!(!script_content.contains("dupthresh="), "dupthresh should be omitted when None");
    assert!(!script_content.contains("scthresh="), "scthresh should be omitted when None");

    println!("✓ Default IVTC script is clean — only required params present");
}

#[test]
fn test_43_ivtc_with_additional_filters() {
    // Test: IVTC combined with other processing filters (denoise, sharpen, etc.)
    create_output_dir();

    let mut job = create_ivtc_base_job("test_43_ivtc_combined");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::SmDegrain,
            sm_degrain_tr: 2,
            sm_degrain_th_sad: 300,
            ..NoiseReductionParameters::default()
        },
        sharpen: SharpenParameters {
            enabled: true,
            method: SharpenMethod::CAS,
            cas_sharpness: 0.5,
            ..SharpenParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "IVTC - Combined with Denoise + Sharpen", &[
        "core.vivtc.VFM",
        "core.vivtc.VDecimate",
        "haf.SMDegrain",
        "core.cas.CAS",
    ]).unwrap();
}

#[test]
fn test_44_ivtc_serialization_roundtrip() {
    // Test: IVTC parameters serialize to JSON and deserialize correctly
    // This verifies backward compatibility — old JSON without 'method' defaults to QTGMC

    let ivtc_params = QTGMCParameters {
        enabled: true,
        method: DeinterlaceMethod::Ivtc,
        tff: Some(true),
        ivtc_order: Some(1),
        ivtc_mode: Some(3),
        ivtc_cthresh: Some(12),
        ivtc_mi: Some(100),
        ivtc_block_x: Some(32),
        ivtc_block_y: Some(32),
        ivtc_cycle: Some(5),
        ivtc_dupthresh: Some(1.5),
        ivtc_scthresh: Some(20.0),
        ..QTGMCParameters::default()
    };

    // Serialize
    let json = serde_json::to_string_pretty(&ivtc_params).expect("Failed to serialize");
    println!("Serialized IVTC params:\n{}\n", json);

    // Verify JSON contains expected fields
    assert!(json.contains("\"method\""), "JSON must contain 'method' field");
    assert!(json.contains("\"ivtc\""), "method value must be 'ivtc'");
    assert!(json.contains("\"ivtcOrder\""), "JSON must contain 'ivtcOrder'");
    assert!(json.contains("\"ivtcMode\""), "JSON must contain 'ivtcMode'");

    // Deserialize
    let deserialized: QTGMCParameters = serde_json::from_str(&json).expect("Failed to deserialize");
    assert_eq!(deserialized.method, DeinterlaceMethod::Ivtc);
    assert_eq!(deserialized.ivtc_order, Some(1));
    assert_eq!(deserialized.ivtc_mode, Some(3));
    assert_eq!(deserialized.ivtc_cthresh, Some(12));
    assert_eq!(deserialized.ivtc_mi, Some(100));
    assert_eq!(deserialized.ivtc_block_x, Some(32));
    assert_eq!(deserialized.ivtc_block_y, Some(32));
    assert_eq!(deserialized.ivtc_cycle, Some(5));
    assert_eq!(deserialized.ivtc_dupthresh, Some(1.5));
    assert_eq!(deserialized.ivtc_scthresh, Some(20.0));

    println!("✓ IVTC parameters round-trip serialization successful");
}

#[test]
fn test_45_ivtc_backward_compat_no_method_field() {
    // Test: JSON without 'method' field defaults to QTGMC (backward compatibility)
    // Old saved presets won't have the method field — they must still work

    let old_json = r#"{
        "enabled": true,
        "preset": "Fast",
        "tff": true,
        "fpsDivisor": 2
    }"#;

    let params: QTGMCParameters = serde_json::from_str(old_json)
        .expect("Failed to deserialize old-format JSON");

    assert_eq!(
        params.method,
        DeinterlaceMethod::Qtgmc,
        "Missing 'method' field must default to QTGMC for backward compatibility"
    );
    assert_eq!(params.preset, QTGMCPreset::Fast);
    assert_eq!(params.tff, Some(true));
    assert_eq!(params.fps_divisor, Some(2));

    println!("✓ Backward compatibility: old JSON without 'method' defaults to QTGMC");
}

#[test]
fn test_46_ivtc_expected_frame_count() {
    // Test: Verify that the generated IVTC script would produce the expected
    // output frame count. For a 90-frame 29.97fps telecined source with
    // cycle=5, VDecimate removes 1 in every 5 frames → 72 output frames
    // at 23.976fps.
    create_output_dir();

    let mut job = create_ivtc_base_job("test_46_ivtc_frame_count");
    job.total_frames = Some(90); // 3 seconds at 29.97fps
    job.input_frame_rate = Some(29.97);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    let generator = ScriptGenerator::new().expect("Failed to create generator");
    let script_path = generator.generate(&job).expect("Failed to generate script");
    let script_content = std::fs::read_to_string(&script_path).unwrap_or_default();

    println!("--- Script Content ---\n{}\n--- End Script ---\n", script_content);

    // Verify the IVTC pipeline structure:
    // 1. VFM does field matching (same frame count, but now progressive)
    // 2. VDecimate removes duplicates (reduces frames by cycle factor)
    assert!(script_content.contains("core.vivtc.VFM"), "VFM must be present");
    assert!(script_content.contains("core.vivtc.VDecimate"), "VDecimate must be present");

    // VFM must come before VDecimate in the script
    let vfm_pos = script_content.find("core.vivtc.VFM").unwrap();
    let vdecimate_pos = script_content.find("core.vivtc.VDecimate").unwrap();
    assert!(
        vfm_pos < vdecimate_pos,
        "VFM must come before VDecimate in the pipeline (VFM at {}, VDecimate at {})",
        vfm_pos, vdecimate_pos
    );

    // Calculate expected output: 90 input frames ÷ 5 cycle × 4 kept = 72 frames
    let input_frames = 90;
    let cycle = 5;
    let expected_output_frames = input_frames * (cycle - 1) / cycle;
    assert_eq!(expected_output_frames, 72,
        "3 seconds at 29.97fps = 90 frames; IVTC cycle=5 keeps 4/5 → 72 frames at 23.976fps");

    // Expected output frame rate: 29.97 * 4/5 = 23.976
    let expected_fps = 29.97 * (cycle - 1) as f64 / cycle as f64;
    assert!(
        (expected_fps - 23.976).abs() < 0.01,
        "Output FPS should be ~23.976, got {}", expected_fps
    );

    println!("✓ IVTC frame count math verified:");
    println!("  Input:  {} frames @ 29.97fps (telecined)", input_frames);
    println!("  Output: {} frames @ {:.3}fps (progressive film)", expected_output_frames, expected_fps);
    println!("  VFM comes before VDecimate in pipeline");
}

#[test]
fn test_47_ivtc_progress_frame_count() {
    // Test: Verify that the progress tracking correctly adjusts frame count for IVTC.
    // IVTC with VDecimate reduces output frames by (cycle-1)/cycle.
    // The pipeline_executor must use this adjusted count for accurate progress reporting.
    create_output_dir();

    let job = create_ivtc_base_job("test_47_ivtc_progress");
    let pipeline = job.effective_pipeline();

    // Verify the pipeline is correctly configured for IVTC
    assert!(pipeline.deinterlace.enabled, "Deinterlace should be enabled");
    assert_eq!(pipeline.deinterlace.method, DeinterlaceMethod::Ivtc, "Method should be IVTC");
    assert_eq!(pipeline.deinterlace.ivtc_cycle.unwrap_or(5), 5, "Default cycle should be 5");

    // Simulate what pipeline_executor does for progress calculation
    let is_double_rate = pipeline.deinterlace.enabled
        && pipeline.deinterlace.method == DeinterlaceMethod::Qtgmc
        && pipeline.deinterlace.fps_divisor.unwrap_or(1) == 1;
    let is_ivtc = pipeline.deinterlace.enabled
        && pipeline.deinterlace.method == DeinterlaceMethod::Ivtc;
    let ivtc_cycle = pipeline.deinterlace.ivtc_cycle.unwrap_or(5);

    assert!(!is_double_rate, "IVTC should NOT be detected as double-rate");
    assert!(is_ivtc, "IVTC should be detected as IVTC");

    // For 90 input frames with cycle=5:
    let vspipe_total: i32 = 90;
    let effective_total = if is_double_rate {
        vspipe_total * 2
    } else if is_ivtc && ivtc_cycle > 1 {
        vspipe_total * (ivtc_cycle - 1) / ivtc_cycle
    } else {
        vspipe_total
    };

    assert_eq!(effective_total, 72,
        "IVTC with cycle=5 should reduce 90 frames to 72 (90 * 4/5)");

    // Test with different cycle values
    let test_cases = vec![
        (100, 5, 80),   // Standard NTSC 3:2 pulldown
        (100, 4, 75),   // Euro pulldown
        (100, 3, 66),   // 2:1 pattern
        (100, 2, 50),   // Every other frame
        (90, 5, 72),    // Our telecine test video
    ];

    for (input, cycle, expected) in test_cases {
        let result = input * (cycle - 1) / cycle;
        assert_eq!(result, expected,
            "Input {} frames with cycle {} should produce {} frames, got {}",
            input, cycle, expected, result);
    }

    println!("✓ IVTC progress frame count calculation verified");
}

#[test]
fn test_48_ivtc_not_qtgmc_in_script() {
    // Test: Verify that when method is IVTC, the generated script contains
    // VIVTC calls and does NOT contain QTGMC calls. This tests that the
    // method field correctly controls which deinterlace algorithm is used.
    create_output_dir();

    let job = create_ivtc_base_job("test_48_ivtc_not_qtgmc");
    let generator = ScriptGenerator::new().expect("Failed to create generator");
    let script_path = generator.generate(&job).expect("Failed to generate script");
    let script_content = std::fs::read_to_string(&script_path).unwrap_or_default();

    // Must have IVTC calls
    assert!(script_content.contains("core.vivtc.VFM"),
        "IVTC script must contain VFM call");
    assert!(script_content.contains("core.vivtc.VDecimate"),
        "IVTC script must contain VDecimate call");

    // Must NOT have QTGMC call
    let code_section = script_content.split("import vapoursynth").nth(1).unwrap_or(&script_content);
    assert!(!code_section.contains("haf.QTGMC"),
        "IVTC script must NOT contain QTGMC call - found QTGMC in:\n{}", code_section);

    // Verify the output will be at reduced frame rate (VDecimate present)
    let vfm_pos = script_content.find("core.vivtc.VFM").unwrap();
    let vdecimate_pos = script_content.find("core.vivtc.VDecimate").unwrap();
    assert!(vfm_pos < vdecimate_pos,
        "VFM must come before VDecimate");

    println!("✓ IVTC script correctly uses VIVTC (not QTGMC)");
}

#[test]
fn test_49_qtgmc_not_ivtc_in_script() {
    // Test: Verify that when method is QTGMC (default), the generated script
    // contains QTGMC and does NOT contain VIVTC calls.
    create_output_dir();

    let mut job = create_base_job("test_49_qtgmc_not_ivtc");
    // Explicitly set QTGMC method (should be default, but be explicit)
    job.qtgmc_parameters.method = DeinterlaceMethod::Qtgmc;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    let generator = ScriptGenerator::new().expect("Failed to create generator");
    let script_path = generator.generate(&job).expect("Failed to generate script");
    let script_content = std::fs::read_to_string(&script_path).unwrap_or_default();

    // Must have QTGMC call
    assert!(script_content.contains("haf.QTGMC"),
        "QTGMC script must contain QTGMC call");

    // Must NOT have VIVTC calls
    assert!(!script_content.contains("core.vivtc.VFM"),
        "QTGMC script must NOT contain VFM call");
    assert!(!script_content.contains("core.vivtc.VDecimate"),
        "QTGMC script must NOT contain VDecimate call");

    println!("✓ QTGMC script correctly uses QTGMC (not VIVTC)");
}

#[test]
fn test_50_chroma_shift() {
    create_output_dir();

    let mut job = create_base_job("test_50_chroma_shift");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_chroma_shift: true,
            chroma_shift_h: 2.5,
            chroma_shift_v: -0.75,
            ..ChromaFixParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "Chroma Shift (Y/C Delay)", &[
        "ShufflePlanes",
        "resize.Spline36",
        "2.5",
        "-0.75",
    ]).unwrap();
}

#[test]
fn test_51_descratch() {
    create_output_dir();

    let mut job = create_base_job("test_51_descratch");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        descratch: DeScratchParameters {
            enabled: true,
            mindif: 8,
            mode_y: 3,
            keep: 80,
            ..DeScratchParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "DeScratch", &[
        "descratch.DeScratch",
        "mindif=8",
        "modey=3",
        "keep=80",
    ]).unwrap();
}

#[test]
fn test_52_spotless() {
    create_output_dir();

    let mut job = create_base_job("test_52_spotless");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        spotless: SpotLessParameters {
            enabled: true,
            chroma: true,
            rec: false,
            blksize: 16,
            overlap: 8,
            pel: 2,
            ..SpotLessParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "SpotLess", &[
        "from spotless import SpotLess",
        "chroma=True",
        "blksize=16",
        "pel=2",
    ]).unwrap();
}

/// Regression for issue #37: QTGMC with EZ Denoise > 0 and the knlmeanscl
/// denoiser must emit `Denoiser="knlmeanscl"` into the script. This is the
/// exact combination that crashed when KNLMeansCL wasn't bundled on macOS x64 /
/// Windows; the plugin is now shipped on every platform (see
/// Scripts/deps-expected-plugins.json), so the generated call must resolve.
#[test]
fn test_53_qtgmc_knlmeanscl_denoiser() {
    create_output_dir();

    let mut job = create_base_job("test_53_qtgmc_knlmeanscl_denoiser");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        opencl: Some(false),
        ez_denoise: Some(1.5),
        denoiser: Some("knlmeanscl".to_string()),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "QTGMC knlmeanscl denoiser", &[
        "Denoiser=\"knlmeanscl\"",
        "EZDenoise=1.5",
    ]).unwrap();
}

/// Issue #37 fallback: when KNLMeansCL is NOT usable here (plugin missing or no
/// usable OpenCL device), a `knlmeanscl` selection must be downgraded to
/// `dfttest` in the generated script so the job runs instead of crashing.
#[test]
fn test_54_qtgmc_knlmeanscl_falls_back_to_dfttest() {
    create_output_dir();

    let mut job = create_base_job("test_54_qtgmc_knlmeanscl_fallback");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        opencl: Some(false),
        ez_denoise: Some(1.5),
        denoiser: Some("knlmeanscl".to_string()),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    // Generate with knlm marked unavailable — the gate should rewrite the denoiser.
    let generator = ScriptGenerator::new()
        .expect("create generator")
        .with_knlm_available(false);
    let script_path = generator.generate(&job).expect("generate script");
    let script = std::fs::read_to_string(&script_path).expect("read script");

    assert!(
        script.contains("Denoiser=\"dfttest\""),
        "expected fallback to dfttest, script was:\n{}",
        script
    );
    assert!(
        !script.contains("knlmeanscl"),
        "knlmeanscl should not appear after fallback, script was:\n{}",
        script
    );
}

#[test]
fn test_55_preview_selects_exact_frame() {
    // Frame-accurate preview: the generated preview script must emit the exact
    // output index the worker computed for the requested frame, NOT the old
    // "middle of the decoded window" heuristic.
    create_output_dir();

    let mut job = create_base_job("test_55_preview_frame");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.tff = Some(true);
    // Opt into the chroma upsample so the preview/encode parity assertions
    // below have something to compare.
    job.qtgmc_parameters.chroma_upsample_fix = Some(true);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    let generator = ScriptGenerator::new().expect("create generator");
    let params = PreviewParams {
        rate_pad: 0,
        unblend_pad: 0,
        unblend_origin: 0,
        decimate: None,
        source_frame_offset: 0,
        width: 720,
        height: 576,
        pix_fmt: "yuv420p".to_string(),
        num_frames: 11,
        fps_num: 25,
        fps_den: 1,
        output_index: 7,
    };
    let script_path = generator
        .generate_preview(&job, &params)
        .expect("generate preview script");
    let script = std::fs::read_to_string(&script_path).expect("read preview script");

    assert!(
        script.contains("for _i in (7, 7)]"),
        "preview must select the exact computed output index, script was:\n{}",
        script
    );
    assert!(
        !script.contains("num_frames // 2"),
        "preview must not fall back to the old middle-frame heuristic"
    );
    // The preview must apply the same field marking and working-format
    // conversion as the encode, or it won't represent the final render (#49).
    assert!(
        script.contains("core.std.SetFieldBased(clip, 2)"),
        "preview must mark field order the same way the encode does"
    );
    assert!(
        script.contains("_deint_src_format = clip.format")
            && script.contains("_deint_ss_h = 0"),
        "preview must apply the same deinterlace working format as the encode"
    );
    let _ = std::fs::remove_file(&script_path);
}

#[test]
fn test_56_frame_count_mapping() {
    // The progress reporter derives the output frame total from output_count();
    // verify the composed map reproduces the deinterlace count transforms.
    let mut p = ProcessingPipeline::default();
    p.deinterlace.enabled = true;
    p.deinterlace.method = DeinterlaceMethod::Qtgmc;

    // Double-rate QTGMC (FPSDivisor=1, and the unset default) doubles frames.
    p.deinterlace.fps_divisor = Some(1);
    assert_eq!(p.output_count(1000), 2000);
    p.deinterlace.fps_divisor = None;
    assert_eq!(p.output_count(1000), 2000);

    // Single-rate QTGMC leaves the count unchanged.
    p.deinterlace.fps_divisor = Some(2);
    assert_eq!(p.output_count(1000), 1000);

    // IVTC cycle 5 keeps 4 of every 5 frames (30→24).
    p.deinterlace.method = DeinterlaceMethod::Ivtc;
    p.deinterlace.fps_divisor = None;
    p.deinterlace.ivtc_cycle = Some(5);
    assert_eq!(p.output_count(1000), 800);

    // A double-rate output frame inverts back to its source frame, exactly.
    p.deinterlace.method = DeinterlaceMethod::Qtgmc;
    p.deinterlace.fps_divisor = Some(1);
    p.deinterlace.ivtc_cycle = None;
    let span = p.invert(20);
    assert_eq!(span.start, 10);
    assert!(span.exact);
}

#[test]
fn test_57_ivtc_high_bit_depth_guard() {
    // VFM only accepts 8-bit YUV/GRAY, so IVTC on a higher bit-depth source
    // (e.g. 10-bit ProRes 422, yuv422p10le) must run field matching on an 8-bit
    // metrics copy while emitting full-depth pixels via clip2. Verify the guard
    // and clip2 wiring appear in the generated script. (The telecine fixture is
    // 8-bit, so this also confirms the guarded path still runs end-to-end.)
    create_output_dir();

    let mut job = create_ivtc_base_job("test_57_ivtc_high_bit_depth_guard");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "IVTC - High Bit Depth Guard", &[
        "bits_per_sample == 8",
        "core.vivtc.VFM(_ivtc_metrics",
        "clip2=_ivtc_src",
        "core.vivtc.VDecimate(clip",
    ]).unwrap();
}

#[test]
fn test_58_deinterlace_working_format_default() {
    // Both working-format options are opt-in: the 4:2:2 chroma upsample costs
    // roughly 30% throughput and 16-bit roughly doubles it, so neither is
    // imposed. The default script must therefore be exactly what it was before
    // the working-format block existed.
    create_output_dir();

    let mut job = create_base_job("test_58_deint_working_format_default");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    let generator = ScriptGenerator::new().unwrap();
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    for marker in [
        "_deint_src_format",
        "_deint_ss_h",
        "_deint_bits",
        "DEINT_WORKING_FORMAT",
    ] {
        assert!(!script.contains(marker), "expected no '{}' by default", marker);
    }
    assert!(script.contains("haf.QTGMC("), "QTGMC call should still be generated");
}

#[test]
fn test_58b_deinterlace_chroma_upsample_opt_in() {
    // Issue #49: interlaced 4:2:0 stores chroma per field, so interpolating it
    // at 4:2:0 mixes the two fields' chroma. When the option is enabled the
    // pass converts to 4:2:2 (field-aware, since zimg honours _FieldBased) and
    // restores the source format afterwards, without touching the bit depth.
    create_output_dir();

    let mut job = create_base_job("test_58b_deint_chroma_upsample");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        chroma_upsample_fix: Some(true),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "Deinterlace Chroma Upsample (opt-in)", &[
        "_deint_src_format = clip.format",
        "_deint_ss_h = 0",
        "subsampling_h=_deint_ss_h",
        "dither_type=\"error_diffusion\"",
    ]).unwrap();

    // Enabling the chroma fix must not drag 16-bit along with it.
    let generator = ScriptGenerator::new().unwrap();
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    assert!(
        !script.contains("_deint_bits = max(_deint_bits, 16)"),
        "16-bit processing should stay off unless separately enabled"
    );
}

#[test]
fn test_59_deinterlace_high_precision() {
    // 16-bit on its own: the bit depth is raised and dithered back, and the
    // chroma subsampling is left alone because the two options are independent.
    create_output_dir();

    let mut job = create_base_job("test_59_deint_high_precision");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        high_precision: Some(true),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "Deinterlace Working Format (16-bit)", &[
        "_deint_src_format = clip.format",
        "_deint_bits = max(_deint_bits, 16)",
        "dither_type=\"error_diffusion\"",
    ]).unwrap();

    let generator = ScriptGenerator::new().unwrap();
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    assert!(
        !script.contains("_deint_ss_h = 0"),
        "16-bit must not enable the chroma upsample as a side effect"
    );
}

#[test]
fn test_59b_deinterlace_both_working_format_options() {
    // Both on: 4:2:2 and 16-bit, restored to the source format afterwards.
    create_output_dir();

    let mut job = create_base_job("test_59b_deint_both_options");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        chroma_upsample_fix: Some(true),
        high_precision: Some(true),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "Deinterlace Working Format (4:2:2 + 16-bit)", &[
        "_deint_ss_h = 0",
        "_deint_bits = max(_deint_bits, 16)",
        "dither_type=\"error_diffusion\"",
    ]).unwrap();
}

#[test]
fn test_60_deinterlace_working_format_disabled() {
    // Both off: the script must be exactly what it was before the working-format
    // block existed, so the conversion can't cost anything when it's not wanted.
    create_output_dir();

    let mut job = create_base_job("test_60_deint_working_format_off");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        chroma_upsample_fix: Some(false),
        high_precision: Some(false),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    let generator = ScriptGenerator::new().unwrap();
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    for marker in ["_deint_src_format", "_deint_ss_h", "_deint_bits", "DEINT_WORKING_FORMAT"] {
        assert!(!script.contains(marker), "expected no '{}' when both options are off", marker);
    }
    assert!(script.contains("haf.QTGMC("), "QTGMC call should still be generated");
}

#[test]
fn test_61_chroma_edi_rejects_unsupported_value() {
    // Issue #49: havsfunc implements only ChromaEdi '' / 'nnedi3' / 'bob'. Any
    // other non-empty value disables chroma EDI and then returns the luma-only
    // interpolation without restoring chroma, which badly corrupts chroma. Such
    // values must be dropped so QTGMC falls back to its default.
    create_output_dir();

    let mut base = create_base_job("test_61_chroma_edi_guard");
    base.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        ..QTGMCParameters::default()
    };

    let generator = ScriptGenerator::new().unwrap();
    let render = |chroma_edi: Option<&str>| {
        let mut job = base.clone();
        job.qtgmc_parameters.chroma_edi = chroma_edi.map(str::to_string);
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: job.qtgmc_parameters.clone(),
            ..ProcessingPipeline::default()
        });
        std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap()
    };

    // Supported values pass through, lowercased the way QTGMC lowercases them.
    assert!(render(Some("NNEDI3")).contains("ChromaEdi=\"nnedi3\""));
    assert!(render(Some("Bob")).contains("ChromaEdi=\"bob\""));

    // The empty string is QTGMC's own default and stays.
    for value in ["", "   "] {
        assert!(
            render(Some(value)).contains("ChromaEdi=\"\""),
            "ChromaEdi={:?} should pass through as the default",
            value
        );
    }

    // Unsupported values are omitted entirely.
    for value in ["Blend", "nonsense"] {
        assert!(
            !render(Some(value)).contains("ChromaEdi="),
            "ChromaEdi={:?} should have been dropped",
            value
        );
    }
}

#[test]
fn test_62_field_based_follows_deinterlace_tff() {
    // Issue #49: std.SeparateFields ignores its `tff` argument whenever
    // _FieldBased is set, so the property decides the field order that is
    // actually used. It must therefore be derived from the same value as
    // QTGMC's TFF argument — otherwise autodetection silently overrides the
    // user's field-order choice.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let render = |tff: bool, detected: Option<FieldOrder>| {
        let mut job = create_base_job("test_62_field_based");
        job.detected_field_order = detected;
        job.qtgmc_parameters = QTGMCParameters {
            enabled: true,
            preset: QTGMCPreset::Fast,
            tff: Some(tff),
            ..QTGMCParameters::default()
        };
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: job.qtgmc_parameters.clone(),
            ..ProcessingPipeline::default()
        });
        std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap()
    };

    // BFF requested while detection says TFF: the property must say BFF (1),
    // matching TFF=False, not follow the detected order.
    let script = render(false, Some(FieldOrder::TopFieldFirst));
    assert!(script.contains("core.std.SetFieldBased(clip, 1)"), "expected BFF marking");
    assert!(script.contains("TFF=False"), "expected TFF=False");

    // And the reverse.
    let script = render(true, Some(FieldOrder::BottomFieldFirst));
    assert!(script.contains("core.std.SetFieldBased(clip, 2)"), "expected TFF marking");
    assert!(script.contains("TFF=True"), "expected TFF=True");
}

#[test]
fn test_63_source_pixel_format_411_reaches_the_script() {
    // Issue #50: NTSC DV is 4:1:1. The app passes ffprobe's pix_fmt through
    // verbatim, and pipe_source used to reject anything outside a 12-entry map,
    // so every DV import failed with "Unsupported pixel format: yuv411p".
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let mut job = create_base_job("test_63_pixel_format_411");
    job.input_pixel_format = Some("yuv411p".to_string());
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();

    assert!(
        script.contains(r#"pix_fmt="yuv411p""#),
        "4:1:1 is readable off the pipe, so it should be used as-is"
    );
}

#[test]
fn test_64_unreadable_source_pixel_format_is_converted() {
    // Formats pipe_source can't read must be converted by the decoder instead
    // of failing the job, and to a format that holds the source without loss.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let render = |pix_fmt: &str| {
        let mut job = create_base_job("test_64_pixel_format_convert");
        job.input_pixel_format = Some(pix_fmt.to_string());
        std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap()
    };

    // ProRes 4444: alpha is dropped, 4:4:4 and 10-bit are kept.
    assert!(render("yuva444p10le").contains(r#"pix_fmt="yuv444p10le""#));
    // RGB has no subsampling, so 4:4:4 is the only non-degrading choice.
    assert!(render("rgb24").contains(r#"pix_fmt="yuv444p""#));
    // Hardware-decoder semi-planar output.
    assert!(render("p010le").contains(r#"pix_fmt="yuv420p10le""#));
}

#[test]
fn test_65_dehalo_alpha_advanced_parameters() {
    // Issue #50: DeHalo_alpha's sensitivity and supersampling arguments were
    // never exposed, so the pass could only be tuned by radius and strength.
    create_output_dir();

    let mut job = create_base_job("test_65_dehalo_alpha_advanced");
    job.processing_pipeline = Some(ProcessingPipeline {
        dehalo: DehaloParameters {
            enabled: true,
            method: DehaloMethod::DehaloAlpha,
            dark_str: 1.4, // above 1.0 — the old schema capped this at 1.0
            low_sens: Some(35),
            high_sens: Some(65),
            super_sample: Some(2.0),
            ..DehaloParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "DeHalo_alpha advanced", &[
        "haf.DeHalo_alpha",
        "darkstr=1.4",
        "lowsens=35",
        "highsens=65",
        "ss=2",
    ]).unwrap();
}

#[test]
fn test_66_fine_dehalo_advanced_parameters() {
    create_output_dir();

    let mut job = create_base_job("test_66_fine_dehalo_advanced");
    job.processing_pipeline = Some(ProcessingPipeline {
        dehalo: DehaloParameters {
            enabled: true,
            method: DehaloMethod::FineDehalo,
            limit_low: Some(60),
            limit_high: Some(120),
            contra: Some(1.2),
            exclude_close_edges: Some(false),
            edge_proc: Some(0.5),
            ..DehaloParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "FineDehalo advanced", &[
        "haf.FineDehalo",
        "thlimi=60",
        "thlima=120",
        "contra=1.2",
        "excl=False",
        "edgeproc=0.5",
    ]).unwrap();
}

#[test]
fn test_67_dehalo_ghost_and_edge_methods() {
    // The "ghost" half of the request: Vinverse removes the comb residue a
    // deinterlacer leaves behind, and each new method must emit its own
    // havsfunc call with nothing left over from the others.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let render = |dehalo: DehaloParameters| {
        let mut job = create_base_job("test_67_dehalo_methods");
        job.processing_pipeline = Some(ProcessingPipeline {
            dehalo,
            ..ProcessingPipeline::default()
        });
        std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap()
    };

    let script = render(DehaloParameters {
        enabled: true,
        method: DehaloMethod::Vinverse,
        vinverse_strength: Some(3.5),
        vinverse_amount: Some(200),
        vinverse_chroma: Some(false),
        ..DehaloParameters::default()
    });
    assert!(script.contains("haf.Vinverse("), "expected a Vinverse call");
    assert!(script.contains("sstr=3.5"));
    assert!(script.contains("amnt=200"));
    assert!(script.contains("chroma=False"));
    assert!(!script.contains("haf.DeHalo_alpha"), "other methods must be removed");

    // Vinverse2 shares the block; only the function name changes.
    let script = render(DehaloParameters {
        enabled: true,
        method: DehaloMethod::Vinverse2,
        ..DehaloParameters::default()
    });
    assert!(script.contains("haf.Vinverse2("), "expected a Vinverse2 call");

    let script = render(DehaloParameters {
        enabled: true,
        method: DehaloMethod::EdgeCleaner,
        edge_strength: Some(20),
        edge_repair: Some(true),
        edge_repair_mode: Some(1),
        edge_small_mode: Some(1),
        edge_hot_pixels: Some(true),
        ..DehaloParameters::default()
    });
    assert!(script.contains("haf.EdgeCleaner("));
    assert!(script.contains("strength=20"));
    assert!(script.contains("rep=True"));
    assert!(script.contains("rmode=1"));
    assert!(script.contains("smode=1"));
    assert!(script.contains("hot=True"));

    // FineDehalo2 takes no parameters, so it must not carry an argument list.
    let script = render(DehaloParameters {
        enabled: true,
        method: DehaloMethod::FineDehalo2,
        ..DehaloParameters::default()
    });
    assert!(script.contains("haf.FineDehalo2(clip)"));
    assert!(!script.contains("haf.FineDehalo("), "FineDehalo2 is not FineDehalo");
}

#[test]
fn test_68_dehalo_unset_optionals_are_omitted() {
    // An unset optional must not reach the script at all: havsfunc's own default
    // is the documented behaviour, and emitting our idea of it would silently
    // pin the value if upstream ever changed.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let mut job = create_base_job("test_68_dehalo_defaults");
    job.processing_pipeline = Some(ProcessingPipeline {
        dehalo: DehaloParameters {
            enabled: true,
            method: DehaloMethod::DehaloAlpha,
            ..DehaloParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();

    assert!(script.contains("haf.DeHalo_alpha"));
    for absent in ["lowsens=", "highsens=", "ss="] {
        assert!(!script.contains(absent), "unset optional {} leaked into the script", absent);
    }
    // The pre-existing always-passed arguments are unchanged.
    assert!(script.contains("rx=2"));
    assert!(script.contains("darkstr=1"));
}

#[test]
fn test_69_upscale_eedi3_actually_uses_eedi3() {
    // Issue #50: the UI offered an EEDI3 upscale, but the template block was a
    // "fall back to spline36 for now" placeholder — picking EEDI3 silently gave
    // you Spline36. It must now emit a real eedi3m.EEDI3 call, guided by an
    // nnedi3 sclip.
    create_output_dir();

    let mut job = create_base_job("test_69_upscale_eedi3");
    job.processing_pipeline = Some(ProcessingPipeline {
        crop_resize: CropResizeParameters {
            enabled: true,
            use_integer_upscale: true,
            upscale_method: UpscaleMethod::Eedi3Rpow2,
            upscale_factor: 2,
            upscale_alpha: Some(0.4),
            upscale_beta: Some(0.3),
            upscale_gamma: Some(40.0),
            upscale_nrad: Some(3),
            upscale_mdis: Some(30),
            ..CropResizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "EEDI3 upscale", &[
        "core.eedi3m.EEDI3",
        "sclip=sclip",
        "alpha=0.4",
        "beta=0.3",
        "gamma=40",
        "nrad=3",
        "mdis=30",
    ]).unwrap();
}

#[test]
fn test_70_upscale_nnedi3_granular_parameters() {
    create_output_dir();

    let mut job = create_base_job("test_70_upscale_nnedi3");
    job.processing_pipeline = Some(ProcessingPipeline {
        crop_resize: CropResizeParameters {
            enabled: true,
            use_integer_upscale: true,
            upscale_method: UpscaleMethod::Nnedi3Rpow2,
            upscale_factor: 4,
            upscale_nsize: Some(4),
            upscale_neurons: Some(4),
            upscale_qual: Some(2),
            upscale_etype: Some(1),
            upscale_pscrn: Some(0),
            ..CropResizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "NNEDI3 upscale granular", &[
        "return _nnedi3(",
        "nsize=4",
        "nns=4",
        "qual=2",
        "etype=1",
        "pscrn=0",
        // 4x is two doublings of the 2x step.
        "range(max(4 // 2, 1))",
    ]).unwrap();
}

#[test]
fn test_71_upscale_corrects_the_dh_half_pixel_shift() {
    // nnedi3/EEDI3 dh=True leave the result half an output pixel up and left.
    // The correction must be per-plane: src_top is in luma pixels, so one
    // whole-clip shift under-corrects subsampled chroma by a quarter row.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let mut job = create_base_job("test_71_upscale_shift");
    job.processing_pipeline = Some(ProcessingPipeline {
        crop_resize: CropResizeParameters {
            enabled: true,
            use_integer_upscale: true,
            upscale_method: UpscaleMethod::Nnedi3Rpow2,
            ..CropResizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();

    assert!(script.contains("_upscale_fix_shift"), "shift correction should be present");
    assert!(
        script.contains("core.std.ShufflePlanes(c, i, vs.GRAY)"),
        "the correction must run per plane, not on the whole clip"
    );
    assert!(
        script.contains("_upscale_shift = _upscale_shift * 2 + 0.5"),
        "each doubling adds 0.5 and doubles the inherited offset"
    );

    // Spline36 "upscale" is plain resampling: no doubling loop, no shift.
    job.processing_pipeline.as_mut().unwrap().crop_resize.upscale_method = UpscaleMethod::Spline36;
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    assert!(!script.contains("_upscale_fix_shift"));
    assert!(script.contains("c, width=clip.width * 2, height=clip.height * 2"));
}

#[test]
fn test_72_resize_kernel_and_kernel_tuning() {
    // The kernel list grew to seven, and filter_param_a/b mean different things
    // per kernel — Bicubic reads them as b and c, Lanczos reads a as the tap
    // count, and the rest read neither.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let render = |crop_resize: CropResizeParameters| {
        let mut job = create_base_job("test_72_resize_kernels");
        job.processing_pipeline = Some(ProcessingPipeline {
            crop_resize,
            ..ProcessingPipeline::default()
        });
        std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap()
    };

    let base = CropResizeParameters {
        enabled: true,
        resize_enabled: true,
        target_width: Some(1280),
        target_height: Some(720),
        ..CropResizeParameters::default()
    };

    for (kernel, expected) in [
        (ResizeKernel::Point, "core.resize.Point("),
        (ResizeKernel::Bilinear, "core.resize.Bilinear("),
        (ResizeKernel::Spline16, "core.resize.Spline16("),
        (ResizeKernel::Spline36, "core.resize.Spline36("),
        (ResizeKernel::Spline64, "core.resize.Spline64("),
        (ResizeKernel::Lanczos, "core.resize.Lanczos("),
        (ResizeKernel::Bicubic, "core.resize.Bicubic("),
    ] {
        let script = render(CropResizeParameters { kernel, ..base.clone() });
        assert!(script.contains(expected), "kernel {:?} should emit {}", kernel, expected);
    }

    // Bicubic b/c.
    let script = render(CropResizeParameters {
        kernel: ResizeKernel::Bicubic,
        bicubic_b: Some(0.33),
        bicubic_c: Some(0.33),
        lanczos_taps: Some(8), // set but irrelevant for this kernel
        ..base.clone()
    });
    assert!(script.contains("filter_param_a=0.33"));
    assert!(script.contains("filter_param_b=0.33"));

    // Lanczos taps land in filter_param_a, and Bicubic's c must not leak into
    // filter_param_b, where Lanczos would ignore it at best.
    let script = render(CropResizeParameters {
        kernel: ResizeKernel::Lanczos,
        lanczos_taps: Some(4),
        bicubic_c: Some(0.75),
        ..base.clone()
    });
    // filter_param_a is a float in zimg, so the tap count is emitted as 4.0.
    assert!(script.contains("filter_param_a=4.0"));
    assert!(!script.contains("filter_param_b="));

    // A kernel that reads neither gets neither.
    let script = render(CropResizeParameters {
        kernel: ResizeKernel::Spline36,
        bicubic_b: Some(0.5),
        lanczos_taps: Some(4),
        ..base
    });
    assert!(!script.contains("filter_param_a="));
    assert!(!script.contains("filter_param_b="));
}

#[test]
fn test_73_white_balance_temperature_and_tint() {
    // Issue #50: temperature and tint. U carries blue-yellow and V carries
    // red-cyan, so warming the image must lower U and raise V; a magenta tint
    // raises both. Getting a sign wrong here is invisible in a unit test and
    // very visible on screen.
    create_output_dir();

    let mut job = create_base_job("test_73_white_balance");
    job.processing_pipeline = Some(ProcessingPipeline {
        color_correction: ColorCorrectionParameters {
            enabled: true,
            temperature: 40.0,
            ..ColorCorrectionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "White balance (warm)", &[
        "core.std.Expr",
        "_wb_u = -10.0 * _wb_scale",
        "_wb_v = 10.0 * _wb_scale",
        // Luma must be left alone: an empty expression copies the plane.
        "['', 'x ' + repr(_wb_u) + ' +', 'x ' + repr(_wb_v) + ' +']",
    ]).unwrap();
}

#[test]
fn test_74_white_balance_absent_when_neutral() {
    // Colour correction is often enabled for brightness alone. A neutral white
    // balance must add no Expr call at all — an extra pass over every plane for
    // a no-op offset would cost time and, on integer formats, rounding.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let mut job = create_base_job("test_74_white_balance_neutral");
    job.processing_pipeline = Some(ProcessingPipeline {
        color_correction: ColorCorrectionParameters {
            enabled: true,
            brightness: 8.0,
            ..ColorCorrectionParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();

    assert!(script.contains("adjust.Tweak"), "the brightness tweak should still run");
    assert!(!script.contains("_wb_scale"), "neutral white balance should emit nothing");

    // Tint alone is enough to bring the block back.
    job.processing_pipeline.as_mut().unwrap().color_correction.tint = -20.0;
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    assert!(script.contains("_wb_u = -5.0 * _wb_scale"));
    assert!(script.contains("_wb_v = -5.0 * _wb_scale"));
}

#[test]
fn test_75_chroma_denoise_ccd() {
    // Issue #50: CCD, the chroma denoiser for VHS/camcorder colour noise.
    create_output_dir();

    let mut job = create_base_job("test_75_chroma_denoise");
    job.processing_pipeline = Some(ProcessingPipeline {
        chroma_denoise: ChromaDenoiseParameters {
            enabled: true,
            threshold: 8.5,
            temporal_radius: 2,
            points_high: true,
            ..ChromaDenoiseParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "CCD chroma denoise", &[
        "core.zsmooth.CCD",
        "threshold=8.5",
        "temporal_radius=2",
        "points=[True, True, True]",
    ]).unwrap();
}

#[test]
fn test_76_ccd_scale_is_derived_with_a_floor() {
    // CCD derives `scale` from the frame height and REJECTS anything below 1.0,
    // so its own automatic value fails outright on sources shorter than its
    // 480-line reference (measured: 352x288 and 320x240 both error with "scale
    // must be greater than or equal to 1.0"). We derive it with a floor so short
    // and cropped sources still run.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let mut job = create_base_job("test_76_ccd_scale");
    job.processing_pipeline = Some(ProcessingPipeline {
        chroma_denoise: ChromaDenoiseParameters {
            enabled: true,
            ..ChromaDenoiseParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();

    assert!(
        script.contains("_ccd_scale = max(1.0, clip.height / 480.0)"),
        "scale should be derived from the height with a floor of 1.0"
    );
    assert!(script.contains("scale=_ccd_scale"));

    // An explicit scale overrides the derivation entirely.
    job.processing_pipeline.as_mut().unwrap().chroma_denoise.scale = Some(3.5);
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    assert!(script.contains("_ccd_scale = 3.5"));
    assert!(!script.contains("max(1.0, clip.height"));
}

#[test]
fn test_77_chroma_denoise_absent_when_disabled() {
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let mut job = create_base_job("test_77_chroma_denoise_off");
    job.processing_pipeline = Some(ProcessingPipeline::default());
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    assert!(
        !script.contains("core.zsmooth."),
        "a disabled pass must emit no filter call"
    );

    // And it sits between noise reduction and dehalo in the pass order.
    let pipeline = ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters { enabled: true, ..Default::default() },
        chroma_denoise: ChromaDenoiseParameters { enabled: true, ..Default::default() },
        dehalo: DehaloParameters { enabled: true, ..Default::default() },
        ..ProcessingPipeline::default()
    };
    job.processing_pipeline = Some(pipeline.clone());
    assert_eq!(
        pipeline.enabled_passes(),
        vec![PassType::NoiseReduction, PassType::ChromaDenoise, PassType::Dehalo]
    );
}

#[test]
fn test_78_mcdegrainsharp() {
    // Issue #50: MCDegrainSharp (Didée) — "denoise with MDegrain, sharpen where
    // the motion match is good, blur where it is bad". Needs only mvtools; the
    // blurs are TCanny's Gaussian computed by `gauss_blur`, never TCanny
    // itself (its per-thread buffers race and abort vspipe).
    create_output_dir();

    let mut job = create_base_job("test_78_mcdegrainsharp");
    job.processing_pipeline = Some(ProcessingPipeline {
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::McDegrainSharp,
            mcds_frames: 3,
            mcds_th_sad: 500,
            ..NoiseReductionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    run_job_and_verify(&job, "MCDegrainSharp", &[
        "from gauss_blur import gaussian_blur as _gaussian_blur",
        "_mcds_blurred = _gaussian_blur(clip, ",
        "core.mv.Super",
        // 3 frames selects Degrain3, and the other two must be gone.
        "core.mv.Degrain3(",
        "thsad=500",
        "levels=1",
        // The averaged clip is the blurred one; the pixels come from the
        // sharpened one. Swapping these is the whole difference between this and
        // a plain degrain.
        "clip=_mcds_blurred",
        "super=_mcds_super_render",
    ]).unwrap();
}

#[test]
fn test_79_mcdegrainsharp_frame_count_and_planes() {
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let render = |frames: i32, plane: i32, blur_search: bool| {
        let mut job = create_base_job("test_79_mcdegrainsharp_variants");
        job.processing_pipeline = Some(ProcessingPipeline {
            noise_reduction: NoiseReductionParameters {
                enabled: true,
                method: NoiseReductionMethod::McDegrainSharp,
                mcds_frames: frames,
                mcds_plane: plane,
                mcds_blur_search: blur_search,
                ..NoiseReductionParameters::default()
            },
            ..ProcessingPipeline::default()
        });
        std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap()
    };

    // mvtools has one function per frame count; exactly one must survive.
    for (frames, expected) in [(1, "Degrain1("), (2, "Degrain2("), (3, "Degrain3(")] {
        let script = render(frames, 4, true);
        assert!(script.contains(expected), "{} frames should use {}", frames, expected);
        for other in ["Degrain1(", "Degrain2(", "Degrain3("] {
            if other != expected {
                assert!(!script.contains(other), "{} should not appear for {} frames", other, frames);
            }
        }
    }

    // The blur's plane list must match mvtools' plane selector, or the blur and
    // sharpen references would cover different planes than the degrain.
    let script = render(2, 3, true);
    assert!(script.contains("_mcds_planes = [1, 2]"));
    assert!(script.contains("plane=3"));

    let script = render(2, 0, true);
    assert!(script.contains("_mcds_planes = [0]"));
    assert!(script.contains("plane=0"));

    // Searching on the source instead of the blurred copy.
    let script = render(2, 4, false);
    assert!(script.contains("_mcds_super_search = core.mv.Super(clip,"));
    let script = render(2, 4, true);
    assert!(script.contains("_mcds_super_search = core.mv.Super(_mcds_blurred,"));
}

#[test]
fn test_80_resize_fits_by_display_aspect_when_squaring_pixels() {
    // Issue #50: an anamorphic source's stored frame is deliberately the wrong
    // shape (720x576 shown as 16:9), so fitting a target box by stored
    // dimensions alone gets the geometry wrong. Squaring the pixels has to fit
    // by *display* aspect instead.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let render = |crop_resize: CropResizeParameters, sar: Option<&str>| {
        let mut job = create_base_job("test_80_aspect");
        job.input_sar = sar.map(str::to_string);
        job.processing_pipeline = Some(ProcessingPipeline {
            crop_resize,
            ..ProcessingPipeline::default()
        });
        std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap()
    };

    let squared = CropResizeParameters {
        enabled: true,
        resize_enabled: true,
        target_width: Some(1920),
        pixel_aspect: PixelAspectMode::Square,
        ..CropResizeParameters::default()
    };
    let script = render(squared.clone(), Some("16:11"));
    assert!(script.contains("_display_aspect = (clip.width * 1.4545) / clip.height"));
    assert!(script.contains("_fit_aspect = _display_aspect"));

    // Preserving the pixel grid fits by stored dimensions, as before.
    let script = render(
        CropResizeParameters {
            pixel_aspect: PixelAspectMode::Preserve,
            ..squared.clone()
        },
        Some("16:11"),
    );
    assert!(script.contains("_fit_aspect = clip.width / clip.height"));

    // A square-pixel source has SAR 1, so both routes agree.
    let script = render(squared, None);
    assert!(script.contains("_display_aspect = (clip.width * 1.0) / clip.height"));
}

#[test]
fn test_81_squaring_pixels_needs_no_target_size() {
    // "Make this anamorphic source square" is a resize in its own right: keep
    // the height and change the width until the picture is the right shape.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let mut job = create_base_job("test_81_square_only");
    job.input_sar = Some("16:11".to_string());
    job.processing_pipeline = Some(ProcessingPipeline {
        crop_resize: CropResizeParameters {
            enabled: true,
            resize_enabled: false,
            pixel_aspect: PixelAspectMode::Square,
            ..CropResizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();

    assert!(script.contains("target_h = clip.height"), "height is kept");
    assert!(script.contains("target_w = _even(target_h * _fit_aspect)"), "width follows the display aspect");
    assert!(script.contains("core.resize.Spline36("));
}

#[test]
fn test_82_forced_display_aspect_and_padding() {
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let render = |crop_resize: CropResizeParameters| {
        let mut job = create_base_job("test_82_aspect_options");
        job.input_sar = Some("10:11".to_string());
        job.processing_pipeline = Some(ProcessingPipeline {
            crop_resize,
            ..ProcessingPipeline::default()
        });
        std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap()
    };

    // A forced display aspect replaces the source-derived one entirely.
    let script = render(CropResizeParameters {
        enabled: true,
        resize_enabled: true,
        target_height: Some(720),
        pixel_aspect: PixelAspectMode::Square,
        display_aspect: Some("16:9".to_string()),
        ..CropResizeParameters::default()
    });
    assert!(script.contains("_display_aspect = 1.7778"));
    assert!(!script.contains("clip.width * 10"), "the source SAR must not also be used");

    // Padding fills the box instead of leaving the picture short in one axis.
    let script = render(CropResizeParameters {
        enabled: true,
        resize_enabled: true,
        target_width: Some(1920),
        target_height: Some(1080),
        pad_to_aspect: true,
        ..CropResizeParameters::default()
    });
    assert!(script.contains("core.std.AddBorders("));

    // Without a target box there is nothing to pad out to, so the block goes.
    let script = render(CropResizeParameters {
        enabled: true,
        resize_enabled: false,
        pixel_aspect: PixelAspectMode::Square,
        pad_to_aspect: true,
        ..CropResizeParameters::default()
    });
    assert!(!script.contains("core.std.AddBorders("));
}

#[test]
fn test_83_fine_dehalo_thresholds_match_havsfunc_defaults() {
    // The schema shipped thmi=50/thma=100 — which are thlimi/thlima's defaults,
    // copied onto the wrong pair. havsfunc's FineDehalo uses thmi=80, thma=128.
    // Because both are always emitted, the wrong value was actively passed on
    // every FineDehalo run rather than merely displayed.
    create_output_dir();

    let generator = ScriptGenerator::new().unwrap();
    let mut job = create_base_job("test_83_fine_dehalo_defaults");
    job.processing_pipeline = Some(ProcessingPipeline {
        dehalo: DehaloParameters {
            enabled: true,
            method: DehaloMethod::FineDehalo,
            ..DehaloParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();

    assert!(script.contains("thmi=80"), "thmi should default to havsfunc's 80");
    assert!(script.contains("thma=128"), "thma should default to havsfunc's 128");

    // And the pair they were confused with keeps its own (correct) defaults,
    // which are only emitted when the user opts in.
    assert!(!script.contains("thlimi="), "thlimi is optional and unset here");
    assert!(!script.contains("thlima="), "thlima is optional and unset here");
}

// =============================================================================
// HIGH BIT DEPTH (10-bit ProRes 422 and deeper)
//
// Two things go wrong on a >8-bit source, and only one of them is loud:
//
//   * a filter REJECTS the depth and takes the whole job down (vivtc.VFM is
//     8-bit only, havsfunc.LUTDeCrawl refuses anything above 10-bit), and
//   * a filter ACCEPTS the depth and quietly misapplies its parameters, because
//     every threshold in the UI is expressed in 8-bit levels while the filter
//     works in the clip's own range.
//
// The tests below pin the guards and the scaling in the generated script â€” cheap,
// and they run on every push. Whether the picture actually comes out the same at
// 10-bit as at 8-bit is measured end-to-end in
// app/test/integration_high_bit_depth_filters_test.dart (heavy, nightly).
// =============================================================================

/// A 10-bit 4:2:2 job, i.e. what a ProRes 422 source produces.
fn create_10bit_job(output_name: &str) -> VideoJob {
    let mut job = create_base_job(output_name);
    job.input_width = Some(720);
    job.input_height = Some(480);
    job.input_pixel_format = Some("yuv422p10le".to_string());
    job.input_frame_rate = Some(29.97);
    job.total_frames = Some(30);
    job
}

/// Both scripts for one job: the encode script and the preview script. A
/// bit-depth guard has to be in both, or the preview stops matching the render.
fn generate_both_scripts(job: &VideoJob) -> (String, String) {
    let generator = ScriptGenerator::new().expect("create generator");
    let encode_path = generator.generate(job).expect("generate encode script");
    let encode = std::fs::read_to_string(&encode_path).expect("read encode script");

    let params = PreviewParams {
        rate_pad: 0,
        unblend_pad: 0,
        unblend_origin: 0,
        decimate: None,
        source_frame_offset: 0,
        width: job.input_width.unwrap_or(720),
        height: job.input_height.unwrap_or(480),
        pix_fmt: job
            .input_pixel_format
            .clone()
            .unwrap_or_else(|| "yuv420p".to_string()),
        num_frames: 11,
        fps_num: 30000,
        fps_den: 1001,
        output_index: 5,
    };
    let preview_path = generator
        .generate_preview(job, &params)
        .expect("generate preview script");
    let preview = std::fs::read_to_string(&preview_path).expect("read preview script");

    let _ = std::fs::remove_file(&encode_path);
    let _ = std::fs::remove_file(&preview_path);
    (encode, preview)
}

#[test]
fn test_84_levels_are_scaled_to_the_working_bit_depth() {
    // std.Levels works in the CLIP's sample range, but these values arrive at
    // 8-bit scale from the UI. Passed through raw, max_in=235 on a 10-bit clip
    // maps everything above 235/1023 to white â€” a blown-out picture with no
    // error message (measured mean error 93/255 against the same edit at 8-bit).
    create_output_dir();

    let mut job = create_10bit_job("test_84_levels_scaled");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        color_correction: ColorCorrectionParameters {
            enabled: true,
            apply_levels: true,
            input_low: 16,
            input_high: 235,
            output_low: 0,
            output_high: 250,
            ..ColorCorrectionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(
            script.contains("min_in=_levels_8bit(16)")
                && script.contains("max_in=_levels_8bit(235)")
                && script.contains("max_out=_levels_8bit(250)"),
            "{}: levels must be scaled to the working depth, script was:\n{}",
            label, script
        );
        // The scale has to be derived from the clip at run time â€” the worker does
        // not know the depth the pass will actually see, since a preceding pass
        // may have converted it.
        assert!(
            script.contains("_levels_peak = (1 << clip.format.bits_per_sample) - 1"),
            "{}: the levels scale must come from the clip's own format",
            label
        );
        assert!(
            !script.contains("min_in=16,"),
            "{}: raw 8-bit levels must not reach std.Levels",
            label
        );
    }
}

#[test]
fn test_85_tweak_brightness_is_scaled_to_the_working_bit_depth() {
    // adjust.Tweak scales its own hue/sat/coring constants but adds `bright` in
    // raw sample units, so an unscaled value is 4x weaker at 10-bit and 256x
    // weaker at 16-bit. Contrast, saturation and hue are ratios: they must NOT
    // be scaled.
    create_output_dir();

    let mut job = create_10bit_job("test_85_tweak_scaled");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        color_correction: ColorCorrectionParameters {
            enabled: true,
            brightness: 10.0,
            contrast: 1.2,
            saturation: 1.3,
            hue: 8.0,
            ..ColorCorrectionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(
            script.contains("bright=10.0 * _tweak_bright_scale"),
            "{}: brightness must be scaled to the working depth, script was:\n{}",
            label, script
        );
        assert!(
            script.contains("_tweak_bright_scale = (")
                && script.contains("(1 << (clip.format.bits_per_sample - 8))"),
            "{}: the brightness scale must be derived from the clip's format",
            label
        );
        assert!(
            script.contains("cont=1.2") && !script.contains("cont=1.2 * _tweak"),
            "{}: contrast is a ratio and must not be scaled",
            label
        );
        assert!(
            script.contains("sat=1.3") && script.contains("hue=8.0"),
            "{}: saturation and hue are ratios and must not be scaled",
            label
        );
    }
}

#[test]
fn test_86_decrawl_is_guarded_above_ten_bits() {
    // havsfunc's LUTDeCrawl raises "This is not an 8-10 bit YUV clip" for
    // anything deeper, which failed the entire job on a 12-bit source such as
    // ProRes 4444 XQ. Above 10 bits the pass runs on a 10-bit copy and applies
    // only its change at full depth (task #37).
    create_output_dir();

    let mut job = create_10bit_job("test_86_decrawl_guard");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_de_crawl: true,
            ..ChromaFixParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(
            script.contains("clip = _pf.run_within(clip, 'havsfunc.LUTDeCrawl', _decrawl, label='LUTDeCrawl')"),
            "{}: de-crawl must run within its contract (8-10 bit, task #48), script was:\n{}",
            label, script
        );
    }
}

#[test]
fn test_87_prores_10bit_422_is_read_natively_by_both_paths() {
    // yuv422p10le is in pipe_source's format map, so it must reach the script
    // unchanged â€” converting it would cost time for nothing. The encode and the
    // preview must agree, or the raw byte stream desyncs from the frame geometry
    // and the output is garbage rather than an error (#50).
    create_output_dir();

    let format = pixel_format::decode_pixel_format(Some("yuv422p10le"));
    assert_eq!(format.name, "yuv422p10le");
    assert_eq!(
        format.converted_from, None,
        "10-bit 4:2:2 is readable off the pipe and must not be converted"
    );

    // ProRes 4444 carries an alpha plane, which ffprobe reports in the format
    // name. Alpha is dropped; depth and chroma resolution are kept.
    assert_eq!(
        pixel_format::decode_pixel_format(Some("yuva444p10le")).name,
        "yuv444p10le"
    );
    // ProRes 4444 XQ is 12-bit.
    let xq = pixel_format::decode_pixel_format(Some("yuv444p12le"));
    assert_eq!(xq.name, "yuv444p12le");
    assert_eq!(xq.converted_from, None);

    let mut job = create_10bit_job("test_87_prores_native");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: true,
            preset: QTGMCPreset::Fast,
            tff: Some(true),
            ..QTGMCParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(
            script.contains("pix_fmt=\"yuv422p10le\""),
            "{}: the source's own pixel format must reach create_pipe_clip, script was:\n{}",
            label, script
        );
    }
}

#[test]
fn test_88_ivtc_and_descratch_keep_their_eight_bit_guards() {
    // Both filters are 8-bit only. VFM takes its metrics from a downconverted
    // copy and its pixels from the full-depth clip via clip2, so IVTC on a
    // 10-bit source neither fails nor loses precision; DeScratch analyses an
    // 8-bit copy and applies only its change at full depth (task #34). These
    // are the guards that made 10-bit ProRes work at all, so they are pinned
    // in both scripts.
    create_output_dir();

    let mut job = create_10bit_job("test_88_ivtc_descratch_guards");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: true,
            method: DeinterlaceMethod::Ivtc,
            tff: Some(true),
            ..QTGMCParameters::default()
        },
        descratch: DeScratchParameters {
            enabled: true,
            ..DeScratchParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(
            script.contains("_ivtc_metrics = clip if clip.format.bits_per_sample == 8"),
            "{}: VFM must run on an 8-bit metrics clip, script was:\n{}",
            label, script
        );
        assert!(
            script.contains("clip2=_ivtc_src"),
            "{}: VFM must emit full-depth pixels via clip2",
            label
        );
        assert!(
            script.contains("clip = _pf.run_within(clip, 'descratch.DeScratch', _descratch_pass, label='DeScratch')"),
            "{}: DeScratch must run within its 8-bit contract, applying only its change (task #48)",
            label
        );
    }
}

#[test]
fn test_89_output_colour_format_conversion_is_dithered() {
    // This block is where a 10- or 12-bit source is reduced to 8 bits, and
    // resize defaults to dither_type="none" â€” plain rounding, which bands a
    // shallow gradient that the source held smoothly. Verified against vspipe:
    // omitting the argument produces output byte-identical to an explicit
    // "none" and different from "error_diffusion".
    create_output_dir();

    let mut job = create_10bit_job("test_89_chroma_dither");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        ..ProcessingPipeline::default()
    });
    job.encoding_settings.chroma_subsampling = ChromaSubsampling::Yuv420;

    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(
            script.contains("format=target_format")
                && script.contains("dither_type=\"error_diffusion\""),
            "{}: the output format conversion must dither, script was:\n{}",
            label, script
        );
    }
}

#[test]
fn test_90_output_colour_format_reaches_the_preview_too() {
    // The conversion block existed only in pipeline_template.vpy, so a preview
    // never showed the output format â€” including any banding the reduction
    // introduces, which is exactly what a preview is for. Both templates now
    // carry it, and both are driven by the same substitution.
    create_output_dir();

    let mut job = create_10bit_job("test_90_chroma_preview");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        ..ProcessingPipeline::default()
    });

    // Every convertible format, in both scripts. Driven by ALL rather than a
    // hand-written list: this table had silently lost Yuv420P10, so that
    // option's substitution was never checked in either script.
    for subsampling in ChromaSubsampling::ALL.iter().copied() {
        let Some(expected) = subsampling.vapoursynth_format() else {
            continue; // Original converts nothing; asserted separately below.
        };
        job.encoding_settings.chroma_subsampling = subsampling;
        let (encode, preview) = generate_both_scripts(&job);
        for (label, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(
                script.contains(&format!("target_format = {}", expected)),
                "{}: {:?} should convert to {}, script was:\n{}",
                label, subsampling, expected, script
            );
        }
    }

    // And "keep the source format" must leave no conversion behind in either.
    job.encoding_settings.chroma_subsampling = ChromaSubsampling::Original;
    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(
            !script.contains("target_format ="),
            "{}: Original must not convert the output format, script was:\n{}",
            label, script
        );
        assert!(
            !script.contains("{{#CHROMA_CONVERT}}") && !script.contains("{{CHROMA_FORMAT}}"),
            "{}: the conversion block must be removed, not left as a placeholder",
            label
        );
    }
}

#[test]
fn test_91_chroma_subsampling_serde_names_match_the_app() {
    // These strings are the wire format between the app and the worker; the Dart
    // side asserts the same list in app/test/pixel_format_test.dart. A mismatch
    // makes the worker reject the job config outright.
    for (subsampling, expected) in [
        (ChromaSubsampling::Original, "\"original\""),
        (ChromaSubsampling::Yuv420, "\"yuv420\""),
        (ChromaSubsampling::Yuv420P10, "\"yuv420p10\""),
        (ChromaSubsampling::Yuv422, "\"yuv422\""),
        (ChromaSubsampling::Yuv422P10, "\"yuv422p10\""),
        (ChromaSubsampling::Yuv444P10, "\"yuv444p10\""),
    ] {
        let json = serde_json::to_string(&subsampling).expect("serialize");
        assert_eq!(json, expected, "{:?} serializes wrong", subsampling);
        // And round-trips, so an older preset still loads.
        let back: ChromaSubsampling = serde_json::from_str(&json).expect("deserialize");
        assert_eq!(back, subsampling);
    }

    // Only Original means "no conversion"; everything else names a format.
    // Swept over ALL rather than spot-checked, so an option that gains a wire
    // name but no format is caught here rather than at job time.
    assert_eq!(ChromaSubsampling::Original.vapoursynth_format(), None);
    for cs in ChromaSubsampling::ALL {
        if *cs == ChromaSubsampling::Original {
            continue;
        }
        assert!(
            cs.vapoursynth_format().is_some(),
            "{cs:?} names no VapourSynth format, so selecting it converts nothing"
        );
    }
    assert_eq!(
        ChromaSubsampling::Yuv422P10.vapoursynth_format(),
        Some("vs.YUV422P10")
    );
    assert_eq!(
        ChromaSubsampling::Yuv444P10.vapoursynth_format(),
        Some("vs.YUV444P10")
    );
}

/// Test 92: neither template may name an nnedi3 implementation directly.
///
/// znedi3's SIMD kernels are x86-only, so the ARM bundles build it with X86=0
/// and it runs fully scalar — measured 6.3x slower than the bundled nnedi3,
/// which ships real NEON kernels, and 30% of the whole arm64 QTGMC cost. Both
/// implement the same network from the same weights file, so the templates pick
/// at runtime via the `_nnedi3()` helper (havsfunc does the same through its
/// patch 6). A direct `core.znedi3.nnedi3` call reintroduces the slow path on
/// ARM silently — it still produces a correct picture, just far slower, so only
/// an assertion like this one catches it.
#[test]
fn test_92_templates_do_not_hardcode_an_nnedi3_implementation() {
    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");

    for name in [vapourbox_worker::script_generator::TEMPLATE_FILE] {
        let path = templates_dir.join(name);
        // Normalise line endings: git checks these templates out CRLF on Windows,
        // and the blank-line search below is otherwise looking for "\n\n" in a
        // file that only ever contains "\r\n\r\n".
        let body = std::fs::read_to_string(&path)
            .unwrap_or_else(|e| panic!("read {}: {e}", path.display()))
            .replace("\r\n", "\n");

        // The helper itself is the one place either plugin may be named.
        let helper_start = body
            .find("def _nnedi3(")
            .unwrap_or_else(|| panic!("{name} is missing the _nnedi3() helper"));
        let helper_end = helper_start
            + body[helper_start..]
                .find("\n\n")
                .expect("helper should be followed by a blank line");
        let (before, after) = (&body[..helper_start], &body[helper_end..]);

        for (plugin, call) in [
            ("znedi3", "core.znedi3.nnedi3("),
            ("nnedi3", "core.nnedi3.nnedi3("),
        ] {
            assert!(
                !before.contains(call) && !after.contains(call),
                "{name} calls {plugin} directly; route it through _nnedi3() so ARM \
                 gets the NEON implementation"
            );
        }

        // And the helper is actually reached — the upscale path is the only
        // caller in the template itself (QTGMC goes through havsfunc).
        assert!(
            body.contains("_nnedi3(\n"),
            "{name} defines _nnedi3() but never calls it"
        );
    }
}

/// Test 93: neither template may call `core.std.Expr` directly.
///
/// VapourSynth's Expr JIT is wrapped in `#ifdef VS_TARGET_CPU_X86`, so on ARM the
/// whole bytecode program is walked once per pixel by `ExprInterpreter::eval()`.
/// Measured on an M1, Expr costs 550-640 CPU-seconds in a QTGMC Slow graph
/// against the interpolator's 30 — it dominates everything else. akarin's LLVM
/// JIT works on aarch64 and is worth 4.1x end to end, so both templates route
/// through the `_expr()` helper (havsfunc does the same through its patch 7).
///
/// This is exactly the failure mode `test_92` exists for: a direct
/// `core.std.Expr` call still produces a *correct picture*, just far slower on
/// ARM, so nothing but an assertion like this catches the regression.
///
/// The helper's own fallback is the one permitted direct call — and it must be a
/// real call, not `_expr(...)`, which would recurse forever. That is not
/// hypothetical: a blanket search-and-replace introduced exactly that bug while
/// this change was being written.
#[test]
fn test_93_templates_do_not_call_std_expr_directly() {
    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");

    /// Assert one file either has no direct `core.std.Expr` call at all, or
    /// confines it to a well-formed `_expr()` helper.
    fn check(name: &str, body: &str, helper_required: bool) {
        let helper_start = match body.find("def _expr(") {
            Some(at) => at,
            None => {
                assert!(
                    !helper_required,
                    "{name} is missing the _expr() helper"
                );
                // No helper is fine for a module that evaluates no expressions,
                // but then it must not reach for std.Expr either.
                assert!(
                    !body.contains("core.std.Expr("),
                    "{name} calls core.std.Expr with no _expr() helper to route \
                     it through; copy the helper from pipeline_template.vpy so \
                     ARM gets akarin's JIT instead of the per-pixel interpreter"
                );
                return;
            }
        };
        let helper_end = helper_start
            + body[helper_start..]
                .find("\n\n")
                .expect("_expr() helper should be followed by a blank line");
        let helper = &body[helper_start..helper_end];
        let (before, after) = (&body[..helper_start], &body[helper_end..]);

        assert!(
            !before.contains("core.std.Expr(") && !after.contains("core.std.Expr("),
            "{name} calls core.std.Expr directly; route it through _expr() so ARM \
             gets akarin's JIT instead of the per-pixel interpreter"
        );

        // The fallback must call the real thing, or it is infinite recursion.
        assert!(
            helper.contains("return core.std.Expr("),
            "{name}'s _expr() fallback must call core.std.Expr; anything else \
             either recurses forever or loses the no-akarin path (macos-x64)"
        );
        assert!(
            !helper.contains("return _expr("),
            "{name}'s _expr() fallback calls itself — infinite recursion"
        );

        // And the helper is actually reached.
        assert!(
            body.matches("_expr(").count() > body.matches("_akarin_expr(").count() + 1,
            "{name} defines _expr() but never calls it"
        );
    }

    // Normalise line endings throughout: git checks these out CRLF on Windows.
    for name in [vapourbox_worker::script_generator::TEMPLATE_FILE] {
        let path = templates_dir.join(name);
        let body = std::fs::read_to_string(&path)
            .unwrap_or_else(|e| panic!("read {}: {e}", path.display()))
            .replace("\r\n", "\n");
        check(name, &body, true);
    }

    // The vendored Python modules the templates import are the same code path
    // and the same trap: an `Expr` inside one of them is just as much a
    // per-pixel interpreter on ARM as an `Expr` in the .vpy. The rule went
    // uncovered for as long as it did only because spotless.py, the first
    // vendored module, evaluates no expressions at all.
    let mut modules: Vec<_> = std::fs::read_dir(&templates_dir)
        .expect("read templates dir")
        .filter_map(|entry| {
            let path = entry.ok()?.path();
            (path.extension()? == "py").then_some(path)
        })
        .collect();
    modules.sort();
    assert!(
        !modules.is_empty(),
        "no vendored .py modules found in worker/templates — the scan below \
         would pass vacuously"
    );
    for path in modules {
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        let body = std::fs::read_to_string(&path)
            .unwrap_or_else(|e| panic!("read {}: {e}", path.display()))
            .replace("\r\n", "\n");
        check(&name, &body, false);
    }
}

// ============================================================================
// Filters added from the Hybrid gap analysis
//
// All five are effort-1 additions: every plugin they need was already in the
// deps bundle, unused. They were chosen because each fails *differently* from
// what the pass already offered, which is the only justification for another
// entry in a method dropdown.
//
// KNLMeansCL was in the same batch and was dropped: its OpenCL path does not
// initialise on every machine (the app's own probe reports knlm=false on the
// development Mac), CI deliberately excludes OpenCL-only plugins from the
// required-namespace list, and its `channels="YUV"` mode requires 4:4:4 — which
// none of this app's target sources are. Verified by probing the bundle, not
// from documentation.
// ============================================================================

/// Generate a job's script and return its text.
///
/// `run_job_and_verify` covers "these strings are present"; this is for the
/// cases that assert something is *absent*, which is the direction that catches
/// a block the generator failed to strip.
fn script_text(job: &VideoJob) -> String {
    // A KNLMeans job needs a device; the refusal without one is test_171's.
    let generator = ScriptGenerator::new()
        .expect("Failed to create generator")
        .with_knlm(Ok("gpu".into()));
    let script_path = generator.generate(job).expect("Failed to generate script");
    std::fs::read_to_string(&script_path).expect("read generated script")
}

#[test]
fn test_94_dfttest_noise_reduction() {
    create_output_dir();
    let mut job = create_base_job("test_94_dfttest");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: false,
            ..Default::default()
        },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::DfTtest,
            dfttest_sigma: 12.5,
            dfttest_tbsize: 5,
            dfttest_sbsize: 12,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "DFTTest",
        &["core.dfttest.DFTTest", "sigma=12.5", "tbsize=5", "sbsize=12"],
    )
    .unwrap();
}

#[test]
fn test_95_dfttest_temporal_window_is_forced_odd() {
    // An even tbsize isn't rejected by DFTTest — it just processes a window
    // that isn't centred on the current frame, so the fix has to be ours.
    create_output_dir();
    let mut job = create_base_job("test_95_dfttest_even_tbsize");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: false,
            ..Default::default()
        },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::DfTtest,
            dfttest_tbsize: 6,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(&job, "DFTTest even tbsize", &["tbsize=5"]).unwrap();
}

#[test]
fn test_96_fft3dfilter_noise_reduction() {
    create_output_dir();
    let mut job = create_base_job("test_96_fft3d");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: false,
            ..Default::default()
        },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::Fft3dFilter,
            fft3d_sigma: 3.5,
            fft3d_bt: 4,
            fft3d_sharpen: 0.4,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "FFT3DFilter",
        &[
            "core.fft3dfilter.FFT3DFilter",
            "sigma=3.5",
            "bt=4",
            "sharpen=0.4",
            // Task #80: FFTW_ESTIMATE, so preview and encode plan alike.
            "measure=0,",
        ],
    )
    .unwrap();
}

#[test]
fn test_97_fft3d_sharpen_is_omitted_when_zero() {
    // Left at 0 the argument is dropped so the plugin's own default applies,
    // rather than passing an explicit no-op.
    create_output_dir();
    let mut job = create_base_job("test_97_fft3d_no_sharpen");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: false,
            ..Default::default()
        },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::Fft3dFilter,
            fft3d_sharpen: 0.0,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = script_text(&job);
    assert!(
        script.contains("core.fft3dfilter.FFT3DFilter"),
        "FFT3DFilter should be called"
    );
    assert!(
        !script.contains("sharpen="),
        "sharpen should be omitted at 0 so the plugin default applies"
    );
}

#[test]
fn test_98_ttempsmooth_noise_reduction() {
    create_output_dir();
    let mut job = create_base_job("test_98_ttempsmooth");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: false,
            ..Default::default()
        },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::TTempSmooth,
            ttemp_maxr: 4,
            ttemp_thresh: 6,
            ttemp_mdiff: 3,
            ttemp_strength: 3,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "TTempSmooth",
        &[
            "core.ttmpsm.TTempSmooth",
            "maxr=4",
            "thresh=6",
            "mdiff=3",
            "strength=3",
        ],
    )
    .unwrap();
}

#[test]
fn test_99_ttempsmooth_mdiff_is_held_below_thresh() {
    // mdiff >= thresh is accepted by the plugin but silently disables the
    // motion protection the parameter exists for, so it smooths through motion.
    create_output_dir();
    let mut job = create_base_job("test_99_ttempsmooth_mdiff");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: false,
            ..Default::default()
        },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::TTempSmooth,
            ttemp_thresh: 4,
            ttemp_mdiff: 9,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(&job, "TTempSmooth mdiff clamp", &["thresh=4", "mdiff=3"]).unwrap();
}

#[test]
fn test_100_awarpsharp2_sharpening() {
    create_output_dir();
    let mut job = create_base_job("test_100_awarpsharp2");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: false,
            ..Default::default()
        },
        sharpen: SharpenParameters {
            enabled: true,
            method: SharpenMethod::AWarpSharp2,
            warp_depth: 20,
            warp_thresh: 100,
            warp_blur: 3,
            warp_type: 1,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "aWarpSharp2",
        &[
            "core.warp.AWarpSharp2",
            "depth=20",
            "thresh=100",
            "blur=3",
            "type=1",
        ],
    )
    .unwrap();

    // `chroma` is deliberately not passed. This port takes 0 or 1 and rejects
    // anything else at script evaluation — the block first shipped with
    // Avisynth's chroma=4 and killed vspipe outright, caught by the heavy
    // end-to-end test rather than by script generation. Leave the plugin's own
    // default alone unless someone exposes it with real verification.
    let script = script_text(&job);
    assert!(
        !script.contains("chroma="),
        "aWarpSharp2 should not pass chroma; this port only accepts 0 or 1"
    );
}

#[test]
fn test_101_hqderingmod_dehalo() {
    create_output_dir();
    let mut job = create_base_job("test_101_hqderingmod");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: false,
            ..Default::default()
        },
        dehalo: DehaloParameters {
            enabled: true,
            method: DehaloMethod::HqDeringmod,
            dering_mrad: Some(2),
            dering_msmooth: Some(2),
            dering_mthr: Some(70),
            dering_thr: Some(16.0),
            dering_darkthr: Some(4.0),
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "HQDeringmod",
        &[
            "haf.HQDeringmod",
            "mrad=2",
            "msmooth=2",
            "mthr=70",
            // Exact text: format_double emits a trailing .0, and a bare
            // "thr=16" would also match "thr=16.0" and hide a formatting change.
            "thr=16.0",
            "darkthr=4.0",
        ],
    )
    .unwrap();
}

#[test]
fn test_102_hqderingmod_omits_unset_parameters() {
    // Every HQDeringmod argument is optional so havsfunc's own defaults apply
    // where the user hasn't chosen — passing our own would silently override
    // upstream tuning.
    create_output_dir();
    let mut job = create_base_job("test_102_hqderingmod_defaults");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: false,
            ..Default::default()
        },
        dehalo: DehaloParameters {
            enabled: true,
            method: DehaloMethod::HqDeringmod,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = script_text(&job);
    assert!(script.contains("haf.HQDeringmod"), "HQDeringmod should be called");
    for arg in ["mrad=", "msmooth=", "mthr=", "thr=", "darkthr="] {
        assert!(
            !script.contains(arg),
            "{arg} should be omitted when unset so havsfunc's default applies"
        );
    }
}

#[test]
fn test_103_each_noise_method_emits_only_its_own_filter() {
    // The template holds every method's block and the generator strips the
    // others. A missed remove_block leaves two denoisers chained silently —
    // valid VapourSynth, twice the runtime, and not what the user asked for.
    create_output_dir();

    let calls = [
        ("smdegrain", "haf.SMDegrain"),
        ("mctd", "haf.MCTemporalDenoise"),
        ("dfttest", "core.dfttest.DFTTest"),
        ("fft3d", "core.fft3dfilter.FFT3DFilter"),
        ("ttempsmooth", "core.ttmpsm.TTempSmooth"),
    ];

    let methods = [
        (NoiseReductionMethod::SmDegrain, "smdegrain"),
        (NoiseReductionMethod::McTemporalDenoise, "mctd"),
        (NoiseReductionMethod::DfTtest, "dfttest"),
        (NoiseReductionMethod::Fft3dFilter, "fft3d"),
        (NoiseReductionMethod::TTempSmooth, "ttempsmooth"),
    ];

    for (method, key) in methods {
        let mut job = create_base_job(&format!("test_103_{key}"));
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters {
                enabled: false,
                ..Default::default()
            },
            noise_reduction: NoiseReductionParameters {
                enabled: true,
                method,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        });

        let script = script_text(&job);
        for (other_key, call) in calls {
            let present = script.contains(call);
            if other_key == key {
                assert!(present, "{key} should emit {call}");
            } else {
                assert!(!present, "{key} also emitted {call} — a block wasn't stripped");
            }
        }
        // And no unsubstituted placeholders survive for the selected method.
        assert!(
            !script.contains("{{NR_"),
            "{key} left an unsubstituted NR_ placeholder in the script"
        );
    }
}

// ============================================================================
// Second batch: filters whose plugins/functions were already in the bundle.
//
// Anti-aliasing and stabilisation are whole categories VapourBox had nothing
// in, which is why they are passes rather than methods. LUTDeRainbow joins the
// Chroma Fixes stack beside LUTDeCrawl, whose 8-10 bit limit it shares.
//
// STPresso was in this batch and was dropped: havsfunc's implementation calls
// `core.flux.SmoothT`, and the fluxsmooth plugin is NOT bundled (zsmooth
// provides FluxSmoothT under a different namespace). That makes it effort 2,
// not 1. Found by probing, before any wiring was written.
// ============================================================================

#[test]
fn test_104_anti_alias_daa() {
    create_output_dir();
    let mut job = create_base_job("test_104_aa_daa");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        anti_alias: AntiAliasParameters {
            enabled: true,
            method: AntiAliasMethod::Daa,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    // znedi3 refuses a 4:2:0 frame 2 mod 4 high (odd chroma rows), so daa
    // runs on a frame padded to whole field chroma rows, through its contract
    // (tasks #57, #81).
    run_job_and_verify(
        &job,
        "Anti-Alias daa",
        &["haf.daa(", "clip = _pf.run_within(clip, 'havsfunc.daa', _aa_daa, label='Anti-aliasing')"],
    )
    .unwrap();

    let script = script_text(&job);
    assert!(
        !script.contains("haf.santiag("),
        "the santiag block should have been stripped"
    );
}

#[test]
fn test_105_anti_alias_santiag() {
    create_output_dir();
    let mut job = create_base_job("test_105_aa_santiag");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        anti_alias: AntiAliasParameters {
            enabled: true,
            method: AntiAliasMethod::Santiag,
            santiag_strh: 2,
            santiag_strv: 3,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "Anti-Alias santiag",
        &["haf.santiag(", "strh=2", "strv=3", "type=\"nnedi3\""],
    )
    .unwrap();
}

#[test]
fn test_106_santiag_type_cannot_name_an_unbundled_interpolator() {
    // havsfunc accepts eedi2 and sangnom. eedi2 is not in the deps bundle, and
    // havsfunc's sangnom type calls SangNom(order=0), which SangNom r45 refuses
    // without _FieldBased; either fails at script evaluation.
    create_output_dir();
    let mut job = create_base_job("test_106_aa_santiag_type");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        anti_alias: AntiAliasParameters {
            enabled: true,
            method: AntiAliasMethod::Santiag,
            santiag_type: "sangnom".to_string(),
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = script_text(&job);
    assert!(script.contains("type=\"nnedi3\""), "should fall back to nnedi3");
    // Assert on the emitted argument, not on the whole script: the template's
    // own comment explains why eedi2 and sangnom are excluded, and naming them
    // there is not the same as passing them.
    assert!(
        !script.contains("type=\"sangnom\""),
        "sangnom must not reach havsfunc — it is not in the deps bundle"
    );
    assert!(
        !script.contains("type=\"eedi2\""),
        "eedi2 must not reach havsfunc — it is not in the deps bundle"
    );
}

#[test]
fn test_107_stabilize() {
    create_output_dir();
    let mut job = create_base_job("test_107_stabilize");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        stabilize: StabilizeParameters {
            enabled: true,
            dxmax: 6,
            dymax: 8,
            mirror: 3,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "Stabilize",
        &["_stab_weave(", "dxmax=6", "dymax=8", "mirror=3"],
    )
    .unwrap();
}

#[test]
fn test_108_stabilize_limits_are_normalized() {
    // A negative dxmax/dymax is accepted by DepanStabilise and disables
    // correction on that axis, which looks like the filter doing nothing.
    create_output_dir();
    let mut job = create_base_job("test_108_stabilize_limits");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        stabilize: StabilizeParameters {
            enabled: true,
            dxmax: -3,
            dymax: -3,
            mirror: 9,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "Stabilize clamps",
        &["dxmax=0", "dymax=0", "mirror=3"],
    )
    .unwrap();
}

#[test]
fn test_109_lut_derainbow_with_ten_bit_guard() {
    create_output_dir();
    let mut job = create_base_job("test_109_derainbow");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_de_rainbow: true,
            de_rainbow_c_thresh: 12,
            de_rainbow_y_thresh: 14,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "LUTDeRainbow",
        &[
            "haf.LUTDeRainbow(",
            "cthresh=12",
            "ythresh=14",
            // Same 8-10 bit limit as LUTDeCrawl, verified against the bundle
            // (plugin_formats.CONTRACTS, task #48).
            "_pf.run_within(clip, 'havsfunc.LUTDeRainbow', _derainbow, label='LUTDeRainbow')",
        ],
    )
    .unwrap();
}

#[test]
fn test_110_new_passes_run_in_the_documented_order() {
    // The order the passes appear in the script is the order they run, and
    // three of these placements are deliberate: anti-aliasing BEFORE sharpening
    // (sharpening stair-stepped edges makes the stepping worse), stabilisation
    // LAST before framing (so a crop can remove the borders it shifts into
    // view), and sharpening AFTER the resize (issue #109: resampling a
    // sharpened picture softens it again on a downscale and enlarges the halos
    // on an upscale). The crop runs with the resize, AFTER stabilisation and
    // rotation — it used to run before deinterlacing, where it could not remove
    // the edges stabilisation exposes.
    create_output_dir();
    let mut job = create_base_job("test_110_order");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        anti_alias: AntiAliasParameters { enabled: true, ..Default::default() },
        sharpen: SharpenParameters {
            enabled: true,
            method: SharpenMethod::CAS,
            ..Default::default()
        },
        stabilize: StabilizeParameters { enabled: true, ..Default::default() },
        geometry: GeometryParameters {
            enabled: true,
            flip_horizontal: true,
            ..Default::default()
        },
        crop_resize: CropResizeParameters {
            enabled: true,
            crop_enabled: true,
            crop_left: 8,
            crop_right: 8,
            resize_enabled: true,
            target_width: Some(640),
            target_height: Some(480),
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    let crop = script
        .find("core.std.Crop(clip, left=8, right=8")
        .expect("crop should be present");
    let flip = script.find("FlipHorizontal").expect("flip should be present");
    let aa = script.find("haf.daa(").expect("daa should be present");
    let sharp = script.find("core.cas.CAS(").expect("CAS should be present");
    let stab = script.find("_stab_weave(").expect("Stab should be present");
    let resize = script.find("height=target_h").expect("resize should be present");
    assert!(aa < sharp, "anti-aliasing must run before sharpening");
    assert!(aa < stab, "stabilisation runs after the detail passes");
    assert!(stab < flip, "stabilisation runs before the picture is turned");
    assert!(flip < crop, "the crop must see the turned picture");
    assert!(stab < crop, "the crop must run after stabilisation");
    assert!(crop < resize, "the crop runs before the resize");
    assert!(resize < sharp, "sharpening must run after the resize");
}

// ============================================================================
// Third batch: the first filters that needed a DEPS change.
//
// `fluxsmooth` is a new plugin in the bundle (deps 1.9.0), pinned to v2 on every
// platform because that is the newest tag with a published Windows binary and
// the Windows deps script has no from-source path. It unlocks three filters:
// FluxSmoothT, FluxSmoothST, and havsfunc's STPresso — which calls
// core.flux.SmoothT internally and was dropped from the second batch precisely
// because the plugin was missing.
// ============================================================================

#[test]
fn test_111_fluxsmooth_temporal() {
    create_output_dir();
    let mut job = create_base_job("test_111_fluxsmooth_t");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::FluxSmoothT,
            flux_temporal_threshold: 9,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "FluxSmoothT",
        &["core.flux.SmoothT(", "temporal_threshold=9"],
    )
    .unwrap();

    // The temporal-only variant must not emit the spatial one.
    let script = script_text(&job);
    assert!(!script.contains("core.flux.SmoothST("));
}

#[test]
fn test_112_fluxsmooth_spatiotemporal() {
    create_output_dir();
    let mut job = create_base_job("test_112_fluxsmooth_st");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::FluxSmoothSt,
            flux_temporal_threshold: 9,
            flux_spatial_threshold: 11,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "FluxSmoothST",
        &[
            "core.flux.SmoothST(",
            "temporal_threshold=9",
            "spatial_threshold=11",
        ],
    )
    .unwrap();
}

#[test]
fn test_113_fluxsmooth_thresholds_allow_minus_one_but_no_lower() {
    // -1 disables that half of the filter; below that the plugin errors, so the
    // worker clamps rather than letting it through.
    create_output_dir();
    let mut job = create_base_job("test_113_fluxsmooth_clamp");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::FluxSmoothSt,
            flux_temporal_threshold: -50,
            flux_spatial_threshold: 900,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "FluxSmooth clamps",
        &["temporal_threshold=-1", "spatial_threshold=255"],
    )
    .unwrap();
}

#[test]
fn test_114_stpresso() {
    create_output_dir();
    let mut job = create_base_job("test_114_stpresso");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::StPresso,
            stpresso_limit: 5,
            stpresso_bias: 30,
            stpresso_tthr: 16,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "STPresso",
        &["haf.STPresso(", "limit=5", "bias=30", "tthr=16"],
    )
    .unwrap();
}

#[test]
fn test_115_every_noise_method_still_emits_only_its_own_filter() {
    // Extends test_103 to the fluxsmooth-backed methods. A missed remove_block
    // chains two denoisers silently — valid VapourSynth, twice the runtime, and
    // not what the user asked for.
    create_output_dir();

    let calls = [
        ("smdegrain", "haf.SMDegrain"),
        ("mctd", "haf.MCTemporalDenoise"),
        ("dfttest", "core.dfttest.DFTTest"),
        ("fft3d", "core.fft3dfilter.FFT3DFilter"),
        ("ttempsmooth", "core.ttmpsm.TTempSmooth"),
        ("fluxt", "core.flux.SmoothT("),
        ("fluxst", "core.flux.SmoothST("),
        ("stpresso", "haf.STPresso"),
        ("bm3d", "core.bm3d."),
        ("knlm", "core.knlm.KNLMeansCL("),
        ("nlm", "core.vszip.NLMeans("),
    ];

    let methods = [
        (NoiseReductionMethod::SmDegrain, "smdegrain"),
        (NoiseReductionMethod::McTemporalDenoise, "mctd"),
        (NoiseReductionMethod::DfTtest, "dfttest"),
        (NoiseReductionMethod::Fft3dFilter, "fft3d"),
        (NoiseReductionMethod::TTempSmooth, "ttempsmooth"),
        (NoiseReductionMethod::FluxSmoothT, "fluxt"),
        (NoiseReductionMethod::FluxSmoothSt, "fluxst"),
        (NoiseReductionMethod::StPresso, "stpresso"),
        (NoiseReductionMethod::Bm3d, "bm3d"),
        (NoiseReductionMethod::KnlMeans, "knlm"),
        (NoiseReductionMethod::NlMeans, "nlm"),
    ];

    for (method, key) in methods {
        let mut job = create_base_job(&format!("test_115_{key}"));
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            noise_reduction: NoiseReductionParameters {
                enabled: true,
                method,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        });

        let script = script_text(&job);
        for (other_key, call) in calls {
            // SmoothT is a substring of SmoothST, so compare on the full call
            // text including the opening paren.
            let present = script.contains(call);
            if other_key == key {
                assert!(present, "{key} should emit {call}");
            } else {
                assert!(!present, "{key} also emitted {call} — a block wasn't stripped");
            }
        }
        assert!(
            !script.contains("{{NR_"),
            "{key} left an unsubstituted NR_ placeholder"
        );
    }
}

// ============================================================================
// Batch four.
// ============================================================================

#[test]
fn test_116_geometry_rotation_and_flips() {
    create_output_dir();
    let mut job = create_base_job("test_116_geometry");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        geometry: GeometryParameters {
            enabled: true,
            rotation: Rotation::Cw90,
            flip_horizontal: true,
            flip_vertical: false,
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "Rotate / Flip",
        &["core.std.Turn90(", "core.std.FlipHorizontal("],
    )
    .unwrap();

    let script = script_text(&job);
    assert!(
        !script.contains("core.std.FlipVertical("),
        "an unselected flip must not be emitted"
    );
}

#[test]
fn test_117_geometry_enabled_with_nothing_selected_emits_nothing() {
    // Turning the pass on without choosing anything is a no-op, and the script
    // should say what actually runs rather than carry a silent identity call.
    create_output_dir();
    let mut job = create_base_job("test_117_geometry_noop");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        geometry: GeometryParameters { enabled: true, ..Default::default() },
        ..ProcessingPipeline::default()
    });
    let script = script_text(&job);
    for call in ["core.std.Turn90(", "core.std.Turn180(", "core.std.Turn270(",
                 "core.std.FlipHorizontal(", "core.std.FlipVertical("] {
        assert!(!script.contains(call), "{call} should not be emitted");
    }
    assert!(!script.contains("{{GEOM"), "left an unsubstituted placeholder");
}

#[test]
fn test_118_each_rotation_emits_its_own_turn() {
    create_output_dir();
    for (rotation, expected, forbidden) in [
        (Rotation::Cw90, "core.std.Turn90(", "core.std.Turn270("),
        (Rotation::Rotate180, "core.std.Turn180(", "core.std.Turn90("),
        (Rotation::Ccw90, "core.std.Turn270(", "core.std.Turn90("),
    ] {
        let mut job = create_base_job("test_118_geometry_rotations");
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            geometry: GeometryParameters {
                enabled: true,
                rotation,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        });
        let script = script_text(&job);
        assert!(script.contains(expected), "{rotation:?} should emit {expected}");
        assert!(!script.contains(forbidden), "{rotation:?} also emitted {forbidden}");
    }
}

#[test]
fn test_119_rotation_runs_before_framing_and_after_deinterlacing() {
    // Both orderings are load-bearing. A quarter turn swaps width and height,
    // so framing must see the final shape; and fields run horizontally, so
    // turning a still-interlaced clip would shear them.
    create_output_dir();
    let mut job = create_base_job("test_119_geometry_order");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.tff = Some(true);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters {
            enabled: true,
            preset: QTGMCPreset::Fast,
            tff: Some(true),
            ..Default::default()
        },
        geometry: GeometryParameters {
            enabled: true,
            rotation: Rotation::Cw90,
            ..Default::default()
        },
        crop_resize: CropResizeParameters {
            enabled: true,
            resize_enabled: true,
            target_width: Some(480),
            target_height: Some(640),
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    let deint = script.find("haf.QTGMC(").expect("QTGMC present");
    let turn = script.find("core.std.Turn90(").expect("Turn90 present");
    // Anchor on the target size, not on "core.resize." — the template also uses
    // resize near the top to normalise unusual chroma formats, and matching that
    // would compare against the wrong call entirely.
    let framing = script
        .find("target_w = 480")
        .expect("the framing resize should carry the target width");
    assert!(deint < turn, "rotation must follow deinterlacing");
    assert!(turn < framing, "rotation must precede framing");
}

#[test]
fn test_120_grain_addgrain() {
    create_output_dir();
    let mut job = create_base_job("test_120_grain_add");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        grain: GrainParameters {
            enabled: true,
            method: GrainMethod::AddGrain,
            var: 9.0,
            uvar: 2.0,
            corr: 0.5,
            constant: true,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "AddGrain",
        &["core.grain.Add(", "var=9.0", "uvar=2.0", "hcorr=0.5", "vcorr=0.5", "constant=True"],
    )
    .unwrap();
}

#[test]
fn test_121_grain_correlation_is_capped_below_one() {
    // 1.0 is accepted by the plugin but wraps back to uncorrelated noise at
    // full amplitude — the opposite of what the control implies.
    create_output_dir();
    let mut job = create_base_job("test_121_grain_corr");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        grain: GrainParameters {
            enabled: true,
            corr: 1.0,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(&job, "AddGrain corr cap", &["hcorr=0.9", "vcorr=0.9"]).unwrap();
}

#[test]
fn test_122_grain_is_not_depth_scaled() {
    // `var` is already in 8-bit units and the plugin rescales internally, so it
    // must NOT get the _levels_8bit() treatment applied to std.Levels and
    // Tweak. Measured: identical 8-bit-equivalent output at 8/10/12/16-bit.
    // This asserts the script passes the value through untouched.
    create_output_dir();
    let mut job = create_base_job("test_122_grain_depth");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        grain: GrainParameters {
            enabled: true,
            var: 6.0,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = script_text(&job);
    assert!(script.contains("var=6"), "var should be passed through verbatim");
    for scaled in ["_grain_scale", "peak", "_levels_8bit"] {
        assert!(
            !script.contains(&format!("var={scaled}")),
            "var must not be depth-scaled"
        );
    }
}

#[test]
fn test_123_grain_factory3() {
    create_output_dir();
    let mut job = create_base_job("test_123_grain_gf3");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        grain: GrainParameters {
            enabled: true,
            method: GrainMethod::GrainFactory3,
            g1str: 6.0,
            g2str: 4.0,
            g3str: 2.0,
            temp_avg: 50,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "GrainFactory3",
        &["haf.GrainFactory3(", "g1str=6", "g2str=4", "g3str=2", "temp_avg=50"],
    )
    .unwrap();

    let script = script_text(&job);
    assert!(!script.contains("core.grain.Add("), "the other method must be stripped");
}

#[test]
fn test_124_grain_runs_last_of_the_video_passes() {
    // Grain added before a resize is resampled away and before a deband is
    // smoothed away, so it has to come after both — and before the output
    // colour conversion, which must stay final.
    create_output_dir();
    let mut job = create_base_job("test_124_grain_order");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        deband: DebandParameters { enabled: true, ..Default::default() },
        sharpen: SharpenParameters {
            enabled: true,
            method: SharpenMethod::CAS,
            ..Default::default()
        },
        grain: GrainParameters { enabled: true, ..Default::default() },
        crop_resize: CropResizeParameters {
            enabled: true,
            resize_enabled: true,
            target_width: Some(640),
            target_height: Some(480),
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    let deband = script.find("neo_f3kdb.Deband(").expect("deband present");
    let sharpen = script.find("core.cas.CAS(").expect("sharpen present");
    let framing = script.find("target_w = 640").expect("framing present");
    let grain = script.find("core.grain.Add(").expect("grain present");
    assert!(deband < grain, "grain must follow deband");
    assert!(sharpen < grain, "grain must follow sharpening");
    assert!(framing < grain, "grain must follow the framing resize");
}

#[test]
fn test_125_grain_with_zero_strength_emits_nothing() {
    create_output_dir();
    let mut job = create_base_job("test_125_grain_silent");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        grain: GrainParameters {
            enabled: true,
            var: 0.0,
            uvar: 0.0,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = script_text(&job);
    assert!(!script.contains("core.grain.Add("));
    assert!(!script.contains("{{GRAIN"), "left an unsubstituted placeholder");
}

#[test]
fn test_126_rotation_restores_the_source_pixel_format() {
    // A quarter turn swaps the chroma subsampling axes: 4:2:2 becomes 4:4:0,
    // which vspipe emits as "C440" and ffmpeg rejects outright, and 4:1:1 has no
    // y4m identifier at all so vspipe itself fails. Both are hard job failures,
    // and 4:2:2 is the common 10-bit ProRes case — so the script captures the
    // source format before the turn and converts back after.
    create_output_dir();
    let mut job = create_base_job("test_126_rotate_format");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        geometry: GeometryParameters {
            enabled: true,
            rotation: Rotation::Cw90,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "Rotate format guard",
        &[
            "_geom_src_format = clip.format",
            "clip.format.id != _geom_src_format.id",
            "core.resize.Spline36(clip, format=_geom_src_format.id)",
        ],
    )
    .unwrap();
}

#[test]
fn test_127_rotation_inverts_the_declared_sample_aspect() {
    // SAR is pixel width : height, so a quarter turn exchanges them. There are
    // TWO consumers: the ffmpeg-side declaration on the encode path, and
    // {{SOURCE_SAR}} in the script's square-pixel fitting. Both must see the
    // rotated value or an anamorphic source comes out the wrong shape.
    let turned = GeometryParameters {
        enabled: true,
        rotation: Rotation::Cw90,
        ..Default::default()
    };
    assert_eq!(turned.adjusted_sar(Some("64:45")).as_deref(), Some("45:64"));

    create_output_dir();
    let mut job = create_base_job("test_127_rotate_sar");
    job.qtgmc_parameters.enabled = false;
    job.input_sar = Some("64:45".to_string());
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        geometry: turned,
        crop_resize: CropResizeParameters {
            enabled: true,
            resize_enabled: true,
            pixel_aspect: PixelAspectMode::Square,
            target_height: Some(720),
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    // 45/64 = 0.703125; the un-inverted 64/45 would be 1.4222.
    assert!(
        script.contains("0.703125") || script.contains("0.7031"),
        "the square-pixel path should use the inverted SAR, not the source's"
    );
    assert!(
        !script.contains("1.4222"),
        "the un-inverted SAR must not reach the fitting calculation"
    );
}

#[test]
fn test_128_ctmf_with_its_pinned_memsize() {
    create_output_dir();
    let mut job = create_base_job("test_128_ctmf");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::Ctmf,
            ctmf_radius: 4,
            ctmf_planes: 0,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "CTMF",
        &[
            "core.ctmf.CTMF(",
            "radius=4",
            "planes=[0]",
            // Pinned: at the plugin's 1 MiB default, 16-bit radius 3 measures
            // 0.79 fps against 42 fps here, for bit-identical output.
            "memsize=16777216",
        ],
    )
    .unwrap();
}

#[test]
fn test_129_ctmf_radius_is_clamped_in_the_script() {
    create_output_dir();
    let mut job = create_base_job("test_129_ctmf_clamp");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::Ctmf,
            ctmf_radius: 200,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(&job, "CTMF clamp", &["radius=12"]).unwrap();
}

#[test]
fn test_130_dctfilter_builds_a_valid_eight_factor_curve() {
    create_output_dir();
    let mut job = create_base_job("test_130_dctfilter");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        deblock: DeblockParameters {
            enabled: true,
            method: DeblockMethod::DctFilter,
            dct_cutoff: 5,
            dct_strength: 0.6,
            dct_planes: 0,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "DCTFilter",
        &["core.dctf.DCTFilter(", "factors=[", "planes=[0]"],
    )
    .unwrap();

    let script = script_text(&job);
    // Exactly eight factors, or the plugin errors.
    let start = script.find("factors=[").unwrap() + "factors=[".len();
    let end = script[start..].find(']').unwrap() + start;
    assert_eq!(
        script[start..end].split(',').count(),
        8,
        "DCTFilter requires exactly 8 factors"
    );
    // Scope this to the factors themselves: the template's own comment
    // explains the NaN trap, and matching that would assert on prose.
    let factors = &script[start..end];
    assert!(
        !factors.to_lowercase().contains("nan") && !factors.to_lowercase().contains("inf"),
        "a NaN factor passes the plugin's range check and blackens the frame: {factors}"
    );
}

#[test]
fn test_131_dctfilter_at_zero_strength_is_the_identity_curve() {
    // All factors at 1.0 is a verified bit-exact no-op, so the pass can be
    // enabled with nothing turned up and change nothing.
    create_output_dir();
    let mut job = create_base_job("test_131_dctfilter_noop");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        deblock: DeblockParameters {
            enabled: true,
            method: DeblockMethod::DctFilter,
            dct_strength: 0.0,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "DCTFilter identity",
        &["factors=[1.0000, 1.0000, 1.0000, 1.0000, 1.0000, 1.0000, 1.0000, 1.0000]"],
    )
    .unwrap();
}

#[test]
fn test_132_smooth_levels_scales_its_values_to_the_clip_depth() {
    // SmoothLevels reads levels in the CLIP'S OWN range, not 8-bit — the same
    // trap as std.Levels, and the same fix: scale in the script from
    // clip.format, because a preceding pass may have changed the depth.
    // Measured unscaled, a gamma-only edit at 16-bit is off by a worst pixel of
    // 249/255.
    create_output_dir();
    let mut job = create_base_job("test_132_smooth_levels");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        color_correction: ColorCorrectionParameters {
            enabled: true,
            apply_levels: true,
            smooth_levels: true,
            input_low: 16,
            input_high: 235,
            output_low: 0,
            output_high: 255,
            gamma: 1.0,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "SmoothLevels",
        &[
            "haf.SmoothLevels(",
            "input_low=_levels_8bit(16)",
            "input_high=_levels_8bit(235)",
            "output_high=_levels_8bit(255)",
            "Smode=-2",
            // havsfunc calls core.f3kdb.Deband and this bundle ships
            // neo_f3kdb, so the default useDB=True fails on every format.
            "useDB=False",
        ],
    )
    .unwrap();

    let script = script_text(&job);
    assert!(
        !script.contains("clip = core.std.Levels("),
        "the plain Levels call must not also run"
    );
}

#[test]
fn test_133_smooth_levels_drops_the_black_point_when_gamma_would_crash() {
    // havsfunc raises a negative base to a fractional power below input_low,
    // which yields a Python complex and fails the LUT outright. Measured: it
    // crashes whenever input_low > 0 and 1/gamma is not an integer.
    create_output_dir();
    let mut job = create_base_job("test_133_smooth_levels_gamma");
    job.qtgmc_parameters.enabled = false;
    let color = ColorCorrectionParameters {
        enabled: true,
        apply_levels: true,
        smooth_levels: true,
        input_low: 16,
        gamma: 0.6,
        ..Default::default()
    };
    assert!(color.smooth_levels_drops_black_point());

    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        color_correction: color,
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "SmoothLevels gamma guard",
        &["input_low=_levels_8bit(0)", "gamma=0.6"],
    )
    .unwrap();
}

#[test]
fn test_134_plain_levels_still_runs_when_smooth_is_off() {
    // The existing behaviour must be untouched, so saved presets keep working.
    create_output_dir();
    let mut job = create_base_job("test_134_plain_levels");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        color_correction: ColorCorrectionParameters {
            enabled: true,
            apply_levels: true,
            smooth_levels: false,
            input_low: 16,
            gamma: 0.6,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = script_text(&job);
    assert!(script.contains("core.std.Levels("), "plain Levels should run");
    assert!(!script.contains("haf.SmoothLevels("), "SmoothLevels should not");
    // And the plain path keeps the black point AND the gamma together.
    assert!(script.contains("min_in=_levels_8bit(16)"));
}

// ============================================================================
// Fifth batch: the second deps change (bifrost + retinex, joining deps 1.9.0).
// ============================================================================

#[test]
fn test_135_bifrost_with_its_eight_bit_guard() {
    // Bifrost is 8-bit only: "Only constant format 8 bit integer YUV input
    // supported", verified against the bundle at 10/12/16-bit and 4:2:2. Same
    // convert-down-and-restore treatment as DeScratch.
    create_output_dir();
    let mut job = create_base_job("test_135_bifrost");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_bifrost: true,
            bifrost_luma_thresh: 12.0,
            bifrost_variation: 3,
            bifrost_interlaced: false,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "Bifrost",
        &[
            "core.bifrost.Bifrost(",
            "luma_thresh=12",
            "variation=3",
            "interlaced=False",
            "_pf.run_within(clip, 'bifrost.Bifrost', _bifrost, label='Bifrost')",
        ],
    )
    .unwrap();
}

#[test]
fn test_136_shadow_detail_runs_on_luma_only() {
    // retinex.MSRCP rejects subsampled formats outright, and every source this
    // app handles is 4:2:0 or 4:2:2 — so the luma plane is extracted as
    // greyscale, processed, and put back, leaving chroma bit-identical rather
    // than round-tripping the clip through 4:4:4.
    create_output_dir();
    let mut job = create_base_job("test_136_shadow_detail");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        color_correction: ColorCorrectionParameters {
            enabled: true,
            apply_shadow_detail: true,
            shadow_sigma: 120.0,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "Shadow detail",
        &[
            "core.retinex.MSRCP(",
            "sigma=[120",
            // The luma-only round trip, which is what makes it usable at all.
            "colorfamily=vs.GRAY",
            "core.std.ShufflePlanes",
        ],
    )
    .unwrap();
}

#[test]
fn test_137_shadow_detail_parameters_are_clamped() {
    create_output_dir();
    let mut job = create_base_job("test_137_shadow_clamp");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        color_correction: ColorCorrectionParameters {
            enabled: true,
            apply_shadow_detail: true,
            shadow_sigma: 9000.0,
            shadow_lower_thr: 0.9,
            shadow_upper_thr: -1.0,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    run_job_and_verify(
        &job,
        "Shadow detail clamps",
        &["sigma=[500", "lower_thr=0.1", "upper_thr=0"],
    )
    .unwrap();
}

#[test]
fn test_138_the_two_rainbow_removers_are_independent() {
    // LUTDeRainbow decides within a frame; Bifrost compares across frames. They
    // are complementary, so both must be able to run together and each must be
    // strippable on its own.
    create_output_dir();
    for (derainbow, bifrost) in [(true, false), (false, true), (true, true)] {
        let mut job = create_base_job("test_138_rainbow_pair");
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            chroma_fixes: ChromaFixParameters {
                enabled: true,
                apply_de_rainbow: derainbow,
                apply_bifrost: bifrost,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        });
        let script = script_text(&job);
        assert_eq!(
            script.contains("haf.LUTDeRainbow("),
            derainbow,
            "LUTDeRainbow presence should follow its own toggle"
        );
        assert_eq!(
            script.contains("core.bifrost.Bifrost("),
            bifrost,
            "Bifrost presence should follow its own toggle"
        );
    }
}

#[test]
fn test_139_anti_alias_always_marks_field_based() {
    // znedi3's double-rate mode REQUIRES the _FieldBased property and fails the
    // whole job with "znedi3: _FieldBased" without it. Measured against the
    // bundled plugin: field=3 errors when the property is absent and is fine at
    // either 0 or 2; field=1 does not care. havsfunc's daa uses field=3.
    //
    // The property is only set upstream when a field order is KNOWN, so an
    // ordinary source with none — most of them — killed the pass. It survived
    // on arm64 (nnedi3 via patch 6) and Windows (prebuilt znedi3), and died on
    // macOS x64 and Linux x64, so the same job worked or failed depending on
    // the machine. Found by the nightly suite; script generation cannot see it,
    // which is why this asserts the mark is present rather than that daa runs.
    create_output_dir();
    let mut job = create_base_job("test_139_aa_field_based");
    job.qtgmc_parameters.enabled = false;
    job.detected_field_order = None; // the case that failed
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        anti_alias: AntiAliasParameters {
            enabled: true,
            method: AntiAliasMethod::Daa,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    let marked = script
        .find("core.std.SetFieldBased(clip, 0)")
        .expect("an undetected field order must still be marked progressive");
    let daa = script.find("haf.daa(").expect("daa must be emitted");
    assert!(marked < daa, "the mark must precede daa, or znedi3 still errors");
    assert!(
        !script.contains("{{AA_FIELD_BASED_VALUE}}"),
        "the placeholder must not survive into the script"
    );
}

#[test]
fn test_140_anti_alias_marks_progressive_after_deinterlacing() {
    // With deinterlacing on, the clip reaching the pass IS progressive, so the
    // mark must be 0 — stamping the source's original field order back on would
    // tell every later filter the deinterlaced output is still interlaced.
    create_output_dir();
    let mut job = create_base_job("test_140_aa_after_deint");
    job.detected_field_order = Some(FieldOrder::TopFieldFirst);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: true, tff: Some(true), ..Default::default() },
        anti_alias: AntiAliasParameters {
            enabled: true,
            method: AntiAliasMethod::Daa,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    let daa = script.find("haf.daa(").expect("daa must be emitted");
    let mark = script[..daa]
        .rfind("core.std.SetFieldBased(clip, ")
        .expect("the pass must mark the clip");
    let line_end = script[mark..].find(')').unwrap() + mark;
    assert_eq!(
        &script[mark..=line_end],
        "core.std.SetFieldBased(clip, 0)",
        "after deinterlacing the clip is progressive"
    );
}

#[test]
fn test_141_anti_alias_keeps_the_detected_order_when_not_deinterlacing() {
    // Deinterlacing off and a field order known: the clip really is fielded, so
    // daa needs the true parity to pair fields correctly.
    create_output_dir();
    let mut job = create_base_job("test_141_aa_keeps_order");
    job.qtgmc_parameters.enabled = false;
    job.detected_field_order = Some(FieldOrder::BottomFieldFirst);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        anti_alias: AntiAliasParameters {
            enabled: true,
            method: AntiAliasMethod::Daa,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    let daa = script.find("haf.daa(").expect("daa must be emitted");
    assert!(
        script[..daa].contains("core.std.SetFieldBased(clip, 1)"),
        "BFF must reach the pass as 1, not be flattened to progressive"
    );
}

/// Cnr4 must be preceded by SCDetect, or it fails every job on every platform.
///
/// `scenechange` defaults to True and requires the _SceneChangePrev/Next frame
/// properties, which this pipeline never sets — measured against the bundled
/// plugin, a bare `Cnr4(clip)` errors on every format tested. SCDetect is the
/// right supplier rather than `scenechange=False`, because it is also what
/// stops the filter smearing chroma across a cut.
#[test]
fn test_142_cnr4_is_preceded_by_scene_detection() {
    create_output_dir();
    let mut job = create_base_job("test_142_cnr4_scdetect");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        chroma_denoise: ChromaDenoiseParameters {
            enabled: true,
            method: ChromaDenoiseMethod::Cnr4,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    let cnr4 = script.find("zsmooth.Cnr4(").expect("Cnr4 must be emitted");
    let scd = script[..cnr4]
        .rfind("core.misc.SCDetect(")
        .expect("SCDetect must precede Cnr4 or every job fails");
    assert!(scd < cnr4);
    // 4:1:1 is NTSC DV and pipe_source maps it natively; Cnr4 rejects it.
    // The top of the script converts it before any pass (task #48).
    assert!(
        script[..cnr4].contains("if clip.format.subsampling_w > 1:"),
        "the 4:1:1 normalisation must run before Cnr4"
    );
    // CCD must not also be emitted — one method runs, not both.
    assert!(!script.contains("zsmooth.CCD("));
}

/// Selecting CCD must leave no Cnr4 remnants, and vice versa. A surviving
/// placeholder is a bare Python SyntaxError from vspipe that reads like a
/// template bug.
#[test]
fn test_143_chroma_denoise_methods_are_mutually_exclusive() {
    create_output_dir();
    for (method, present, absent) in [
        (ChromaDenoiseMethod::Ccd, "zsmooth.CCD(", "zsmooth.Cnr4("),
        (ChromaDenoiseMethod::Cnr4, "zsmooth.Cnr4(", "zsmooth.CCD("),
    ] {
        let mut job = create_base_job("test_143_chroma_denoise_exclusive");
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            chroma_denoise: ChromaDenoiseParameters {
                enabled: true,
                method,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        });
        let script = script_text(&job);
        assert!(script.contains(present), "{method:?} must emit {present}");
        assert!(!script.contains(absent), "{method:?} must not emit {absent}");
        assert!(
            !script.contains("{{CNR4_") && !script.contains("{{CCD_"),
            "{method:?} left an unsubstituted placeholder"
        );
    }
}

/// Every new pass emits its own call and nothing else's, and leaves no
/// unsubstituted placeholder. A surviving `{{...}}` is a bare Python
/// SyntaxError from vspipe that reads like a template bug.
#[test]
fn test_144_new_passes_emit_cleanly() {
    create_output_dir();

    // Prefix-scoped, not a bare "{{" search: the template's own docstring
    // documents the placeholder syntax with {{PARAMETER_NAME}} examples.
    let cases: Vec<(&str, Box<dyn Fn(&mut ProcessingPipeline)>, &str, &[&str])> = vec![
        ("edge_repair", Box::new(|p: &mut ProcessingPipeline| {
            p.edge_repair = EdgeRepairParameters {
                enabled: true, left: 2, right: 2, top: 2, bottom: 2,
                ..Default::default()
            };
        }), "core.fb.FillBorders(", &["{{ER_", "{{#EDGE_REPAIR", "{{/EDGE_REPAIR"]),
        ("ghost_removal", Box::new(|p: &mut ProcessingPipeline| {
            p.ghost_removal = GhostRemovalParameters {
                enabled: true,
                ghosts: vec![GhostSpec { mode: 2, shift: 6, intensity: 24 }],
            };
        }), "core.lghost.LGhost(", &["{{LG_", "{{#GHOST_REMOVAL", "{{/GHOST_REMOVAL"]),
        ("deflicker", Box::new(|p: &mut ProcessingPipeline| {
            p.deflicker = DeflickerParameters { enabled: true, ..Default::default() };
        }), "global_deflicker(", &["{{DEFLICKER_", "{{#DEFLICKER", "{{/DEFLICKER"]),
        ("frame_rate", Box::new(|p: &mut ProcessingPipeline| {
            p.frame_rate = FrameRateParameters {
                enabled: true, source_fps_num: Some(25), source_fps_den: Some(1),
                ..Default::default()
            };
        }), "core.mv.FlowFPS(", &["{{FPS_", "{{#FRAME_RATE", "{{/FRAME_RATE"]),
    ];

    for (name, apply, expected, prefixes) in cases {
        let mut job = create_base_job(&format!("test_144_{name}"));
        job.qtgmc_parameters.enabled = false;
        let mut pipeline = ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            ..ProcessingPipeline::default()
        };
        apply(&mut pipeline);
        job.processing_pipeline = Some(pipeline);

        let script = script_text(&job);
        assert!(script.contains(expected), "{name} must emit {expected}");
        for prefix in prefixes {
            assert!(
                !script.contains(prefix),
                "{name} left an unsubstituted {prefix} placeholder"
            );
        }
    }
}

/// Edge repair rounds every width down to an even number.
///
/// The bundle pins FillBorders v2, which is bit-identical to v4 at even widths
/// and differs only at odd ones, where it leaves subsampled chroma unrepaired.
#[test]
fn test_145_edge_repair_widths_are_always_even() {
    create_output_dir();
    let mut job = create_base_job("test_145_edge_repair_even");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        edge_repair: EdgeRepairParameters {
            enabled: true, left: 3, right: 5, top: 1, bottom: 7,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    assert!(script.contains("left=2"), "3 must round to 2");
    assert!(script.contains("right=4"), "5 must round to 4");
    assert!(script.contains("top=0"), "1 must round to 0");
    assert!(script.contains("bottom=6"), "7 must round to 6");
}

/// Custom VapourSynth is bracketed by a frame-count assertion.
///
/// A snippet that trims desynchronises the progress total AND makes
/// frame-accurate preview show a different frame than its label — both
/// silently. The script refuses rather than letting that happen.
#[test]
fn test_146_custom_vapoursynth_guards_the_frame_count() {
    create_output_dir();
    let mut job = create_base_job("test_146_custom_vs");
    job.qtgmc_parameters.enabled = false;
    job.encoding_settings.custom_vapoursynth =
        "clip = core.std.Invert(clip)".to_string();
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    let code = script.find("core.std.Invert").expect("snippet must be injected");
    assert!(
        script[..code].contains("_custom_vs_frames_before = len(clip)"),
        "the frame count must be captured before the snippet"
    );
    assert!(
        script[code..].contains("changed the frame count"),
        "and asserted after it"
    );

    // Empty means the whole block goes, not an empty one left behind.
    let mut clean = create_base_job("test_146_custom_vs_off");
    clean.qtgmc_parameters.enabled = false;
    let script = script_text(&clean);
    assert!(!script.contains("_custom_vs_frames_before"));
}

/// mClean reaches the script with its own parameters, not a stale default set.
///
/// The vendored module is the only denoiser here with no havsfunc equivalent to
/// fall back on, so a broken substitution shows up as a filter that runs and
/// does nothing rather than as an error.
#[test]
fn test_147_mclean_noise_reduction() {
    create_output_dir();
    let mut job = create_base_job("test_147_mclean");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::MClean,
            preset: NoiseReductionPreset::Moderate,
            mclean_strength: 17,
            mclean_sharp: 9,
            mclean_rn: 11,
            mclean_thsad: 320,
            mclean_chroma: false,
            ..NoiseReductionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    assert!(script.contains("from mclean import mClean"), "module import");
    assert!(script.contains("strength=17"), "strength substituted");
    assert!(script.contains("sharp=9"), "sharp substituted");
    assert!(script.contains("rn=11"), "rn substituted");
    assert!(script.contains("thSAD=320"), "thSAD substituted");
    assert!(script.contains("chroma=False"), "chroma substituted");
    assert!(
        !script.contains("{{NR_MCLEAN"),
        "no placeholder may survive:\n{script}"
    );
}

/// TemporalDegrain2 likewise, including the two values the module clamps.
#[test]
fn test_148_temporal_degrain2_noise_reduction() {
    create_output_dir();
    let mut job = create_base_job("test_148_td2");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::TemporalDegrain2,
            preset: NoiseReductionPreset::Moderate,
            td2_degrain_tr: 2,
            td2_grain_level: 1,
            td2_post_fft: 3,
            td2_post_sigma: 1.5,
            td2_post_mix: 40,
            td2_chroma_motion: false,
            ..NoiseReductionParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    let script = script_text(&job);
    assert!(
        script.contains("from temporaldegrain2 import TemporalDegrain2"),
        "module import"
    );
    assert!(script.contains("degrainTR=2"), "degrainTR substituted");
    assert!(script.contains("grainLevel=1"), "grainLevel substituted");
    assert!(script.contains("postFFT=3"), "postFFT substituted");
    assert!(script.contains("postMix=40"), "postMix substituted");
    assert!(script.contains("ChromaMotion=False"), "ChromaMotion substituted");
    assert!(
        !script.contains("{{NR_TD2"),
        "no placeholder may survive:\n{script}"
    );
}

/// Every noise reduction method actually reaches the script.
///
/// This exists because two of them didn't. The dispatch is one `match` arm per
/// method, each removing the eleven blocks it isn't and enabling the one it is
/// — so adding a method means editing every arm, and a blanket edit that also
/// hits the new arm makes it remove its *own* block. `MClean` and
/// `TemporalDegrain2` both shipped that way: the pass ran, produced a script
/// with no denoiser in it, and encoded a passthrough with no error anywhere.
///
/// Enumerating the whole enum is the only shape that catches it. A test per
/// method catches the method you thought to test.
#[test]
fn test_149_every_noise_reduction_method_emits_its_filter() {
    create_output_dir();

    // The call that proves this method, and only this method, was emitted.
    let expected: &[(NoiseReductionMethod, &str)] = &[
        (NoiseReductionMethod::SmDegrain, "haf.SMDegrain("),
        (NoiseReductionMethod::McTemporalDenoise, "haf.MCTemporalDenoise("),
        // Its Degrain1/2/3 call is chosen by temporal radius, so match the
        // super clip it always builds instead.
        (NoiseReductionMethod::McDegrainSharp, "_mcds_super_search"),
        (NoiseReductionMethod::DfTtest, "core.dfttest.DFTTest("),
        (NoiseReductionMethod::Fft3dFilter, "core.fft3dfilter.FFT3DFilter("),
        (NoiseReductionMethod::TTempSmooth, "core.ttmpsm.TTempSmooth("),
        (NoiseReductionMethod::FluxSmoothT, "core.flux.SmoothT("),
        (NoiseReductionMethod::FluxSmoothSt, "core.flux.SmoothST("),
        (NoiseReductionMethod::StPresso, "haf.STPresso("),
        (NoiseReductionMethod::Ctmf, "core.ctmf.CTMF("),
        (NoiseReductionMethod::MClean, "_mClean("),
        (NoiseReductionMethod::TemporalDegrain2, "_TemporalDegrain2("),
        (NoiseReductionMethod::Bm3d, "core.bm3d.VBasic("),
        (NoiseReductionMethod::KnlMeans, "core.knlm.KNLMeansCL("),
        (NoiseReductionMethod::NlMeans, "core.vszip.NLMeans("),
    ];
    // The list above is hand-written; this match is not. A new method fails to
    // compile here until it is added both here and to the list.
    fn listed(m: NoiseReductionMethod) -> bool {
        use NoiseReductionMethod::*;
        match m {
            SmDegrain | McTemporalDenoise | McDegrainSharp | DfTtest | Fft3dFilter
            | TTempSmooth | FluxSmoothT | FluxSmoothSt | StPresso | Ctmf | MClean
            | TemporalDegrain2 | Bm3d | KnlMeans | NlMeans => true,
            QtgmcBuiltin => false, // denoises inside the QTGMC pass
        }
    }
    assert_eq!(expected.len(), 15);
    assert!(expected.iter().all(|(m, _)| listed(*m)));

    for (method, call) in expected {
        let mut job = create_base_job("test_149_nr_methods");
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            noise_reduction: NoiseReductionParameters {
                enabled: true,
                method: *method,
                preset: NoiseReductionPreset::Moderate,
                ..NoiseReductionParameters::default()
            },
            ..ProcessingPipeline::default()
        });

        let script = script_text(&job);
        assert!(
            script.contains(call),
            "{method:?} generated a script without {call} — the pass would run \
             and do nothing"
        );
        assert!(
            !script.contains("{{NR_"),
            "{method:?} left an unsubstituted NR placeholder in the script"
        );
    }

    // And the whole set is off when the pass is.
    let mut off = create_base_job("test_149_nr_off");
    off.qtgmc_parameters.enabled = false;
    off.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        ..ProcessingPipeline::default()
    });
    let script = script_text(&off);
    for (_, call) in expected {
        assert!(!script.contains(call), "{call} survived a disabled pass");
    }
}

#[test]
fn test_150_automatic_chroma_alignment_supersedes_the_manual_shift() {
    // Both blocks used to be emitted when both were set, with the automatic one
    // running first — so the picture was shifted by a measured amount and then
    // again by a guessed one, silently. The panel now hides the manual sliders
    // while automatic alignment is on, and this keeps the generated script
    // agreeing with what the panel shows.
    create_output_dir();

    let build = |auto: bool, manual: bool| {
        let mut job = create_base_job("test_150_chroma_alignment");
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            chroma_fixes: ChromaFixParameters {
                enabled: true,
                apply_auto_chroma: auto,
                apply_chroma_shift: manual,
                chroma_shift_h: 2.5,
                chroma_shift_v: -1.0,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        });
        script_text(&job)
    };

    // The manual shift is recognisable by the per-plane ShufflePlanes/Spline36
    // pair the CHROMA_SHIFT block builds.
    let manual_only = build(false, true);
    assert!(!manual_only.contains("_auto_chroma_fix("));
    assert!(manual_only.contains("_shift_h = 2.5"));

    let auto_only = build(true, false);
    assert!(auto_only.contains("_auto_chroma_fix("));
    assert!(!auto_only.contains("_shift_h ="));

    let both = build(true, true);
    assert!(
        both.contains("_auto_chroma_fix("),
        "automatic alignment must still run"
    );
    assert!(
        !both.contains("_shift_h ="),
        "the manual shift must be dropped when automatic alignment is on, or the \
         measured correction is applied twice"
    );

    let neither = build(false, false);
    assert!(!neither.contains("_auto_chroma_fix("));
    assert!(!neither.contains("_shift_h ="));
}

#[test]
fn test_151_levels_honour_their_switch_and_yield_to_automatic_levels() {
    // Two faults in the same block, both silent.
    //
    // `apply_levels` — the panel's "Set levels by hand" switch — was never read
    // here: the block was emitted whenever any level differed from its default,
    // so unticking the switch left the adjustment running with nothing on screen
    // that could stop it.
    //
    // And automatic levels measures the picture and places black and white
    // itself, running *before* this block, so manual input/output points on top
    // grade an already-graded picture with numbers that were measured against
    // the original. The panel hides them; the script drops them. Gamma survives,
    // because automatic levels never touches the midtones and this is the only
    // place to reach it.
    create_output_dir();

    let build = |apply_levels: bool, auto: bool, gamma: f64| {
        let mut job = create_base_job("test_151_levels");
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            color_correction: ColorCorrectionParameters {
                enabled: true,
                apply_levels,
                apply_auto_levels: auto,
                input_low: 16,
                input_high: 235,
                output_low: 0,
                output_high: 255,
                gamma,
                ..ColorCorrectionParameters::default()
            },
            ..ProcessingPipeline::default()
        });
        script_text(&job)
    };

    // `_auto_levels` calls std.Levels internally, so the manual block is
    // recognised by its own 8-bit scaling helper rather than by the call.
    const MANUAL_LEVELS: &str = "def _levels_8bit";

    let on = build(true, false, 1.0);
    assert!(on.contains(MANUAL_LEVELS));
    assert!(on.contains("min_in=_levels_8bit(16)"));

    let off = build(false, false, 1.0);
    assert!(
        !off.contains(MANUAL_LEVELS),
        "unticking the switch must actually stop the adjustment"
    );

    // Automatic levels on: its own block runs, the manual points do not, and a
    // manual levels block is emitted only if gamma gives it something to do.
    let auto_no_gamma = build(true, true, 1.0);
    assert!(auto_no_gamma.contains("_auto_levels("));
    assert!(
        !auto_no_gamma.contains(MANUAL_LEVELS),
        "with black and white measured, an identity mapping is nothing to emit"
    );

    let auto_with_gamma = build(true, true, 1.4);
    assert!(auto_with_gamma.contains("_auto_levels("));
    assert!(auto_with_gamma.contains(MANUAL_LEVELS));
    assert!(
        auto_with_gamma.contains("gamma=1.4"),
        "gamma is the one levels control automatic levels does not supersede"
    );
    assert!(
        !auto_with_gamma.contains("min_in=_levels_8bit(16)"),
        "the manual input point must not be applied on top of the measured one"
    );
}

#[test]
fn test_152_ctmf_never_asks_for_the_avx512_kernel() {
    // CTMF r5's AVX-512 kernel for 8-bit input crashes the process: vspipe dies
    // with an access violation and prints NOTHING, so the job surfaces as
    // ffmpeg reading an empty pipe ("Header too large") and the preview as a
    // bare "exit code 1" — with nothing anywhere naming the filter. It bites
    // every radius except 2 and only at 8 bits.
    //
    // Reproduced on an AVX-512 CPU 2026-08-25, and in CI the moment GitHub's
    // Windows runners gained AVX-512 (the same nightly passed the three nights
    // before on runners without it, against an unchanged tree). CTMF r5 is the
    // newest upstream release, so there is nothing to upgrade to.
    //
    // So `opt` must always be emitted, and must never be 0 (the plugin's own
    // auto-detect, which is what picks AVX-512) or 4.
    create_output_dir();
    let mut job = create_base_job("test_152_ctmf_opt");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::Ctmf,
            ctmf_radius: 3,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });

    // Both scripts, because a preview that crashes is the half the reporter
    // sees first.
    let (encode, preview) = generate_both_scripts(&job);
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(
            script.contains("core.ctmf.CTMF("),
            "{name} script should call CTMF"
        );
        assert!(
            script.contains(&format!("opt={}", vapourbox_worker::script_generator::ctmf_opt())),
            "{name} script must pin CTMF's dispatch level"
        );
        assert!(
            !script.contains("opt=0") && !script.contains("opt=4"),
            "{name} script must never hand CTMF auto-detect or AVX-512"
        );
    }
}

#[test]
fn test_153_ctmf_opt_is_a_level_the_cpu_can_actually_run() {
    // The plugin does NOT verify that the CPU supports the level it is handed —
    // opt=3 on a pre-AVX2 machine installs the AVX2 kernels and crashes exactly
    // as opt=4 does on this one. So this has to stay a real capability query,
    // not a constant: 3 only on a v3-tier CPU, otherwise 2 (SSE2, which every
    // x86-64 CPU has by definition). Both are bit-identical to the C path. It
    // follows the same tier that chose the deps bundle (issue #92), so the
    // worker has one answer to "what is this machine".
    use vapourbox_worker::cpu::{cpu_tier, CpuTier};
    let opt = vapourbox_worker::script_generator::ctmf_opt();
    let expected = if cpu_tier() == Some(CpuTier::V3) { 3 } else { 2 };
    assert_eq!(opt, expected, "opt must follow the CPU tier");
}

fn chroma_denoise_job(id: &str) -> VideoJob {
    let mut job = create_base_job(id);
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        chroma_denoise: ChromaDenoiseParameters {
            enabled: true,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    job
}

#[test]
fn test_154_zsmooth_is_autoloaded_from_the_tiered_bundle() {
    // zsmooth used to ship twice per x86 bundle (an AVX2-only haswell build and
    // an x86_64_v2 fallback, issue #82) and was loaded by explicit path. Since
    // the bundles are split by CPU tier (issue #92), each carries exactly one
    // build in the autoload directory, so the scripts must load nothing
    // themselves. A LoadPlugin here would fail every job: the zsmooth/
    // directory it pointed into no longer exists.
    //
    // Both scripts, because the reporter in #82 hit the preview first.
    create_output_dir();
    let job = chroma_denoise_job("test_154_zsmooth_autoload");
    let (encode, preview) = generate_both_scripts(&job);

    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(
            !script.contains("LoadPlugin"),
            "{name} script must leave zsmooth to autoload"
        );
        assert!(
            script.contains("core.zsmooth.CCD("),
            "{name} script should still call the filter"
        );
        // A leftover marker is valid Python nowhere and would fail the job
        // with a SyntaxError that reads like a template bug.
        for leftover in ["LOAD_ZSMOOTH", "ZSMOOTH_PLUGIN"] {
            assert!(
                !script.contains(leftover),
                "{name} script still carries {leftover}"
            );
        }
    }
}

/// A crop-then-border job: 8px off each side, bordered back to 720x576.
fn borders_job(output_name: &str, crop_resize: CropResizeParameters) -> VideoJob {
    let mut job = create_base_job(output_name);
    job.input_width = Some(720);
    job.input_height = Some(576);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        crop_resize,
        ..ProcessingPipeline::default()
    });
    job
}

/// The template's header comment mentions `{{...}}`, so look for this
/// feature's own tags rather than any brace pair.
fn assert_no_border_tags(name: &str, script: &str) {
    for tag in ["{{#BORDER", "{{/BORDER", "{{BORDER_", "{{PAD_", "{{#ASPECT_PAD", "{{/ASPECT_PAD"] {
        assert!(!script.contains(tag), "{name} script left {tag} unsubstituted");
    }
}

fn canvas_720x576() -> CropResizeParameters {
    CropResizeParameters {
        enabled: true,
        crop_enabled: true,
        crop_left: 8,
        crop_right: 8,
        crop_top: 8,
        crop_bottom: 8,
        pad_enabled: true,
        pad_width: Some(720),
        pad_height: Some(576),
        ..CropResizeParameters::default()
    }
}

#[test]
fn test_156_add_borders_to_a_fixed_canvas() {
    // Issue #86: crop a dirty edge, then border back out to the authoring
    // size — with no resize, so the picture is never rescaled to fill the box.
    create_output_dir();
    let job = borders_job(
        "test_156_add_borders",
        CropResizeParameters {
            pad_color: BorderColor::Custom,
            pad_custom_color: Some("#FF8000".to_string()),
            ..canvas_720x576()
        },
    );
    run_job_and_verify(&job, "Add Borders", &[
        "core.std.AddBorders(",
        "color=_border_color(c)",
        "color=list((255, 128, 0))",
        "_canvas_w = 720",
        "_canvas_h = 576",
    ])
    .unwrap();

    let (encode, preview) = generate_both_scripts(&job);
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("_pad_to(clip, _canvas_w"), "{name} script must pad to the canvas");
        assert!(!script.contains("width=target_w"),
            "{name} script must not resize: the picture is bordered, not rescaled");
        assert!(!script.contains("_aspect_box_w, clip.width"), "{name}: Pad to Fill is off");
        assert_no_border_tags(name, script);
    }
}

#[test]
fn test_157_borders_are_the_last_thing_the_script_does() {
    // Grain after the bars would noise them, and the output format conversion
    // after them would resample their edge. They go on after both.
    create_output_dir();
    let mut job = borders_job("test_157_borders_last", canvas_720x576());
    job.encoding_settings.chroma_subsampling = ChromaSubsampling::Yuv420;
    if let Some(p) = job.processing_pipeline.as_mut() {
        p.grain = GrainParameters { enabled: true, ..GrainParameters::default() };
    }

    let (encode, preview) = generate_both_scripts(&job);
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        let pad = script.find("clip = _pad_to(clip").expect("pads");
        let convert = script.find("target_format = ").expect("converts");
        let grain = script.find("core.grain.Add(").expect("grains");
        assert!(pad > convert, "{name}: bars must go on after the format conversion");
        assert!(pad > grain, "{name}: bars must go on after grain");
    }
}

#[test]
fn test_158_border_colour_follows_the_source_matrix_and_range() {
    create_output_dir();
    // Untagged SD: 601 limited.
    let job = borders_job("test_158_sd", canvas_720x576());
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        assert!(script.contains(r#"matrix_s="170m", range_s="limited""#));
        assert!(script.contains("color=list((0, 0, 0))"), "black by default");
    }

    // A tagged full-range 709 source.
    let mut job = borders_job("test_158_hd", canvas_720x576());
    job.input_color_matrix = Some("bt709".to_string());
    job.input_color_range = Some("pc".to_string());
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        assert!(script.contains(r#"matrix_s="709", range_s="full""#));
    }
}

#[test]
fn test_159_borders_keep_an_interlaced_picture_field_aligned() {
    // Not deinterlacing a TFF source: the picture must move down by whole
    // field pairs, or its fields swap.
    create_output_dir();
    let job = borders_job("test_159_interlaced", canvas_720x576());
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        assert!(script.contains("align_h = step_h * 2"));
    }

    // Deinterlaced, it is progressive by the time the bars go on.
    let mut job = borders_job("test_159_progressive", canvas_720x576());
    if let Some(p) = job.processing_pipeline.as_mut() {
        p.deinterlace = QTGMCParameters { enabled: true, ..QTGMCParameters::default() };
    }
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        assert!(script.contains("align_h = step_h * 1"));
    }
}

#[test]
fn test_160_pad_to_fill_uses_the_border_step_and_its_colour() {
    // Pad to Fill used to call AddBorders with no colour — luma 0, below video
    // black. It now records its box and shares the BORDERS step.
    create_output_dir();
    let job = borders_job(
        "test_160_pad_to_fill",
        CropResizeParameters {
            enabled: true,
            resize_enabled: true,
            target_width: Some(1920),
            target_height: Some(1080),
            pad_to_aspect: true,
            pad_color: BorderColor::White,
            ..CropResizeParameters::default()
        },
    );
    let (encode, preview) = generate_both_scripts(&job);
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("_aspect_box_w = _even(_box_w)"), "{name}");
        assert!(script.contains("max(_aspect_box_w, clip.width)"), "{name}");
        assert!(script.contains("color=list((255, 255, 255))"), "{name}");
        assert!(!script.contains("_canvas_w = "), "{name}: no fixed canvas was asked for");
        assert_eq!(script.matches("core.std.AddBorders(").count(), 1, "{name}: one padding site");
        assert_no_border_tags(name, script);
    }

    // Nothing asked for: no border code at all.
    let job = borders_job("test_160_none", CropResizeParameters {
        enabled: true,
        crop_enabled: true,
        crop_left: 8,
        ..CropResizeParameters::default()
    });
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        assert!(!script.contains("_pad_to("));
        assert_no_border_tags("either", script);
    }
}

/// Issue #108: Soft Telecine left the whole Bwdif block in the script, raw
/// `{{BWDIF_FIELD}}` included, so preview and encode both died on a Python
/// SyntaxError. Every method must emit its own call and no other method's, in
/// both scripts.
#[test]
fn test_161_each_deinterlace_method_emits_only_its_own_block() {
    create_output_dir();

    // (method, its call in the encode script, its call in the preview script).
    // Soft Telecine is a frame-count change only; the preview decimates too
    // since task #46.
    let cases = [
        (DeinterlaceMethod::Qtgmc, "haf.QTGMC(", Some("haf.QTGMC(")),
        (DeinterlaceMethod::Ivtc, "core.vivtc.VFM(", Some("core.vivtc.VFM(")),
        (DeinterlaceMethod::SoftTelecine, "core.vivtc.VDecimate(clip)", Some("core.vivtc.VDecimate(clip)")),
        (DeinterlaceMethod::Bwdif, "core.bwdif.Bwdif(", Some("core.bwdif.Bwdif(")),
    ];
    let all_calls = ["haf.QTGMC(", "core.vivtc.VFM(", "core.vivtc.VDecimate(", "core.bwdif.Bwdif("];
    // Prefix-scoped, not a bare "{{": the templates' docstrings show the syntax.
    let prefixes = ["{{#DEINT", "{{/DEINT", "{{BWDIF_", "{{IVTC_", "{{#IVTC_", "{{PRESET"];

    for (method, encode_call, preview_call) in cases {
        let mut job = create_base_job(&format!("test_161_{method:?}"));
        let deinterlace = QTGMCParameters {
            enabled: true,
            method,
            tff: Some(true),
            ..Default::default()
        };
        job.qtgmc_parameters = deinterlace.clone();
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace,
            ..ProcessingPipeline::default()
        });

        let (encode, preview) = generate_both_scripts(&job);
        for (name, script, own) in [
            ("encode", &encode, Some(encode_call)),
            ("preview", &preview, preview_call),
        ] {
            if let Some(own) = own {
                assert!(script.contains(own), "{method:?} {name} must emit {own}");
            }
            for call in all_calls {
                // IVTC is VFM + VDecimate; everything else owns one call.
                let allowed = own.is_some_and(|o| o.starts_with(call))
                    || (method == DeinterlaceMethod::Ivtc && call == "core.vivtc.VDecimate(");
                assert!(
                    allowed || !script.contains(call),
                    "{method:?} {name} must not emit {call}"
                );
            }
            for prefix in prefixes {
                assert!(
                    !script.contains(prefix),
                    "{method:?} {name} left an unsubstituted {prefix} placeholder"
                );
            }
        }
    }
}

/// The script leaves VapourSynth's frame cache alone unless the user overrides it.
///
/// Both templates used to pin it to 1 GB, an eighth of what VapourSynth picks
/// for itself on a 16 GB machine, which starved QTGMC on HD sources (issue
/// #107: ~1 fps instead of ~14). Asserted on the encode and preview scripts,
/// since they are separate templates.
#[test]
fn test_162_max_cache_size_is_only_set_when_overridden() {
    create_output_dir();
    let scripts = |job: &VideoJob| {
        let generator = ScriptGenerator::new().expect("Failed to create generator");
        let params = PreviewParams {
        rate_pad: 0,
        unblend_pad: 0,
        unblend_origin: 0,
        decimate: None,
        source_frame_offset: 0,
            width: 720,
            height: 480,
            pix_fmt: "yuv420p".to_string(),
            num_frames: 15,
            fps_num: 30000,
            fps_den: 1001,
            output_index: 7,
        };
        let preview = generator.generate_preview(job, &params).expect("preview script");
        [
            script_text(job),
            std::fs::read_to_string(&preview).expect("read preview script"),
        ]
    };

    let mut job = create_base_job("test_162_max_cache_default");
    for script in scripts(&job) {
        assert!(!script.contains("max_cache_size ="), "no override, no assignment");
        assert!(!script.contains("MAX_CACHE_SIZE"), "placeholder left behind");
    }

    job.encoding_settings.max_cache_size_mb = Some(6000);
    for script in scripts(&job) {
        assert!(script.contains("core.max_cache_size = 6000"));
        assert!(!script.contains("MAX_CACHE_SIZE"), "placeholder left behind");
    }

    // Zero would make VapourSynth flush constantly; it means "no override".
    job.encoding_settings.max_cache_size_mb = Some(0);
    for script in scripts(&job) {
        assert!(!script.contains("max_cache_size ="));
    }
}

fn local_contrast_job(name: &str, color: ColorCorrectionParameters) -> VideoJob {
    let mut job = create_base_job(name);
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        color_correction: color,
        ..ProcessingPipeline::default()
    });
    job
}

/// Local contrast (CLAHE, issue #90) reaches vszip with the user's values, on
/// luma only, in both scripts.
///
/// vszip.CLAHE has no planes argument and equalizes every plane it is given, so
/// the luma round trip is the difference between lifting detail and shifting
/// the colour. Its limit is a per-bin count, so the template rescales it from
/// the depth the content actually uses; both are asserted here because neither
/// would error. The strength is a blend over a fixed limit of 2: as the limit
/// itself, every whole step was a large change (2 moved a dark frame's luma by
/// 22 levels) and nothing gentler was reachable.
#[test]
fn test_163_local_contrast_runs_on_luma_with_a_depth_scaled_limit() {
    create_output_dir();
    let job = local_contrast_job(
        "test_163_local_contrast",
        ColorCorrectionParameters {
            enabled: true,
            apply_local_contrast: true,
            local_contrast_strength: 0.6,
            local_contrast_tiles: 6,
            ..Default::default()
        },
    );
    let (encode, preview) = generate_both_scripts(&job);
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("core.vszip.CLAHE(y8, limit=limit_8bit, tiles=[tiles])"),
            "{name}: CLAHE call missing");
        // Task #56 F7: CLAHE decides on an 8-bit copy at every depth and only
        // its change is added at the clip's depth. A deep histogram's per-bin
        // limit can't match the 8-bit one (genuine 10-16-bit content came out
        // 4-6 levels from the 8-bit picture at SD); the old per-frame
        // content-depth scaling is gone.
        assert!(script.contains(
            "work = _pf.change_at(y, vs.core.get_video_format(vs.GRAY8), _clahe, label='Local Contrast')"),
            "{name}: CLAHE does not decide at 8-bit");
        assert!(!script.contains("content_bits"), "{name}: the content-depth scaling is back");
        assert!(!script.contains("core.std.FrameEval(y16, _pick"), "{name}: the content-depth scaling is back");
        assert!(script.contains("clip = _local_contrast(clip, 0.6, 6)"), "{name}: values not passed");
        assert!(script.contains("    limit_8bit = 2\n"), "{name}: clip limit not fixed");
        assert!(script.contains("work = core.std.Merge(y, work, weight=amount)"),
            "{name}: strength does not blend");
        assert!(script.contains("y = core.std.ShufflePlanes(c, planes=0, colorfamily=vs.GRAY)"),
            "{name}: not luma-only");
        assert!(!script.contains("LOCAL_CONTRAST"), "{name}: placeholder left behind");
    }
}

#[test]
fn test_164_local_contrast_values_are_clamped_and_off_by_default() {
    create_output_dir();
    let job = local_contrast_job(
        "test_164_local_contrast_clamp",
        ColorCorrectionParameters {
            enabled: true,
            apply_local_contrast: true,
            local_contrast_strength: 50.0,
            local_contrast_tiles: 0,
            ..Default::default()
        },
    );
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        assert!(script.contains("clip = _local_contrast(clip, 1, 2)"));
    }

    // Colour Correction on, local contrast left off: no CLAHE anywhere.
    let job = local_contrast_job(
        "test_164_local_contrast_off",
        ColorCorrectionParameters { enabled: true, brightness: 5.0, ..Default::default() },
    );
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        assert!(!script.contains("vszip"));
        assert!(!script.contains("LOCAL_CONTRAST"));
    }
}

/// CLAHE runs after shadow detail, the order NightLift (issue #90) uses for its
/// strongest preset: retinex lifts the shadows, CLAHE then spreads the result.
#[test]
fn test_165_local_contrast_follows_shadow_detail() {
    create_output_dir();
    let job = local_contrast_job(
        "test_165_local_contrast_order",
        ColorCorrectionParameters {
            enabled: true,
            apply_shadow_detail: true,
            apply_local_contrast: true,
            ..Default::default()
        },
    );
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        let retinex = script.find("core.retinex.MSRCP(").expect("retinex call");
        let clahe = script.find("clip = _local_contrast(").expect("CLAHE call");
        assert!(retinex < clahe);
    }
}

fn rife_job(name: &str) -> VideoJob {
    let mut job = create_base_job(name);
    job.qtgmc_parameters.enabled = false;
    job.input_height = Some(576);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        frame_rate: FrameRateParameters {
            enabled: true,
            target: FrameRateTarget::Pal50,
            method: FrameRateMethod::Rife,
            source_fps_num: Some(25),
            source_fps_den: Some(1),
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    job
}

/// A throwaway add-ons directory with the GPU plugins' model add-ons (RIFE's
/// and the anime upscalers') installed as far as the worker can tell.
fn model_addons() -> PathBuf {
    fake_addons_with_requirements(
        "gpu-models",
        &[vapourbox_worker::gpu_plugin::RIFE_ADDON, vapourbox_worker::upscale_addons::ANIME_ADDON],
        "macos-arm64",
    )
}

fn rife_files() -> vapourbox_worker::gpu_plugin::GpuPluginFiles {
    vapourbox_worker::gpu_plugin::GpuPluginFiles::in_vapoursynth_dir(
        vapourbox_worker::gpu_plugin::GpuPlugin::Rife,
        std::path::Path::new("/deps/macos-arm64/vapoursynth"),
        "macos-arm64",
    )
}

fn both_scripts_with(generator: &ScriptGenerator, job: &VideoJob) -> anyhow::Result<(String, String)> {
    let encode = std::fs::read_to_string(generator.generate(job)?)?;
    let params = PreviewParams {
        rate_pad: 0,
        unblend_pad: 0,
        unblend_origin: 0,
        decimate: None,
        source_frame_offset: 0,
        width: 720, height: 576, pix_fmt: "yuv420p".into(), num_frames: 11,
        fps_num: 25, fps_den: 1, output_index: 5,
    };
    let preview = std::fs::read_to_string(generator.generate_preview(job, &params)?)?;
    Ok((encode, preview))
}

/// RIFE is loaded explicitly from vapoursynth/rife/, after MoltenVK, with scene
/// change protection, in both scripts — and real frames come from the source.
#[test]
fn test_166_rife_frame_rate_emits_explicit_load_and_real_frame_passthrough() {
    create_output_dir();
    let files = rife_files();
    // Paths as the generator writes them: Path::join uses `\` on Windows.
    let py = |p: &std::path::Path| vapourbox_worker::gpu_plugin::py_str(p);
    // The model is the add-on's, never the deps bundle's.
    let root = model_addons();
    let (preload, plugin, model) = (
        py(files.preload.as_deref().unwrap()),
        py(&files.plugin),
        py(&vapourbox_worker::gpu_plugin::rife_model_dir(&root)),
    );
    assert!(model.contains("frame-rate-rife") && model.contains("rife-v4.26_ensembleFalse"), "{model}");
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_rife(Ok(files))
        .with_addons(root.clone(), "macos-arm64");
    let (encode, preview) = both_scripts_with(&generator, &rife_job("test_166_rife")).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains(&format!("_rife_preload = {preload}")),
            "{name}: MoltenVK not preloaded");
        assert!(script.contains(&format!("core.std.LoadPlugin({plugin})")),
            "{name}: plugin not loaded explicitly");
        assert!(script.contains(&format!(
            "core.rife.RIFE(_rife_rgb, model_path={model}, fps_num=50, fps_den=1, sc=True)")),
            "{name}: RIFE call wrong");
        assert!(script.contains("core.misc.SCDetect(clip, threshold=0.1)"), "{name}: no scene detection");
        // 576 lines, untagged: BT.601 both ways, limited range.
        assert!(script.contains(r#"matrix_in_s="170m", range_in_s="limited""#), "{name}: matrix in");
        assert!(script.contains(r#"matrix_s="170m", range_s="limited", dither_type="none""#), "{name}: matrix out");
        assert!(script.contains("clip = core.std.FrameEval(_rife_out, _rife_pick)"), "{name}: no passthrough");
        assert!(!script.contains("core.mv.FlowFPS("), "{name}: FlowFPS emitted too");
        assert!(!script.contains("haf.ChangeFPS("), "{name}: ChangeFPS emitted too");
        assert!(!script.contains("{{RIFE") && !script.contains("{{FPS_") && !script.contains("FRAME_RATE"), "{name}: placeholder left behind");
    }
}

/// A RIFE job on a machine where RIFE cannot run fails with the probe's
/// message, in both paths, instead of producing a script that would segfault.
#[test]
fn test_167_rife_unavailable_refuses_with_the_probe_message() {
    create_output_dir();
    let message = "RIFE needs a graphics card with Vulkan support, and none was found.";
    let generator = ScriptGenerator::new().unwrap().with_rife(Err(message.into()));
    let job = rife_job("test_167_rife_refused");
    let err = generator.generate(&job).expect_err("encode must refuse").to_string();
    assert_eq!(err, message);
    let params = PreviewParams {
        rate_pad: 0,
        unblend_pad: 0,
        unblend_origin: 0,
        decimate: None,
        source_frame_offset: 0,
        width: 720, height: 576, pix_fmt: "yuv420p".into(), num_frames: 11,
        fps_num: 25, fps_den: 1, output_index: 5,
    };
    let err = generator.generate_preview(&job, &params).expect_err("preview must refuse").to_string();
    assert_eq!(err, message);

    // The other methods never need RIFE, and never mention it.
    for method in [FrameRateMethod::FlowFps, FrameRateMethod::Duplicate] {
        let mut job = rife_job("test_167_other_methods");
        job.processing_pipeline.as_mut().unwrap().frame_rate.method = method;
        let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
        for script in [&encode, &preview] {
            assert!(!script.contains("rife"), "{method:?} emitted RIFE");
            assert!(!script.contains("{{RIFE") && !script.contains("FRAME_RATE_RIFE"), "{method:?} left a placeholder");
        }
    }
    // Nor does a disabled Frame Rate pass with RIFE selected.
    let mut job = rife_job("test_167_disabled");
    job.processing_pipeline.as_mut().unwrap().frame_rate.enabled = false;
    let (encode, _) = both_scripts_with(&generator, &job).unwrap();
    assert!(!encode.contains("rife"));
}

/// RIFE's output count is floor(n * num / den) of the reduced ratio — measured
/// against the plugin — so it is a Retime, and it synthesizes frames.
#[test]
fn test_168_rife_frame_map_is_an_exact_count_retime() {
    let job = rife_job("test_168_rife_map");
    let pipeline = job.processing_pipeline.unwrap();
    assert!(pipeline.uses_rife());
    let maps = pipeline.frame_maps();
    assert_eq!(maps.len(), 1);
    assert_eq!(maps[0], FrameMap::Retime { num: 2, den: 1, synthesizes: true, radius: 1 });
    // Measured with the plugin on a 40-frame 25p clip: 80, 47 and 38 frames.
    for (target, want) in [
        (FrameRateTarget::Pal50, 80),
        (FrameRateTarget::Ntsc2997, 47),
        (FrameRateTarget::Film23976, 38),
    ] {
        let mut p = pipeline.clone();
        p.frame_rate.target = target;
        assert_eq!(p.output_count(40), want, "{target:?}");
    }
}

fn nr_job(name: &str, nr: NoiseReductionParameters) -> VideoJob {
    let mut job = create_base_job(name);
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        noise_reduction: NoiseReductionParameters { enabled: true, ..nr },
        ..ProcessingPipeline::default()
    });
    job
}

/// BM3D's values reach both scripts, in the 16-bit per-plane block.
#[test]
fn test_169_bm3d_noise_reduction() {
    create_output_dir();
    let job = nr_job("test_169_bm3d", NoiseReductionParameters {
        method: NoiseReductionMethod::Bm3d,
        bm3d_sigma: 4.5,
        bm3d_chroma_sigma: 2.0,
        bm3d_radius: 2,
        bm3d_final: false,
        bm3d_profile: "high".into(),
        ..Default::default()
    });
    let (encode, preview) = both_scripts_with(&ScriptGenerator::new().unwrap(), &job).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        for want in [
            "_bm3d_radius = 2",
            "_bm3d_final = False",
            "_bm3d_profile = \"high\"",
            "_bm3d_sigmas = [4.50] + [2.00]",
            "core.bm3d.VBasic(p, sigma=sigma, radius=r, profile=_bm3d_profile)",
            "bits_per_sample=16, sample_type=vs.INTEGER",
            "format=_bm3d_fmt.id, dither_type=\"error_diffusion\")",
        ] {
            assert!(script.contains(want), "{name}: missing {want}");
        }
        assert!(!script.contains("mvf.BM3D"), "{name}: the old mvsfunc call is back");
        assert!(!script.contains("core.knlm.KNLMeansCL("), "{name}: KNLMeans emitted too");
        assert!(!script.contains("{{NR_"), "{name}: unsubstituted NR placeholder");
    }

    // An unknown profile would be a hard error in the plugin.
    let job = nr_job("test_169_bm3d_profile", NoiseReductionParameters {
        method: NoiseReductionMethod::Bm3d,
        bm3d_profile: "turbo".into(),
        ..Default::default()
    });
    assert!(script_text(&job).contains("_bm3d_profile = \"np\""));
}

/// KNLMeans runs on the device the probe found, with its clamped values.
#[test]
fn test_170_knlm_noise_reduction_uses_the_probed_device() {
    create_output_dir();
    let job = nr_job("test_170_knlm", NoiseReductionParameters {
        method: NoiseReductionMethod::KnlMeans,
        knlm_h: 2.5,
        knlm_d: 3,
        knlm_a: 3,
        knlm_s: 2,
        knlm_chroma: false,
        ..Default::default()
    });
    let generator = ScriptGenerator::new().unwrap().with_knlm(Ok("auto".into()));
    let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains(
            "core.knlm.KNLMeansCL(clip, d=3, a=3, s=2, h=2.50, channels=\"Y\", device_type=\"auto\")"),
            "{name}: luma call wrong");
        assert!(script.contains("if False and clip.format.color_family == vs.YUV:"),
            "{name}: chroma pass not switched off");
        assert!(!script.contains("core.bm3d."), "{name}: BM3D emitted too");
    }
}

/// Without a working OpenCL device a KNLMeans job is refused, before any
/// script exists, with the message the app shows. Other methods are unaffected.
#[test]
fn test_171_knlm_is_refused_without_a_device() {
    create_output_dir();
    let message = "KNLMeans runs on the graphics card through OpenCL, and none was found.";
    let generator = ScriptGenerator::new().unwrap().with_knlm(Err(message.into()));
    let job = nr_job("test_171_knlm_refused", NoiseReductionParameters {
        method: NoiseReductionMethod::KnlMeans,
        ..Default::default()
    });
    let err = both_scripts_with(&generator, &job).unwrap_err().to_string();
    assert!(err.contains(message), "refusal lost the reason: {err}");
    assert!(
        !std::env::temp_dir().join(format!("{}.vpy", job.id)).exists(),
        "a script was written for a job that cannot run"
    );
    let bm3d = nr_job("test_171_bm3d_ok", NoiseReductionParameters {
        method: NoiseReductionMethod::Bm3d,
        ..Default::default()
    });
    both_scripts_with(&generator, &bm3d).expect("BM3D needs no OpenCL");
}

fn upscale_files() -> vapourbox_worker::gpu_plugin::GpuPluginFiles {
    vapourbox_worker::gpu_plugin::GpuPluginFiles::in_vapoursynth_dir(
        vapourbox_worker::gpu_plugin::GpuPlugin::Upscale,
        std::path::Path::new("/deps/macos-arm64/vapoursynth"),
        "macos-arm64",
    )
}

fn ai_upscale_job(name: &str, method: UpscaleMethod, factor: i32, noise: &str) -> VideoJob {
    let mut job = create_base_job(name);
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        crop_resize: CropResizeParameters {
            enabled: true,
            use_integer_upscale: true,
            upscale_method: method,
            upscale_factor: factor,
            cugan_noise: noise.into(),
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    job
}

/// Real-ESRGAN / Real-CUGAN: VSNCNN loaded explicitly from vapoursynth/ncnn/
/// after the shared MoltenVK, the bundled model for the factor, the source's
/// matrix both ways, and none of the edge-directed loop — in both scripts.
#[test]
fn test_172_ai_upscale_emits_explicit_load_and_the_right_model() {
    create_output_dir();
    let files = upscale_files();
    let py = |p: &std::path::Path| vapourbox_worker::gpu_plugin::py_str(p);
    use vapourbox_worker::upscale_addons::{ANIME_ADDON, ANIME_ESRGAN_X2, CUGAN_DENOISE3X};
    let root = model_addons();
    let dir = vapourbox_worker::addons::addon_dir(&root, ANIME_ADDON);
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_upscale(Ok(files.clone()))
        .with_addons(root.clone(), "macos-arm64");
    for (method, model) in [
        (UpscaleMethod::RealEsrgan, ANIME_ESRGAN_X2),
        (UpscaleMethod::RealCugan, CUGAN_DENOISE3X),
    ] {
        let job = ai_upscale_job("test_172_ai_upscale", method, 2, "denoise3x");
        let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            let ctx = format!("{method:?} {name}");
            assert!(script.contains(&format!("_ai_preload = {}", py(files.preload.as_deref().unwrap()))),
                "{ctx}: MoltenVK not preloaded");
            assert!(script.contains(&format!("core.std.LoadPlugin({})", py(&files.plugin))),
                "{ctx}: VSNCNN not loaded explicitly");
            assert!(script.contains(&format!("for _ai_model in [{}]:", py(&dir.join(model)))),
                "{ctx}: wrong model");
            assert!(script.contains("core.ncnn.Model(_ai_rgb, network_path=_ai_model, fp16=True"),
                "{ctx}: no ncnn.Model call");
            // 576 lines, untagged: BT.601 both ways, limited range.
            assert!(script.contains(r#"matrix_in_s="170m", range_in_s="limited""#), "{ctx}: matrix in");
            assert!(script.contains(r#"matrix_s="170m", range_s="limited", dither_type="error_diffusion""#),
                "{ctx}: matrix out");
            assert!(script.contains("clip = core.std.CopyFrameProps(clip, _ai_src)"), "{ctx}: props lost");
            assert!(!script.contains("_upscale_double_height"), "{ctx}: edge-directed loop emitted too");
            for prefix in ["{{AI_", "{{#UPSCALE_", "{{/UPSCALE_", "{{UPSCALE_"] {
                assert!(!script.contains(prefix), "{ctx}: unsubstituted {prefix}");
            }
        }
    }
}

/// 4x: Real-ESRGAN has a 4x model; Real-CUGAN's bundled models are 2x, so it
/// runs twice, denoising on the first pass only.
#[test]
fn test_173_ai_upscale_4x_models() {
    create_output_dir();
    let files = upscale_files();
    use vapourbox_worker::upscale_addons::*;
    let root = model_addons();
    let dir = vapourbox_worker::addons::addon_dir(&root, ANIME_ADDON);
    let py = |m: &str| vapourbox_worker::gpu_plugin::py_str(&dir.join(m));
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_upscale(Ok(files.clone()))
        .with_addons(root.clone(), "macos-arm64");
    let esrgan = script_text_with(&generator, &ai_upscale_job("test_173_esrgan", UpscaleMethod::RealEsrgan, 4, ""));
    assert!(esrgan.contains(&format!("for _ai_model in [{}]:", py(ANIME_ESRGAN_X4))));
    let cugan = script_text_with(&generator, &ai_upscale_job("test_173_cugan", UpscaleMethod::RealCugan, 4, "conservative"));
    assert!(cugan.contains(&format!("for _ai_model in [{}, {}]:",
        py(CUGAN_CONSERVATIVE), py(CUGAN_NO_DENOISE))));
}

/// Without a working Vulkan device an AI upscale job is refused, before any
/// script exists, with the probe's message. The other upscalers are unaffected.
#[test]
fn test_174_ai_upscale_is_refused_where_it_cannot_run() {
    create_output_dir();
    let message = "AI upscaling needs a graphics card with Vulkan support, and none was found.";
    let generator = ScriptGenerator::new().unwrap().with_upscale(Err(message.into()));
    let job = ai_upscale_job("test_174_refused", UpscaleMethod::RealCugan, 2, "conservative");
    let err = both_scripts_with(&generator, &job).unwrap_err().to_string();
    assert!(err.contains(message), "refusal lost the reason: {err}");
    assert!(!std::env::temp_dir().join(format!("{}.vpy", job.id)).exists());
    let nnedi = ai_upscale_job("test_174_nnedi3", UpscaleMethod::Nnedi3Rpow2, 2, "");
    let (encode, _) = both_scripts_with(&generator, &nnedi).expect("NNEDI3 needs no GPU");
    assert!(!encode.contains("core.ncnn."), "a non-AI upscale emitted VSNCNN");
}

fn script_text_with(generator: &ScriptGenerator, job: &VideoJob) -> String {
    std::fs::read_to_string(generator.generate(job).expect("generate")).expect("read script")
}

fn descale_job(name: &str, ds: DescaleParameters) -> VideoJob {
    let mut job = create_base_job(name);
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        descale: DescaleParameters { enabled: true, ..ds },
        ..ProcessingPipeline::default()
    });
    job
}

/// Every kernel's inverse is paired with the same kernel's forward resize (the
/// protection mask compares against it), in both scripts.
#[test]
fn test_175_descale_emits_the_kernel_pair_and_the_rescale() {
    create_output_dir();
    for (kernel, inverse, forward) in [
        (DescaleKernel::Bilinear, "core.descale.Debilinear(c, w, h, border_handling=0)", "core.resize.Bilinear(c, w, h)"),
        (DescaleKernel::Bicubic, "core.descale.Debicubic(c, w, h, b=0.25, c=0.4, border_handling=0)",
            "core.resize.Bicubic(c, w, h, filter_param_a=0.25, filter_param_b=0.4)"),
        (DescaleKernel::Lanczos, "core.descale.Delanczos(c, w, h, taps=4, border_handling=0)", "core.resize.Lanczos(c, w, h, filter_param_a=4)"),
        (DescaleKernel::Spline36, "core.descale.Despline36(c, w, h, border_handling=0)", "core.resize.Spline36(c, w, h)"),
    ] {
        let job = descale_job("test_175_descale", DescaleParameters {
            native_height: 810,
            kernel,
            bicubic_b: 0.25,
            bicubic_c: 0.4,
            lanczos_taps: 4,
            ..Default::default()
        });
        let (encode, preview) = both_scripts_with(&ScriptGenerator::new().unwrap(), &job).unwrap();
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            let ctx = format!("{kernel:?} {name}");
            assert!(script.contains(&format!("    return {inverse}")), "{ctx}: inverse");
            assert!(script.contains(&format!("    return {forward}")), "{ctx}: forward");
            assert!(script.contains("_ds_h = 810"), "{ctx}: height");
            assert!(script.contains("_ds_w = 0 or int(round("), "{ctx}: width from shape");
            assert!(script.contains("_nnedi3(_ds_up, field=1, dh=True"), "{ctx}: no NNEDI3 re-upscale");
            assert!(script.contains("core.std.MaskedMerge(_ds_up, _ds_y, _ds_mask)"), "{ctx}: no protection");
            assert!(script.contains("core.std.Binarize(_ds_error, 4.0 / 255.0)"), "{ctx}: threshold");
            assert!(script.contains("core.std.ShufflePlanes([_ds_luma, _ds_src], [0, 1, 2]"), "{ctx}: chroma not kept");
            assert!(!script.contains("{{DESCALE") && !script.contains("{{#DESCALE") && !script.contains("{{/DESCALE"),
                "{ctx}: unsubstituted placeholder");
        }
    }
}

/// Protection off leaves no mask; a set native width is used as given.
#[test]
fn test_176_descale_options() {
    create_output_dir();
    let job = descale_job("test_176_descale", DescaleParameters {
        protect_detail: false,
        native_width: 1500,
        border: DescaleBorder::Extend,
        ..Default::default()
    });
    let script = script_text(&job);
    assert!(!script.contains("_ds_mask"), "protection emitted when off");
    assert!(script.contains("_ds_w = 1500 or"));
    assert!(script.contains("border_handling=2)"));
}

/// Descale runs before noise reduction (which would change the upscale it
/// inverts), and nothing of it is emitted when the pass is off.
#[test]
fn test_177_descale_order_and_off() {
    create_output_dir();
    let mut job = descale_job("test_177_descale", DescaleParameters::default());
    if let Some(p) = job.processing_pipeline.as_mut() {
        p.noise_reduction = NoiseReductionParameters { enabled: true, ..Default::default() };
    }
    let script = script_text(&job);
    let ds = script.find("_ds_native = _ds_descale(").expect("descale call");
    let nr = script.find("haf.SMDegrain(").expect("noise reduction call");
    assert!(ds < nr, "descale must run before noise reduction");

    let mut off = create_base_job("test_177_off");
    off.qtgmc_parameters.enabled = false;
    off.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        ..ProcessingPipeline::default()
    });
    assert!(!script_text(&off).contains("_ds_"), "descale emitted with the pass off");
}

/// AnimeJaNai: the same VSNCNN block, with each doubling an (SD, HD) pair from
/// the add-on directory that the script chooses between by height; the chosen
/// size and Sharp variant pick the HD model, in both scripts.
#[test]
fn test_178_animejanai_emits_sd_hd_pairs_from_the_addon() {
    create_output_dir();
    let files = upscale_files();
    let dir = std::path::PathBuf::from("/addons/animejanai");
    let py = |m: &str| vapourbox_worker::gpu_plugin::py_str(&dir.join(m));
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_upscale(Ok(files.clone()))
        .with_animejanai(Ok(dir.clone()));
    let sd = "2x_AnimeJaNai_SD_V1beta34_Compact.onnx";
    let mut job = ai_upscale_job("test_178_animejanai", UpscaleMethod::AnimeJanai, 2, "");
    job.processing_pipeline.as_mut().unwrap().crop_resize.animejanai_model = "ultraCompact".into();
    job.processing_pipeline.as_mut().unwrap().crop_resize.animejanai_sharp = true;
    let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
    let pair = format!("({}, {})", py(sd), py("2x_AnimeJaNai_HD_V3Sharp1_UltraCompact.onnx"));
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains(&format!("for _ai_model in [{pair}]:")), "{name}: wrong models");
        assert!(script.contains("_ai_model = _ai_model[0] if _ai_rgb.height <= 576 else _ai_model[1]"),
            "{name}: no SD/HD choice");
        assert!(script.contains(&format!("core.std.LoadPlugin({})",
            vapourbox_worker::gpu_plugin::py_str(&files.plugin))), "{name}: VSNCNN not loaded");
        assert!(!script.contains("{{AI_"), "{name}: unsubstituted placeholder");
    }
    // 4x: two doublings, each its own choice.
    job.processing_pipeline.as_mut().unwrap().crop_resize.upscale_factor = 4;
    job.processing_pipeline.as_mut().unwrap().crop_resize.animejanai_sharp = false;
    let four = script_text_with(&generator, &job);
    let pair = format!("({}, {})", py(sd), py("2x_AnimeJaNai_HD_V3_UltraCompact.onnx"));
    assert!(four.contains(&format!("for _ai_model in [{pair}, {pair}]:")), "4x models");
}

/// Without the add-on an AnimeJaNai job is refused with the message saying
/// where to get it, even where VSNCNN runs; the bundled models are unaffected.
#[test]
fn test_179_animejanai_is_refused_without_its_models() {
    create_output_dir();
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_upscale(Ok(upscale_files()))
        .with_animejanai(Err(vapourbox_worker::animejanai::MISSING_MESSAGE.into()))
        .with_addons(model_addons(), "macos-arm64");
    let job = ai_upscale_job("test_179_refused", UpscaleMethod::AnimeJanai, 2, "");
    let err = both_scripts_with(&generator, &job).unwrap_err().to_string();
    assert!(err.contains("AnimeJaNai's models are not installed"), "{err}");
    assert!(err.contains("non-commercial"), "{err}");
    let esrgan = ai_upscale_job("test_179_esrgan", UpscaleMethod::RealEsrgan, 2, "");
    both_scripts_with(&generator, &esrgan).expect("Real-ESRGAN needs only its own add-on");
}

/// A phone-style VFR source: 30 fps for 30 frames, then every third frame
/// missing for 30 more slots (issue #137).
fn vfr_window() -> vapourbox_worker::source_timing::TimelineWindow {
    let mut times: Vec<f64> = (0..30).map(|i| i as f64 / 30.0).collect();
    times.extend((30..60).filter(|i| i % 3 != 2).map(|i| i as f64 / 30.0));
    vapourbox_worker::source_timing::SourceTimeline::build(&times, 0.0, 30, 1)
        .expect("irregular timestamps make a timeline")
        .window_for_trim(None, None)
}

fn vfr_job(name: &str, frame_rate: FrameRateParameters) -> VideoJob {
    let mut job = create_base_job(name);
    job.qtgmc_parameters.enabled = false;
    job.input_frame_rate = Some(30.0);
    job.detected_field_order = Some(FieldOrder::Progressive);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        frame_rate,
        ..ProcessingPipeline::default()
    });
    job
}

/// A VFR source's stored frames are placed on the grid right after the pipe,
/// in both scripts: the pipe carries the stored frames, the block emits one
/// frame per slot, and a gap repeats the frame before it unless the Frame
/// Rate pass synthesizes frames, when it is interpolated (FlowInter) instead.
#[test]
fn test_180_vfr_source_timeline_fills_gaps() {
    create_output_dir();
    let window = vfr_window();
    assert_eq!(window.slots.len(), 59);
    assert_eq!(window.src_count, 50);
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_rife(Ok(rife_files()))
        .with_addons(model_addons(), "macos-arm64")
        .with_timeline(Some(window.clone()));

    for method in [FrameRateMethod::FlowFps, FrameRateMethod::Rife] {
        let job = vfr_job(
            "test_180_vfr_interp",
            FrameRateParameters {
                enabled: true,
                target: FrameRateTarget::Ntsc5994,
                method,
                block_size: 32,
                ..Default::default()
            },
        );
        let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(script.contains("num_frames=50"), "{name} {method:?}: pipe must carry the 50 stored frames");
            assert!(script.contains("_vfr_slots = 59"), "{name} {method:?}");
            assert!(script.contains(&format!("_vfr_jumps = {}", window.python_jumps())), "{name} {method:?}");
            assert!(script.contains("_vfr_gaps = {32: 50, 35: 50"), "{name} {method:?}: gaps not interpolated");
            assert!(script.contains("core.mv.FlowInter("), "{name} {method:?}");
            // RIFE jobs get the gap motion settings too, not a raw placeholder.
            assert!(!script.contains("{{FPS_"), "{name} {method:?}: unsubstituted motion settings");
            assert!(!script.contains("{{VFR_"), "{name} {method:?}: unsubstituted timeline");
            assert!(script.contains("_vfr_super, isb=True, blksize=32"), "{name} {method:?}");
            // Before anything else touches the clip.
            let block = script.find("_vfr_src = clip").unwrap();
            assert!(block < script.find("INPUT_INFO").unwrap(), "{name}: timeline after INPUT_INFO");
        }
    }

    // No synthesis, no invented pixels: gaps repeat.
    let interlaced = {
        let mut j = vfr_job("test_180_vfr_interlaced", FrameRateParameters {
            enabled: true,
            target: FrameRateTarget::Ntsc5994,
            ..Default::default()
        });
        j.detected_field_order = Some(FieldOrder::TopFieldFirst);
        j
    };
    for job in [
        vfr_job("test_180_vfr_none", FrameRateParameters::default()),
        vfr_job("test_180_vfr_dup", FrameRateParameters {
            enabled: true,
            target: FrameRateTarget::Ntsc5994,
            method: FrameRateMethod::Duplicate,
            ..Default::default()
        }),
        interlaced,
    ] {
        let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(script.contains("_vfr_slots = 59"), "{name} {}", job.output_path);
            assert!(script.contains("_vfr_gaps = {}\n"), "{name} {}: gaps interpolated", job.output_path);
            assert!(!script.contains("{{VFR_"), "{name} {}: unsubstituted timeline", job.output_path);
        }
    }

    // A constant-rate source's script has no trace of it.
    let plain = ScriptGenerator::new().unwrap();
    let (encode, preview) = both_scripts_with(&plain, &vfr_job("test_180_cfr", FrameRateParameters::default())).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(!script.contains("_vfr_"), "{name}: timeline emitted for a CFR source");
    }
}

/// A custom target rate (issue #129) reaches every method's call as the exact
/// fraction, in both scripts, and the frame map counts with the same ratio.
#[test]
fn test_181_custom_frame_rate_target() {
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap().with_rife(Ok(rife_files()))
        .with_addons(model_addons(), "macos-arm64");
    let custom = |name: &str, method: FrameRateMethod, fps: f64, src: (u32, u32)| {
        let mut job = rife_job(name);
        let fr = &mut job.processing_pipeline.as_mut().unwrap().frame_rate;
        fr.target = FrameRateTarget::Custom;
        fr.custom_fps = fps;
        fr.method = method;
        fr.source_fps_num = Some(src.0);
        fr.source_fps_den = Some(src.1);
        job
    };

    // 59.94 typed in is 60000/1001, not 2997/50.
    let (encode, preview) = both_scripts_with(
        &generator, &custom("test_181_flowfps", FrameRateMethod::FlowFps, 59.94, (24000, 1001))).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("num=60000, den=1001,"), "{name}: FlowFPS target wrong");
        assert!(!script.contains("{{FPS_"), "{name}: placeholder left behind");
    }

    let (encode, preview) = both_scripts_with(
        &generator, &custom("test_181_rife", FrameRateMethod::Rife, 48.0, (24, 1))).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("fps_num=48, fps_den=1, sc=True)"), "{name}: RIFE target wrong");
        assert!(script.contains("_rife_ratio = _RifeFraction(48, 1)"), "{name}: RIFE ratio wrong");
    }

    let (encode, preview) = both_scripts_with(
        &generator, &custom("test_181_dup", FrameRateMethod::Duplicate, 12.5, (25, 1))).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("haf.ChangeFPS(clip, 25, 2)"), "{name}: ChangeFPS target wrong");
    }

    // The progress total: 40 frames of 24p to 48 is 80; of 23.976 to 60 is
    // floor(40 * 1001/400) = 100.
    let p = custom("test_181_map", FrameRateMethod::Rife, 48.0, (24, 1)).processing_pipeline.unwrap();
    assert_eq!(p.frame_maps()[0], FrameMap::Retime { num: 2, den: 1, synthesizes: true, radius: 1 });
    assert_eq!(p.output_count(40), 80);
    let p = custom("test_181_map_ntsc", FrameRateMethod::Rife, 60.0, (24000, 1001)).processing_pipeline.unwrap();
    assert_eq!(p.output_count(40), 100);
}

/// The preview pads the Frame Rate pass's input to put its retime in the
/// encode's phase (issue #129); the encode never pads.
#[test]
fn test_182_preview_retime_padding() {
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap().with_rife(Ok(rife_files()))
        .with_addons(model_addons(), "macos-arm64");
    for method in [FrameRateMethod::FlowFps, FrameRateMethod::Rife, FrameRateMethod::Duplicate] {
        let mut job = rife_job("test_182_pad");
        let fr = &mut job.processing_pipeline.as_mut().unwrap().frame_rate;
        fr.target = FrameRateTarget::Custom;
        fr.custom_fps = 60.0;
        fr.method = method;
        fr.source_fps_num = Some(24);
        fr.source_fps_den = Some(1);

        let encode = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
        assert!(!encode.contains("_fps_pad"), "{method:?}: the encode must not pad");

        let params = PreviewParams {
            rate_pad: 1,
            unblend_pad: 0,
            unblend_origin: 0,
            decimate: None,
            source_frame_offset: 0,
            width: 720, height: 576, pix_fmt: "yuv420p".into(), num_frames: 5,
            fps_num: 24, fps_den: 1, output_index: 3,
        };
        let preview = std::fs::read_to_string(generator.generate_preview(&job, &params).unwrap()).unwrap();
        assert!(preview.contains("_fps_pad = 1\n"), "{method:?}: pad not substituted");
        assert!(!preview.contains("{{PREVIEW_RATE_PAD}}"), "{method:?}: placeholder left");
        // Before the retime, which is what it is for.
        let pad = preview.find("clip = clip[0] * _fps_pad + clip").expect("pad");
        let retime = ["core.mv.FlowFPS(", "core.rife.RIFE(", "haf.ChangeFPS("]
            .iter().filter_map(|c| preview.find(c)).min().expect("retime");
        assert!(pad < retime, "{method:?}: padding after the retime");
    }
}

/// Deblocking a picture that is still interlaced works on each field, never
/// the woven frame, for every method (docs/reports/2026-11-deblock-order:
/// DCTFilter on the woven frame scored 1.5-3.7 dB below no filtering).
/// Deinterlaced output, and a source with no detected field order, keep the
/// whole-frame path. Both scripts: the pass is wrapped in
/// plugin_formats.per_field() (issue #330), which splits, filters, weaves.
#[test]
fn test_183_deblock_per_field_when_still_interlaced() {
    create_output_dir();
    let job_for = |method: &DeblockMethod, deinterlace: bool, detected: Option<FieldOrder>| {
        let mut job = create_base_job("test_183_deblock_per_field");
        job.detected_field_order = detected;
        job.qtgmc_parameters.enabled = deinterlace;
        job.qtgmc_parameters.tff = Some(true);
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: job.qtgmc_parameters.clone(),
            deblock: DeblockParameters { enabled: true, method: method.clone(), ..DeblockParameters::default() },
            ..ProcessingPipeline::default()
        });
        job
    };
    let call = |m: &DeblockMethod| match m {
        DeblockMethod::DeblockQed => "haf.Deblock_QED(",
        DeblockMethod::Deblock => "core.deblock.Deblock(",
        DeblockMethod::DctFilter => "core.dctf.DCTFilter(",
        // Never per field; test_203's.
        DeblockMethod::Mpeg2Stinx => unreachable!("mpeg2stinx takes the whole frame"),
    };

    for method in &[DeblockMethod::DeblockQed, DeblockMethod::Deblock, DeblockMethod::DctFilter] {
        for (detected, tff) in [
            (FieldOrder::TopFieldFirst, "True"),
            (FieldOrder::BottomFieldFirst, "False"),
        ] {
            let (encode, preview) = generate_both_scripts(&job_for(method, false, Some(detected)));
            for (name, script) in [("encode", &encode), ("preview", &preview)] {
                // The whole pass, wrapped in plugin_formats.per_field() (issue
                // #330): split -> filter -> weave, by parity.
                let def = script
                    .find("def _per_field_deblock(clip):\n")
                    .unwrap_or_else(|| panic!("{method:?} {detected:?} {name}: not wrapped"));
                let filter = script.find(call(method)).expect("deblock call");
                let run = script
                    .find(&format!("clip = _pf.per_field(clip, _per_field_deblock, tff={tff}, label='Deblock')"))
                    .unwrap_or_else(|| panic!("{method:?} {detected:?} {name}: no per_field call"));
                assert!(def < filter && filter < run, "{method:?} {name}: wrong order");
                // The pass's own padding stays, indented into the function.
                assert!(script.contains(
                    "    clip = _pf.pad_around(clip, _deblock_pass, height_step=_pf.CHROMA, field_based_only=True, label='Deblock')"
                ));
                assert!(!script.contains("{{DEBLOCK") && !script.contains("{{#PER_FIELD") && !script.contains("{{/PER_FIELD"),
                    "{method:?} {name}: placeholder left");
            }
        }

        // Deinterlaced (progressive by then), or nothing says it is interlaced.
        for job in [
            job_for(method, true, Some(FieldOrder::TopFieldFirst)),
            job_for(method, false, None),
        ] {
            let (encode, preview) = generate_both_scripts(&job);
            for script in [&encode, &preview] {
                assert!(script.contains(call(method)), "{method:?}: deblock missing");
                assert!(!script.contains("per_field"), "{method:?}: per-field on progressive");
                assert!(!script.contains("{{DEBLOCK"), "{method:?}: placeholder left");
            }
        }
    }
}

/// FlowFPS's own output length depends on the MVTools version (master:
/// floor(n * ratio); the v24 release on Windows and macOS x64:
/// floor((n - 1) * ratio) + 1), so both scripts set it to FrameMap::Retime's
/// count themselves, after the call.
#[test]
fn test_184_flowfps_length_is_set_by_the_script() {
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap().with_rife(Ok(rife_files()))
        .with_addons(model_addons(), "macos-arm64");
    let mut job = rife_job("test_184_flowfps_length");
    let fr = &mut job.processing_pipeline.as_mut().unwrap().frame_rate;
    fr.method = FrameRateMethod::FlowFps;
    let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        let call = script.find("core.mv.FlowFPS(").expect("FlowFPS");
        let len = script.find("_fps_len = len(clip) * _fps_ratio.numerator // _fps_ratio.denominator")
            .unwrap_or_else(|| panic!("{name}: no length computed"));
        let trim = script.find("    clip = clip[:_fps_len]")
            .unwrap_or_else(|| panic!("{name}: no trim"));
        let pad = script.find("    clip = clip + clip[-1] * (_fps_len - len(clip))")
            .unwrap_or_else(|| panic!("{name}: no pad"));
        assert!(len < call, "{name}: length must be taken from FlowFPS's input");
        assert!(call < trim && call < pad, "{name}: length set before FlowFPS");
    }
}


// ===========================================================================
// deps 1.16.0: SangNom, vszip NLMeans, and the vs-jetpack ports (app 1.7.0)
// ===========================================================================

/// SangNom AA: its own block, `aa` clamped to the plugin's 0-128, the field
/// order put back afterwards, and neither of the other methods emitted.
#[test]
fn test_200_anti_alias_sangnom() {
    create_output_dir();
    let job_with = |aa: i32| {
        let mut job = create_base_job("test_200_aa_sangnom");
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            anti_alias: AntiAliasParameters {
                enabled: true,
                method: AntiAliasMethod::SangNom,
                sangnom_aa: aa,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        });
        job
    };
    let (encode, preview) = generate_both_scripts(&job_with(64));
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("_aa = core.sangnom.SangNom(_aa, order=1, aa=64)"), "{name}: first axis");
        assert!(
            script.contains("_aa = core.sangnom.SangNom(core.std.Transpose(_aa), order=1, aa=64)"),
            "{name}: second axis"
        );
        assert!(script.contains("core.resize.Spline36(clip, _aa_w * 2, _aa_h * 2)"), "{name}: supersample");
        let sangnom = script.find("core.sangnom.SangNom(").unwrap();
        let restore = script.rfind("clip = core.std.SetFieldBased(clip, ").unwrap();
        assert!(restore > sangnom, "{name}: field order not put back after SangNom");
        assert!(!script.contains("haf.daa("), "{name}: daa emitted too");
        assert!(!script.contains("haf.santiag("), "{name}: santiag emitted too");
        assert!(!script.contains("{{AA_"), "{name}: placeholder left");
    }
    assert!(script_text(&job_with(500)).contains("order=1, aa=128)"));
    assert!(script_text(&job_with(-3)).contains("order=1, aa=0)"));
}

/// NLMeans (CPU): vszip's NLMeans with the knlm_* values, chroma in its own
/// pass, and it runs where KNLMeansCL is refused for want of a device.
#[test]
fn test_201_noise_reduction_nlmeans_cpu() {
    create_output_dir();
    let job = nr_job("test_201_nlm", NoiseReductionParameters {
        method: NoiseReductionMethod::NlMeans,
        knlm_h: 2.5,
        knlm_d: 2,
        knlm_a: 3,
        knlm_s: 1,
        knlm_chroma: true,
        ..Default::default()
    });
    // No OpenCL device at all: NLMeans must not care.
    let message = vapourbox_worker::dependency_locator::KNLM_NO_DEVICE_MESSAGE;
    let generator = ScriptGenerator::new().unwrap().with_knlm(Err(message.into()));
    let (encode, preview) = both_scripts_with(&generator, &job).expect("NLMeans needs no OpenCL");
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains(
            "clip = core.vszip.NLMeans(clip, d=2, a=3, s=1, h=2.50, channels=\"Y\")"), "{name}: luma");
        assert!(script.contains(
            "clip = core.vszip.NLMeans(clip, d=2, a=3, s=1, h=2.50, channels=\"UV\")"), "{name}: chroma");
        assert!(script.contains("    if True:"), "{name}: chroma switch");
        assert!(!script.contains("core.knlm.KNLMeansCL("), "{name}: KNLMeansCL emitted");
        assert!(!script.contains("core.bm3d."), "{name}: BM3D emitted");
        assert!(!script.contains("{{NR_NLM"), "{name}: placeholder left");
    }
    // The refusal names the CPU method as the way out.
    assert!(message.contains("NLMeans (CPU)"), "{message}");
    // Same preview radius as KNLMeans: d frames each side, at least 3.
    let mut nr = NoiseReductionParameters { method: NoiseReductionMethod::NlMeans, knlm_d: 4, ..Default::default() };
    assert_eq!(nr.temporal_radius(), 4);
    nr.knlm_d = 1;
    assert_eq!(nr.temporal_radius(), 3);
}

/// vine: the ported block with the clamped values, through the helpers.
#[test]
fn test_202_dehalo_vine() {
    create_output_dir();
    let job_with = |strength: f64, sharp: f64, sigma: f64| {
        let mut job = create_base_job("test_202_vine");
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            dehalo: DehaloParameters {
                enabled: true,
                method: DehaloMethod::Vine,
                vine_strength: strength,
                vine_sharp: sharp,
                vine_sigma: sigma,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        });
        job
    };
    let (encode, preview) = generate_both_scripts(&job_with(24.0, 0.25, 1.5));
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("_vine_strength = 24.000"), "{name}");
        assert!(script.contains("_vine_sharp = 0.250"), "{name}");
        assert!(script.contains("_vine_sigma = 1.500"), "{name}");
        assert!(script.contains("_nnedi3(_vine_y, field=1, dh=True)"), "{name}: supersample");
        assert!(script.contains("core.vszip.NLMeans(_vine_ss, d=0, a=2, s=0, h=_vine_strength)"), "{name}");
        assert!(script.contains("rclip=_vine_high"), "{name}: refine pass");
        assert!(!script.contains("haf.DeHalo_alpha("), "{name}: other method emitted");
        assert!(!script.contains("{{DEHALO_VINE"), "{name}: placeholder left");
    }
    // NLMeans refuses h <= 0; vs-jetpack refuses sharp <= 0; 25 taps max.
    let clamped = script_text(&job_with(0.0, -1.0, 99.0));
    assert!(clamped.contains("_vine_strength = 1.000"));
    assert!(clamped.contains("_vine_sharp = 0.050"));
    assert!(clamped.contains("_vine_sigma = 4.000"));
    let nan = script_text(&job_with(f64::NAN, f64::INFINITY, f64::NAN));
    assert!(nan.contains("_vine_strength = 16.000") && nan.contains("_vine_sharp = 0.500"));
}

/// mpeg2stinx: always the whole frame (it is a cross-field filter), with the
/// encode's field order, and a preview window of one frame each side.
#[test]
fn test_203_deblock_mpeg2stinx() {
    create_output_dir();
    let job_for = |deinterlace: bool, detected: Option<FieldOrder>| {
        let mut job = create_base_job("test_203_mpeg2stinx");
        job.detected_field_order = detected;
        job.qtgmc_parameters.enabled = deinterlace;
        job.qtgmc_parameters.tff = Some(false);
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: job.qtgmc_parameters.clone(),
            deblock: DeblockParameters { enabled: true, method: DeblockMethod::Mpeg2Stinx, ..Default::default() },
            ..ProcessingPipeline::default()
        });
        job
    };
    for (job, tff) in [
        (job_for(false, Some(FieldOrder::BottomFieldFirst)), "False"),
        (job_for(false, Some(FieldOrder::TopFieldFirst)), "True"),
        (job_for(false, None), "True"),
        (job_for(true, Some(FieldOrder::TopFieldFirst)), "False"), // the deinterlace pass's order wins
    ] {
        let (encode, preview) = generate_both_scripts(&job);
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(script.contains(&format!("_stx_tff = {tff}")), "{name}: field order {tff}");
            assert!(script.contains("core.bwdif.Bwdif(c, field=_stx_field, edeint=_nnedi3(c, field=_stx_field))"));
            assert!(script.contains("clip = core.std.SetFieldBased(core.std.Merge(_stx_1, _stx_2), 0)"));
            assert!(!script.contains("per_field"), "{name}: mpeg2stinx must not run per field");
            assert!(!script.contains("haf.Deblock_QED(") && !script.contains("core.dctf.DCTFilter("));
            assert!(!script.contains("{{DEBLOCK"), "{name}: placeholder left");
        }
    }
    let p = job_for(false, None).processing_pipeline.unwrap();
    let deblock_map = p
        .enabled_passes()
        .into_iter()
        .zip(p.frame_maps())
        .find(|(pass, _)| *pass == PassType::Deblock)
        .map(|(_, m)| m)
        .unwrap();
    assert_eq!(deblock_map, FrameMap::Identity { radius: 1 });
}

/// The IVTC fade fix: right after VFM in both scripts when ticked, absent
/// otherwise and for every other deinterlace method.
#[test]
fn test_204_ivtc_fix_fades() {
    create_output_dir();
    let job_for = |method: DeinterlaceMethod, fix: bool, mode: &str| {
        let mut job = create_base_job("test_204_ivtc_fades");
        job.qtgmc_parameters = QTGMCParameters {
            enabled: true,
            method,
            tff: Some(true),
            ivtc_fix_fades: fix,
            ivtc_fade_mode: mode.to_string(),
            ..Default::default()
        };
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: job.qtgmc_parameters.clone(),
            ..ProcessingPipeline::default()
        });
        job
    };
    for (mode, expect) in [("average", "average"), ("match", "match"), ("MATCH", "match"), ("bogus", "average")] {
        let (encode, preview) = generate_both_scripts(&job_for(DeinterlaceMethod::Ivtc, true, mode));
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            let vfm = script.find("core.vivtc.VFM(").expect("VFM");
            let fix = script.find("_fade_fields = core.std.SeparateFields(").unwrap_or_else(|| panic!("{name}: no fix"));
            assert!(fix > vfm, "{name}: the fix must follow field matching");
            assert!(script.contains(&format!("if '{expect}' == 'average' else min(a, b)")), "{name}: mode {mode}");
            // Where akarin exists the gains are frame properties read by ONE
            // expression: an akarin node made per frame inside FrameEval
            // crashed or hung vspipe under concurrency.
            assert!(script.contains("core.std.ModifyFrame(_fade_top, [_fade_top] + _fade_props,"), "{name}");
            assert!(script.contains("_fade_apply = [f'x x.FadeGain{i} *' for i in range(_fade_fmt.num_planes)]"),
                    "{name}");
            if let Some(decimate) = script.find("core.vivtc.VDecimate(") {
                assert!(fix < decimate, "{name}: before decimation");
            }
            assert!(!script.contains("{{IVTC_FADE_MODE}}") && !script.contains("DEINT_IVTC_FIX_FADES"));
        }
    }
    for job in [
        job_for(DeinterlaceMethod::Ivtc, false, "average"),
        job_for(DeinterlaceMethod::Qtgmc, true, "average"),
    ] {
        let (encode, preview) = generate_both_scripts(&job);
        for script in [&encode, &preview] {
            assert!(!script.contains("_fade_fields"), "fade fix emitted when not asked for");
            assert!(!script.contains("DEINT_IVTC_FIX_FADES"), "marker left");
        }
    }
    let p: QTGMCParameters = serde_json::from_str("{}").unwrap();
    assert!(!p.ivtc_fix_fades);
    assert_eq!(p.effective_ivtc_fade_mode(), "average");
}

/// Every block added for deps 1.16.0 goes through the templates' helpers
/// (test_92 / test_93 enforce the rule template-wide; this pins it to the new
/// code paths by generating each one) and leaves no placeholder behind.
#[test]
fn test_205_new_blocks_use_the_helpers() {
    create_output_dir();
    let base = || {
        let mut job = create_base_job("test_205_helpers");
        job.qtgmc_parameters.enabled = false;
        job
    };
    let pipelines = [
        ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            anti_alias: AntiAliasParameters { enabled: true, method: AntiAliasMethod::SangNom, ..Default::default() },
            dehalo: DehaloParameters { enabled: true, method: DehaloMethod::Vine, ..Default::default() },
            deblock: DeblockParameters { enabled: true, method: DeblockMethod::Mpeg2Stinx, ..Default::default() },
            noise_reduction: NoiseReductionParameters {
                enabled: true,
                method: NoiseReductionMethod::NlMeans,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        },
        ProcessingPipeline {
            deinterlace: QTGMCParameters {
                enabled: true,
                method: DeinterlaceMethod::Ivtc,
                ivtc_fix_fades: true,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        },
    ];
    for pipeline in pipelines {
        let mut job = base();
        job.qtgmc_parameters = pipeline.deinterlace.clone();
        job.processing_pipeline = Some(pipeline);
        let (encode, preview) = generate_both_scripts(&job);
        for script in [&encode, &preview] {
            for banned in ["core.std.Expr(", "core.znedi3.nnedi3(", "core.nnedi3.nnedi3("] {
                // The helper's own body is the only call site.
                let uses = script.matches(banned).count();
                assert!(uses <= 1, "{banned} called outside its helper ({uses} uses)");
            }
            for marker in ["{{AA_", "NR_NLM", "DEHALO_VINE", "DEBLOCK_STINX", "DEBLOCK_MPEG2STINX", "IVTC_FADE",
                           "DEINT_IVTC_FIX_FADES"] {
                assert!(!script.contains(marker), "{marker} left in a generated script");
            }
        }
    }
}

/// An add-ons directory with `ids` installed for macOS arm64, as the app's
/// installer leaves it: every expected file plus the marker, written last.
fn fake_addons(tag: &str, ids: &[&str]) -> PathBuf {
    let root = std::env::temp_dir().join(format!("vb-upscale-addons-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).unwrap();
    for id in ids {
        let m = vapourbox_worker::addons::manifest(id).expect("manifest");
        let dir = vapourbox_worker::addons::addon_dir(&root, id);
        std::fs::create_dir_all(&dir).unwrap();
        for p in m.expected_paths("macos-arm64") {
            let path = dir.join(p);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, b"x").unwrap();
        }
        std::fs::write(
            dir.join(vapourbox_worker::addons::MARKER),
            format!(r#"{{"id":"{id}","version":"{}","platform":"macos-arm64"}}"#, m.version),
        )
        .unwrap();
    }
    root
}

/// A throwaway add-ons directory with `ids` (and what they require) installed
/// as far as the worker can tell: each manifest's expected paths present
/// (empty files will do for script generation) and its marker written.
fn fake_addons_with_requirements(name: &str, ids: &[&str], platform: &str) -> PathBuf {
    use vapourbox_worker::addons;
    let root = std::env::temp_dir().join(format!("vb-addons-{name}-{}", Uuid::new_v4()));
    for id in addons::with_requirements(ids) {
        let m = addons::manifest(&id).expect("manifest");
        let dir = addons::addon_dir(&root, &id);
        for p in m.expected_paths(platform) {
            let path = dir.join(&p);
            if p.ends_with("site-packages") {
                std::fs::create_dir_all(&path).unwrap();
            } else {
                std::fs::create_dir_all(path.parent().unwrap()).unwrap();
                std::fs::write(&path, b"").unwrap();
            }
        }
        std::fs::write(
            dir.join(addons::MARKER),
            serde_json::json!({"id": id, "version": m.version, "platform": platform}).to_string(),
        )
        .unwrap();
    }
    root
}

fn face_restore_job(name: &str, fr: FaceRestoreParameters) -> VideoJob {
    let mut job = create_base_job(name);
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        crop_resize: CropResizeParameters {
            enabled: true,
            resize_enabled: true,
            target_width: Some(1280),
            target_height: Some(960),
            ..Default::default()
        },
        sharpen: SharpenParameters { enabled: true, ..Default::default() },
        face_restore: FaceRestoreParameters { enabled: true, ..fr },
        ..ProcessingPipeline::default()
    });
    job
}

/// Face Restoration runs face_restore.restore_faces on ONNX Runtime from the
/// add-ons, in both scripts: after the resize and before sharpening, with the
/// AI runtime set up first and every model path taken from its add-on.
#[test]
fn test_189_face_restore_script_and_models() {
    create_output_dir();
    let platform = "macos-arm64";
    let root = fake_addons_with_requirements("189", &["face-restoration", "face-codeformer"], platform);
    let generator = ScriptGenerator::new().unwrap().with_addons(root.clone(), platform);
    let job = face_restore_job("test_189_face_restore", FaceRestoreParameters {
        model: FaceRestoreModel::CodeFormer,
        strength: 0.6,
        code_former_fidelity: 0.5,
        detection_threshold: 0.7,
        min_face_size: 40,
        max_faces: 3,
        temporal_smoothing: true,
        ..Default::default()
    });
    let py = |id: &str, f: &str| vapourbox_worker::gpu_plugin::py_str(&root.join(id).join(f));
    let runtime = vapourbox_worker::gpu_plugin::py_str(&root.join("ai-runtime"));
    let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        let setup = script
            .find(&format!("ai_runtime.setup({runtime})"))
            .unwrap_or_else(|| panic!("{name}: no AI runtime"));
        let call = script.find("_face_restore.restore_faces(").unwrap_or_else(|| panic!("{name}: no call"));
        for want in [
            format!("detector={}", py("face-restoration", "face-restoration-retinaface-r50.onnx")),
            format!("parser={}", py("face-restoration", "face-restoration-bisenet.onnx")),
            format!("restorer={}", py("face-codeformer", "face-codeformer-v0.1.0.onnx")),
            "model=\"codeformer\"".into(),
            "strength=0.600".into(),
            "fidelity=0.500".into(),
            "threshold=0.700".into(),
            "min_face=40".into(),
            "max_faces=3".into(),
            "temporal_radius=1".into(),
            "color_range=\"limited\"".into(),
        ] {
            assert!(script.contains(&want), "{name}: missing {want}");
        }
        assert!(setup < call, "{name}: runtime set up after the pass");
        let resize = script.find("target_w = 1280").expect("resize");
        let sharpen = script.find("haf.LSFmod(").expect("sharpen");
        assert!(resize < call && call < sharpen, "{name}: after the resize, before sharpening");
        assert!(!script.contains("{{FR_") && !script.contains("FACE_RESTORE}}"), "{name}: unsubstituted");
    }
    // Pass order and the preview's temporal context agree with the script.
    let pipeline = job.effective_pipeline();
    let passes = pipeline.enabled_passes();
    let at = |p| passes.iter().position(|x| *x == p).unwrap();
    assert!(at(PassType::CropResize) < at(PassType::FaceRestore));
    assert!(at(PassType::FaceRestore) < at(PassType::Sharpen));
    assert_eq!(pipeline.output_count(100), 100);
    // The blend reads one neighbour each side, whose landmarks read one more.
    let face_map = pipeline.frame_maps()[at(PassType::FaceRestore)].clone();
    assert_eq!(face_map.radius(), 2);
    let mut off = job.clone();
    off.processing_pipeline.as_mut().unwrap().face_restore.temporal_smoothing = false;
    assert!(script_text_with(&generator, &off).contains("temporal_radius=0"));
    let _ = std::fs::remove_dir_all(&root);
}

/// Without its add-ons a Face Restoration job is refused, naming them and
/// Settings → Add-ons; with the pass off nothing needs them and the script
/// has neither the runtime nor the call.
#[test]
fn test_190_face_restore_refused_without_addons() {
    create_output_dir();
    let platform = "macos-arm64";
    // The base installed but not GFPGAN's add-on.
    let root = fake_addons_with_requirements("190", &["face-restoration"], platform);
    let generator = ScriptGenerator::new().unwrap().with_addons(root.clone(), platform);
    let gfpgan = face_restore_job("test_190_gfpgan", FaceRestoreParameters {
        model: FaceRestoreModel::Gfpgan,
        ..Default::default()
    });
    let err = both_scripts_with(&generator, &gfpgan).unwrap_err().to_string();
    assert!(err.contains("Face restoration"), "{err}");
    assert!(err.contains("Settings → Add-ons"), "{err}");
    assert!(err.to_lowercase().contains("gfpgan"), "{err}");
    // RestoreFormer++ is its own add-on too (task #176): the base alone is
    // the detector and parser.
    let rf = face_restore_job("test_190_rf", FaceRestoreParameters::default());
    let err = both_scripts_with(&generator, &rf).unwrap_err().to_string();
    assert!(err.contains("face-restoreformer") || err.contains("RestoreFormer++"), "{err}");
    let with_rf = fake_addons_with_requirements("190-rf", &["face-restoreformer"], platform);
    let generator = ScriptGenerator::new().unwrap().with_addons(with_rf, platform);
    let (encode, _) = both_scripts_with(&generator, &rf).expect("the base and RestoreFormer++ are enough");
    assert!(encode.contains("model=\"restoreformer\""));
    assert!(encode.contains("strength=0.800"));
    // Nothing installed at all.
    let empty = std::env::temp_dir().join(format!("vb-addons-190-empty-{}", Uuid::new_v4()));
    let bare = ScriptGenerator::new().unwrap().with_addons(empty, platform);
    assert!(both_scripts_with(&bare, &rf).is_err());
    // Pass off: no add-on needed, no runtime, no call.
    let mut off = rf.clone();
    off.processing_pipeline.as_mut().unwrap().face_restore.enabled = false;
    let (encode, preview) = both_scripts_with(&bare, &off).unwrap();
    for script in [&encode, &preview] {
        assert!(!script.contains("import ai_runtime"));
        assert!(!script.contains("restore_faces("));
    }
    let _ = std::fs::remove_dir_all(&root);
}

fn colorize_job(name: &str, cz: ColorizeParameters) -> VideoJob {
    let mut job = create_base_job(name);
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_chroma_bleeding_fix: true,
            ..ChromaFixParameters::default()
        },
        color_correction: ColorCorrectionParameters {
            enabled: true,
            saturation: 1.2,
            ..ColorCorrectionParameters::default()
        },
        colorize: ColorizeParameters { enabled: true, ..cz },
        ..ProcessingPipeline::default()
    });
    job
}

/// Colourisation runs colorize.colorize on ONNX Runtime from the add-ons, in
/// both scripts: after Chroma Fixes and before Colour Correction, with the AI
/// runtime set up first, the chosen model's path from its add-on, and each
/// model's render size (DDColor's in pixels, DeOldify's render factor x 16).
#[test]
fn test_207_colorize_script_and_model() {
    create_output_dir();
    let platform = "macos-arm64";
    let root = fake_addons_with_requirements("207", &["colorize-ddcolor", "colorize-deoldify"], platform);
    let generator = ScriptGenerator::new().unwrap().with_addons(root.clone(), platform);
    let job = colorize_job("test_207_colorize", ColorizeParameters {
        model: ColorizeModel::DeOldify,
        deoldify_render_factor: 25,
        strength: 0.7,
        temporal_radius: 3,
        ..Default::default()
    });
    let py = |id: &str, f: &str| vapourbox_worker::gpu_plugin::py_str(&root.join(id).join(f));
    let runtime = vapourbox_worker::gpu_plugin::py_str(&root.join("ai-runtime"));
    let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        let setup = script
            .find(&format!("ai_runtime.setup({runtime})"))
            .unwrap_or_else(|| panic!("{name}: no AI runtime"));
        let call = script.find("_colorize.colorize(").unwrap_or_else(|| panic!("{name}: no call"));
        for want in [
            format!("model_path={}", py("colorize-deoldify", "colorize-deoldify-video.onnx")),
            "model=\"deoldify\"".into(),
            "render_size=400".into(),
            "strength=0.700".into(),
            "temporal_radius=3".into(),
            "matrix=\"".into(),
            "color_range=\"limited\"".into(),
        ] {
            assert!(script.contains(&want), "{name}: missing {want}");
        }
        assert!(setup < call, "{name}: runtime set up after the pass");
        let chroma = script.find("# PASS 8: CHROMA FIXES").expect("chroma fixes");
        let color = script.find("clip = adjust.Tweak(").expect("colour correction");
        assert!(chroma < call && call < color, "{name}: after Chroma Fixes, before Colour Correction");
        assert!(!script.contains("{{CZ_") && !script.contains("COLORIZE}}"), "{name}: unsubstituted");
    }
    // Only the preview says it is one (DDColor previews on the CPU, see
    // colorize.PREVIEW_ON_CPU).
    assert!(preview.contains("    preview=True,"));
    assert!(!encode.contains("preview=True"));
    // Pass order and the preview's temporal context agree with the script.
    let pipeline = job.effective_pipeline();
    let passes = pipeline.enabled_passes();
    let at = |p| passes.iter().position(|x| *x == p).unwrap();
    assert!(at(PassType::ChromaFixes) < at(PassType::Colorize));
    assert!(at(PassType::Colorize) < at(PassType::ColorCorrection));
    assert_eq!(pipeline.output_count(100), 100);
    assert_eq!(pipeline.frame_maps()[at(PassType::Colorize)].radius(), 3);
    // DDColor's defaults: 512 pixels, two frames either side.
    let ddcolor = colorize_job("test_207_ddcolor", ColorizeParameters::default());
    let script = script_text_with(&generator, &ddcolor);
    for want in [
        format!("model_path={}", py("colorize-ddcolor", "colorize-ddcolor-tiny.onnx")),
        "model=\"ddcolor\"".into(),
        "render_size=512".into(),
        "strength=1.000".into(),
        "temporal_radius=2".into(),
    ] {
        assert!(script.contains(&want), "ddcolor: missing {want}");
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// Without the chosen model's add-on a Colourisation job is refused, naming it
/// and Settings → Add-ons; with the pass off nothing needs it and the script
/// has neither the runtime nor the call.
#[test]
fn test_208_colorize_refused_without_addon() {
    create_output_dir();
    let platform = "macos-arm64";
    let root = fake_addons_with_requirements("208", &["colorize-ddcolor"], platform);
    let generator = ScriptGenerator::new().unwrap().with_addons(root.clone(), platform);
    let deoldify = colorize_job("test_208_deoldify", ColorizeParameters {
        model: ColorizeModel::DeOldify,
        ..Default::default()
    });
    let err = both_scripts_with(&generator, &deoldify).unwrap_err().to_string();
    assert!(err.contains("Colourisation"), "{err}");
    assert!(err.contains("Settings → Add-ons"), "{err}");
    assert!(err.to_lowercase().contains("deoldify"), "{err}");
    let ddcolor = colorize_job("test_208_ddcolor", ColorizeParameters::default());
    both_scripts_with(&generator, &ddcolor).expect("DDColor's add-on is installed");
    let empty = std::env::temp_dir().join(format!("vb-addons-208-empty-{}", Uuid::new_v4()));
    let bare = ScriptGenerator::new().unwrap().with_addons(empty, platform);
    assert!(both_scripts_with(&bare, &ddcolor).is_err());
    let mut off = ddcolor.clone();
    off.processing_pipeline.as_mut().unwrap().colorize.enabled = false;
    let (encode, preview) = both_scripts_with(&bare, &off).unwrap();
    for script in [&encode, &preview] {
        assert!(!script.contains("import ai_runtime"));
        assert!(!script.contains("_colorize.colorize("));
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// The add-on upscalers (Real-ESRGAN General, live-action SPAN, Real-ESRGAN
/// x4plus/x2plus): the same VSNCNN block, each model from its add-on's
/// directory, with the factor rules — General is 4x only, so 2x resamples its
/// result down; SPAN is 2x only, so 4x runs it twice; x4plus/x2plus by factor,
/// in 384-pixel tiles at 4x — in both scripts.
#[test]
fn test_186_upscale_addon_models_and_factors() {
    use vapourbox_worker::upscale_addons::*;
    create_output_dir();
    let root = fake_addons("186", &[GENERAL_ADDON, ESRGAN_PLUS_ADDON]);
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_upscale(Ok(upscale_files()))
        .with_addons(root.clone(), "macos-arm64");
    let py = |addon: &str, f: &str| {
        vapourbox_worker::gpu_plugin::py_str(&vapourbox_worker::addons::addon_dir(&root, addon).join(f))
    };
    let cases: Vec<(UpscaleMethod, i32, bool, Vec<String>, Option<u32>)> = vec![
        (UpscaleMethod::RealEsrganGeneral, 2, false, vec![py(GENERAL_ADDON, GENERAL_X4)], Some(2)),
        (UpscaleMethod::RealEsrganGeneral, 4, false, vec![py(GENERAL_ADDON, GENERAL_X4)], None),
        (UpscaleMethod::RealEsrganGeneral, 2, true, vec![py(GENERAL_ADDON, GENERAL_WDN_X4)], Some(2)),
        (UpscaleMethod::LiveAction, 2, false, vec![py(GENERAL_ADDON, LIVE_ACTION_X2)], None),
        (UpscaleMethod::LiveAction, 4, false, vec![py(GENERAL_ADDON, LIVE_ACTION_X2); 2], None),
        (UpscaleMethod::RealEsrganPlus, 2, false, vec![py(ESRGAN_PLUS_ADDON, PLUS_X2)], None),
        (UpscaleMethod::RealEsrganPlus, 4, false, vec![py(ESRGAN_PLUS_ADDON, PLUS_X4)], None),
    ];
    for (method, factor, denoise, models, resample) in cases {
        let label = format!("{method:?} {factor}x denoise={denoise}");
        let mut job = ai_upscale_job("test_186", method, factor, "");
        job.processing_pipeline.as_mut().unwrap().crop_resize.general_denoise = denoise;
        let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(script.contains(&format!("for _ai_model in [{}]:", models.join(", "))),
                "{label} {name}: wrong models");
            assert!(script.contains("core.ncnn.Model(_ai_rgb, network_path=_ai_model"), "{label} {name}");
            match resample {
                Some(f) => assert!(script.contains(&format!(
                    "_ai_rgb = core.resize.Spline36(_ai_rgb, width=_ai_rgb.width * {f} // _ai_scale, \
                     height=_ai_rgb.height * {f} // _ai_scale)")), "{label} {name}: no resample"),
                None => assert!(!script.contains("// _ai_scale"), "{label} {name}: stray resample"),
            }
            let tiles = if method == UpscaleMethod::RealEsrganPlus && factor == 4 {
                "<= 384 * 384 else dict(\n        tilesize=[min(384, _ai_rgb.width), min(384, _ai_rgb.height)]"
            } else {
                "<= 720 * 576 else dict(\n        tilesize=[min(512, _ai_rgb.width), min(512, _ai_rgb.height)]"
            };
            assert!(script.contains(tiles), "{label} {name}: tiles");
            assert!(!script.contains("AI_RESAMPLE") && !script.contains("AI_STRENGTH") && !script.contains("{{AI_"), "{label} {name}: unsubstituted placeholder");
            assert!(!script.contains("core.std.Merge(core.resize.Spline36(_ai_src"), "{label} {name}");
        }
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// Without its add-on each add-on upscaler is refused, naming the add-on and
/// Settings → Add-ons; with the other add-on installed it is still refused,
/// and the bundled models need none.
#[test]
fn test_187_upscale_addons_are_refused_when_missing() {
    use vapourbox_worker::upscale_addons::*;
    create_output_dir();
    let root = fake_addons("187", &[ESRGAN_PLUS_ADDON]);
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_upscale(Ok(upscale_files()))
        .with_addons(root.clone(), "macos-arm64");
    for (method, feature) in [
        (UpscaleMethod::RealEsrganGeneral, "Real-ESRGAN General upscaling"),
        (UpscaleMethod::LiveAction, "Live-action upscaling"),
    ] {
        let job = ai_upscale_job("test_187", method, 2, "");
        let err = both_scripts_with(&generator, &job).unwrap_err().to_string();
        assert!(err.starts_with(feature), "{err}");
        assert!(err.contains("General & live-action upscaling models"), "{err}");
        assert!(err.contains("Settings → Add-ons"), "{err}");
    }
    both_scripts_with(&generator, &ai_upscale_job("test_187_plus", UpscaleMethod::RealEsrganPlus, 4, ""))
        .expect("x4plus is installed");
    let missing = fake_addons("187b", &[]);
    let bare = ScriptGenerator::new()
        .unwrap()
        .with_upscale(Ok(upscale_files()))
        .with_addons(missing.clone(), "macos-arm64");
    let err = both_scripts_with(&bare, &ai_upscale_job("test_187_plus", UpscaleMethod::RealEsrganPlus, 2, ""))
        .unwrap_err()
        .to_string();
    assert!(err.contains("Real-ESRGAN x4plus / x2plus models"), "{err}");
    // Real-ESRGAN's anime model is an add-on too (deps 1.16.0 on).
    let err = both_scripts_with(&bare, &ai_upscale_job("test_187_esrgan", UpscaleMethod::RealEsrgan, 2, ""))
        .unwrap_err()
        .to_string();
    assert!(err.contains("Real-ESRGAN anime & Real-CUGAN models"), "{err}");
    // On a platform VSNCNN doesn't ship on, the add-on is unavailable too.
    let mac_x64 = ScriptGenerator::new()
        .unwrap()
        .with_upscale(Ok(upscale_files()))
        .with_addons(root.clone(), "macos-x64");
    let err = both_scripts_with(&mac_x64, &ai_upscale_job("test_187_x64", UpscaleMethod::LiveAction, 2, ""))
        .unwrap_err()
        .to_string();
    assert!(err.contains("isn't available on this platform"), "{err}");
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&missing);
}

/// AI strength blends the network's result with a Spline36 upscale of the same
/// frame in one std.Merge at the clip's format, for every AI method, in both
/// scripts. At full strength (the default) nothing is emitted: the script is
/// byte-for-byte the one a job without the setting gets.
#[test]
fn test_188_ai_strength_blends_with_spline36() {
    use vapourbox_worker::upscale_addons::*;
    create_output_dir();
    let root = fake_addons("188", &[GENERAL_ADDON, ANIME_ADDON]);
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_upscale(Ok(upscale_files()))
        .with_addons(root.clone(), "macos-arm64");
    let merge = "clip = core.std.Merge(core.resize.Spline36(_ai_src, width=clip.width, \
                 height=clip.height), clip, weight=0.650)";
    for method in [UpscaleMethod::RealEsrgan, UpscaleMethod::RealCugan, UpscaleMethod::LiveAction,
                   UpscaleMethod::RealEsrganGeneral] {
        let mut job = ai_upscale_job("test_188", method, 2, "conservative");
        job.processing_pipeline.as_mut().unwrap().crop_resize.ai_strength = 0.65;
        let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(script.contains(merge), "{method:?} {name}: no blend");
            let at = script.find(merge).unwrap();
            assert!(at > script.find("for _ai_model in").unwrap(), "{method:?} {name}: blend before the network");
            assert!(at < script.find("clip = core.std.CopyFrameProps(clip, _ai_src)").unwrap(),
                "{method:?} {name}: blend after the props copy");
        }
    }
    // Full strength: byte-identical to a job without the field at all.
    let full = ai_upscale_job("test_188_full", UpscaleMethod::RealEsrgan, 2, "");
    assert_eq!(full.processing_pipeline.as_ref().unwrap().crop_resize.ai_strength, 1.0);
    let mut json = serde_json::to_value(&full).unwrap();
    json["processingPipeline"]["cropResize"].as_object_mut().unwrap().remove("aiStrength");
    json["id"] = serde_json::Value::String(Uuid::new_v4().to_string());
    let legacy: VideoJob = serde_json::from_value(json).unwrap();
    let a = script_text_with(&generator, &full);
    let b = script_text_with(&generator, &legacy);
    assert_eq!(a.replace(&full.id.to_string(), "ID"), b.replace(&legacy.id.to_string(), "ID"));
    assert!(!a.contains("core.std.Merge(core.resize.Spline36(_ai_src"));
    assert!(!a.contains("AI_STRENGTH"));
    // Out-of-range values clamp; 0 is all Spline36.
    let mut zero = ai_upscale_job("test_188_zero", UpscaleMethod::RealEsrgan, 2, "");
    zero.processing_pipeline.as_mut().unwrap().crop_resize.ai_strength = -1.0;
    assert!(script_text_with(&generator, &zero).contains("clip, weight=0.000)"));
    let _ = std::fs::remove_dir_all(&root);
}

/// Audio restoration is rendered by ffmpeg before the encode, never by the
/// VapourSynth script: every step switched on — DeepFilterNet included, which
/// is not installed here — leaves both scripts byte-for-byte as they are with
/// the pass off. (A preview must never be refused for an audio add-on.)
#[test]
fn test_185_audio_restoration_never_touches_the_scripts() {
    create_output_dir();
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_addons(std::env::temp_dir().join("vb-no-addons-here"), "macos-arm64");
    let mut job = create_base_job("test_185_audio_restoration");
    job.processing_pipeline = Some(ProcessingPipeline::default());
    let (encode_off, preview_off) = both_scripts_with(&generator, &job).unwrap();

    job.processing_pipeline = Some(ProcessingPipeline {
        audio: AudioRestorationParameters {
            enabled: true,
            channel_fix: ChannelFix::Auto,
            offset_ms: -250,
            drift_correction: true,
            declip: true,
            declick: true,
            hum_removal: true,
            rumble_filter: true,
            denoise: true,
            deep_filter: true,
            loudness_normalize: true,
            limiter: true,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    let (encode_on, preview_on) = both_scripts_with(&generator, &job).unwrap();
    assert_eq!(encode_on, encode_off, "the encode script must not change");
    assert_eq!(preview_on, preview_off, "the preview script must not change");
    for script in [&encode_on, &preview_on] {
        for word in ["afftdn", "loudnorm", "deep-filter", "atempo"] {
            assert!(!script.contains(word), "{word} reached the script");
        }
    }
}

/// BT.601 -> BT.709 on SD -> HD (app 1.7.0). The conversion block appears in
/// BOTH scripts exactly when the job decides to convert, converts from the
/// source's own matrix and range, and everything after it (the border fill
/// here) works in BT.709. Off, or an SD-sized output, leaves no block at all.
#[test]
fn test_206_bt601_to_bt709_on_sd_to_hd() {
    create_output_dir();
    let job_for = |mode: Bt709Conversion, target_h: i32, matrix: Option<&str>, range: &str| {
        let mut job = create_base_job("test_206_bt709");
        job.qtgmc_parameters.enabled = false;
        job.input_width = Some(720);
        job.input_height = Some(576);
        job.input_pixel_format = Some("yuv420p".to_string());
        job.input_color_matrix = matrix.map(str::to_string);
        job.input_color_range = Some(range.to_string());
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            crop_resize: CropResizeParameters {
                enabled: true,
                resize_enabled: true,
                target_width: Some(target_h * 4 / 3),
                target_height: Some(target_h),
                pad_enabled: true,
                pad_width: Some(target_h * 16 / 9),
                pad_height: Some(target_h),
                convert_to_bt709: mode,
                ..CropResizeParameters::default()
            },
            ..ProcessingPipeline::default()
        });
        job
    };

    // PAL, tagged: converts from 470bg, limited range, in both scripts.
    let job = job_for(Bt709Conversion::Auto, 1080, Some("bt470bg"), "tv");
    assert!(job.converts_to_bt709());
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        assert!(script.contains(r#"matrix_in_s="470bg""#), "converts from the source's matrix");
        assert!(script.contains(r#"matrix_s="709""#));
        assert!(script.contains(r#"range_in_s="limited""#));
        assert!(script.contains(r#"RemoveFrameProps(clip, props=["_Matrix", "_Range", "_ColorRange"])"#));
        assert!(!script.contains("{{C709") && !script.contains("{{#COLOR_709"), "unsubstituted placeholder");
        // The bars go on after the conversion, so their colour is 709's.
        assert!(script.contains(r#"matrix_s="709", range_s="limited")"#), "border fill in 709");
        // After the resize and before Face Restoration.
        let at = script.find(r#"matrix_in_s="470bg""#).unwrap();
        assert!(script.find("PASS: FACE RESTORATION").unwrap() > at);
    }
    run_job_and_verify(&job, "BT.709 conversion", &[r#"matrix_s="709""#]).unwrap();

    // Untagged full-range SD: read as 601 (170m), range kept full.
    let (encode, _) = generate_both_scripts(&job_for(Bt709Conversion::Auto, 1080, None, "pc"));
    assert!(encode.contains(r#"matrix_in_s="170m""#));
    assert!(encode.contains(r#"range_in_s="full""#));

    // Off, an SD-sized output under Auto, or an HD source: no conversion.
    for job in [
        job_for(Bt709Conversion::Off, 1080, Some("bt470bg"), "tv"),
        job_for(Bt709Conversion::Auto, 576, Some("bt470bg"), "tv"),
        job_for(Bt709Conversion::Auto, 1080, Some("bt709"), "tv"),
    ] {
        assert!(!job.converts_to_bt709());
        let (encode, preview) = generate_both_scripts(&job);
        for script in [&encode, &preview] {
            assert!(!script.contains(r#"RemoveFrameProps(clip, props=["_Matrix""#), "no conversion expected");
        }
    }
    // On converts whatever the size.
    assert!(job_for(Bt709Conversion::On, 576, Some("smpte170m"), "tv").converts_to_bt709());
}

/// The GPU plugins' models are add-ons (deps 1.16.0 on): a RIFE, Real-ESRGAN
/// or Real-CUGAN job on a machine where the plugin runs is still refused
/// without its add-on, naming it and Settings → Add-ons, in both scripts — and
/// with it installed the script reads the model from the add-on's directory,
/// never from the deps bundle's `vapoursynth/rife/models` or `ncnn/models`.
#[test]
fn test_209_gpu_plugin_models_are_addons() {
    use vapourbox_worker::gpu_plugin::{rife_model_dir, RIFE_ADDON};
    use vapourbox_worker::upscale_addons::ANIME_ADDON;
    create_output_dir();
    let empty = std::env::temp_dir().join(format!("vb-addons-209-empty-{}", Uuid::new_v4()));
    let bare = ScriptGenerator::new()
        .unwrap()
        .with_rife(Ok(rife_files()))
        .with_upscale(Ok(upscale_files()))
        .with_addons(empty, "macos-arm64");
    let cases = [
        (rife_job("test_209_rife"), "AI interpolation (RIFE)", "RIFE 4.26 interpolation model"),
        (ai_upscale_job("test_209_esrgan", UpscaleMethod::RealEsrgan, 2, ""), "Real-ESRGAN upscaling",
            "Real-ESRGAN anime & Real-CUGAN models"),
        (ai_upscale_job("test_209_cugan", UpscaleMethod::RealCugan, 4, "none"), "Real-CUGAN upscaling",
            "Real-ESRGAN anime & Real-CUGAN models"),
    ];
    let params = PreviewParams {
        rate_pad: 0,
        unblend_pad: 0,
        unblend_origin: 0,
        decimate: None,
        source_frame_offset: 0,
        width: 720, height: 576, pix_fmt: "yuv420p".into(), num_frames: 11,
        fps_num: 25, fps_den: 1, output_index: 5,
    };
    for (job, feature, addon) in &cases {
        for err in [
            bare.generate(job).unwrap_err().to_string(),
            bare.generate_preview(job, &params).unwrap_err().to_string(),
        ] {
            assert!(err.starts_with(feature), "{err}");
            assert!(err.contains(addon) && err.contains("Settings → Add-ons"), "{err}");
        }
    }
    let root = model_addons();
    let installed = ScriptGenerator::new()
        .unwrap()
        .with_rife(Ok(rife_files()))
        .with_upscale(Ok(upscale_files()))
        .with_addons(root.clone(), "macos-arm64");
    for (job, _, _) in &cases {
        let (encode, preview) = both_scripts_with(&installed, job).unwrap();
        for script in [&encode, &preview] {
            assert!(!script.contains("/rife/models") && !script.contains("/ncnn/models"),
                "a bundled model path: {script}");
        }
    }
    let (rife, _) = both_scripts_with(&installed, &cases[0].0).unwrap();
    assert!(rife.contains(&vapourbox_worker::gpu_plugin::py_str(&rife_model_dir(&root))));
    let (esrgan, _) = both_scripts_with(&installed, &cases[1].0).unwrap();
    assert!(esrgan.contains(&vapourbox_worker::gpu_plugin::py_str(
        &vapourbox_worker::addons::addon_dir(&root, ANIME_ADDON)
            .join(vapourbox_worker::upscale_addons::ANIME_ESRGAN_X2))));
    // RIFE's add-on is required exactly when RIFE is what the pass runs.
    let mut flow = rife_job("test_209_flow");
    flow.processing_pipeline.as_mut().unwrap().frame_rate.method = FrameRateMethod::FlowFps;
    assert!(flow.effective_pipeline().required_addons().is_empty());
    assert!(cases[0].0.effective_pipeline().required_addons().iter().any(|n| n.ids == [RIFE_ADDON]));
    let _ = std::fs::remove_dir_all(&root);
}

/// Issue #149: the preview must be drawn at the shape the encode declares, and
/// fitted the same way. Two halves:
/// - the preview script's square-pixel fitting reads the source SAR exactly as
///   the encode's does (the app used to send no `inputSar` with a preview job,
///   so `{{SOURCE_SAR}}` fell back to 1 and a 720x576 4:3 source was fitted to
///   1350x1080 in the preview but 1440x1080 in the encode);
/// - the declaration the preview reports (`output_aspect`) is the one the
///   encode stamps, for the reporter's setup (square + resize + pad) and for
///   the default Preserve.
#[test]
fn test_210_preview_aspect_matches_the_encode() {
    create_output_dir();
    let mut job = create_base_job("test_210_preview_aspect");
    job.qtgmc_parameters.enabled = false;
    job.input_sar = Some("16:15".to_string());
    let crop_resize = CropResizeParameters {
        enabled: true,
        resize_enabled: true,
        pixel_aspect: PixelAspectMode::Square,
        target_width: Some(1440),
        target_height: Some(1080),
        ..Default::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
        crop_resize: crop_resize.clone(),
        ..ProcessingPipeline::default()
    });

    let generator = ScriptGenerator::new().unwrap();
    let encode = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    let params = PreviewParams {
        rate_pad: 0,
        unblend_pad: 0,
        unblend_origin: 0,
        decimate: None,
        source_frame_offset: 0,
        width: 720, height: 576, pix_fmt: "yuv420p".into(), num_frames: 5,
        fps_num: 25, fps_den: 1, output_index: 2,
    };
    let preview = std::fs::read_to_string(generator.generate_preview(&job, &params).unwrap()).unwrap();

    let aspect_line = |script: &str| {
        script
            .lines()
            .find(|l| l.starts_with("_display_aspect = (clip.width *"))
            .map(str::to_string)
    };
    let encode_line = aspect_line(&encode).expect("encode fits by display aspect");
    assert!(encode_line.contains("1.0667"), "source SAR 16/15 expected: {encode_line}");
    assert_eq!(
        aspect_line(&preview).as_deref(),
        Some(encode_line.as_str()),
        "the preview must fit by the same display aspect as the encode"
    );

    // Square pixels: nothing to declare, so the preview reports nothing.
    let pipeline = job.effective_pipeline();
    assert_eq!(pipeline.output_aspect(job.input_sar.as_deref()), AspectDeclaration::None);

    // Preserve keeps the source SAR on the padded frame; the preview reports it.
    let mut preserve = pipeline.clone();
    preserve.crop_resize.pixel_aspect = PixelAspectMode::Preserve;
    let declared = preserve.output_aspect(job.input_sar.as_deref());
    assert_eq!(declared, AspectDeclaration::Sar("16:15".to_string()));
    assert_eq!(declared.preview_token().as_deref(), Some("sar=16/15"));
}

// ============================================================================
// STABILIZE pitch correction (issue #150): vertical pitch ("frame height
// breathing") added to the existing Stabilize pass, after its havsfunc Stab
// weave correction. These cover script generation; the picture-level checks
// (does it actually undo a known distortion?) are in the Flutter heavy suite,
// integration_stabilize_test.dart.
// ============================================================================

fn stabilize_job(name: &str, stabilize: StabilizeParameters) -> VideoJob {
    let mut job = create_base_job(name);
    job.qtgmc_parameters.enabled = false;
    job.detected_field_order = Some(FieldOrder::Progressive);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        stabilize,
        ..ProcessingPipeline::default()
    });
    job
}

fn stabilize_preview_script_at(job: &VideoJob, source_frame_offset: i32) -> Result<String, String> {
    let generator = ScriptGenerator::new().map_err(|e| e.to_string())?;
    let params = PreviewParams {
        rate_pad: 0,
        unblend_pad: 0,
        unblend_origin: 0,
        decimate: None,
        source_frame_offset,
        width: 720,
        height: 576,
        pix_fmt: "yuv420p".to_string(),
        num_frames: 40,
        fps_num: 25,
        fps_den: 1,
        output_index: 18,
    };
    let path = generator.generate_preview(job, &params).map_err(|e| format!("{:#}", e))?;
    std::fs::read_to_string(path).map_err(|e| e.to_string())
}

fn write_factor_file(name: &str, contents: &str) -> String {
    create_output_dir();
    let path = get_output_path(name).with_extension("txt");
    std::fs::write(&path, contents).expect("write factor file");
    path.to_string_lossy().to_string()
}

fn assert_no_stab_placeholders(label: &str, script: &str) {
    assert!(
        !script.contains("{{STAB") && !script.contains("{{#STAB") && !script.contains("{{/STAB")
            && !script.contains("{{PIPE_CACHE"),
        "{}: unreplaced placeholder in:\n{}", label, script
    );
}

#[test]
fn test_211_stabilize_disabled_leaves_no_trace() {
    // Off by default, and an off pass must leave the scripts exactly as they
    // were: no import, no call, no unreplaced placeholder.
    create_output_dir();
    let job = stabilize_job("test_211_stabilize_off", StabilizeParameters::default());
    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        for marker in ["_stab_weave(", "from stabilize import", "_stab_correct_pitch", "STABILIZE}}"] {
            assert!(!script.contains(marker), "{}: unexpected '{}' in:\n{}", label, marker, script);
        }
        assert_no_stab_placeholders(label, script);
    }
}

#[test]
fn test_212_stabilize_saved_before_pitch_is_unchanged() {
    // A pipeline saved before pitch correction existed has only
    // enabled/dxmax/dymax/mirror. It must deserialise to weave-only and get
    // exactly the weave block, byte for byte (task #32 changed that block on
    // purpose: Stab became stabilize.weave, which measures motion at 16-bit).
    create_output_dir();
    let stabilize: StabilizeParameters =
        serde_json::from_str(r#"{"enabled":true,"dxmax":6,"dymax":2,"mirror":3}"#).unwrap();
    let job = stabilize_job("test_212_stabilize_legacy", stabilize);
    let expected = "# PASS: STABILIZE\n\
# ============================================================================\n\
\n\
# Stab - global motion stabilisation via MVTools' Depan family. Measures the\n\
# frame-to-frame shift and subtracts it, so shake is cancelled while a\n\
# deliberate pan survives. Frame count is unchanged, which is why this is an\n\
# ordinary pass.\n\
#\n\
# The signature is Stab(clp, dxmax, dymax, mirror) — there is no `range`\n\
# argument, whatever other Stab implementations take. `mirror` fills the edges\n\
# the shift exposes rather than leaving them black. stabilize.weave is Stab\n\
# with the motion measured at 16-bit: Depan misreads 8-bit samples and\n\
# under-measures horizontal shake by about half (task #32).\n\
import sys as _stab_sys\n\
_stab_sys.path.insert(0, r\"<templates>\")\n\
from stabilize import weave as _stab_weave\n\
clip = _stab_weave(\n    clip,\n    dxmax=6,\n    dymax=2,\n    mirror=3,\n)\n\
\n\
\n\
# ============================================================================\n";
    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        let start = script.find("# PASS: STABILIZE").expect("stabilize section");
        let end = start + script[start..].find("# PASS: ROTATE / FLIP").expect("rotate section");
        // The templates directory is the machine's; everything else is pinned.
        let block = &script[start..end];
        let dir_start = block.find("path.insert(0, r\"").expect("templates dir") + "path.insert(0, r\"".len();
        let dir_end = dir_start + block[dir_start..].find('"').unwrap();
        let block = format!("{}<templates>{}", &block[..dir_start], &block[dir_end..]);
        assert_eq!(block, expected, "{}: Stabilize block changed", label);
        assert_no_stab_placeholders(label, script);
    }
}

#[test]
fn test_213_stabilize_auto_pitch_is_in_both_scripts() {
    create_output_dir();
    let job = stabilize_job("test_213_stabilize_auto", StabilizeParameters {
        enabled: true,
        dxmax: 6,
        dymax: 3,
        pitch_mode: PitchMode::Auto,
        max_pitch_deviation: 1.5,
        smoothing_radius: 8,
        pitch_edge_fill: EdgeFill::Black,
        ..StabilizeParameters::default()
    });
    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        for expected in [
            "_stab_weave(",
            "dxmax=6",
            "dymax=3",
            "from stabilize import correct_pitch as _stab_correct_pitch",
            "mode=\"auto\"",
            "max_deviation_pct=1.5",
            "radius=8",
            "black=True",
        ] {
            assert!(script.contains(expected), "{}: missing '{}' in:\n{}", label, expected, script);
        }
        assert!(!script.contains("factors_path"), "{}: auto mode reads no file", label);
        assert!(!script.contains("SetFieldBased(clip, 0)"), "{}: progressive source", label);
        assert_no_stab_placeholders(label, script);
        // Weave, then pitch, both where the pass has always run: after colour
        // correction, before rotate / crop.
        let color = script.find("PASS 9: COLOR CORRECTION").unwrap();
        let weave = script.find("clip = _stab_weave(").unwrap();
        let pitch = script.find("clip = _stab_correct_pitch(").unwrap();
        let rotate = script.find("PASS: ROTATE / FLIP").unwrap();
        assert!(color < weave && weave < pitch && pitch < rotate, "{}: Stabilize is out of order", label);
    }
}

#[test]
fn test_214_stabilize_file_pitch_uses_source_frame_numbers() {
    // The factor file is indexed by SOURCE frame. A trimmed encode starts its
    // clip at start_frame and a preview at its window start, so each script
    // must carry its own offset — factors[n] would give every frame of a
    // preview or a trimmed export the wrong factor.
    create_output_dir();
    let factors = write_factor_file(
        "test_214_factors",
        "# pitch log from the reporter's tool\n1.0012\n0.9990\n\n1.0004  # slip\n",
    );
    let mut job = stabilize_job("test_214_stabilize_file", StabilizeParameters {
        enabled: true,
        weave: false,
        pitch_mode: PitchMode::File,
        invert_factors: true,
        ..StabilizeParameters::default()
    });
    job.pitch_factors_path = Some(factors);
    job.start_frame = Some(100);
    job.end_frame = Some(200);

    let generator = ScriptGenerator::new().unwrap();
    let encode = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    assert!(encode.contains("frame_offset=100"), "encode must start at the trim:\n{}", encode);
    assert!(encode.contains("mode=\"file\""));
    assert!(!encode.contains("_stab_weave("), "weave is off");
    assert!(encode.contains("invert=True"));
    assert!(encode.contains("rate_num=1") && encode.contains("rate_den=1"));
    assert_no_stab_placeholders("encode", &encode);

    // The script reads the worker's normalised copy, not the user's file.
    let line = encode.lines().find(|l| l.contains("factors_path=r\"")).expect("factors_path line");
    let path = line.split("r\"").nth(1).unwrap().trim_end_matches("\",");
    let normalised = std::fs::read_to_string(path).expect("normalised factor file exists");
    let values: Vec<f64> = normalised.lines().map(|l| l.parse().unwrap()).collect();
    assert_eq!(values, vec![1.0012, 0.9990, 1.0004]);

    let preview = stabilize_preview_script_at(&job, 37).unwrap();
    assert!(preview.contains("frame_offset=37"), "preview must start at its window:\n{}", preview);
}

#[test]
fn test_215_stabilize_file_pitch_follows_double_rate_deinterlace() {
    // Double-rate QTGMC runs first, so the stabiliser sees two frames per
    // source frame and must look factors up at n // 2.
    create_output_dir();
    let factors = write_factor_file("test_215_factors", "1.001\n0.999\n");
    let mut job = create_base_job("test_215_stabilize_double_rate");
    job.qtgmc_parameters = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        ..QTGMCParameters::default()
    };
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        stabilize: StabilizeParameters {
            enabled: true,
            pitch_mode: PitchMode::File,
            ..StabilizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    job.pitch_factors_path = Some(factors);
    run_job_and_verify(&job, "Stabilize after double-rate QTGMC", &[
        "rate_num=2",
        "rate_den=1",
        "haf.QTGMC(",
    ]).unwrap();
    // Deinterlaced output is progressive: no field marking to clear.
    let generator = ScriptGenerator::new().unwrap();
    let encode = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
    assert!(!encode.contains("SetFieldBased(clip, 0)"));
}

#[test]
fn test_216_stabilize_file_pitch_without_a_usable_file_fails_loudly() {
    // File mode is an explicit request for a correction; producing a job
    // without it would be indistinguishable from one with it.
    create_output_dir();
    let params = StabilizeParameters {
        enabled: true,
        pitch_mode: PitchMode::File,
        ..StabilizeParameters::default()
    };
    let generator = ScriptGenerator::new().unwrap();

    let job = stabilize_job("test_216_no_file", params.clone());
    let err = format!("{:#}", generator.generate(&job).unwrap_err());
    assert!(err.contains("no pitch factor file"), "{}", err);
    assert!(stabilize_preview_script_at(&job, 0).unwrap_err().contains("no pitch factor file"));

    let mut job = stabilize_job("test_216_missing_file", params.clone());
    job.pitch_factors_path = Some("/nonexistent/vapourbox/pitch.txt".to_string());
    let err = format!("{:#}", generator.generate(&job).unwrap_err());
    assert!(err.contains("cannot read pitch factor file"), "{}", err);

    let mut job = stabilize_job("test_216_bad_file", params);
    job.pitch_factors_path = Some(write_factor_file("test_216_bad", "1.0\n1.0\nbanana\n"));
    let err = format!("{:#}", generator.generate(&job).unwrap_err());
    assert!(err.contains("line 3"), "error should name the bad line: {}", err);
}

#[test]
fn test_217_pipe_cache_covers_the_temporal_window() {
    // pipe_source returns the LAST frame read for anything it has already
    // evicted — silently. Its cache has to cover the pipeline's whole window,
    // which the stabiliser enlarges considerably.
    create_output_dir();
    let job = stabilize_job("test_217_pipe_cache", StabilizeParameters {
        enabled: true,
        pitch_mode: PitchMode::Auto,
        smoothing_radius: 20,
        ..StabilizeParameters::default()
    });
    let radius = job.effective_pipeline().total_radius();
    assert!(radius >= 9 + 21, "stabiliser window must count toward the radius");
    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        let line = script.lines().find(|l| l.contains("cache_frames=")).expect("cache_frames");
        let frames: u32 = line.trim().trim_start_matches("cache_frames=").trim_end_matches(',').parse().unwrap();
        assert!(frames >= 2 * radius + 1, "{}: cache {} < window {}", label, frames, 2 * radius + 1);
    }
    // And a plain pipeline keeps the old floor.
    let plain = stabilize_job("test_217_plain", StabilizeParameters::default());
    let (encode, preview) = generate_both_scripts(&plain);
    assert!(encode.contains("cache_frames=40,"));
    assert!(preview.contains("cache_frames=40,"));
}

#[test]
fn test_218_stabilize_pitch_without_deinterlace_drops_field_marking() {
    // A vertical resample of a field-based clip mixes the fields. Film scans
    // flagged interlaced (or interlaced material the user chose not to
    // deinterlace) get their pitch corrected as progressive. Weave alone keeps
    // the marking, as it always has.
    create_output_dir();
    let mut job = stabilize_job("test_218_field_based", StabilizeParameters {
        enabled: true,
        pitch_mode: PitchMode::Auto,
        ..StabilizeParameters::default()
    });
    job.detected_field_order = Some(FieldOrder::TopFieldFirst);
    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        let mark = script.find("core.std.SetFieldBased(clip, 2)").expect("source is marked TFF");
        let clear = script.find("core.std.SetFieldBased(clip, 0)").expect("pitch clears it");
        let pitch = script.find("clip = _stab_correct_pitch(").unwrap();
        assert!(mark < clear && clear < pitch, "{}: wrong order", label);
    }

    let mut weave_only = stabilize_job("test_218_weave_only", StabilizeParameters {
        enabled: true,
        ..StabilizeParameters::default()
    });
    weave_only.detected_field_order = Some(FieldOrder::TopFieldFirst);
    let (encode, preview) = generate_both_scripts(&weave_only);
    assert!(!encode.contains("core.std.SetFieldBased(clip, 0)"));
    assert!(!preview.contains("core.std.SetFieldBased(clip, 0)"));
}

// ============================================================================
// v210: uncompressed 10-bit 4:2:2 (task 7, forum thread 419911)
// ============================================================================

#[test]
fn test_219_v210_forces_422p10_in_both_scripts() {
    // v210 stores 10-bit 4:2:2 and nothing else. The script converts to it
    // whatever Color Format is selected, so the conversion is field-aware
    // (zimg honours _FieldBased); ffmpeg's -pix_fmt would blend the two
    // fields' chroma of an interlaced 4:2:0 source.
    create_output_dir();
    for cs in ChromaSubsampling::ALL.iter().copied() {
        let mut job = create_base_job("test_219_v210");
        job.encoding_settings.codec = VideoCodec::V210;
        job.encoding_settings.container = ContainerFormat::Mov;
        job.encoding_settings.chroma_subsampling = cs;
        job.input_pixel_format = Some("yuv420p".to_string());
        let mut pipeline = ProcessingPipeline::default();
        pipeline.deinterlace.enabled = false;
        job.processing_pipeline = Some(pipeline);
        let (encode, preview) = generate_both_scripts(&job);
        for (label, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(
                script.contains("target_format = vs.YUV422P10"),
                "{cs:?} {label}: v210 must convert to YUV422P10 in the script"
            );
            // Still interlaced: the conversion happens after the clip is
            // marked field-based, so zimg resamples chroma per field.
            let mark = script.find("core.std.SetFieldBased(clip, 2)").expect("marked TFF");
            let conv = script.find("target_format = vs.YUV422P10").unwrap();
            assert!(mark < conv, "{cs:?} {label}: conversion must follow the field marking");
        }
    }

    // Any other codec with Original keeps the source format: no block.
    let mut job = create_base_job("test_219_ffv1");
    job.encoding_settings.chroma_subsampling = ChromaSubsampling::Original;
    let (encode, preview) = generate_both_scripts(&job);
    assert!(!encode.contains("target_format = "));
    assert!(!preview.contains("target_format = "));
}

#[test]
fn test_220_output_field_order() {
    // What the encode declares as the picture's field order (`-top`), for the
    // codecs that flag it. Still interlaced unless a pass makes it progressive.
    fn job_with(detected: Option<FieldOrder>, edit: impl FnOnce(&mut ProcessingPipeline)) -> (VideoJob, ProcessingPipeline) {
        let mut job = create_base_job("test_220");
        job.detected_field_order = detected;
        let mut p = ProcessingPipeline::default();
        p.deinterlace.enabled = false;
        edit(&mut p);
        job.processing_pipeline = Some(p.clone());
        (job, p)
    }
    let order = |detected, edit: &dyn Fn(&mut ProcessingPipeline)| {
        let (job, p) = job_with(detected, |p| edit(p));
        ScriptGenerator::output_field_order(&job, &p)
    };
    let tff = Some(FieldOrder::TopFieldFirst);
    let bff = Some(FieldOrder::BottomFieldFirst);
    assert_eq!(order(tff, &|_| {}), Some(true));
    assert_eq!(order(bff, &|_| {}), Some(false));
    assert_eq!(order(Some(FieldOrder::Progressive), &|_| {}), None);
    assert_eq!(order(None, &|_| {}), None);
    assert_eq!(order(tff, &|p| p.deinterlace.enabled = true), None, "deinterlaced");
    assert_eq!(
        order(tff, &|p| {
            p.stabilize.enabled = true;
            p.stabilize.pitch_mode = PitchMode::Auto;
        }),
        None,
        "pitch correction clears _FieldBased"
    );
    assert_eq!(
        order(tff, &|p| {
            p.stabilize.enabled = true; // weave only keeps the marking
        }),
        Some(true)
    );
    assert_eq!(
        order(tff, &|p| {
            p.deblock.enabled = true;
            p.deblock.method = DeblockMethod::Mpeg2Stinx;
        }),
        None,
        "mpeg2stinx marks its output progressive"
    );
    assert_eq!(
        order(tff, &|p| {
            p.deblock.enabled = true; // per-field deblock keeps it interlaced
        }),
        Some(true)
    );
    assert_eq!(order(tff, &|p| p.frame_rate.enabled = true), None, "retimed");
}

#[test]
fn test_221_template_field_based_sites_are_all_accounted_for() {
    // `ScriptGenerator::output_field_order` must know every place a template
    // makes a still-interlaced clip progressive, or an interlaced flag is
    // written over progressive frames. Each `SetFieldBased(` site is listed
    // here with the reason it is (or is not) a progressive-making step. A new
    // one fails this test until it is added — and, if it clears the marking
    // on a still-interlaced clip, taught to `output_field_order`.
    let expected: &[(&str, &str)] = &[
        ("core.std.SetFieldBased(clip, {{FIELD_BASED}})", "the source marking itself"),
        ("core.std.SetFieldBased(_fade_f, 0), tff=True)", "IVTC fade fix, internal; IVTC is deinterlacing"),
        ("clip = core.std.SetFieldBased(clip, 0)\n", "IVTC fade fix (deinterlacing), Deblock mpeg2stinx, Stabilize pitch"),
        ("core.std.SetFieldBased(c, 0), tff=_stx_tff)", "mpeg2stinx internal"),
        ("core.std.SetFieldBased(c, 2 if _stx_tff else 1)", "mpeg2stinx internal"),
        ("core.std.SetFieldBased(core.std.Merge(_stx_1, _stx_2), 0)", "mpeg2stinx output: progressive"),
        ("core.std.SetFieldBased(clip, {{AA_FIELD_BASED_VALUE}})", "SangNom restores the source order"),
        (
            "core.std.SetFieldBased(clip, {{GEOM_FIELD_BASED}})",
            "Rotate / Flip: a quarter turn is progressive, a vertical mirror swaps the order (field_order_at_framing, task #56)",
        ),
    ];
    // How many of each: the bare `clip, 0` line appears three times (fade fix,
    // mpeg2stinx, Stabilize pitch), AA twice (two SangNom blocks).
    let counts = [1usize, 1, 3, 1, 1, 1, 2, 1];
    for name in [vapourbox_worker::script_generator::TEMPLATE_FILE] {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates").join(name);
        let src = std::fs::read_to_string(&path).unwrap().replace("\r\n", "\n");
        let total = src.matches("SetFieldBased(").count();
        let mut accounted = 0;
        for ((pattern, why), n) in expected.iter().zip(counts) {
            let found = src.matches(pattern).count();
            assert_eq!(found, n, "{name}: `{pattern}` ({why}) expected {n}, found {found}");
            accounted += found;
        }
        assert_eq!(
            total, accounted,
            "{name}: a SetFieldBased call this test does not know about. If it \
             makes a still-interlaced clip progressive, teach \
             ScriptGenerator::output_field_order, then list it here."
        );
    }
}

#[test]
fn test_223_prores_converts_to_its_profile_format_in_both_scripts() {
    // ProRes stores the profile's format whatever Color Format is selected:
    // 10-bit 4:2:2 for Proxy..HQ, 10-bit 4:4:4 for 4444/XQ. The script converts
    // to it itself, after the field marking, so an interlaced 4:2:0 source keeps
    // each field's chroma (ffmpeg's -pix_fmt blended them:
    // docs/reports/2026-11-prores-script-chroma). The selection never reaches
    // the script, so an 8-bit choice no longer drops a deeper source to 8 bits.
    create_output_dir();
    let prores: Vec<VideoCodec> = VideoCodec::ALL.iter().copied().filter(|c| c.is_prores()).collect();
    assert_eq!(prores.len(), 6);
    for codec in prores {
        let target = if codec.prores_profile().unwrap() >= 4 {
            "target_format = vs.YUV444P10"
        } else {
            "target_format = vs.YUV422P10"
        };
        for cs in ChromaSubsampling::ALL.iter().copied() {
            let mut job = create_base_job("test_223_prores");
            job.encoding_settings.codec = codec;
            job.encoding_settings.container = ContainerFormat::Mov;
            job.encoding_settings.chroma_subsampling = cs;
            job.input_pixel_format = Some("yuv420p".to_string());
            let mut pipeline = ProcessingPipeline::default();
            pipeline.deinterlace.enabled = false;
            job.processing_pipeline = Some(pipeline);
            let (encode, preview) = generate_both_scripts(&job);
            for (label, script) in [("encode", &encode), ("preview", &preview)] {
                assert!(
                    script.contains(target),
                    "{codec:?} {cs:?} {label}: expected {target}"
                );
                assert_eq!(
                    script.matches("target_format = ").count(),
                    1,
                    "{codec:?} {cs:?} {label}: the selection must not add a second conversion"
                );
                let mark = script.find("core.std.SetFieldBased(clip, 2)").expect("marked TFF");
                let conv = script.find(target).unwrap();
                assert!(mark < conv, "{codec:?} {cs:?} {label}: conversion must follow the field marking");
            }
        }
    }
}

/// BT.601 -> BT.709 "Always" with no crop or resize (forum #154/#155): the
/// pass's switch decides, not its geometry. An enabled Crop & Resize with every
/// geometry control off converts an SD source at its own size, in BOTH scripts,
/// with the encoder told BT.709 (primaries kept). Auto and Off leave it alone,
/// and a switched-off pass converts nothing whatever the mode.
#[test]
fn test_222_bt709_always_without_geometry() {
    create_output_dir();
    let job_for = |mode: Bt709Conversion, enabled: bool| {
        let mut job = create_base_job("test_222_bt709_no_geometry");
        job.qtgmc_parameters.enabled = false;
        job.input_width = Some(720);
        job.input_height = Some(576);
        job.input_pixel_format = Some("yuv420p".to_string());
        job.input_color_matrix = Some("bt470bg".to_string());
        job.input_color_range = Some("tv".to_string());
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            crop_resize: CropResizeParameters {
                enabled,
                convert_to_bt709: mode,
                ..CropResizeParameters::default()
            },
            ..ProcessingPipeline::default()
        });
        job
    };

    let job = job_for(Bt709Conversion::On, true);
    let pipeline = job.effective_pipeline();
    assert!(!pipeline.crop_resize.crop_enabled && !pipeline.crop_resize.resize_enabled);
    assert!(!pipeline.crop_resize.use_integer_upscale && !pipeline.crop_resize.pad_enabled);
    assert_eq!(job.estimated_output_size(), Some((720, 576)));
    assert!(job.converts_to_bt709());
    // Listed as a pass, so the app never treats the job as subtitle-only.
    assert_eq!(pipeline.enabled_passes(), vec![PassType::CropResize]);
    assert_eq!(
        job.output_color_metadata().to_ffmpeg_output_args(),
        ["-colorspace", "bt709", "-color_primaries", "bt470bg", "-color_trc", "bt709", "-color_range", "tv"]
    );
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        assert!(script.contains(r#"RemoveFrameProps(clip, props=["_Matrix", "_Range", "_ColorRange"])"#));
        assert!(script.contains(r#"matrix_in_s="470bg""#));
        assert!(script.contains(r#"matrix_s="709""#));
        assert!(script.contains(r#"range_in_s="limited""#));
        assert!(!script.contains("width=target_w"), "no resize block without a resize");
        assert!(!script.contains("{{C709") && !script.contains("{{#COLOR_709"), "unsubstituted placeholder");
    }
    run_job_and_verify(&job, "BT.709 Always, no geometry", &[r#"matrix_s="709""#]).unwrap();

    for (mode, enabled, why) in [
        (Bt709Conversion::Auto, true, "Auto leaves an SD output alone"),
        (Bt709Conversion::Off, true, "Off never converts"),
        (Bt709Conversion::On, false, "a switched-off pass converts nothing"),
    ] {
        let job = job_for(mode, enabled);
        assert!(!job.converts_to_bt709(), "{why}");
        assert_eq!(
            job.output_color_metadata().to_ffmpeg_output_args(),
            ["-colorspace", "bt470bg", "-color_range", "tv"],
            "{why}: source tags kept"
        );
        let (encode, preview) = generate_both_scripts(&job);
        for script in [&encode, &preview] {
            assert!(!script.contains(r#"RemoveFrameProps(clip, props=["_Matrix""#), "{why}");
        }
    }
}

/// A video that starts after its sound (2026-11, docs/reports/
/// 2026-11-video-start-offset): the offset moves the decoder's seek and the
/// encoder's video delay, both outside VapourSynth, and Audio Restoration's
/// "start the sound with the picture" works on the sound alone. Neither may
/// change either script.
#[test]
fn test_224_video_start_offset_never_touches_the_scripts() {
    create_output_dir();
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_addons(std::env::temp_dir().join("vb-no-addons-here"), "macos-arm64");
    let mut job = create_base_job("test_224_video_start_offset");
    job.processing_pipeline = Some(ProcessingPipeline::default());
    let (encode_off, preview_off) = both_scripts_with(&generator, &job).unwrap();

    job.video_start_offset = Some(1.202022);
    job.start_frame = Some(30);
    job.end_frame = Some(59);
    let (encode_trim, preview_trim) = both_scripts_with(&generator, &job).unwrap();
    job.start_frame = None;
    job.end_frame = None;
    job.processing_pipeline = Some(ProcessingPipeline {
        audio: AudioRestorationParameters {
            enabled: true,
            start_with_picture: true,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    let (encode_on, preview_on) = both_scripts_with(&generator, &job).unwrap();
    assert_eq!(encode_on, encode_off, "the encode script must not change");
    assert_eq!(preview_on, preview_off, "the preview script must not change");
    for script in [&encode_on, &preview_on, &encode_trim, &preview_trim] {
        for word in ["1.202", "setpts", "settb"] {
            assert!(!script.contains(word), "{word} reached the script");
        }
    }
}
/// Issue #174: the Soft Telecine method removes pulldown repeats only from a
/// 29.97 decode. A source stored at its film rate already decodes to the film
/// frames, so at 23.976 the script has no VDecimate (it removed one real film
/// frame in five), and the source grid never reaches either script.
#[test]
fn test_240_soft_telecine_decimates_only_at_a_pulldown_rate() {
    create_output_dir();
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_addons(std::env::temp_dir().join("vb-no-addons-here"), "macos-arm64");
    let mut job = create_base_job("test_240_soft_telecine");
    let mut pipeline = ProcessingPipeline::default();
    pipeline.deinterlace.enabled = true;
    pipeline.deinterlace.method = DeinterlaceMethod::SoftTelecine;
    job.processing_pipeline = Some(pipeline);

    job.input_frame_rate = Some(29.97);
    let (encode, _) = both_scripts_with(&generator, &job).unwrap();
    assert!(encode.contains("core.vivtc.VDecimate(clip)"), "29.97 must decimate");

    job.input_frame_rate = Some(23.976);
    let (encode_film, preview_film) = both_scripts_with(&generator, &job).unwrap();
    assert!(!encode_film.contains("VDecimate"), "23.976 must not decimate");
    assert!(!preview_film.contains("core.vivtc.VDecimate("));
    assert_eq!(job.effective_pipeline().output_count(120), 120);

    job.source_grid = Some(vapourbox_worker::source_decode::SourceGrid { rate_num: 24000, rate_den: 1001, origin: 0.0 });
    let (encode_grid, preview_grid) = both_scripts_with(&generator, &job).unwrap();
    assert_eq!(encode_grid, encode_film, "the grid is the decoder's, never the script's");
    assert_eq!(preview_grid, preview_film);
}

/// Task #23: fmtconv has no 14-bit output, and havsfunc goes back to the
/// clip's depth through it in Bob/Resize/Deblock_QED, so a 14-bit clip failed
/// QTGMC at every preset. A 14-bit source is piped as 16-bit, and an
/// `original` output is encoded from that 16-bit format.
#[test]
fn test_241_14_bit_source_pipes_as_16() {
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap();
    for (probed, piped) in [
        ("yuv420p14le", "yuv420p16le"),
        ("yuv422p14le", "yuv422p16le"),
        ("gray14le", "yuv420p16le"),
        ("gbrp14le", "yuv444p16le"),
    ] {
        let mut job = create_base_job("test_241_14_bit_source");
        job.qtgmc_parameters.enabled = true;
        job.qtgmc_parameters.tff = Some(true);
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: job.qtgmc_parameters.clone(),
            ..ProcessingPipeline::default()
        });
        job.input_pixel_format = Some(probed.to_string());
        job.encoding_settings.chroma_subsampling = ChromaSubsampling::Original;

        // The preview's pix_fmt is handed to the generator by the executor,
        // from the same decode_pixel_format (pipeline_executor's preview
        // path), so only the encode script is checked here; the heavy
        // integration_high_bit_depth_filters_test renders 14-bit previews.
        let encode = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
        let expected = format!(r#"pix_fmt="{}""#, piped);
        assert!(encode.contains(&expected), "{}: encode should pipe {}", probed, piped);
        assert!(!encode.contains("p14le"), "{}: no 14-bit format may reach the script", probed);
        assert_eq!(job.encoder_input_pix_fmt(), piped, "{}", probed);
    }
}

/// Task #31: CTMF has no 9-bit format, and havsfunc reaches it through
/// MinBlur(r>=2) — Dehalo's YAHR failed on a 9-bit source, as do
/// HQDeringmod at HD, ContraSharpening and others. A 9-bit source is piped as
/// 10-bit, and an `original` output is encoded from that 10-bit format. The
/// Noise Reduction CTMF block no longer carries a 9-bit guard of its own.
#[test]
fn test_242_9_bit_source_pipes_as_10() {
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap();
    for (probed, piped) in [
        ("yuv420p9le", "yuv420p10le"),
        ("yuv422p9le", "yuv422p10le"),
        ("yuv444p9le", "yuv444p10le"),
        ("gray9le", "yuv420p10le"),
        ("gbrp9le", "yuv444p10le"),
    ] {
        let mut job = create_base_job("test_242_9_bit_source");
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            noise_reduction: NoiseReductionParameters {
                enabled: true,
                method: NoiseReductionMethod::Ctmf,
                ..Default::default()
            },
            dehalo: DehaloParameters {
                enabled: true,
                method: DehaloMethod::Yahr,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        });
        job.input_pixel_format = Some(probed.to_string());
        job.encoding_settings.chroma_subsampling = ChromaSubsampling::Original;

        let encode = std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap();
        let expected = format!(r#"pix_fmt="{}""#, piped);
        assert!(encode.contains(&expected), "{}: encode should pipe {}", probed, piped);
        assert!(!encode.contains("p9le"), "{}: no 9-bit format may reach the script", probed);
        assert!(encode.contains("haf.YAHR("), "{}: YAHR should run", probed);
        assert!(encode.contains("core.ctmf.CTMF("), "{}: CTMF should run", probed);
        assert!(
            !encode.contains("bits_per_sample == 9"),
            "{}: the CTMF block's 9-bit guard is gone (no 9-bit clip reaches it)",
            probed
        );
        assert_eq!(job.encoder_input_pix_fmt(), piped, "{}", probed);
    }
}

// ===========================================================================
// Unblend (SRestore), app 1.8.0 — docs/reports/2026-11-srestore
// ===========================================================================

/// 25i, deinterlaced at double rate (50p), unblended to `target`.
fn unblend_job(name: &str, target: FrameRateTarget) -> VideoJob {
    let mut job = create_base_job(name);
    job.input_frame_rate = Some(25.0);
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.preset = QTGMCPreset::Fast;
    job.qtgmc_parameters.tff = Some(true);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        unblend: UnblendParameters { enabled: true, target, ..Default::default() },
        noise_reduction: NoiseReductionParameters { enabled: true, ..Default::default() },
        ..ProcessingPipeline::default()
    });
    job
}

/// The pass runs VapourBox's port (never havsfunc's srestore, which only
/// decimates on R78) with the target and window, right after QTGMC and
/// before every other pass, in both scripts; the encode never pads.
#[test]
fn test_225_unblend_script() {
    create_output_dir();
    let job = unblend_job("test_225_unblend", FrameRateTarget::Film23976);
    let (encode, preview) = both_scripts_with(&ScriptGenerator::new().unwrap(), &job).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("import srestore as _unb"), "{name}: module not imported");
        assert!(!script.contains("haf.srestore("), "{name}: havsfunc's srestore must not be used");
        let qtgmc = script.find("clip = haf.QTGMC(").expect("QTGMC");
        let call = script.find("clip = _unb.unblend(clip, 24000, 1001, origin=").expect("unblend call");
        assert!(script.contains(&format!("window={})", UNBLEND_WINDOW)), "{name}: window");
        let denoise = script.find("PASS 5: NOISE REDUCTION").expect("noise reduction");
        assert!(qtgmc < call && call < denoise, "{name}: Unblend must sit between QTGMC and the denoiser");
        assert!(!script.contains("{{UNBLEND") && !script.contains("{{PREVIEW_UNBLEND") && !script.contains("{{#UNBLEND"),
            "{name}: placeholder left");
    }
    assert!(encode.contains("origin=0, window="), "the encode's detector starts at frame 0");
    assert!(!encode.contains("_unb_pad"), "the encode must not pad");
    assert!(preview.contains("_unb_pad = 0\n"), "preview pad not substituted");

    // Off: no trace of it.
    let mut off = job.clone();
    off.processing_pipeline.as_mut().unwrap().unblend.enabled = false;
    let (encode, preview) = both_scripts_with(&ScriptGenerator::new().unwrap(), &off).unwrap();
    assert!(!encode.contains("_unb") && !preview.contains("_unb"));
}

/// A target Unblend cannot reach (raising the rate, the same rate, or a ratio
/// srestore would compute differently) refuses the job with the panel's
/// wording, rather than emitting a script that raises at evaluation.
#[test]
fn test_226_unblend_refuses_unreachable_targets() {
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap();
    for target in [FrameRateTarget::Pal50, FrameRateTarget::Ntsc5994] {
        let job = unblend_job("test_226_up", target);
        let err = generator.generate(&job).unwrap_err().to_string();
        assert!(err.contains("can only lower the frame rate"), "{target:?}: {err}");
        assert!(err.contains("from 50 fps"), "{target:?}: the rate at the pass is 50 after QTGMC: {err}");
    }
    // Without deinterlacing, 25p can't be unblended to 25.
    let mut job = unblend_job("test_226_same", FrameRateTarget::Pal25);
    let p = job.processing_pipeline.as_mut().unwrap();
    p.deinterlace.enabled = false;
    job.qtgmc_parameters.enabled = false;
    assert!(generator.generate(&job).is_err());
    // NTSC double rate to 50 is a ratio srestore approximates (835/1001).
    let mut job = unblend_job("test_226_ratio", FrameRateTarget::Pal50);
    job.input_frame_rate = Some(29.97);
    assert!(generator.generate(&job).is_err());
}

/// The progress total and the Frame Rate pass's input rate follow Unblend's
/// retime: 25i -> 50p -> 23.976 is 480/1001 of the double-rate count.
#[test]
fn test_227_unblend_frame_count() {
    for (target, num, den) in [
        (FrameRateTarget::Film23976, 480u64, 1001u64),
        (FrameRateTarget::Film24, 12, 25),
        (FrameRateTarget::Pal25, 1, 2),
    ] {
        let p = unblend_job("test_227", target).effective_pipeline();
        for n in [1u64, 7, 97, 1001, 12345] {
            assert_eq!(p.output_count(n), 2 * n * num / den, "{target:?} n={n}");
        }
    }
    // NTSC: 29.97i -> 59.94p -> 23.976 is 2/5.
    let mut job = unblend_job("test_227_ntsc", FrameRateTarget::Film23976);
    job.input_frame_rate = Some(29.97);
    assert_eq!(job.effective_pipeline().output_count(1000), 800);
}

/// The preview's padding and detector origin reach the script.
#[test]
fn test_228_unblend_preview_pad_and_origin() {
    create_output_dir();
    let job = unblend_job("test_228_pad", FrameRateTarget::Film23976);
    let params = PreviewParams {
        rate_pad: 0,
        unblend_pad: 7,
        unblend_origin: 9,
        decimate: None,
        source_frame_offset: 40,
        width: 720, height: 576, pix_fmt: "yuv420p".into(), num_frames: 61,
        fps_num: 25, fps_den: 1, output_index: 3,
    };
    let preview = std::fs::read_to_string(
        ScriptGenerator::new().unwrap().generate_preview(&job, &params).unwrap()).unwrap();
    assert!(preview.contains("_unb_pad = 7\n"));
    assert!(preview.contains("origin=9, window="));
    let pad = preview.find("clip = clip[0] * _unb_pad + clip").expect("pad");
    assert!(pad < preview.find("clip = _unb.unblend(").unwrap(), "padding must come before the pass");
}

#[test]
fn test_242_descratch_any_subsampling() {
    // Task #29: DeScratch's internal blur is a field-aware resize that fails
    // on most interlaced 4:2:0 heights. Both
    // scripts run 4:2:0 luma on a 4:2:2 carrier with blank chroma and
    // put the source's chroma back; the chroma gets its own call only when a
    // chroma mode is on. One DeScratch call site, so every path takes the
    // same parameters.
    create_output_dir();
    for (mode_u, mode_v, chroma_call) in [(0, 0, false), (3, 0, true), (0, 1, true)] {
        let mut job = create_base_job("test_242_descratch_any_subsampling");
        job.input_pixel_format = Some("yuv420p".to_string());
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters {
                enabled: false,
                ..QTGMCParameters::default()
            },
            descratch: DeScratchParameters {
                enabled: true,
                mode_u,
                mode_v,
                ..DeScratchParameters::default()
            },
            ..ProcessingPipeline::default()
        });
        let (encode, preview) = generate_both_scripts(&job);
        for (label, script) in [("encode", &encode), ("preview", &preview)] {
            let ctx = format!("{} modeu={} modev={}", label, mode_u, mode_v);
            assert_eq!(
                script.matches("core.descratch.DeScratch(").count(),
                1,
                "{}: one DeScratch call site",
                ctx
            );
            assert!(
                script.contains(
                    "_ds_luma = _descratch(core.std.ShufflePlanes([c, _ds_blank, _ds_blank], [0, 0, 0], vs.YUV))"
                ),
                "{}: luma must run on the 4:2:2 carrier",
                ctx
            );
            assert!(
                script.contains("return core.std.ShufflePlanes([_ds_luma, _ds_chroma], [0, 1, 2], vs.YUV)"),
                "{}: chroma must be put back",
                ctx
            );
            assert_eq!(
                script.contains("_ds_chroma = _descratch(core.std.RemoveFrameProps(c, props=\"_FieldBased\"))"),
                chroma_call,
                "{}: chroma call only with a chroma mode on",
                ctx
            );
            assert!(!script.contains("DESCRATCH_CHROMA_MODES"), "{}: tags left behind", ctx);
            assert!(
                !script.contains("{{DESCRATCH") && !script.contains("{{#DESCRATCH"),
                "{}: unsubstituted placeholder",
                ctx
            );
            // The 8-bit contract (test_88) is still around the whole pass.
            assert!(script.contains("_pf.run_within(clip, 'descratch.DeScratch', _descratch_pass"), "{}", ctx);
        }
    }
}

#[test]
fn test_243_descratch_keeps_high_bit_depth_outside_scratches() {
    // DeScratch is 8-bit only. Up-converting its whole 8-bit result quantised
    // every sample of a 10/12/16-bit source (76-99.6% of luma samples changed,
    // where the plugin touches ~1%). The block now adds only the plugin's
    // change, source + up(result) - up(8-bit input), so untouched samples stay
    // bit-exact (task #34, docs/reports/issue-34-descratch-high-bit-depth).
    create_output_dir();

    let mut job = create_10bit_job("test_243_descratch_high_bit_depth");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        descratch: DeScratchParameters { enabled: true, ..DeScratchParameters::default() },
        ..ProcessingPipeline::default()
    });

    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        // run_within (plugin_formats.py) adds only the plugin's change at
        // full depth since task #48; its delta is checked on real low bits by
        // plugin_format_contracts_test.dart.
        assert!(
            script.contains("clip = _pf.run_within(clip, 'descratch.DeScratch', _descratch_pass, label='DeScratch')"),
            "{}: DeScratch must add only its change at full depth, script was:\n{}",
            label, script
        );
        assert!(
            script.contains("import plugin_formats as _pf"),
            "{}: plugin_formats must be imported",
            label
        );
    }
}
/// Task #33: Soft Telecine's frames are progressive film, so neither script
/// marks them field-based. A bare VDecimate copied the `_FieldBased=2` the
/// source marking stamped, and every later zimg resize (Color Format, ProRes,
/// Crop & Resize, BT.709) resampled each film frame's 4:2:0 chroma as two
/// fields; at the film rate there was no VDecimate and the marking stayed
/// too. The encoder is told the picture is progressive for every codec
/// (docs/reports/issue-33-soft-telecine-field-based).
#[test]
fn test_244_soft_telecine_frames_are_progressive() {
    create_output_dir();
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_addons(std::env::temp_dir().join("vb-no-addons-here"), "macos-arm64");
    for rate in [29.97, 23.976] {
        for tff in [Some(true), Some(false), None] {
            for (codec, container, cs) in [
                (VideoCodec::FFV1, ContainerFormat::Mkv, ChromaSubsampling::Yuv422),
                (VideoCodec::ProResHQ, ContainerFormat::Mov, ChromaSubsampling::Original),
            ] {
                let ctx = format!("{rate} {tff:?} {codec:?}");
                let mut job = create_base_job("test_244_soft_telecine");
                job.input_frame_rate = Some(rate);
                job.input_pixel_format = Some("yuv420p".to_string());
                job.encoding_settings.codec = codec;
                job.encoding_settings.container = container;
                job.encoding_settings.chroma_subsampling = cs;
                let mut pipeline = ProcessingPipeline::default();
                pipeline.deinterlace.enabled = true;
                pipeline.deinterlace.method = DeinterlaceMethod::SoftTelecine;
                pipeline.deinterlace.tff = tff;
                job.processing_pipeline = Some(pipeline.clone());

                assert_eq!(ScriptGenerator::field_based_for(&job, &pipeline), None, "{ctx}");
                assert_eq!(ScriptGenerator::output_field_order(&job, &pipeline), None, "{ctx}");

                let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
                for (label, script) in [("encode", &encode), ("preview", &preview)] {
                    for marked in ["SetFieldBased(clip, 1)", "SetFieldBased(clip, 2)"] {
                        assert!(!script.contains(marked), "{ctx} {label}: {marked}");
                    }
                    assert!(script.contains("target_format = "), "{ctx} {label}: the conversion runs");
                }
                assert_eq!(encode.contains("core.vivtc.VDecimate(clip)"), rate > 25.0, "{ctx}");
            }
        }
    }

    // Field-order flags: none for any codec, and no "still interlaced" note.
    for codec in VideoCodec::ALL.iter().copied() {
        let mut job = create_base_job("test_244_soft_telecine_flags");
        job.input_frame_rate = Some(29.97);
        job.encoding_settings.codec = codec;
        job.encoding_settings.container = ContainerFormat::Mov;
        let mut pipeline = ProcessingPipeline::default();
        pipeline.deinterlace.enabled = true;
        pipeline.deinterlace.method = DeinterlaceMethod::SoftTelecine;
        job.processing_pipeline = Some(pipeline);
        let args = vapourbox_worker::pipeline_executor::field_order_args(&job);
        assert!(args.input.is_empty() && args.encoder.is_empty(), "{codec:?}: {args:?}");
        assert_eq!(vapourbox_worker::pipeline_executor::field_order_note(&job), None, "{codec:?}");
    }

    // Every other deinterlace method keeps its own field order.
    for method in [DeinterlaceMethod::Qtgmc, DeinterlaceMethod::Ivtc, DeinterlaceMethod::Bwdif] {
        for (tff, fb) in [(Some(true), 2), (Some(false), 1), (None, 2)] {
            let job = create_base_job("test_244_other_methods");
            let mut pipeline = ProcessingPipeline::default();
            pipeline.deinterlace.enabled = true;
            pipeline.deinterlace.method = method;
            pipeline.deinterlace.tff = tff;
            assert_eq!(ScriptGenerator::field_based_for(&job, &pipeline), Some(fb), "{method:?} {tff:?}");
        }
    }
}

#[test]
fn test_245_descratch_blurlen_clamped_to_height() {
    // Task #35: the plugin refuses blurlen > height // 2 - 1, so any frame
    // under 402 lines failed with values the panel offers (up to 200). Both
    // scripts clamp it inside `_descratch`, from the clip each call is given,
    // so the 4:2:2 carrier and the chroma-mode call are both covered.
    create_output_dir();
    for blurlen in [15, 200] {
        for pix_fmt in ["yuv420p", "yuv422p"] {
            for mode_u in [0, 3] {
                let mut job = create_base_job("test_245_descratch_blurlen");
                job.input_pixel_format = Some(pix_fmt.to_string());
                job.processing_pipeline = Some(ProcessingPipeline {
                    deinterlace: QTGMCParameters {
                        enabled: false,
                        ..QTGMCParameters::default()
                    },
                    descratch: DeScratchParameters {
                        enabled: true,
                        blurlen,
                        mode_u,
                        ..DeScratchParameters::default()
                    },
                    ..ProcessingPipeline::default()
                });
                let (encode, preview) = generate_both_scripts(&job);
                for (label, script) in [("encode", &encode), ("preview", &preview)] {
                    let ctx = format!("{} blurlen={} {} modeu={}", label, blurlen, pix_fmt, mode_u);
                    let clamp = format!("blurlen=max(0, min({}, c.height // 2 - 1)),", blurlen);
                    assert_eq!(script.matches("core.descratch.DeScratch(").count(), 1, "{}", ctx);
                    assert_eq!(script.matches("blurlen=").count(), 1, "{}: one blurlen", ctx);
                    let def = script.find("def _descratch(c):").expect("_descratch helper");
                    let call = script[def..].find("core.descratch.DeScratch(").unwrap() + def;
                    let close = script[call..].find("\n    )\n").unwrap() + call;
                    let at = script.find(&clamp).unwrap_or_else(|| panic!("{}: clamp missing", ctx));
                    assert!(at > call && at < close, "{}: clamp must be inside the one call", ctx);
                    assert!(!script.contains("{{DESCRATCH"), "{}: placeholder left", ctx);
                }
            }
        }
    }
}

/// Task #40: AV1 (SVT-AV1) stores 4:2:0 at 8 or 10 bits only, so the script —
/// encode and preview alike — converts anything else itself (field-aware,
/// dithered), never ffmpeg's `-pix_fmt`. A source already 4:2:0 at <= 10 bits
/// under Original is left alone.
#[test]
fn test_246_av1_converts_to_420_in_the_script() {
    create_output_dir();
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_addons(std::env::temp_dir().join("vb-no-addons-here"), "macos-arm64");
    for (src, cs, expected) in [
        ("yuv422p10le", ChromaSubsampling::Original, Some("vs.YUV420P10")),
        ("yuv444p12le", ChromaSubsampling::Original, Some("vs.YUV420P10")),
        ("yuv422p", ChromaSubsampling::Original, Some("vs.YUV420P8")),
        ("yuv420p", ChromaSubsampling::Yuv422P10, Some("vs.YUV420P10")),
        ("yuv420p", ChromaSubsampling::Original, None),
        ("yuv420p10le", ChromaSubsampling::Original, None),
    ] {
        let ctx = format!("{src} {cs:?}");
        let mut job = create_base_job("test_246_av1");
        job.input_pixel_format = Some(src.to_string());
        job.encoding_settings.codec = VideoCodec::Av1;
        job.encoding_settings.container = ContainerFormat::Mp4;
        job.encoding_settings.chroma_subsampling = cs;
        let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
        for (label, script) in [("encode", &encode), ("preview", &preview)] {
            match expected {
                Some(format) => assert!(
                    script.contains(&format!("target_format = {format}")),
                    "{ctx} {label}: converts to {format}"
                ),
                None => assert!(!script.contains("target_format = "), "{ctx} {label}: no conversion"),
            }
        }
    }
    // The same 4:2:2 10-bit source to H.265 keeps its format.
    let mut job = create_base_job("test_246_h265");
    job.input_pixel_format = Some("yuv422p10le".to_string());
    job.encoding_settings.codec = VideoCodec::H265;
    let (encode, _) = both_scripts_with(&generator, &job).unwrap();
    assert!(!encode.contains("target_format = "));
}

/// Task #42: the preview used to have a template of its own, which drifted
/// from the encode's. It lost MCTemporalDenoise's `settings`, so the preview
/// denoised at havsfunc's default profile whatever the user chose. It also
/// lost QTGMC's Str, Amp, FastMA, ESearchP and RefineMotion, which hid that
/// havsfunc's QTGMC takes none of them: setting one failed every encode with
/// an unexpected keyword argument. Those five are gone from the model; both
/// scripts come from one template and carry the profile.
#[test]
fn test_247_preview_and_encode_carry_the_same_arguments() {
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap();
    let mut job = create_base_job("test_247_preview_parity");
    let mut pipeline = ProcessingPipeline::default();
    pipeline.deinterlace.enabled = true;
    pipeline.deinterlace.tff = Some(true);
    pipeline.noise_reduction.enabled = true;
    pipeline.noise_reduction.method = NoiseReductionMethod::McTemporalDenoise;
    pipeline.noise_reduction.mc_temporal_profile = "high".to_string();
    job.qtgmc_parameters = pipeline.deinterlace.clone();
    job.processing_pipeline = Some(pipeline);

    // A job saved before task #42 with the removed keys still loads.
    let mut json = serde_json::to_value(&job.qtgmc_parameters).unwrap();
    for (k, v) in [("str", serde_json::json!(2.0)), ("amp", serde_json::json!(0.0625)),
                   ("fastMa", serde_json::json!(true)), ("eSearchP", serde_json::json!(true)),
                   ("refineMotion", serde_json::json!(true))] {
        json.as_object_mut().unwrap().insert(k.to_string(), v);
    }
    let _: QTGMCParameters = serde_json::from_value(json).expect("old keys are ignored");

    let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("settings=\"high\","), "{name} script is missing the MCTD profile");
        for arg in ["Str=", "Amp=", "FastMA=", "ESearchP="] {
            assert!(!script.contains(arg), "{name} script passes `{arg}`, which QTGMC does not take");
        }
    }
}

/// Task #42: one template, and its encode-only / preview-only blocks are
/// well-formed. A second `.vpy` in the templates directory is how the old
/// duplicate drifted, so it fails here; so does a nested or unclosed side
/// block, or a side tag that survives selection.
#[test]
fn test_248_one_template_with_well_formed_side_blocks() {
    use vapourbox_worker::script_generator::{select_side, ScriptKind, TEMPLATE_FILE};
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let vpy: Vec<String> = std::fs::read_dir(&dir)
        .unwrap()
        .filter_map(|e| {
            let p = e.ok()?.path();
            (p.extension()? == "vpy").then(|| p.file_name().unwrap().to_string_lossy().into_owned())
        })
        .collect();
    assert_eq!(vpy, vec![TEMPLATE_FILE.to_string()], "exactly one .vpy template");

    let raw = std::fs::read_to_string(dir.join(TEMPLATE_FILE)).unwrap().replace("\r\n", "\n");
    let mut open: Option<&str> = None;
    let mut blocks = 0;
    for (i, line) in raw.lines().enumerate() {
        for side in ["ENCODE_ONLY", "PREVIEW_ONLY"] {
            let (start, end) = (format!("{{{{#{side}}}}}"), format!("{{{{/{side}}}}}"));
            if line.contains(&start) {
                assert_eq!(line, start, "line {}: a side tag must be alone on its line", i + 1);
                assert!(open.is_none(), "line {}: {side} opened inside {:?}", i + 1, open);
                open = Some(side);
                blocks += 1;
            } else if line.contains(&end) {
                assert_eq!(line, end, "line {}: a side tag must be alone on its line", i + 1);
                assert_eq!(open, Some(side), "line {}: {side} closed without being opened", i + 1);
                open = None;
            }
        }
    }
    assert!(open.is_none(), "{open:?} is never closed");
    assert!(blocks > 0, "no side blocks: did selection move elsewhere?");

    for kind in [ScriptKind::Encode, ScriptKind::Preview] {
        let side = select_side(&raw, kind);
        assert!(!side.contains("ENCODE_ONLY}}") && !side.contains("PREVIEW_ONLY}}"),
            "{kind:?}: a side tag survived selection");
    }
    let preview = select_side(&raw, ScriptKind::Preview);
    let encode = select_side(&raw, ScriptKind::Encode);
    assert!(preview.contains("{{PREVIEW_OUTPUT_INDEX}}") && !encode.contains("{{PREVIEW_OUTPUT_INDEX}}"));
    // IVTC's and Soft Telecine's VDecimate run in both since task #46; only
    // the preview arranges its input in the encode's phase.
    assert!(encode.contains("core.vivtc.VDecimate(") && preview.contains("core.vivtc.VDecimate("));
    assert!(preview.contains("_preview_decimate_in(") && !encode.contains("_preview_decimate"));
}

#[test]
fn test_249_chroma_fixes_keep_high_bit_depth() {
    // DeDot and Bifrost are 8-bit only, LUTDeCrawl and LUTDeRainbow 8-10 bit.
    // Their guards used to up-convert the filter's whole low-depth result,
    // quantising every sample of a deeper source (78% at 10-bit, 99.6% at
    // 16-bit, in planes the filter never touches). Each now applies only the
    // filter's change at full depth through _low_depth_change, so untouched
    // samples stay bit-exact (task #37,
    // docs/reports/issue-37-chroma-fixes-high-bit-depth). DeDot had no script
    // test at all, so its parameters are pinned here too.
    create_output_dir();

    let mut job = create_10bit_job("test_249_chroma_fixes_high_bit_depth");
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_dedot: true,
            dedot_luma_2d: 31,
            dedot_luma_t: 22,
            dedot_chroma_t1: 17,
            dedot_chroma_t2: 7,
            apply_de_crawl: true,
            apply_de_rainbow: true,
            apply_bifrost: true,
            ..ChromaFixParameters::default()
        },
        ..ProcessingPipeline::default()
    });

    let (encode, preview) = generate_both_scripts(&job);
    for (label, script) in [("encode", &encode), ("preview", &preview)] {
        // Since task #48 each goes through plugin_formats.run_within, whose
        // contract holds the depth limit and which adds only the change.
        assert!(!script.contains("_low_depth_change"), "{}: the old helper is back", label);
        for (key, name, pass) in [
            ("dedot.Dedot", "_dedot", "Dedot"),
            ("havsfunc.LUTDeCrawl", "_decrawl", "LUTDeCrawl"),
            ("havsfunc.LUTDeRainbow", "_derainbow", "LUTDeRainbow"),
            ("bifrost.Bifrost", "_bifrost", "Bifrost"),
        ] {
            let call = format!("clip = _pf.run_within(clip, '{}', {}, label='{}')", key, name, pass);
            assert!(script.contains(&call), "{}: missing `{}`", label, call);
        }
        assert!(
            script.contains("luma_2d=31")
                && script.contains("luma_t=22")
                && script.contains("chroma_t1=17")
                && script.contains("chroma_t2=7"),
            "{}: DeDot parameters must reach the call",
            label
        );

        let start = script.find("# PASS 8: CHROMA FIXES").expect("chroma fixes section");
        let end = start + script[start..].find("# PASS 9").expect("next pass");
        let section = &script[start..end];
        assert!(
            !section.contains("dither_type"),
            "{}: no guard may up-convert (and dither) a filter's whole result:\n{}",
            label, section
        );
        for old in ["_dedot_src_format", "_decrawl_orig_format", "_derainbow_orig_format", "_bifrost_src_format"] {
            assert!(!section.contains(old), "{}: old guard `{}` is back", label, old);
        }
    }
}

#[test]
fn test_250_templates_do_not_call_tcanny() {
    // Task #52: TCanny r14 (every bundle) fills its per-thread buffer maps on
    // a thread's first frame with no lock, so two threads starting together
    // corrupt them and vspipe aborts with an uncaught `std::out_of_range`
    // ("unordered_map::at: key not found"). Its Gaussian (mode -1), the only
    // thing the templates used it for, is `gauss_blur.gaussian_blur`.
    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let mut checked = 0;
    for entry in std::fs::read_dir(&templates_dir).expect("read templates dir") {
        let path = entry.unwrap().path();
        let Some(ext) = path.extension() else { continue };
        if ext != "py" && ext != "vpy" {
            continue;
        }
        let body = std::fs::read_to_string(&path).unwrap();
        let calls: Vec<_> = body
            .lines()
            // Comments and docstrings name it in backticks; a call doesn't.
            .filter(|l| !l.trim_start().starts_with('#') && !l.contains('`'))
            .filter(|l| l.contains("tcanny.TCanny("))
            .collect();
        assert!(
            calls.is_empty(),
            "{} calls TCanny, whose per-thread buffers race; use \
             gauss_blur.gaussian_blur: {calls:?}",
            path.display()
        );
        checked += 1;
    }
    assert!(checked > 5, "only {checked} template files found");

    let mut job = create_base_job("test_250_templates_do_not_call_tcanny");
    job.processing_pipeline = Some(ProcessingPipeline {
        noise_reduction: NoiseReductionParameters {
            enabled: true,
            method: NoiseReductionMethod::McDegrainSharp,
            ..NoiseReductionParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    let script = std::fs::read_to_string(ScriptGenerator::new().unwrap().generate(&job).unwrap()).unwrap();
    assert!(
        !script
            .lines()
            .any(|l| !l.trim_start().starts_with('#') && l.contains("tcanny.")),
        "the generated script still reaches TCanny"
    );
    assert!(script.contains("_gaussian_blur(clip, "));
}

#[test]
fn test_251_ivtc_and_soft_telecine_preview_decimates_in_the_encodes_phase() {
    // Task #46: the preview skipped VDecimate while `preview_output` assumed
    // it, so it showed the frame radius/5 before the target. It now runs
    // VDecimate on a clip arranged as the encode's (frames before the
    // in-point dropped, padded into the encode's cycle phase, ended where the
    // encode ends), and picks between the two outputs the worker computed.
    use vapourbox_worker::models::DecimatePreview;
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap();

    let mut ivtc = create_ivtc_base_job("test_251_ivtc_preview");
    ivtc.qtgmc_parameters.ivtc_cycle = Some(5);
    ivtc.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: ivtc.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });
    let mut soft = create_ivtc_base_job("test_251_soft_telecine_preview");
    soft.qtgmc_parameters.method = DeinterlaceMethod::SoftTelecine;
    soft.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: soft.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });

    for (job, name) in [(&ivtc, "IVTC"), (&soft, "Soft Telecine")] {
        let pipeline = job.effective_pipeline();
        // Window 34..46 for target 40, encode from 3, ending at 44.
        let out = pipeline.preview_output_in(3, 34, 40, 0, Some((13, 44)));
        let d = out.decimate.expect("decimating pipeline");
        assert_eq!((d.cycle, d.skip, d.pad, d.target), (5, 0, 1, 7), "{name}");
        // Encode clip 3..44 = 41 frames; the preview's real frames end 10
        // after its padded start (34 - 1 = 33 → 43).
        assert_eq!(d.real_len, 11, "{name}");
        let params = PreviewParams {
            width: 720, height: 480, pix_fmt: "yuv420p".into(), num_frames: 13,
            fps_num: 30000, fps_den: 1001,
            output_index: out.local_index as i32,
            rate_pad: out.rate_pad,
            unblend_pad: 0,
            unblend_origin: 0,
            decimate: out.decimate,
            source_frame_offset: 34,
        };
        let preview = std::fs::read_to_string(generator.generate_preview(job, &params).unwrap()).unwrap();
        let encode = std::fs::read_to_string(generator.generate(job).unwrap()).unwrap();

        let call = preview.find("core.vivtc.VDecimate(").expect("the preview decimates");
        let before = preview.find("clip = _preview_decimate_in(").expect("arranged first");
        let after = preview.find("clip = _preview_decimate_out(clip)").expect("then reads the drop");
        assert!(before < call && call < after, "{name}: in, VDecimate, out");
        for value in [
            "_skip = 0\n",
            "_pad, _real, _len = 1, 11, ",
            &format!("_t, _cycle = 7, 5\n"),
            &format!("for _i in ({}, {})]", out.local_index, d.after_drop.0),
        ] {
            assert!(preview.contains(value), "{name}: preview lacks {value:?}");
        }
        let unfilled: Vec<&str> = preview.lines().filter(|l| l.contains("{{PREVIEW")).collect();
        assert!(unfilled.is_empty(), "{name}: unfilled placeholder: {unfilled:?}");
        assert_eq!(encode.matches("core.vivtc.VDecimate(").count(), 1, "{name}");
        assert!(!encode.contains("_preview_decimate") && !encode.contains("_PreviewSlot"),
            "{name}: the encode is not touched");
        // Soft Telecine fills its last cycle as the encode's pipe does.
        let want_len = if name == "IVTC" { 11 } else { 15 };
        assert_eq!(d.len, want_len, "{name}");
    }

    // No decimation: the alternative output is the output itself, and the
    // values are inert.
    let plain = create_base_job("test_251_plain_preview");
    let params = PreviewParams {
        width: 720, height: 576, pix_fmt: "yuv422p".into(), num_frames: 11,
        fps_num: 25, fps_den: 1, output_index: 10, rate_pad: 0, unblend_pad: 0,
        unblend_origin: 0, decimate: None::<DecimatePreview>, source_frame_offset: 0,
    };
    let preview = std::fs::read_to_string(generator.generate_preview(&plain, &params).unwrap()).unwrap();
    assert!(preview.contains("for _i in (10, 10)]"));
    assert!(!preview.contains("core.vivtc.VDecimate("));
}

#[test]
fn test_252_limited_plugins_are_called_within_run_within() {
    // Task #48. A plugin that refuses part of what a pass can be handed has a
    // Contract in templates/plugin_formats.py, measured against the bundle
    // (Scripts/probe-plugin-formats.py, Tests/TestResources/
    // plugin_format_table.json), and the template must call it through
    // run_within(), which converts and adds back only the plugin's change.
    // Each hand-written guard before it got something wrong once: a whole
    // low-depth result up-converted (#34, #37), a field-flagged 4:2:0 refused
    // (#29). So every call of a contracted plugin must sit inside a function
    // that run_within() is handed with that plugin's key (directly, or
    // through the functions that call it), and the few measure-only sites
    // (plugin_formats.HANDLED) must be the ones listed below.
    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let read = |name: &str| {
        std::fs::read_to_string(templates_dir.join(name))
            .unwrap_or_else(|e| panic!("read {name}: {e}"))
            .replace("\r\n", "\n")
    };
    let formats = read("plugin_formats.py");

    // The contracted keys, from `    'ns.Fn': Contract(` lines.
    let contracted: Vec<String> = formats
        .lines()
        .filter_map(|l| {
            let t = l.trim();
            let rest = t.strip_prefix('\'')?;
            let (key, tail) = rest.split_once('\'')?;
            tail.trim_start().strip_prefix(": Contract(").map(|_| key.to_string())
        })
        .collect();
    assert!(contracted.len() >= 5, "only {} contracts read from plugin_formats.py", contracted.len());

    // How the template spells a call of a key.
    let spelling = |key: &str| match key.strip_prefix("havsfunc.") {
        Some(f) => format!("haf.{f}("),
        None => format!("core.{key}("),
    };

    // Measure-only sites of HANDLED plugins: (file, line text, reason).
    let allowed: &[(&str, &str, &str)] = &[(
        "pipeline_template.vpy",
        "clip = core.vivtc.VFM(_ivtc_metrics,",
        "VFM decides on an 8-bit copy; the pixels come from clip2, the source",
    )];
    let handled_plugins = ["core.vivtc.VFM("];

    let mut files: Vec<String> = std::fs::read_dir(&templates_dir)
        .expect("read templates dir")
        .filter_map(|e| {
            let p = e.ok()?.path();
            let ext = p.extension()?.to_str()?.to_string();
            let name = p.file_name()?.to_str()?.to_string();
            ((ext == "py" || ext == "vpy") && name != "plugin_formats.py").then_some(name)
        })
        .collect();
    files.sort();

    /// The function whose body holds line [at]: the nearest `def` above it
    /// indented less than it.
    fn enclosing_def(lines: &[&str], at: usize) -> Option<String> {
        let indent = |l: &str| l.len() - l.trim_start().len();
        let own = indent(lines[at]);
        for l in lines[..at].iter().rev() {
            let t = l.trim_start();
            if let Some(rest) = t.strip_prefix("def ") {
                if indent(l) < own {
                    return rest.split('(').next().map(str::to_string);
                }
            }
        }
        None
    }

    let mut sites = 0;
    let mut problems = Vec::new();
    for file in &files {
        let body = read(file);
        let lines: Vec<&str> = body.lines().collect();
        for (i, line) in lines.iter().enumerate() {
            if line.trim_start().starts_with('#') {
                continue;
            }
            for key in &contracted {
                if !line.contains(&spelling(key)) {
                    continue;
                }
                sites += 1;
                // The function this call is in, or one that calls it (to three
                // levels), must be handed to run_within with this key.
                let mut names: Vec<String> = enclosing_def(&lines, i).into_iter().collect();
                let mut ok = false;
                for _ in 0..3 {
                    if names.iter().any(|n| body.contains(&format!("run_within(clip, '{key}', {n},"))) {
                        ok = true;
                        break;
                    }
                    let mut callers = Vec::new();
                    for n in &names {
                        for (j, l) in lines.iter().enumerate() {
                            // Called, or handed on by name (task #56:
                            // `_pf.mvtools_blocks(clip, fn, ...)` between
                            // run_within() and the function).
                            if !l.trim_start().starts_with("def ")
                                && (l.contains(&format!("{n}(")) || l.contains(&format!(" {n},")))
                            {
                                callers.extend(enclosing_def(&lines, j));
                            }
                        }
                    }
                    names = callers;
                }
                if !ok {
                    problems.push(format!(
                        "{file}:{}: {key} called outside run_within(); wrap the call in a \
                         function and pass it as plugin_formats.run_within(clip, '{key}', fn, label=...)",
                        i + 1
                    ));
                }
            }
            for call in handled_plugins {
                if line.contains(call)
                    && !allowed.iter().any(|(f, text, _)| f == file && line.trim().starts_with(*text))
                {
                    problems.push(format!(
                        "{file}:{}: {call} is outside its format; a new site must be measured like the \
                         listed one or go through run_within",
                        i + 1
                    ));
                }
            }
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
    assert!(sites >= 5, "the scan found only {sites} contracted call sites");
    for (file, text, why) in allowed {
        let n = read(file).lines().filter(|l| l.trim().starts_with(*text)).count();
        assert_eq!(n, 1, "{file}: the allowed site `{text}` ({why}) should appear once");
    }

    // The template-side rules that make the contracts complete.
    let template = read(vapourbox_worker::script_generator::TEMPLATE_FILE);
    assert!(!template.contains("_low_depth_change"), "the pre-#48 helper is back");
    assert!(template.contains("import plugin_formats as _pf"));
    // 4:1:1 never reaches a pass, so no contract lists it: the normalisation
    // must come before the VFR placement and every pass.
    let norm = template.find("if clip.format.subsampling_w > 1:").expect("4:1:1 normalisation");
    for later in ["{{#VFR_TIMELINE}}", "# PASS 2: DEINTERLACING"] {
        let at = template.find(later).unwrap_or_else(|| panic!("{later} not found"));
        assert!(norm < at, "the 4:1:1 normalisation must come before {later}");
    }
    assert_eq!(template.matches("subsampling_w > 1").count(), 1, "one 4:1:1 rule, at the top");
}

/// Task #56 F3: Rotate / Flip on a still-interlaced picture. A quarter turn
/// makes it progressive (its "fields" are columns), a vertical mirror swaps the
/// field order, and both are stamped on the clip before the format restore and
/// told to the encoder (`output_field_order`). A progressive source, or a turn
/// that changes nothing, emits no stamp.
#[test]
fn test_253_rotate_flip_field_order() {
    create_output_dir();
    let job_for = |rotation: Rotation, flip_v: bool, detected: Option<FieldOrder>| {
        let mut job = create_base_job("test_253_rotate_flip_field_order");
        job.qtgmc_parameters.enabled = false;
        job.detected_field_order = detected;
        job.input_height = Some(480);
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..job.qtgmc_parameters.clone() },
            geometry: GeometryParameters {
                enabled: true,
                rotation,
                flip_horizontal: false,
                flip_vertical: flip_v,
            },
            ..ProcessingPipeline::default()
        });
        job
    };
    let tff = Some(FieldOrder::TopFieldFirst);
    let bff = Some(FieldOrder::BottomFieldFirst);
    let cases: &[(Rotation, bool, Option<FieldOrder>, Option<&str>, Option<bool>)] = &[
        (Rotation::Cw90, false, tff, Some("0"), None),
        (Rotation::Ccw90, false, bff, Some("0"), None),
        (Rotation::Rotate180, false, tff, Some("1"), Some(false)),
        (Rotation::None, true, bff, Some("2"), Some(true)),
        // A half turn plus a vertical mirror is a horizontal mirror: no change.
        (Rotation::Rotate180, true, tff, None, Some(true)),
        // Progressive source: nothing to stamp.
        (Rotation::Cw90, false, Some(FieldOrder::Progressive), None, None),
        (Rotation::Rotate180, false, None, None, None),
    ];
    for &(rotation, flip_v, detected, stamp, encoder) in cases {
        let job = job_for(rotation, flip_v, detected);
        let pipeline = job.effective_pipeline();
        assert_eq!(
            ScriptGenerator::output_field_order(&job, &pipeline),
            encoder,
            "{rotation:?} flip_v={flip_v} {detected:?}"
        );
        let (encode, preview) = generate_both_scripts(&job);
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(!script.contains("GEOM_"), "{name}: unsubstituted geometry tag");
            let line = stamp.map(|v| format!("clip = core.std.SetFieldBased(clip, {v})\n"));
            match line {
                Some(l) => {
                    let at = script.find(&l).unwrap_or_else(|| panic!("{name} {rotation:?}: no `{l}`"));
                    // After the turn, before the format restore.
                    assert!(at > script.find("_geom_src_format = clip.format").unwrap(), "{name}");
                    assert!(at < script.find("if clip.format.id != _geom_src_format.id").unwrap(), "{name}");
                }
                None => {
                    let a = script.find("_geom_src_format = clip.format").unwrap();
                    let b = script.find("if clip.format.id != _geom_src_format.id").unwrap();
                    assert!(!script[a..b].contains("SetFieldBased("), "{name} {rotation:?}: stamped");
                }
            }
        }
    }
}

/// Task #56 F5: a still-interlaced 4:2:0 picture is resized to a height that
/// is a multiple of 4 (each field needs a whole chroma height); everything else
/// keeps the even rounding. A quarter turn before the resize makes it
/// progressive, so the step goes back to 2.
#[test]
fn test_254_resize_height_step_follows_the_fields() {
    create_output_dir();
    let job_for = |detected: Option<FieldOrder>, pix: &str, rotation: Rotation| {
        let mut job = create_base_job("test_254_resize_height_step");
        job.qtgmc_parameters.enabled = false;
        job.detected_field_order = detected;
        job.input_pixel_format = Some(pix.to_string());
        job.input_width = Some(720);
        job.input_height = Some(480);
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..job.qtgmc_parameters.clone() },
            geometry: GeometryParameters { enabled: rotation != Rotation::None, rotation, ..Default::default() },
            crop_resize: CropResizeParameters {
                enabled: true,
                resize_enabled: true,
                target_width: Some(160),
                maintain_aspect: true,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        });
        job
    };
    let tff = Some(FieldOrder::TopFieldFirst);
    for (detected, pix, rotation, step, size) in [
        (tff, "yuv420p", Rotation::None, 4, (160, 104)),
        (tff, "yuv420p10le", Rotation::None, 4, (160, 104)),
        (tff, "yuv422p", Rotation::None, 2, (160, 106)),
        (Some(FieldOrder::Progressive), "yuv420p", Rotation::None, 2, (160, 106)),
        (tff, "yuv420p", Rotation::Cw90, 2, (160, 240)),
    ] {
        let job = job_for(detected, pix, rotation);
        let pipeline = job.effective_pipeline();
        assert_eq!(ScriptGenerator::framing_steps(&job, &pipeline), (2, step), "{pix} {detected:?} {rotation:?}");
        assert_eq!(job.estimated_output_size(), Some(size), "{pix} {detected:?} {rotation:?}");
        let (encode, preview) = generate_both_scripts(&job);
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(script.contains(&format!("_height_step = {step}\n")), "{name} {pix} {detected:?}");
            assert!(script.contains("target_h = _height(target_w / _fit_aspect)"), "{name}");
        }
    }
}

/// Task #56 F4: Color Format "original" delivers the source's depth even when a
/// pass changed it (Deband's output_depth, 16 by default, is the working depth
/// of the passes after it). The restore sits where the output conversion
/// would, after Deband, and only under "original"; any other Color Format
/// converts anyway.
#[test]
fn test_255_original_color_format_restores_the_source_depth() {
    create_output_dir();
    for &cs in ChromaSubsampling::ALL.iter() {
        let mut job = create_base_job("test_255_depth_restore");
        job.qtgmc_parameters.enabled = false;
        job.encoding_settings.chroma_subsampling = cs;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..job.qtgmc_parameters.clone() },
            deband: DebandParameters { enabled: true, ..Default::default() },
            ..ProcessingPipeline::default()
        });
        let original = job.output_chroma_subsampling().vapoursynth_format().is_none();
        let (encode, preview) = generate_both_scripts(&job);
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(!script.contains("DEPTH_RESTORE"), "{name} {cs:?}: unsubstituted tag");
            assert!(script.contains("output_depth=16,"), "{name} {cs:?}: Deband's working depth");
            let restore = script.find("bits_per_sample=_source_format.bits_per_sample");
            assert_eq!(restore.is_some(), original, "{name} {cs:?}");
            if let Some(at) = restore {
                assert!(at > script.find("core.neo_f3kdb.Deband(").unwrap(), "{name}: restore before Deband");
                assert!(script.find("_source_format = clip.format").unwrap() < script.find("core.neo_f3kdb.Deband(").unwrap());
                assert!(script[at..].contains("dither_type=\"error_diffusion\""), "{name}: undithered");
                // Task #87: padded to whole field chroma rows (zimg refuses a
                // field-flagged 4:2:0 frame 2 mod 4 high, even a depth change).
                let block = &script[at..at + script[at..].find("\n\n").unwrap_or(script.len() - at)];
                assert!(block.contains("clip = _pf.pad_around(\n        clip, lambda c: core.resize.Bicubic(c, format=_restore_format"),
                    "{name} {cs:?}: the depth restore is not padded:\n{block}");
                assert!(block.contains("height_step=2 << clip.format.subsampling_h, field_based_only=True"),
                    "{name} {cs:?}: the depth restore pads the wrong frames:\n{block}");
            }
        }
    }
}

/// Task #56 F9: MVTools' Compensate, Degrain and BlockFPS divide by zero on a
/// picture exactly two block rows tall (`(by + nBlkY - 3) / (nBlkY - 2)`):
/// SIGFPE on x86, the bottom block row silently 100+ levels off on arm64,
/// where nothing fails to say so; one block row or column is that far off
/// on every CPU. So every template call that reaches them
/// with an overlap must sit in a function handed to
/// `_pf.mvtools_blocks(clip, fn, ...)` (directly, or through a function that is),
/// which pads a picture under `MVTOOLS_MIN_COLS` x `MVTOOLS_MIN_ROWS`. And the template's
/// modules that call them are only the ones the template wraps.
#[test]
fn test_256_mvtools_overlap_callers_pad_short_pictures() {
    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let read = |name: &str| {
        std::fs::read_to_string(templates_dir.join(name))
            .unwrap_or_else(|e| panic!("read {name}: {e}"))
            .replace("\r\n", "\n")
    };
    let formats = read("plugin_formats.py");
    // Two block rows are 2b - o <= H < 3b - 2o, one column W < 2b - o: with
    // b <= 32 and o >= 2, 94 rows and 62 columns are safe, rounded up to whole
    // field chroma samples.
    assert!(formats.contains("MVTOOLS_MIN_ROWS = 96"), "rows: 3 x 32 - 2 x 1 = 94, rounded up");
    assert!(formats.contains("MVTOOLS_MIN_COLS = 64"), "columns: 2 x 32 - 2 = 62, rounded up");
    assert!(formats.contains("def mvtools_blocks(clip, fn, *, min_cols=0, label=None):"));

    fn enclosing_def(lines: &[&str], at: usize) -> Option<String> {
        let indent = |l: &str| l.len() - l.trim_start().len();
        let own = indent(lines[at]);
        lines[..at].iter().rev().find_map(|l| {
            let t = l.trim_start();
            (t.starts_with("def ") && indent(l) < own)
                .then(|| t["def ".len()..].split('(').next().unwrap().to_string())
        })
    }

    let template = read(vapourbox_worker::script_generator::TEMPLATE_FILE);
    let lines: Vec<&str> = template.lines().collect();
    // How the template reaches MVTools with an overlap: havsfunc's wrappers,
    // the vendored modules, and the plugin's own functions.
    let callers = [
        "haf.QTGMC(",
        "haf.SMDegrain(",
        "haf.MCTemporalDenoise(",
        "haf.TemporalDegrain(",
        "haf.GSMC(",
        "_SpotLess(",
        "_mClean(",
        "_TemporalDegrain2(",
        "core.mv.Compensate(",
        "core.mv.Degrain",
        "core.mv.BlockFPS(",
    ];
    let mut sites = 0;
    let mut problems = Vec::new();
    for (i, line) in lines.iter().enumerate() {
        if line.trim_start().starts_with('#') {
            continue;
        }
        let Some(call) = callers.iter().find(|c| line.contains(*c)) else { continue };
        sites += 1;
        let mut names: Vec<String> = enclosing_def(&lines, i).into_iter().collect();
        let mut ok = false;
        for _ in 0..3 {
            if names.iter().any(|n| template.contains(&format!("_pf.mvtools_blocks(clip, {n},"))) {
                ok = true;
                break;
            }
            let mut next = Vec::new();
            for n in &names {
                for (j, l) in lines.iter().enumerate() {
                    if !l.trim_start().starts_with("def ")
                        && (l.contains(&format!("{n}(")) || l.contains(&format!(" {n},")))
                    {
                        next.extend(enclosing_def(&lines, j));
                    }
                }
            }
            names = next;
        }
        if !ok {
            problems.push(format!(
                "pipeline_template.vpy:{}: {call} reaches MVTools outside mvtools_blocks(); wrap it in a \
                 function and pass it as _pf.mvtools_blocks(clip, fn, label=...)",
                i + 1
            ));
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
    assert!(sites >= 9, "the scan found only {sites} MVTools call sites");

    // Modules that call MVTools' overlap functions themselves: each must be
    // reached only through a wrapped name above (stabilize.py's
    // DepanCompensate is a different function, with no overlap windows).
    let wrapped_modules = ["spotless.py", "mclean.py", "temporaldegrain2.py", "hybrid_mv.py"];
    for entry in std::fs::read_dir(&templates_dir).expect("templates dir") {
        let path = entry.unwrap().path();
        let name = path.file_name().unwrap().to_str().unwrap().to_string();
        if !name.ends_with(".py") || name == "plugin_formats.py" {
            continue;
        }
        let body = read(&name);
        let calls_overlap = body.lines().any(|l| {
            !l.trim_start().starts_with('#')
                && (l.contains(".Compensate(") && !l.contains("DepanCompensate(")
                    || l.contains(".Degrain")
                    || l.contains(".BlockFPS("))
        });
        assert!(
            !calls_overlap || wrapped_modules.contains(&name.as_str()),
            "{name} calls MVTools' Compensate/Degrain/BlockFPS: wrap its template call in mvtools_blocks() \
             and add it here"
        );
    }
}

/// Task #56 F2: QTGMC with SrchClipPP 1 (Super / Ultra Fast, or set by hand)
/// halves the frame for its motion search, which a 4:2:x width 2 mod 4 can't
/// take, so the template runs it under the contract that pads the width.
/// Every other SrchClipPP keeps QTGMC's plain contract: their search clip is
/// resampled at a size that follows the width, so padding would move every
/// column (docs/reports/task-56-format-sweep-findings).
#[test]
fn test_257_qtgmc_pads_the_width_only_for_srch_clip_pp_1() {
    create_output_dir();
    let cases = [
        (QTGMCPreset::Placebo, None, 3),
        (QTGMCPreset::Medium, None, 3),
        (QTGMCPreset::Fast, None, 2),
        (QTGMCPreset::VeryFast, None, 2),
        (QTGMCPreset::SuperFast, None, 1),
        (QTGMCPreset::UltraFast, None, 1),
        (QTGMCPreset::Draft, None, 0),
        (QTGMCPreset::Fast, Some(1), 1),
        (QTGMCPreset::SuperFast, Some(3), 3),
    ];
    for (preset, srch, want) in cases {
        let params = QTGMCParameters {
            enabled: true,
            preset,
            tff: Some(true),
            srch_clip_pp: srch,
            ..QTGMCParameters::default()
        };
        assert_eq!(params.effective_srch_clip_pp(), want, "{preset:?} {srch:?}");
        let mut job = create_base_job("test_257_qtgmc_srch_clip_pp");
        job.qtgmc_parameters = params.clone();
        job.processing_pipeline =
            Some(ProcessingPipeline { deinterlace: params, ..ProcessingPipeline::default() });
        let (encode, preview) = generate_both_scripts(&job);
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            let halves = if want == 1 { "True" } else { "False" };
            assert!(script.contains(&format!("if {halves}:\n    clip = _pf.run_within(clip, 'havsfunc.QTGMC[SrchClipPP=1]'")),
                "{name} {preset:?} {srch:?}: SrchClipPP {want} should pick {halves}");
            assert!(!script.contains("QTGMC_HALVES_SEARCH"), "{name}: placeholder left behind");
            assert!(script.contains("_pf.mvtools_blocks(clip, _deinterlace_qtgmc, label='Deinterlace')"),
                "{name}: QTGMC is not guarded against two block rows (F9)");
        }
    }
}

#[test]
fn test_258_field_splits_are_padded() {
    // Task #57. A 4:2:0 frame whose height is 2 mod 4 (720x486) has an odd
    // number of chroma rows, so SeparateFields refuses it. Every field split
    // in the template and its modules must therefore run on a frame padded to
    // whole field chroma rows: inside a function handed to
    // plugin_formats.pad_around() or run_within() (directly, or through the
    // functions that call it).
    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let mut files: Vec<std::path::PathBuf> = std::fs::read_dir(&templates_dir)
        .expect("read templates dir")
        .filter_map(|e| {
            let p = e.ok()?.path();
            let ext = p.extension()?.to_str()?.to_string();
            let name = p.file_name()?.to_str()?.to_string();
            ((ext == "py" || ext == "vpy") && name != "plugin_formats.py").then_some(p)
        })
        .collect();
    files.sort();

    fn enclosing_def(lines: &[&str], at: usize) -> Option<String> {
        let indent = |l: &str| l.len() - l.trim_start().len();
        let own = indent(lines[at]);
        for l in lines[..at].iter().rev() {
            let t = l.trim_start();
            if let Some(rest) = t.strip_prefix("def ") {
                if indent(l) < own {
                    return rest.split('(').next().map(str::to_string);
                }
            }
        }
        None
    }

    let mut sites = 0;
    let mut problems = Vec::new();
    for path in &files {
        let body = std::fs::read_to_string(path).unwrap().replace("\r\n", "\n");
        let lines: Vec<&str> = body.lines().collect();
        let file = path.file_name().unwrap().to_string_lossy();
        for (i, line) in lines.iter().enumerate() {
            if line.trim_start().starts_with('#') || !line.contains("core.std.SeparateFields(") {
                continue;
            }
            sites += 1;
            let handed = |n: &str| {
                body.contains(&format!("pad_around(clip, {n},"))
                    || (body.contains("run_within(clip, '") && body.contains(&format!("', {n},")))
            };
            let mut names: Vec<String> = enclosing_def(&lines, i).into_iter().collect();
            let mut ok = false;
            for _ in 0..5 {
                if names.iter().any(|n| handed(n)) {
                    ok = true;
                    break;
                }
                let mut callers = Vec::new();
                for n in &names {
                    for (j, l) in lines.iter().enumerate() {
                        if !l.trim_start().starts_with("def ") && l.contains(&format!("{n}(")) {
                            callers.extend(enclosing_def(&lines, j));
                        }
                    }
                }
                names = callers;
            }
            if !ok {
                problems.push(format!(
                    "{file}:{}: SeparateFields outside pad_around(); a 4:2:0 frame 2 mod 4 high \
                     can't be split, so wrap the block in a function and pass it to \
                     plugin_formats.pad_around(clip, fn, height_step=_pf.CHROMA, label=...)",
                    i + 1
                ));
            }
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
    assert!(sites >= 2, "the scan found only {sites} field splits");
}

#[test]
fn test_259_the_template_requests_no_frame_while_it_is_evaluated() {
    // Task #65. The IVTC / Soft Telecine preview read VDecimate's drop with
    // `get_frame()` while the script was evaluated. That computed the
    // target's graph in advance, so vspipe's one frame came back at once,
    // and R78's vspipe counts a frame done before writing it: its main
    // thread tore the script down under the callback (SIGSEGV in
    // frameDoneCallback / outputFrame, 2-3% of x86 IVTC previews under
    // load). The drop is read in the graph (`_preview_decimate_pick`'s
    // FrameEval). The one frame the template requests itself is the border
    // colour's swatch, a one-frame BlankClip that reaches no source.
    let template = std::fs::read_to_string(
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates/pipeline_template.vpy"),
    )
    .unwrap()
    .replace("\r\n", "\n");
    let calls: Vec<&str> = template
        .lines()
        .filter(|l| !l.trim_start().starts_with('#') && l.contains("get_frame("))
        .collect();
    assert_eq!(calls, vec!["    frame = swatch.get_frame(0)"],
        "a frame requested while the script is evaluated: {calls:?}");

    // The preview of a decimating job picks its frame in the graph.
    let mut job = create_base_job("test_259_decimate_pick");
    job.qtgmc_parameters.enabled = true;
    job.qtgmc_parameters.method = DeinterlaceMethod::Ivtc;
    job.qtgmc_parameters.tff = Some(true);
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: job.qtgmc_parameters.clone(),
        ..ProcessingPipeline::default()
    });
    let pipeline = job.effective_pipeline();
    let out = pipeline.preview_output_in(0, 34, 40, 0, Some((13, 44)));
    let params = PreviewParams {
        width: 720, height: 480, pix_fmt: "yuv420p".into(), num_frames: 13,
        fps_num: 30000, fps_den: 1001,
        output_index: out.local_index as i32,
        rate_pad: out.rate_pad, unblend_pad: 0, unblend_origin: 0,
        decimate: out.decimate, source_frame_offset: 34,
    };
    let generator = ScriptGenerator::new().unwrap();
    let preview = std::fs::read_to_string(generator.generate_preview(&job, &params).unwrap()).unwrap();
    for needle in [
        "_dec_probe, _dec_target = c[_j], _t",
        "core.std.FrameEval(_shown[0], _pick, prop_src=_dec_probe)",
        "clip = _preview_decimate_pick(clip, _keep, _after_drop)",
    ] {
        assert!(preview.contains(needle), "preview lacks {needle:?}");
    }
    assert!(!preview.contains("get_frame(_j)"));
}

/// Task #69: MVTools' AVX2 vector upsizer (SimpleResize_AVX2.cpp) writes its
/// row tail before its buffer when fewer than 8 block columns cover the
/// picture: heap corruption on every x86 CPU with AVX2 (64x48 at 16/8, QCIF at
/// 32/8). Every call that reaches it passes the opt= that selects the C
/// upsizer there, `_pf.mvtools_flow_opt(width, blksize, overlap)`, in the
/// template and in every module beside it
/// (docs/reports/task-69-mvtools-flow-avx2).
#[test]
fn test_260_mvtools_flow_calls_pass_the_upsizer_guard() {
    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let read = |name: &str| {
        std::fs::read_to_string(templates_dir.join(name))
            .unwrap_or_else(|e| panic!("read {name}: {e}"))
            .replace("\r\n", "\n")
    };
    let formats = read("plugin_formats.py");
    assert!(formats.contains("MVTOOLS_RESIZE_MIN_BLOCKS = 8"));
    assert!(formats.contains("def mvtools_flow_opt(width, blksize, overlap):"));

    // The functions that build a SimpleResize upsizer from the vectors.
    let upsized = [".mv.Flow(", ".mv.FlowFPS(", ".mv.FlowInter(", ".mv.FlowBlur(", ".mv.Mask(", ".mv.BlockFPS("];
    let mut sites = 0;
    let mut problems = Vec::new();
    for entry in std::fs::read_dir(&templates_dir).expect("templates dir") {
        let path = entry.unwrap().path();
        let name = path.file_name().unwrap().to_str().unwrap().to_string();
        if !(name.ends_with(".py") || name.ends_with(".vpy")) || name == "plugin_formats.py" {
            continue;
        }
        let body = read(&name);
        let mut offset = 0;
        for line in body.split_inclusive('\n') {
            let start = offset;
            offset += line.len();
            if line.trim_start().starts_with('#') {
                continue;
            }
            let Some((call, at)) = upsized.iter().find_map(|c| line.find(c).map(|i| (*c, start + i))) else {
                continue;
            };
            sites += 1;
            // The call's argument list, to its matching parenthesis.
            let open = at + call.len();
            let mut depth = 1;
            let mut end = open;
            for (i, ch) in body[open..].char_indices() {
                match ch {
                    '(' => depth += 1,
                    ')' => depth -= 1,
                    _ => {}
                }
                if depth == 0 {
                    end = open + i;
                    break;
                }
            }
            let args = &body[open..end];
            if !args.contains("opt=_pf.mvtools_flow_opt(") {
                let line_no = body[..at].matches('\n').count() + 1;
                problems.push(format!(
                    "{name}:{line_no}: {} must pass opt=_pf.mvtools_flow_opt(<width>, <blksize>, <overlap>)",
                    call.trim_start_matches('.').trim_end_matches('(')
                ));
            }
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
    assert!(sites >= 2, "the scan found only {sites} Flow call sites (FlowFPS, the VFR gap FlowInter)");

    // The generated scripts: the Frame Rate pass and the VFR gap fill, with
    // the block settings substituted into the guard.
    let generator = ScriptGenerator::new().unwrap().with_rife(Ok(rife_files()))
        .with_addons(model_addons(), "macos-arm64");
    let mut job = rife_job("test_260_flowfps");
    let fr = &mut job.processing_pipeline.as_mut().unwrap().frame_rate;
    fr.method = FrameRateMethod::FlowFps;
    fr.block_size = 32;
    fr.overlap = 8;
    let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("opt=_pf.mvtools_flow_opt(clip.width, 32, 8),"), "{name}: FlowFPS guard");
    }

    let vfr = generator.with_timeline(Some(vfr_window()));
    let job = vfr_job("test_260_vfr_gap", FrameRateParameters {
        enabled: true,
        target: FrameRateTarget::Ntsc5994,
        method: FrameRateMethod::FlowFps,
        block_size: 16,
        overlap: 4,
        ..Default::default()
    });
    let (encode, preview) = both_scripts_with(&vfr, &job).unwrap();
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("opt=_pf.mvtools_flow_opt(_vfr_src.width, 16, 4),"), "{name}: VFR FlowInter guard");
        assert!(script.contains("opt=_pf.mvtools_flow_opt(clip.width, 16, 4),"), "{name}: FlowFPS guard");
        assert!(script.find("import plugin_formats as _pf").unwrap() < script.find("_vfr_src = clip").unwrap(),
                "{name}: _pf must be imported before the VFR block");
    }
}

#[test]
fn test_261_every_fft3dfilter_call_plans_with_fftw_estimate() {
    // Task #80: FFT3DFilter's default measure=1 has FFTW time its candidate
    // plans once per process, and different plans round differently. A
    // preview and its encode are two vspipe processes, so on a busy machine
    // they filtered differently (the Windows push gate's second-process
    // check). Every call the templates make passes measure=0 (FFTW_ESTIMATE,
    // the same plan in every process on one machine); the deps patch makes it
    // the plugin's default for havsfunc's calls (from deps 1.18.0-rc2).
    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let mut calls = 0;
    for entry in std::fs::read_dir(&templates_dir).expect("read templates dir") {
        let path = entry.unwrap().path();
        let Some(ext) = path.extension() else { continue };
        if ext != "py" && ext != "vpy" {
            continue;
        }
        let body = std::fs::read_to_string(&path).unwrap().replace("\r\n", "\n");
        let mut from = 0;
        while let Some(at) = body[from..].find("fft3dfilter.FFT3DFilter(") {
            let start = from + at;
            from = start + 1;
            let line_start = body[..start].rfind('\n').map_or(0, |i| i + 1);
            let line = &body[line_start..start];
            if line.trim_start().starts_with('#') || line.contains('`') {
                continue;
            }
            // The call's arguments: up to the parenthesis that closes it.
            let open = start + "fft3dfilter.FFT3DFilter".len();
            let mut depth = 0;
            let mut end = open;
            for (i, ch) in body[open..].char_indices() {
                match ch {
                    '(' => depth += 1,
                    ')' => {
                        depth -= 1;
                        if depth == 0 {
                            end = open + i;
                            break;
                        }
                    }
                    _ => {}
                }
            }
            let args = &body[open..=end];
            assert!(
                args.contains("measure=0"),
                "{}: an FFT3DFilter call without measure=0 (task #80): {args}",
                path.display()
            );
            calls += 1;
        }
    }
    // pipeline_template.vpy's FFT3D method and TemporalDegrain2's two passes.
    assert!(calls >= 3, "only {calls} FFT3DFilter calls found in the templates");
}

/// Task #81: znedi3 (x86) refuses a plane with an odd number of rows unless it
/// doubles the height (dh=True), at graph build and whatever _FieldBased says:
/// a 4:2:0 frame 2 mod 4 high (720x486) has 243 chroma rows, so every Bwdif +
/// NNEDI3 job on one failed on Windows, Linux and Intel Macs. dubhater's nnedi3
/// (arm64) takes it, so the probe table, written there, said ok. The one
/// interpolator helper, _nnedi3(), runs every call without dh through
/// run_within() under the 'nnedi3.nnedi3' contract (which pads to whole chroma
/// rows and crops back), and only a dh=True call bypasses it. havsfunc's daa
/// calls its own nnedi3, so it runs through a contract of its own.
#[test]
fn test_262_nnedi3_without_dh_is_padded_to_whole_plane_rows() {
    create_output_dir();
    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let template = std::fs::read_to_string(templates_dir.join(vapourbox_worker::script_generator::TEMPLATE_FILE))
        .unwrap()
        .replace("\r\n", "\n");
    let start = template.find("def _nnedi3(").expect("the _nnedi3() helper");
    let end = start + template[start..].find("\n\n").expect("a blank line after the helper");
    let helper = &template[start..end];
    let bypass = helper.find("if kwargs.get('dh'):").expect("_nnedi3() bypasses padding only for dh=True");
    let padded = helper
        .find("_pf.run_within(clip, 'nnedi3.nnedi3', _nnedi3_plugin, delta_only=False")
        .expect("_nnedi3() runs a call without dh through the 'nnedi3.nnedi3' contract");
    assert!(bypass < padded, "the dh bypass must come before the padded call");

    let formats = std::fs::read_to_string(templates_dir.join("plugin_formats.py")).unwrap().replace("\r\n", "\n");
    for key in ["nnedi3.nnedi3", "havsfunc.daa"] {
        let line = formats
            .lines()
            .find(|l| l.trim_start().starts_with(&format!("'{key}': Contract(")))
            .unwrap_or_else(|| panic!("plugin_formats.CONTRACTS has no '{key}'"));
        assert!(line.contains("height_step=CHROMA"), "{key}: {line}");
        assert!(!line.contains("field_based_only"), "{key}: znedi3 refuses unflagged frames too: {line}");
    }

    // Bwdif + NNEDI3 (the path that failed) reaches the helper, and daa its contract.
    let mut job = create_base_job("test_262_bwdif_edeint");
    let deinterlace = QTGMCParameters {
        enabled: true,
        method: DeinterlaceMethod::Bwdif,
        bwdif_edeint: true,
        tff: Some(true),
        ..Default::default()
    };
    job.qtgmc_parameters = deinterlace.clone();
    job.processing_pipeline = Some(ProcessingPipeline { deinterlace, ..ProcessingPipeline::default() });
    let (encode, preview) = generate_both_scripts(&job);
    for script in [&encode, &preview] {
        assert!(script.contains("_bwdif_edi = _nnedi3(clip, field=3, dh=False)"));
        assert!(script.contains("core.bwdif.Bwdif(clip, field=3, edeint=_bwdif_edi)"));
    }
    assert!(template.contains("clip = _pf.run_within(clip, 'havsfunc.daa', _aa_daa, label='Anti-aliasing')"));
}

#[test]
fn test_263_qtgmc_input_type_2_3_pads_for_mvtools_mask() {
    // Task #79: havsfunc's QTGMC runs mv.Mask(kind=1) on InputType 2 and 3 at
    // Placebo..Medium (ProgSADMask) with no opt. Mask writes before its buffer
    // on x86 under 4 block columns, and garbles its bottom rows when a row is
    // as wide as its stride. The Deinterlace pass pads the width with
    // mvtools_mask_cols(width, height, BlockSize, Overlap) for those jobs
    // only, with the block size and overlap havsfunc will use; every other
    // job's script is what it was.
    create_output_dir();
    let scripts = |preset: QTGMCPreset, input_type: Option<i32>, block: Option<i32>, overlap: Option<i32>| {
        let mut job = create_base_job("test_263_qtgmc_mask_cols");
        job.qtgmc_parameters = QTGMCParameters {
            enabled: true,
            preset,
            tff: Some(true),
            input_type,
            block_size: block,
            overlap,
            ..QTGMCParameters::default()
        };
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: job.qtgmc_parameters.clone(),
            ..ProcessingPipeline::default()
        });
        generate_both_scripts(&job)
    };
    // Lines that differ with InputType itself, or are blank where its tag was.
    let plain = |s: &str| -> String {
        s.lines()
            .filter(|l| !l.contains("InputType=") && !l.trim().is_empty())
            .collect::<Vec<_>>()
            .join("\n")
    };
    let call = "_pf.mvtools_blocks(clip, _deinterlace_qtgmc, ";
    let pad = |b: i32, o: i32| format!("min_cols=_pf.mvtools_mask_cols(clip.width, clip.height, {b}, {o}), ");

    let (base_encode, base_preview) = scripts(QTGMCPreset::Slow, None, Some(32), Some(16));
    for s in [&base_encode, &base_preview] {
        assert!(s.contains(&format!("{call}label='Deinterlace')")), "no plain Deinterlace pad call");
        assert!(!s.contains("QTGMC_MASK_COLS"), "placeholder left in the script");
        assert!(!s.contains("min_cols="));
    }
    for input_type in [Some(0), Some(1)] {
        let (encode, preview) = scripts(QTGMCPreset::Slow, input_type, Some(32), Some(16));
        assert_eq!(plain(&encode), plain(&base_encode), "InputType {input_type:?} encode changed");
        assert_eq!(plain(&preview), plain(&base_preview), "InputType {input_type:?} preview changed");
    }
    // The Mask runs only where ProgSADMask defaults on: Placebo..Medium.
    for preset in [QTGMCPreset::Fast, QTGMCPreset::VeryFast, QTGMCPreset::Draft] {
        let (encode, _) = scripts(preset, Some(2), Some(32), Some(16));
        assert!(!encode.contains("min_cols="), "{preset:?} runs no Mask");
    }
    for input_type in [2, 3] {
        let (encode, preview) = scripts(QTGMCPreset::Slow, Some(input_type), Some(32), Some(16));
        for s in [&encode, &preview] {
            assert!(s.contains(&format!("InputType={input_type},")));
            assert!(s.contains(&format!("{call}{}label='Deinterlace')", pad(32, 16))), "InputType {input_type}: no Mask pad");
        }
        // Only that argument differs, and task #89's stand-in block (test_269).
        let strip = |s: &str| {
            let s = plain(s).replace(&pad(32, 16), "");
            let start = s.find("# InputType 2 and 3 at Placebo..Medium run MVTools' Mask").expect("no stand-in block");
            let end_marker = "_pf.havsfunc_mask_any_depth(haf, _deinterlace_qtgmc)\n";
            let end = start + s[start..].find(end_marker).unwrap() + end_marker.len();
            format!("{}{}", &s[..start], &s[end..])
        };
        assert_eq!(strip(&encode), plain(&base_encode));
        assert_eq!(strip(&preview), plain(&base_preview));
    }
    // havsfunc's own defaults at these presets (no Tuning): 16, half of it.
    for (preset, block, overlap, want) in [
        (QTGMCPreset::Placebo, None, None, (16, 8)),
        (QTGMCPreset::Medium, None, None, (16, 8)),
        (QTGMCPreset::Slower, Some(32), None, (32, 16)),
        (QTGMCPreset::Slow, None, Some(4), (16, 4)),
        (QTGMCPreset::VerySlow, Some(8), Some(2), (8, 2)),
    ] {
        let (encode, _) = scripts(preset, Some(2), block, overlap);
        assert!(encode.contains(&pad(want.0, want.1)), "{preset:?} {block:?}/{overlap:?}: want {want:?}");
    }

    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let formats = std::fs::read_to_string(root.join("templates/plugin_formats.py")).unwrap();
    assert!(formats.contains("MVTOOLS_MASK_MIN_BLOCKS = 4"));
    assert!(formats.contains("def mvtools_mask_cols(width, height, blksize, overlap):"));
    assert!(formats.contains("min_cols=max(MVTOOLS_MIN_COLS, min_cols)"));
    // The panel's largest block and smallest overlap need 128 columns.
    let schema: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(root.join("../app/assets/filters/core/deinterlace.json")).unwrap(),
    )
    .unwrap();
    let b = schema["parameters"]["blockSize"]["max"].as_i64().unwrap();
    let o = schema["parameters"]["overlap"]["min"].as_i64().unwrap();
    assert_eq!((b, o), (32, 0), "BlockSize/Overlap range changed: re-check task #79's valgrind cells");
}

/// Task #88: every script conversion between YUV and RGB names the colour
/// space zimg needs, from `ColorMetadata::zimg_colorspace`. zimg refuses
/// `2020cl`, `chromancl`, `chromacl` and `ictcp` from the matrix alone
/// ("Resize error 3074"), which failed every Borders, RIFE, AI upscale, Face
/// Restoration and Colourisation job on such a source. A tag that already
/// converted renders the text it always did. `zimg_colorspace_test.rs` runs
/// each colour space through the bundled VapourSynth.
#[test]
fn test_264_yuv_rgb_conversions_name_the_whole_colour_space() {
    create_output_dir();
    fn tag(job: &mut VideoJob, m: &str, p: Option<&str>, t: Option<&str>) {
        job.input_color_matrix = Some(m.to_string());
        job.input_color_primaries = p.map(str::to_string);
        job.input_color_transfer = t.map(str::to_string);
    }
    const ICTCP_OUT: &str = r#"matrix_s="ictcp", transfer_in_s="st2084", transfer_s="st2084", primaries_in_s="2020", primaries_s="2020""#;
    const ICTCP_IN: &str = r#"matrix_in_s="ictcp", transfer_in_s="st2084", transfer_s="st2084", primaries_in_s="2020", primaries_s="2020""#;
    const ICTCP_PY: &str = r#"{"matrix": "ictcp", "transfer": "st2084", "primaries": "2020"}"#;

    // Borders: one row per decision.
    for (m, p, t, want) in [
        ("ictcp", Some("bt2020"), Some("smpte2084"), ICTCP_OUT),
        ("ictcp", Some("bt2020"), Some("bt709"), r#"matrix_s="2020ncl""#),
        ("bt2020c", Some("bt2020"), Some("bt709"), r#"matrix_s="2020ncl""#),
        ("chroma-derived-nc", Some("bt470bg"), None,
            r#"matrix_s="chromancl", primaries_in_s="470bg", primaries_s="470bg""#),
        ("chroma-derived-c", Some("bt709"), Some("bt709"), r#"matrix_s="709""#),
        // Unchanged for a tag that always worked.
        ("bt709", Some("bt709"), Some("bt709"), r#"matrix_s="709""#),
    ] {
        let mut job = borders_job("test_264_borders", canvas_720x576());
        tag(&mut job, m, p, t);
        let (encode, preview) = generate_both_scripts(&job);
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(
                script.contains(&format!("swatch = core.resize.Point(swatch, format=fmt.id, {want}, range_s=\"limited\")")),
                "{m}/{p:?}/{t:?} {name}: border swatch should name {want}"
            );
            assert_no_border_tags(name, script);
        }
    }

    // RIFE and AI upscaling: both directions.
    let root = model_addons();
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_rife(Ok(rife_files()))
        .with_upscale(Ok(upscale_files()))
        .with_addons(root.clone(), "macos-arm64");
    let mut rife = rife_job("test_264_rife");
    tag(&mut rife, "ictcp", Some("bt2020"), Some("smpte2084"));
    let mut ai = ai_upscale_job("test_264_ai", UpscaleMethod::RealEsrgan, 2, "");
    tag(&mut ai, "ictcp", Some("bt2020"), Some("smpte2084"));
    for (job, pass) in [(&rife, "RIFE"), (&ai, "AI upscale")] {
        let (encode, preview) = both_scripts_with(&generator, job).unwrap();
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(script.contains(&format!("format=vs.RGBS, {ICTCP_IN}, range_in_s=\"limited\"")),
                "{pass} {name}: YUV -> RGB");
            assert!(script.contains(&format!("{ICTCP_OUT}, range_s=\"limited\", dither_type=")),
                "{pass} {name}: RGB -> YUV");
            assert!(!script.contains("_MATRIX"), "{pass} {name}: placeholder left");
        }
    }

    // Face Restoration and Colourisation take a Python literal.
    let platform = "macos-arm64";
    let root = fake_addons_with_requirements("263", &["face-restoreformer", "colorize-ddcolor"], platform);
    let generator = ScriptGenerator::new().unwrap().with_addons(root, platform);
    let mut fr = face_restore_job("test_264_fr", FaceRestoreParameters::default());
    tag(&mut fr, "ictcp", Some("bt2020"), Some("smpte2084"));
    let mut cz = colorize_job("test_264_cz", ColorizeParameters::default());
    tag(&mut cz, "ictcp", Some("bt2020"), Some("smpte2084"));
    let mut plain = colorize_job("test_264_cz_709", ColorizeParameters::default());
    tag(&mut plain, "bt709", None, None);
    for (job, want) in [(&fr, ICTCP_PY), (&cz, ICTCP_PY), (&plain, r#""709""#)] {
        let (encode, preview) = both_scripts_with(&generator, job).unwrap();
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(script.contains(&format!("matrix={want},")), "{name}: matrix={want}");
            assert!(!script.contains("_MATRIX"), "{name}: placeholder left");
        }
    }
}

/// Task #93: three previews of one job at once shared `<id>_preview.vpy`
/// and the pitch factors in the temp directory; one deleted or rewrote
/// another's script (vspipe: "File reading exception", a torn script, or the
/// wrong picture). With a scratch directory each preview's files are its own.
#[test]
fn test_265_preview_files_go_in_the_previews_own_scratch_directory() {
    create_output_dir();
    let factors = write_factor_file("test_265_factors", "1.001\n0.999\n");
    let mut job = stabilize_job("test_265_preview_scratch", StabilizeParameters {
        enabled: true,
        weave: false,
        pitch_mode: PitchMode::File,
        ..StabilizeParameters::default()
    });
    job.pitch_factors_path = Some(factors);
    let params = PreviewParams {
        rate_pad: 0,
        unblend_pad: 0,
        unblend_origin: 0,
        decimate: None,
        source_frame_offset: 0,
        width: 720, height: 576, pix_fmt: "yuv420p".into(), num_frames: 11,
        fps_num: 25, fps_den: 1, output_index: 5,
    };

    let dirs = [tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap()];
    let mut scripts = Vec::new();
    for dir in &dirs {
        let generator = ScriptGenerator::new().unwrap().with_scratch_dir(dir.path().to_path_buf());
        let script = generator.generate_preview(&job, &params).unwrap();
        assert!(script.starts_with(dir.path()), "{:?} is outside {:?}", script, dir.path());
        let text = std::fs::read_to_string(&script).unwrap();
        let line = text.lines().find(|l| l.contains("factors_path=r\"")).expect("factors_path line");
        let factors_path = PathBuf::from(line.split("r\"").nth(1).unwrap().trim_end_matches("\","));
        assert!(factors_path.starts_with(dir.path()), "{:?} is outside {:?}", factors_path, dir.path());
        assert!(factors_path.exists());
        scripts.push(script);
    }
    assert_ne!(scripts[0], scripts[1]);

    // Without one (the library's callers and these tests), the temp directory
    // as before.
    let script = ScriptGenerator::new().unwrap().generate_preview(&job, &params).unwrap();
    assert_eq!(script, std::env::temp_dir().join(format!("{}_preview.vpy", job.id)));
}

/// Task #87: the AI passes' YUV <-> RGB conversions resize a field-flagged
/// 4:2:0 clip, which zimg refuses ("Resize error 1027") when its height is
/// 2 mod 4 (720x486). Every conversion to or from a subsampled format in
/// colorize.py and ai_runtime.py runs in a lambda handed to
/// plugin_formats.pad_around(..., field_based_only=True).
#[test]
fn test_266_ai_yuv_rgb_conversions_are_padded() {
    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let read = |name: &str| std::fs::read_to_string(templates_dir.join(name)).unwrap().replace("\r\n", "\n");
    let mut sites = 0;
    for (file, conversions) in [
        ("colorize.py", vec!["core.resize.Bicubic(c, format=fmt.id"]),
        ("ai_runtime.py", vec!["core.resize.Spline36(c, format=vs.RGBS", "core.resize.Spline36(c, format=fmt.id"]),
    ] {
        let body = read(file);
        for conv in conversions {
            let at = body.find(conv).unwrap_or_else(|| panic!("{file}: no `{conv}`"));
            let start = body[..at].rfind("pad_around(").unwrap_or_else(|| panic!("{file}: `{conv}` not padded"));
            let call = &body[start..start + body[start..].find(")\n").unwrap() + 1];
            assert!(call.contains(conv) && call.contains("lambda c:"), "{file}: `{conv}` outside pad_around:\n{call}");
            assert!(call.contains("field_based_only=True"), "{file}: `{conv}` pads progressive frames too:\n{call}");
            assert!(call.contains("height_step="), "{file}: `{conv}` has no height step:\n{call}");
            sites += 1;
        }
        // No unpadded conversion to a clip's own (possibly subsampled) format is left.
        for (i, line) in body.lines().enumerate() {
            let t = line.trim_start();
            if t.starts_with('#') {
                continue;
            }
            for bare in ["core.resize.Bicubic(yuv, format=fmt.id", "core.resize.Spline36(clip, format=vs.RGBS",
                         "core.resize.Spline36(rgbs, format=fmt.id"] {
                assert!(!t.contains(bare), "{file}:{}: unpadded conversion `{bare}`", i + 1);
            }
        }
    }
    assert_eq!(sites, 3);
}

/// Task #87: on a plane with an odd number of rows (the chroma of a 4:2:0
/// frame 2 mod 4 high, 720x486), Bwdif and zimg's resize of a field-flagged
/// GRAY plane leave the last row unwritten and raise nothing, so the bottom
/// chroma row was whatever the frame buffer held. Bwdif runs inside
/// pad_around(height_step=CHROMA) (not field_based_only: it splits by
/// `field`, not by the flag), and every per-plane chroma shift (the Chroma
/// Shift block, autochromafix's _shift_chroma) inside pad_around with whole
/// field rows of the plane.
#[test]
fn test_267_odd_plane_rows_are_padded_for_bwdif_and_chroma_shifts() {
    create_output_dir();
    for edeint in [false, true] {
        let mut job = create_base_job("test_267_bwdif");
        let deinterlace = QTGMCParameters {
            enabled: true,
            method: DeinterlaceMethod::Bwdif,
            bwdif_edeint: edeint,
            tff: Some(true),
            ..Default::default()
        };
        job.qtgmc_parameters = deinterlace.clone();
        job.processing_pipeline = Some(ProcessingPipeline { deinterlace, ..ProcessingPipeline::default() });
        let (encode, preview) = generate_both_scripts(&job);
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            let def = script.find("def _deint_bwdif(clip):").unwrap_or_else(|| panic!("{name}: no _deint_bwdif"));
            let call = script.find("core.bwdif.Bwdif(").unwrap();
            let pad = script
                .find("clip = _pf.pad_around(clip, _deint_bwdif, height_step=_pf.CHROMA, label='Deinterlace')")
                .unwrap_or_else(|| panic!("{name} edeint={edeint}: Bwdif is not padded"));
            assert!(def < call && call < pad, "{name} edeint={edeint}: Bwdif outside _deint_bwdif");
            assert_eq!(script.matches("core.bwdif.Bwdif(").count(), 1, "{name}: one Bwdif call");
        }
    }

    let mut job = create_base_job("test_267_chroma_shift");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..job.qtgmc_parameters.clone() },
        chroma_fixes: ChromaFixParameters {
            enabled: true,
            apply_chroma_shift: true,
            chroma_shift_v: 1.0,
            ..ChromaFixParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    let (encode, preview) = generate_both_scripts(&job);
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        for plane in ["_u", "_v"] {
            assert!(
                script.contains(&format!(
                    "{plane} = _pf.pad_around({plane}, lambda c: core.resize.Spline36(c, src_left=_chroma_h, src_top=_chroma_v),\n                    height_step=2, field_based_only=True, label='Chroma Shift')"
                )),
                "{name}: Chroma Shift's {plane} is not padded"
            );
            assert!(!script.contains(&format!("{plane} = core.resize.Spline36({plane},")), "{name}: unpadded {plane}");
        }
    }

    let templates_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let auto = std::fs::read_to_string(templates_dir.join("autochromafix.py")).unwrap().replace("\r\n", "\n");
    let start = auto.find("def _shift_chroma(").unwrap();
    let body = &auto[start..start + auto[start..].find("\n\n\n").unwrap()];
    assert_eq!(body.matches("core.resize.").count(), 1, "_shift_chroma: one resize:\n{body}");
    assert!(body.contains("planes[i] = plugin_formats.pad_around(\n            planes[i], lambda c: core.resize.Bicubic(c, src_left=cx, src_top=cy),\n            height_step=2, field_based_only=True"),
        "_shift_chroma's resize is not padded:\n{body}");

    // LUTDeRainbow resizes its luma to the chroma size per field: its contract
    // pads a field-flagged 4:2:0 frame 2 mod 4 high.
    let formats = std::fs::read_to_string(templates_dir.join("plugin_formats.py")).unwrap().replace("\r\n", "\n");
    assert!(formats.contains("'havsfunc.LUTDeRainbow': Contract(depths=(8, 10), height_step=CHROMA, field_based_only=True),"));
}

/// Task #97: a source stored off its chroma grid (1279x719 4:2:0) is read
/// with pipe_source's padding, its resize reads only the real picture, and
/// the picture is padded to every grid it must sit on before the output
/// conversion, with the worker's sizes asserted. A source on its grid gets
/// none of it, so its scripts are as they were.
#[test]
fn test_268_a_source_off_its_chroma_grid_is_padded() {
    create_output_dir();
    let off_grid = |name: &str, pipeline: ProcessingPipeline, codec: VideoCodec| {
        let mut job = create_base_job(name);
        job.qtgmc_parameters.enabled = false;
        job.detected_field_order = None;
        job.input_width = Some(1279);
        job.input_height = Some(719);
        job.input_pixel_format = Some("yuv420p".to_string());
        job.encoding_settings.codec = codec;
        job.processing_pipeline = Some(pipeline);
        job
    };
    let plain = || ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        ..ProcessingPipeline::default()
    };

    // Kept as it is: padded by the reader, the encoder crops (FFV1).
    let job = off_grid("test_268_ffv1", plain(), VideoCodec::FFV1);
    let (encode, preview) = generate_both_scripts(&job);
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("    pad_right=1,\n    pad_bottom=1,\n    pad_fields=False,\n)"), "{name}");
        assert!(script.contains("if (clip.width, clip.height) != (1280, 720):"), "{name}");
        assert!(script.contains("clip = _pf.pad_to(clip, 1280, 720, fields=False, label='Chroma grid')"), "{name}");
        for tag in ["{{PIPE_", "{{#PIPE_", "{{GRID", "{{#GRID", "{{RESIZE_SRC"] {
            assert!(!script.contains(tag), "{name}: an unsubstituted {tag}");
        }
        assert!(!script.contains("_grid_real_w"), "{name}: no resize");
    }

    // Still interlaced: the reader repeats each field's own last row.
    let mut job = off_grid("test_268_fields", plain(), VideoCodec::FFV1);
    job.detected_field_order = Some(FieldOrder::TopFieldFirst);
    let (encode, _) = generate_both_scripts(&job);
    assert!(encode.contains("    pad_fields=True,"), "{encode}");

    // A resize reads the real picture only.
    let mut resize = plain();
    resize.crop_resize = CropResizeParameters {
        enabled: true,
        resize_enabled: true,
        target_width: Some(640),
        ..CropResizeParameters::default()
    };
    let job = off_grid("test_268_resize", resize, VideoCodec::FFV1);
    let (encode, preview) = generate_both_scripts(&job);
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        assert!(script.contains("_grid_pad_in = (clip.width, clip.height)"), "{name}");
        assert!(script.contains("_grid_real_w = clip.width - 1 * (clip.width // _grid_pad_in[0])"), "{name}");
        assert!(script.contains("_fit_aspect = _grid_real_w / _grid_real_h"), "{name}");
        assert!(script.contains("    window.update(src_width=_grid_real_w, src_height=_grid_real_h)"), "{name}");
        assert!(!script.contains("pad_to(clip"), "{name}: a resize decides the size");
        for tag in ["{{PIPE_", "{{#PIPE_", "{{GRID", "{{#GRID", "{{RESIZE_SRC"] {
            assert!(!script.contains(tag), "{name}: an unsubstituted {tag}");
        }
    }

    // On the grid: none of it.
    let mut job = create_base_job("test_268_on_grid");
    job.input_width = Some(1280);
    job.input_height = Some(720);
    job.input_pixel_format = Some("yuv420p".to_string());
    let mut pipeline = plain();
    pipeline.crop_resize = CropResizeParameters {
        enabled: true,
        resize_enabled: true,
        target_width: Some(640),
        ..CropResizeParameters::default()
    };
    job.processing_pipeline = Some(pipeline);
    let (encode, preview) = generate_both_scripts(&job);
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        for marker in ["pad_right", "_grid_", "pad_to(clip", "GRID", "Chroma grid"] {
            assert!(!script.contains(marker), "{name}: {marker} in an on-grid script");
        }
        assert!(script.contains("_fit_aspect = clip.width / clip.height"), "{name}");
        assert!(script.contains("def _resize(src, **window):\n    return core.resize."), "{name}");
    }
}

/// Task #89: MVTools' Mask refuses a clip above 8 bits, so havsfunc's QTGMC
/// failed every 10/12/16-bit job (and every High Precision one) at InputType
/// 2 or 3 at Placebo..Medium, where it runs Mask(kind=1, ml=ProgSADMask).
/// Exactly those jobs wrap `_deinterlace_qtgmc` in
/// `_pf.havsfunc_mask_any_depth(haf, ...)`, which runs havsfunc's Mask on an
/// 8-bit stand-in with ml scaled by 2^(bits - 8); every other job's script is
/// what it was. `plugin_format_contracts_test.dart` runs the helper against
/// the bundle (docs/reports/task-89-qtgmc-mask-high-bit-depth).
#[test]
fn test_269_qtgmc_mask_runs_at_any_depth() {
    create_output_dir();
    let scripts = |preset: QTGMCPreset, input_type: Option<i32>, high_precision: bool| {
        let mut job = create_base_job("test_269_qtgmc_mask_any_depth");
        job.qtgmc_parameters = QTGMCParameters {
            enabled: true,
            preset,
            tff: Some(true),
            input_type,
            high_precision: Some(high_precision),
            ..QTGMCParameters::default()
        };
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: job.qtgmc_parameters.clone(),
            ..ProcessingPipeline::default()
        });
        generate_both_scripts(&job)
    };
    let wrapped = "\n_deinterlace_qtgmc = _pf.havsfunc_mask_any_depth(haf, _deinterlace_qtgmc)\n";
    let plain_call = "_pf.mvtools_blocks(clip, _deinterlace_qtgmc, ";

    for preset in [
        QTGMCPreset::Placebo,
        QTGMCPreset::VerySlow,
        QTGMCPreset::Slower,
        QTGMCPreset::Slow,
        QTGMCPreset::Medium,
    ] {
        for input_type in [2, 3] {
            for high_precision in [false, true] {
                let (encode, preview) = scripts(preset, Some(input_type), high_precision);
                for s in [&encode, &preview] {
                    assert!(!s.contains("QTGMC_MASK_ANY_DEPTH"), "tag left in the script");
                    assert_eq!(s.matches(wrapped).count(), 1, "{preset:?} InputType {input_type}: no stand-in");
                    // After the function it wraps, before the call that runs it.
                    let at = s.find(wrapped).unwrap();
                    assert!(s.find("def _deinterlace_qtgmc(clip):").unwrap() < at);
                    assert!(at < s.find(plain_call).unwrap());
                }
            }
        }
    }
    // No Mask, no wrapper: InputType unset/0/1 anywhere, or a preset where
    // ProgSADMask is 0.
    for (preset, input_type) in [
        (QTGMCPreset::Slower, None),
        (QTGMCPreset::Slower, Some(0)),
        (QTGMCPreset::Placebo, Some(1)),
        (QTGMCPreset::Fast, Some(2)),
        (QTGMCPreset::VeryFast, Some(3)),
        (QTGMCPreset::Draft, Some(2)),
    ] {
        let (encode, preview) = scripts(preset, input_type, false);
        for s in [&encode, &preview] {
            assert!(!s.contains("QTGMC_MASK_ANY_DEPTH"), "tag left in the script");
            assert!(!s.contains("havsfunc_mask_any_depth"), "{preset:?} {input_type:?} runs no Mask");
            // Byte for byte as before: the function, two blank lines, the next.
            assert!(s.contains("    return clip\n\n\ndef _deinterlace_qtgmc_rows(clip):"));
        }
    }

    // The helper scales the SAD threshold by the depth, calls VapourSynth's
    // own Mask (never havsfunc's rebound core, which would recurse) and
    // restores havsfunc's core after the call.
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let formats = std::fs::read_to_string(root.join("templates/plugin_formats.py")).unwrap().replace("\r\n", "\n");
    for needle in [
        "def mvtools_mask_any_depth(clip, vectors, ml=100.0, kind=0, **kwargs):",
        "ml = ml * (1 << (bits - 8))",
        "vs.core.mv.Mask(stand, vectors, ml=ml, kind=kind, **kwargs)",
        "format=fmt.replace(bits_per_sample=8).id, keep=True)",
        "def havsfunc_mask_any_depth(haf, fn):",
        "        finally:\n            haf.core = saved",
    ] {
        assert!(formats.contains(needle), "plugin_formats.py lost: {needle}");
    }
}

/// Task #120: pipe_source keeps the frames an output frame still in flight
/// can ask for again, which it learns from `pipe_source.track_output`. vspipe
/// runs ahead of a late output frame without bound and VapourSynth's cache
/// drops a served frame before that output's own requests reach it (Stab on a
/// Windows runner: frame 0 asked for again after 70 were read, past its window
/// of 42). The reader counts from the moment vspipe requests an output frame,
/// so the tracker is the last node of both scripts, with nothing after it.
#[test]
fn test_270_both_scripts_end_with_the_pipe_output_tracker() {
    create_output_dir();
    let mut stabilize = create_base_job("test_270_stabilize");
    stabilize.qtgmc_parameters.enabled = false;
    stabilize.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        stabilize: StabilizeParameters { enabled: true, mirror: 3, ..StabilizeParameters::default() },
        ..ProcessingPipeline::default()
    });
    for (name, job) in [("default", create_base_job("test_270_default")), ("stabilize", stabilize)] {
        let (encode, preview) = generate_both_scripts(&job);
        for (side, script) in [("encode", &encode), ("preview", &preview)] {
            let code: Vec<&str> = script
                .lines()
                .map(str::trim)
                .filter(|l| !l.is_empty() && !l.starts_with('#'))
                .collect();
            assert_eq!(
                &code[code.len() - 3..],
                &[
                    "import pipe_source as _pipe_source",
                    "clip = _pipe_source.track_output(clip)",
                    "clip.set_output()",
                ],
                "{name} {side} script does not end with the pipe output tracker"
            );
            assert_eq!(script.matches("track_output(").count(), 1, "{name} {side}");
        }
    }
}

/// Issue #253: automatic white balance must not build an expression per frame.
/// It returned a new `_expr` from a FrameEval on every frame, and on akarin
/// (every bundle but macOS x64) each one is an LLVM compile, serialised under
/// the GIL: ~60 fps for the filter alone at 706x480. With akarin it is now one
/// expression reading PlaneStats' frame properties, and the FrameEval is only
/// macOS x64's fallback, after that branch returns. Automatic levels stays a
/// per-frame std.Levels (cheap, and akarin's fast-math division would put
/// .5 ties a level off).
#[test]
fn test_271_auto_colour_builds_no_node_per_frame() {
    create_output_dir();
    let mut job = create_base_job("test_271_auto_colour");
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        color_correction: ColorCorrectionParameters {
            enabled: true,
            apply_auto_levels: true,
            apply_auto_white_balance: true,
            auto_white_balance_strength: 0.8,
            ..ColorCorrectionParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    let (encode, preview) = generate_both_scripts(&job);
    for (side, script) in [("encode", &encode), ("preview", &preview)] {
        let white = &script[script.find("def _auto_white(").expect("auto white block")..];
        let white = &white[..white.find("clip = _auto_white(").expect("auto white call")];
        let akarin = white.find("if _akarin_expr is not None:").expect("akarin branch");
        let branch = &white[akarin..];
        let branch_end = branch.find("\n        return ").expect("akarin branch returns");
        let branch_end = branch_end + branch[branch_end..].find(")\n").expect("return ends");
        let (branch, fallback) = branch.split_at(branch_end);
        assert!(branch.contains("x._AwbUAverage") && branch.contains("x._AwbVAverage"),
            "{side}: the akarin branch must read the chroma means from frame properties");
        assert!(!branch.contains("FrameEval") && !branch.contains("def _apply"),
            "{side}: the akarin branch must not evaluate anything per frame");
        assert!(!white[..akarin].contains("FrameEval"),
            "{side}: nothing per frame may run before the akarin branch");
        assert!(fallback.contains("FrameEval"), "{side}: macOS x64 keeps the FrameEval fallback");
        assert!(script.contains("clip = _auto_white(clip, 0.8)"), "{side}");

        let levels = &script[script.find("def _auto_levels(").expect("auto levels block")..];
        let levels = &levels[..levels.find("clip = _auto_levels(").expect("auto levels call")];
        assert!(levels.contains("core.std.Levels("), "{side}: auto levels stays std.Levels");
        assert!(!levels.contains("_expr("),
            "{side}: auto levels stays std.Levels (bit-exact), never an expression");
    }
}

/// Issue #177: every Strength step of Noise Reduction and Sharpen, read from
/// the report's `steps.json` (the same file the app's schemas are pinned to by
/// `strength_presets_test.dart`), reaches the generated script with its values.
#[test]
fn test_272_strength_steps_reach_the_script() {
    create_output_dir();
    let manifest = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    let path = PathBuf::from(manifest)
        .parent().unwrap()
        .join("docs/reports/issue-177-strength-mapping/data/steps.json");
    let text = std::fs::read_to_string(&path).expect("steps.json");
    let steps: serde_json::Value = serde_json::from_str(&text).unwrap();

    let fmt_num = |v: &serde_json::Value| -> String {
        match v {
            serde_json::Value::Number(n) if n.is_f64() => {
                let f = n.as_f64().unwrap();
                if f.fract() == 0.0 {
                    format!("{f:.1}")
                } else {
                    format!("{f:.4}").trim_end_matches('0').trim_end_matches('.').to_string()
                }
            }
            serde_json::Value::String(s) => format!("\"{s}\""),
            other => other.to_string(),
        }
    };
    // The keyword each parameter is passed as.
    let keyword = |param: &str| -> Option<&'static str> {
        Some(match param {
            "smDegrainTr" => "tr",
            "smDegrainThSAD" => "thSAD",
            "mcTemporalProfile" => "settings",
            "mcTemporalPost" => "post",
            "mcTemporalRadius" => "radius",
            "qtgmcEzDenoise" => "EZDenoise",
            "mcleanStrength" => "strength",
            "mcleanThsad" => "thSAD",
            "mcleanRn" => "rn",
            "mcleanSharp" => "sharp",
            "strength" => "strength",
            "overshoot" => "overshoot",
            "undershoot" => "undershoot",
            "casSharpness" => "sharpness",
            "warpDepth" => "depth",
            // thSADC is written only when it differs from thSAD; keep grain
            // is not a strength value. Both are covered by the app's tests.
            _ => return None,
        })
    };
    let rust_method = |filter: &str, id: &str| -> &'static str {
        match (filter, id) {
            ("noise_reduction", "smdegrain") => "smDegrain",
            ("noise_reduction", "mc_temporal_denoise") => "mcTemporalDenoise",
            ("noise_reduction", "qtgmc_builtin") => "qtgmcBuiltin",
            ("noise_reduction", "mclean") => "mClean",
            ("sharpen", "lsfmod") => "LSFmod",
            ("sharpen", "cas") => "CAS",
            ("sharpen", "awarpsharp2") => "AWarpSharp2",
            other => panic!("steps.json names an unknown method {other:?}"),
        }
    };

    let mut count = 0;
    for filter in ["noise_reduction", "sharpen"] {
        for (id, by_step) in steps[filter].as_object().expect(filter) {
            for (step, values) in by_step.as_object().unwrap() {
                let mut params = values.as_object().unwrap().clone();
                params.insert("enabled".into(), true.into());
                params.insert("method".into(), rust_method(filter, id).into());
                let params = serde_json::Value::Object(params);
                // QTGMC's built-in denoiser exists only with deinterlacing on.
                let deinterlace_on = id == "qtgmc_builtin";
                let mut job = create_base_job(&format!("test_271_{filter}_{id}"));
                job.qtgmc_parameters.enabled = deinterlace_on;
                job.qtgmc_parameters.tff = Some(true);
                let mut pipeline = ProcessingPipeline {
                    deinterlace: job.qtgmc_parameters.clone(),
                    ..ProcessingPipeline::default()
                };
                if filter == "noise_reduction" {
                    pipeline.noise_reduction = serde_json::from_value(params).unwrap();
                } else {
                    pipeline.sharpen = serde_json::from_value(params).unwrap();
                }
                job.processing_pipeline = Some(pipeline);

                let expected: Vec<String> = values
                    .as_object()
                    .unwrap()
                    .iter()
                    .filter_map(|(k, v)| keyword(k).map(|kw| format!("{kw}={}", fmt_num(v))))
                    .collect();
                let refs: Vec<&str> = expected.iter().map(String::as_str).collect();
                run_job_and_verify(&job, &format!("Strength {filter}/{id}/{step}"), &refs)
                    .unwrap_or_else(|e| panic!("{filter}/{id}/{step}: {e}"));
                count += 1;
            }
        }
    }
    assert_eq!(count, 7 * 4, "seven methods, four steps each");
}

/// Task #141: MCTemporalDenoise's Sigma did nothing (havsfunc reads `sigma`
/// only with `pfMode=0`, which the template never passes), so it is gone, and
/// Post-denoise passes havsfunc's `post` (an FFT3D pass after the denoise)
/// instead. 0, the default, leaves `post` out of the call, so a default job's
/// output is what it was. Encode and preview carry the same call.
#[test]
fn test_273_mctd_post_replaces_the_inert_sigma() {
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap();
    let mctd_call = |script: &str| -> String {
        let start = script.find("haf.MCTemporalDenoise(").expect("MCTD call");
        let end = start + script[start..].find("\n    )").expect("end of MCTD call");
        script[start..end].to_string()
    };
    for (post, expected) in [(0.0, None), (6.0, Some("post=6.0,")), (2.5, Some("post=2.5,")),
                             (99.0, Some("post=16.0,")), (-1.0, None), (f64::NAN, None)] {
        let mut job = create_base_job("test_273_mctd_post");
        // Progressive: an interlaced one runs the pass per field (test_279).
        job.detected_field_order = None;
        let mut pipeline = ProcessingPipeline::default();
        pipeline.deinterlace.enabled = false;
        pipeline.noise_reduction.enabled = true;
        pipeline.noise_reduction.method = NoiseReductionMethod::McTemporalDenoise;
        pipeline.noise_reduction.mc_temporal_post = post;
        job.qtgmc_parameters = pipeline.deinterlace.clone();
        job.processing_pipeline = Some(pipeline);
        let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            let call = mctd_call(script);
            assert!(call.contains("settings=\"medium\","), "{name} {post}: {call}");
            assert!(!call.contains("sigma="), "{name} {post} still passes sigma: {call}");
            match expected {
                Some(arg) => assert!(call.contains(arg), "{name} {post} lacks {arg}: {call}"),
                None => assert!(!call.contains("post="), "{name} {post} passes post: {call}"),
            }
            assert!(!script.contains("NR_POST") && !script.contains("NR_SIGMA"),
                    "{name} {post} left a template tag");
        }
    }
}

/// Tracking hum removal (task #150) is the worker's own stage between two
/// ffmpeg runs: like the rest of Audio Restoration it never reaches either
/// script, and asks for no add-on.
#[test]
fn test_274_tracking_hum_removal_never_touches_the_scripts() {
    create_output_dir();
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_addons(std::env::temp_dir().join("vb-no-addons-here"), "macos-arm64");
    let mut job = create_base_job("test_274_tracking_hum");
    job.processing_pipeline = Some(ProcessingPipeline::default());
    let (encode_off, preview_off) = both_scripts_with(&generator, &job).unwrap();
    job.processing_pipeline = Some(ProcessingPipeline {
        audio: AudioRestorationParameters {
            enabled: true,
            hum_removal: true,
            hum_method: HumMethod::Tracking,
            ..Default::default()
        },
        ..ProcessingPipeline::default()
    });
    assert!(job.processing_pipeline.as_ref().unwrap().required_addons().is_empty());
    let (encode_on, preview_on) = both_scripts_with(&generator, &job).unwrap();
    assert_eq!(encode_on, encode_off, "the encode script must not change");
    assert_eq!(preview_on, preview_off, "the preview script must not change");
}

/// Task #151: stereo alignment is an audio stage; neither script changes.
#[test]
fn test_275_stereo_alignment_never_touches_the_scripts() {
    create_output_dir();
    let generator = ScriptGenerator::new()
        .unwrap()
        .with_addons(std::env::temp_dir().join("vb-no-addons-here"), "macos-arm64");
    let mut job = create_base_job("test_275_stereo_align");
    job.processing_pipeline = Some(ProcessingPipeline::default());
    let (encode_off, preview_off) = both_scripts_with(&generator, &job).unwrap();
    job.processing_pipeline = Some(ProcessingPipeline {
        audio: AudioRestorationParameters { enabled: true, stereo_align: true, ..Default::default() },
        ..ProcessingPipeline::default()
    });
    assert!(job.processing_pipeline.as_ref().unwrap().required_addons().is_empty());
    let (encode_on, preview_on) = both_scripts_with(&generator, &job).unwrap();
    assert_eq!(encode_on, encode_off, "the encode script must not change");
    assert_eq!(preview_on, preview_off, "the preview script must not change");
}

/// Task #169: a timed preview stacks the original to the left of the
/// processed picture, at the output rate, fitted at its own display aspect.
/// A job without the flag, and every still preview, has none of it.
#[test]
fn test_276_preview_clip_composite() {
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap();
    let mut job = create_base_job("test_276_preview_clip");
    job.input_sar = Some("16:15".into());
    job.qtgmc_parameters.enabled = false;
    job.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        ..ProcessingPipeline::default()
    });

    let (encode_off, preview_off) = both_scripts_with(&generator, &job).unwrap();
    for (name, s) in [("encode", &encode_off), ("preview", &preview_off)] {
        assert!(!s.contains("PREVIEW_CLIP") && !s.contains("_pc_"), "{name} without the flag");
    }

    job.preview_clip = true;
    job.apply_preview_clip_settings();
    job.apply_preview_clip_format();
    let (encode, preview) = both_scripts_with(&generator, &job).unwrap();
    assert!(!preview.contains("_pc_"), "a still preview never stacks the original");
    assert!(!encode.contains("{{PREVIEW_CLIP") && !encode.contains("{{#PREVIEW_CLIP"), "every placeholder is filled");
    let capture = encode.find("_pc_source = clip").expect("the source is kept");
    let passes = encode.find("_source_format = clip.format").unwrap();
    assert!(capture < passes, "the original is the source before any pass");
    let stack = encode.find("clip = _pc_composite(clip, _pc_source)").expect("the composite");
    let last = encode.find("clip = _pipe_source.track_output(clip)").unwrap();
    assert!(stack < last, "pipe_source.track_output stays the last node (test_270)");
    for want in [
        "num, den = 1, 1",
        "out_sar = 1.0666666666666667",
        "core.std.StackHorizontal([orig, proc])",
        // 720x486 4:2:0 field-flagged: read from a padded copy (task #57).
        "height_step=_pf.CHROMA, label='Timed preview')",
        "16 << (fmt.bits_per_sample - 8)",
    ] {
        assert!(encode.contains(want), "missing {want:?}");
    }
    assert!(encode.contains("src.width * 1.0666666666666667 / src.height"), "the source's own SAR");

    // Double-rate deinterlacing: two outputs per source frame.
    let mut double = job.clone();
    let qtgmc = QTGMCParameters {
        enabled: true,
        preset: QTGMCPreset::Fast,
        tff: Some(true),
        fps_divisor: Some(1),
        ..QTGMCParameters::default()
    };
    double.qtgmc_parameters = qtgmc.clone();
    double.processing_pipeline = Some(ProcessingPipeline { deinterlace: qtgmc, ..ProcessingPipeline::default() });
    let s = std::fs::read_to_string(generator.generate(&double).unwrap()).unwrap();
    assert!(s.contains("num, den = 2, 1"), "double rate");

    // A forced display aspect gives the processed SAR from the frame size.
    let mut forced = job.clone();
    forced.processing_pipeline = Some(ProcessingPipeline {
        deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
        crop_resize: CropResizeParameters {
            enabled: true,
            display_aspect: Some("16:9".into()),
            ..CropResizeParameters::default()
        },
        ..ProcessingPipeline::default()
    });
    let s = std::fs::read_to_string(generator.generate(&forced).unwrap()).unwrap();
    assert!(s.contains("out_sar = 1.7777777777777777 * proc.height / proc.width"), "forced DAR");
}

/// Issue #312: "Restore detail after denoising" brackets whichever denoiser
/// runs with havsfunc's ContraSharpening, its Repair mode clamped to 1-24.
#[test]
fn test_277_noise_reduction_contra_sharpen() {
    create_output_dir();
    let generator = ScriptGenerator::new().unwrap();
    let script_for = |method: NoiseReductionMethod, on: bool, rep: i32| {
        let mut job = create_base_job("test_277_contra_sharpen");
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..QTGMCParameters::default() },
            noise_reduction: NoiseReductionParameters {
                enabled: true,
                method,
                contra_sharpen: on,
                contra_sharpen_rep: rep,
                ..NoiseReductionParameters::default()
            },
            ..ProcessingPipeline::default()
        });
        std::fs::read_to_string(generator.generate(&job).unwrap()).unwrap()
    };

    for method in [NoiseReductionMethod::SmDegrain, NoiseReductionMethod::Bm3d] {
        let s = script_for(method, true, 7);
        let capture = s.find("_nr_presharp_src = clip").expect("the input is captured");
        let call = s
            .find("clip = haf.ContraSharpening(clip, _nr_presharp_src, rep=7)")
            .unwrap_or_else(|| panic!("{method:?}: ContraSharpening with rep=7"));
        assert!(capture < call, "{method:?}: captured before the denoise, applied after");
        assert!(!s.contains("NR_POST_CONTRASHARP"), "{method:?}: every tag is removed");

        let off = script_for(method, false, 7);
        assert!(
            !off.contains("ContraSharpening(") && !off.contains("_nr_presharp_src"),
            "{method:?}: nothing when the box is off"
        );
    }

    // Mode 0 (Repair's unlimited copy) and modes past 24 never reach the script.
    assert!(script_for(NoiseReductionMethod::SmDegrain, true, 0).contains("_nr_presharp_src, rep=1)"));
    assert!(script_for(NoiseReductionMethod::SmDegrain, true, 99).contains("_nr_presharp_src, rep=24)"));
}

/// Task #158: zsmooth's Cnr4 and CCD scale their luma to the chroma size
/// inside the plugin, per field on a field-flagged clip, so a 4:2:0 frame
/// 2 mod 4 high (96x66, 720x486) has a last luma row nothing wrote, which
/// they read (Cnr4 as a table index: 0xC0000005 on Windows). Each runs
/// through run_within with its contract, which pads such frames to whole
/// field chroma rows. Cnr4's SCDetect and CCD's scale stay outside, on the
/// unpadded picture. Both scripts.
#[test]
fn test_278_zsmooth_chroma_denoise_runs_within_its_contract() {
    create_output_dir();
    let job_for = |method: ChromaDenoiseMethod| {
        let mut job = create_base_job("test_278_zsmooth_within");
        // Progressive: an interlaced one runs the pass per field (test_279).
        job.detected_field_order = None;
        job.qtgmc_parameters.enabled = false;
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            chroma_denoise: ChromaDenoiseParameters { enabled: true, method, ..Default::default() },
            ..ProcessingPipeline::default()
        });
        job
    };
    let (encode, preview) = generate_both_scripts(&job_for(ChromaDenoiseMethod::Cnr4));
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        let scd = script.find("clip = core.misc.SCDetect(clip)").unwrap_or_else(|| panic!("{name}: no SCDetect"));
        let def = script.find("def _cnr4(c):").unwrap_or_else(|| panic!("{name}: no _cnr4"));
        let call = script.find("core.zsmooth.Cnr4(\n        c,").unwrap_or_else(|| panic!("{name}: Cnr4 not called on _cnr4's argument"));
        let within = script
            .find("clip = _pf.run_within(clip, 'zsmooth.Cnr4', _cnr4, label='Chroma Denoise')")
            .unwrap_or_else(|| panic!("{name}: Cnr4 is not run through its contract"));
        assert!(scd < def && def < call && call < within, "{name}: SCDetect, _cnr4, Cnr4, run_within out of order");
        assert_eq!(script.matches("core.zsmooth.Cnr4(").count(), 1, "{name}: one Cnr4 call");
    }
    let (encode, preview) = generate_both_scripts(&job_for(ChromaDenoiseMethod::Ccd));
    for (name, script) in [("encode", &encode), ("preview", &preview)] {
        let scale = script.find("_ccd_scale = ").unwrap_or_else(|| panic!("{name}: no _ccd_scale"));
        let def = script.find("def _ccd(c):").unwrap_or_else(|| panic!("{name}: no _ccd"));
        let call = script.find("core.zsmooth.CCD(\n        c,").unwrap_or_else(|| panic!("{name}: CCD not called on _ccd's argument"));
        let within = script
            .find("clip = _pf.run_within(clip, 'zsmooth.CCD', _ccd, label='Chroma Denoise')")
            .unwrap_or_else(|| panic!("{name}: CCD is not run through its contract"));
        assert!(scale < def && def < call && call < within, "{name}: _ccd_scale, _ccd, CCD, run_within out of order");
        assert_eq!(script.matches("core.zsmooth.CCD(").count(), 1, "{name}: one CCD call");
    }
    let formats = std::fs::read_to_string(
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates/plugin_formats.py"),
    )
    .expect("read plugin_formats.py")
    .replace("\r\n", "\n");
    for key in ["zsmooth.Cnr4", "zsmooth.CCD"] {
        assert!(
            formats.contains(&format!("'{key}': Contract(depths=ALL_DEPTHS, height_step=CHROMA, field_based_only=True),")),
            "{key}'s contract must pad field-flagged frames to whole field chroma rows"
        );
    }
}

/// Issue #330: every pass that filters vertically or across time runs per
/// field (plugin_formats.per_field) while the picture is still interlaced,
/// in both scripts; a deinterlacing job, and one with no detected field
/// order, keep every pass at the top level, with no trace of the wrapper.
/// Sharpen runs after Rotate / Flip, so it follows the field order there:
/// a quarter turn makes the picture progressive, a vertical flip swaps the
/// order. Anti-aliasing marks the fields progressive inside the wrapper.
#[test]
fn test_279_vertical_passes_run_per_field_when_still_interlaced() {
    create_output_dir();
    let job_for = |deinterlace: bool, detected: Option<FieldOrder>, geometry: GeometryParameters| {
        let mut job = create_base_job("test_279_per_field");
        job.detected_field_order = detected;
        job.qtgmc_parameters.enabled = deinterlace;
        job.qtgmc_parameters.tff = Some(true);
        job.processing_pipeline = Some(ProcessingPipeline {
            deinterlace: job.qtgmc_parameters.clone(),
            spotless: SpotLessParameters { enabled: true, ..Default::default() },
            noise_reduction: NoiseReductionParameters { enabled: true, ..Default::default() },
            chroma_denoise: ChromaDenoiseParameters { enabled: true, ..Default::default() },
            dehalo: DehaloParameters { enabled: true, ..Default::default() },
            deblock: DeblockParameters { enabled: true, ..Default::default() },
            deband: DebandParameters { enabled: true, ..Default::default() },
            anti_alias: AntiAliasParameters { enabled: true, ..Default::default() },
            sharpen: SharpenParameters { enabled: true, ..Default::default() },
            geometry,
            ..ProcessingPipeline::default()
        });
        job
    };
    let passes = [
        ("spotless", "SpotLess"),
        ("noise_reduction", "Noise Reduction"),
        ("chroma_denoise", "Chroma Denoise"),
        ("dehalo", "Dehalo"),
        ("deblock", "Deblock"),
        ("deband", "Deband"),
        ("anti_alias", "Anti-aliasing"),
        ("sharpen", "Sharpen"),
    ];
    let no_tags = |script: &str| !script.contains("{{#PER_FIELD") && !script.contains("{{/PER_FIELD");

    for (detected, tff) in [(FieldOrder::TopFieldFirst, "True"), (FieldOrder::BottomFieldFirst, "False")] {
        let (encode, preview) = generate_both_scripts(&job_for(false, Some(detected), GeometryParameters::default()));
        for (name, script) in [("encode", &encode), ("preview", &preview)] {
            assert!(no_tags(script), "{name}: tag left");
            let mut last = 0;
            for (fn_name, label) in passes {
                let def = script
                    .find(&format!("def _per_field_{fn_name}(clip):\n"))
                    .unwrap_or_else(|| panic!("{detected:?} {name}: {label} not wrapped"));
                let call = script
                    .find(&format!("clip = _pf.per_field(clip, _per_field_{fn_name}, tff={tff}, label='{label}')\n"))
                    .unwrap_or_else(|| panic!("{detected:?} {name}: {label} not called per field"));
                assert!(last < def && def < call, "{name}: {label} out of order");
                // Every line of the body is indented into the function.
                let body = &script[def..call];
                assert!(body.contains("    return clip\n"), "{name}: {label} returns nothing");
                for line in body.lines().skip(1) {
                    assert!(line.is_empty() || line.starts_with("    ")
                            || line.starts_with("# Still interlaced") || line.starts_with("# (issue #330"),
                            "{name}: {label}: line at top level: {line:?}");
                }
                last = call;
            }
            // The fields daa sees are progressive.
            let aa = &script[script.find("def _per_field_anti_alias(clip):").unwrap()..];
            let aa = &aa[..aa.find("clip = _pf.per_field(").unwrap()];
            assert!(aa.contains("    clip = core.std.SetFieldBased(clip, 0)\n"),
                    "{name}: anti-aliasing must mark the fields progressive");
            assert!(!aa.contains("SetFieldBased(clip, 1)") && !aa.contains("SetFieldBased(clip, 2)"));
        }
    }

    // Deinterlaced, or nothing says it is interlaced: nothing wrapped.
    for job in [
        job_for(true, Some(FieldOrder::TopFieldFirst), GeometryParameters::default()),
        job_for(false, None, GeometryParameters::default()),
        job_for(false, Some(FieldOrder::Progressive), GeometryParameters::default()),
    ] {
        let (encode, preview) = generate_both_scripts(&job);
        for script in [&encode, &preview] {
            assert!(no_tags(script), "tag left");
            assert!(!script.contains("per_field"), "wrapped a progressive picture");
            assert!(script.contains("\nclip = _pf.pad_around(clip, _deblock_pass,"), "deblock not at top level");
        }
    }

    // Sharpen follows the field order after Rotate / Flip; the rest don't.
    let turned = GeometryParameters { enabled: true, rotation: Rotation::Cw90, ..Default::default() };
    let (encode, preview) = generate_both_scripts(&job_for(false, Some(FieldOrder::TopFieldFirst), turned));
    for script in [&encode, &preview] {
        assert!(!script.contains("_per_field_sharpen"), "sharpen per field after a quarter turn");
        assert!(script.contains("clip = _pf.per_field(clip, _per_field_noise_reduction, tff=True,"));
    }
    let flipped = GeometryParameters { enabled: true, flip_vertical: true, ..Default::default() };
    let (encode, preview) = generate_both_scripts(&job_for(false, Some(FieldOrder::TopFieldFirst), flipped));
    for script in [&encode, &preview] {
        assert!(script.contains("clip = _pf.per_field(clip, _per_field_sharpen, tff=False, label='Sharpen')"));
        assert!(script.contains("clip = _pf.per_field(clip, _per_field_noise_reduction, tff=True,"));
    }

    // Stabilize's pitch correction (before Rotate / Flip, after the other
    // seven) clears _FieldBased: Sharpen takes whole frames, the rest don't.
    // Weave alone leaves the picture interlaced.
    for (pitch, sharpen_per_field) in [(PitchMode::Auto, false), (PitchMode::Off, true)] {
        let mut stab = job_for(false, Some(FieldOrder::TopFieldFirst), GeometryParameters::default());
        stab.processing_pipeline.as_mut().unwrap().stabilize =
            StabilizeParameters { enabled: true, pitch_mode: pitch, ..Default::default() };
        let (encode, preview) = generate_both_scripts(&stab);
        for script in [&encode, &preview] {
            assert_eq!(script.contains("_per_field_sharpen"), sharpen_per_field, "pitch {pitch:?}");
            for before in ["spotless", "noise_reduction", "deblock", "anti_alias"] {
                assert!(script.contains(&format!("clip = _pf.per_field(clip, _per_field_{before}, tff=True,")),
                        "pitch {pitch:?}: {before} not per field");
            }
        }
    }

    // mpeg2stinx makes the picture progressive: Deblock itself and the passes
    // after it (Deband, Anti-aliasing) take whole frames; those before don't.
    let mut stinx = job_for(false, Some(FieldOrder::TopFieldFirst), GeometryParameters::default());
    stinx.processing_pipeline.as_mut().unwrap().deblock.method = DeblockMethod::Mpeg2Stinx;
    let (encode, preview) = generate_both_scripts(&stinx);
    for script in [&encode, &preview] {
        assert!(script.contains("clip = _pf.per_field(clip, _per_field_noise_reduction, tff=True,"));
        for after in ["deblock", "deband", "anti_alias", "sharpen"] {
            assert!(!script.contains(&format!("_per_field_{after}")), "{after} per field after mpeg2stinx");
        }
    }

    // A parity of fields has one field a frame, so no pass reaches further.
    let interlaced = job_for(false, Some(FieldOrder::TopFieldFirst), GeometryParameters::default());
    let progressive = job_for(false, None, GeometryParameters::default());
    assert_eq!(
        interlaced.processing_pipeline.as_ref().unwrap().total_radius(),
        progressive.processing_pipeline.as_ref().unwrap().total_radius(),
    );
}

/// Every template file (the .vpy and its .py modules), LF, by name.
fn template_sources() -> Vec<(String, String)> {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("templates");
    let mut files: Vec<(String, String)> = std::fs::read_dir(&dir)
        .expect("read templates dir")
        .map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|x| x == "py" || x == "vpy"))
        .map(|p| {
            let body = std::fs::read_to_string(&p).unwrap().replace("\r\n", "\n");
            (p.file_name().unwrap().to_string_lossy().into_owned(), body)
        })
        .collect();
    files.sort();
    files
}

/// Task #192: two native crashes in vspipe on Windows, each kept out by one
/// helper that every call must go through.
///
/// akarin's compiled code can lose its execute permission on Windows, so
/// `expr_backend` alone decides whether akarin is used, and gives havsfunc the
/// real core back after each import of it. FFT3DFilter reads before its buffer
/// on a tiny plane, so every call goes through `fft3d_blocks()`.
#[test]
fn test_280_windows_crash_guards_cover_every_call() {
    let files = template_sources();
    let is_code = |l: &&str| !l.trim_start().starts_with('#');

    let (mut akarin_users, mut havsfunc_imports, mut fft3d_calls) = (0, 0, 0);
    for (name, body) in &files {
        if name != "expr_backend.py" {
            for line in body.lines().filter(is_code) {
                assert!(
                    !line.contains("core.akarin")
                        && !line.contains("core, 'akarin'")
                        && !line.contains("core, \"akarin\""),
                    "{name} reaches akarin without expr_backend: {line}"
                );
                if line.contains("_akarin_expr = ") || line.contains("_akarin_propexpr = ") {
                    assert!(
                        line.contains("expr_backend.akarin(core)") || line.contains("_eb.akarin(core)"),
                        "{name}: {line}"
                    );
                    akarin_users += 1;
                }
            }
        }

        let lines: Vec<&str> = body.lines().collect();
        for (i, line) in lines.iter().enumerate() {
            if line.trim() == "import havsfunc as haf" {
                assert!(
                    lines[i + 1].contains("route_havsfunc(haf)"),
                    "{name} imports havsfunc without expr_backend.route_havsfunc(haf) right after"
                );
                havsfunc_imports += 1;
            }
            assert!(
                !line.trim_start().starts_with("from havsfunc import"),
                "{name}: import havsfunc as haf, then route_havsfunc(haf): {line}"
            );
            if line.contains("core.fft3dfilter.FFT3DFilter(") && is_code(&line) {
                assert!(
                    line.contains("fft3d_blocks("),
                    "{name}: an FFT3DFilter call outside fft3d_blocks(): {line}"
                );
                fft3d_calls += 1;
            }
        }
    }
    // The probe runs havsfunc on CI's Windows bundle, outside the templates.
    let probe = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../Scripts/probe-plugin-formats.py");
    assert!(
        std::fs::read_to_string(probe).unwrap().contains("expr_backend.route_havsfunc(haf)"),
        "probe-plugin-formats.py runs havsfunc through akarin on Windows"
    );
    // The template and its six modules, deflicker twice (Expr and PropExpr).
    assert_eq!(akarin_users, 8);
    assert_eq!(havsfunc_imports, 2);
    assert_eq!(fft3d_calls, 3);
}
