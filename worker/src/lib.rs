//! VapourBox Worker Library
//!
//! Provides video processing functionality using VapourSynth.

pub mod models;
pub mod comment_metadata;
pub mod crop_detect;
pub mod cpu;
pub mod dependency_locator;
pub mod dvd_reader;
pub mod filter_registry;
pub mod filter_schema;
pub mod pipeline_executor;
pub mod encode_progress;
pub mod partial_output;
pub mod vspipe_exit;
pub mod vspipe_failure;
pub mod pixel_format;
pub mod ffprobe_run;
pub mod source_continuity;
pub mod source_decode;
pub mod source_timing;
pub mod source_model;
pub mod progress_reporter;
pub mod addons;
pub mod audio_restoration;
pub mod chunked_helper;
pub mod hum_tracking;
pub mod stereo_align;
pub mod avi_header;
pub mod ai_model_prep;
pub mod ai_runtime;
pub mod animejanai;
pub mod upscale_addons;
pub mod gpu_plugin;
pub mod hdr_metadata;
pub mod native_res;
pub mod noise_halo;
pub mod schema_script_generator;
pub mod script_generator;
pub mod subtitle_generator;
pub mod subtitle_delivery;
pub mod platform;
