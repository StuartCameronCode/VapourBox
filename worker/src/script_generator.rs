//! VapourSynth script generator.
//!
//! Generates .vpy scripts from templates by substituting pipeline parameters.

use std::env;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};

use crate::gpu_plugin::{py_str, GpuPluginFiles};
use crate::source_timing::TimelineWindow;
use crate::models::{
    AntiAliasMethod, DecimatePreview, GrainMethod,
    VideoJob, ProcessingPipeline, NoiseReductionMethod, UpscaleMethod, AiModel, CCD_REFERENCE_HEIGHT,
    ChromaDenoiseMethod, FrameRateMethod, SpotLessMethod, DeflickerMethod, EdgeRepairParameters,
    parse_ratio, AspectDeclaration,
    DehaloMethod, DeblockMethod, SharpenMethod, DeinterlaceMethod,
    FieldOrder, EdgeFill, PitchMode, parse_pitch_factors,
};

/// CPU dispatch level to hand `ctmf.CTMF`'s `opt` argument.
///
/// CTMF r5's AVX-512 kernel for 8-bit input crashes the process outright — an
/// access violation with no message, so the encode surfaces as ffmpeg reading
/// an empty pipe and the preview as a bare "exit code 1". `opt=0` (the plugin's
/// default) auto-detects and picks AVX-512 wherever the CPU has it, so it is
/// never safe to emit. The CTMF block in `pipeline_template.vpy` carries the
/// full measurements.
///
/// The plugin does **not** verify that the CPU can run the level it is handed,
/// so this has to be a real capability query rather than a constant: 3 (AVX2)
/// on a v3-tier CPU, otherwise 2 (SSE2, which every x86-64 CPU has by
/// definition). It follows `cpu::cpu_tier`, the same answer that chose the deps
/// bundle, so the worker has one notion of what this machine is. The three
/// non-AVX-512 levels are bit-identical, so a v2 machine that happens to have
/// AVX2 loses throughput and nothing else. Non-x86 builds of the plugin compile
/// the dispatch out and ignore the value.
///
/// This belongs in the worker rather than in the script because it is a
/// property of the machine, not of the clip — unlike the depth scalings, no
/// preceding pass can change the answer.
pub fn ctmf_opt() -> u8 {
    match crate::cpu::cpu_tier() {
        Some(crate::cpu::CpuTier::V3) => 3,
        _ => 2,
    }
}

/// Which script a template is read for. There is one template file,
/// `pipeline_template.vpy`; the few lines that differ between the two scripts
/// sit in `{{#ENCODE_ONLY}}` / `{{#PREVIEW_ONLY}}` blocks, chosen when the
/// file is loaded (`select_side`). Before task #42 the preview had a copy of
/// its own, and the copy drifted: it lost five QTGMC arguments and
/// MCTemporalDenoise's `settings`, so the preview ignored them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScriptKind {
    Encode,
    Preview,
}

/// The one template file both scripts are generated from.
pub const TEMPLATE_FILE: &str = "pipeline_template.vpy";

/// Keep `kind`'s side blocks and remove the other side's. Runs on the raw
/// template, before any substitution, so no other block sees the side tags.
pub fn select_side(template: &str, kind: ScriptKind) -> String {
    let (keep, drop) = match kind {
        ScriptKind::Encode => ("ENCODE_ONLY", "PREVIEW_ONLY"),
        ScriptKind::Preview => ("PREVIEW_ONLY", "ENCODE_ONLY"),
    };
    let script = remove_block(&format!("{{{{#{}}}}}", drop), &format!("{{{{/{}}}}}", drop), template.to_string());
    keep_block_lines(keep, script)
}

/// Generates VapourSynth scripts from templates.
pub struct ScriptGenerator {
    template: String,
    preview_template: String,
    /// Whether a usable OpenCL device is available. When false, the GPU
    /// NNEDI3CL path is never emitted (QTGMC falls back to CPU NNEDI3), so the
    /// script runs on headless/VM/remote-desktop machines without a GPU.
    /// Defaults to true; callers set it from `DependencyLocator::opencl_available()`.
    opencl_available: bool,
    /// Whether the `knlm.KNLMeansCL` denoiser can actually run here (plugin
    /// present AND a usable OpenCL device). When false, a `Denoiser="knlmeanscl"`
    /// selection is downgraded to `"dfttest"` so the job doesn't crash with
    /// `knlm.KNLMeansCL: CL_INVALID_VALUE` / a missing-namespace error. Defaults
    /// to true; callers set it from `DependencyLocator::knlm_available()`.
    knlm_available: bool,
    /// RIFE's files when its probe says it runs here, otherwise the message
    /// explaining why not. A job choosing RIFE fails with that message instead
    /// of producing a script that would segfault without a Vulkan device.
    /// Defaults to "not checked"; callers set it from
    /// `DependencyLocator::rife_runtime()`.
    rife: std::result::Result<GpuPluginFiles, String>,
    /// The same for AI upscaling (VSNCNN with Real-ESRGAN / Real-CUGAN).
    upscale: std::result::Result<GpuPluginFiles, String>,
    /// The OpenCL `device_type` the KNLMeans noise-reduction method runs on, or
    /// the message explaining why it cannot run here. Like RIFE, a job choosing
    /// it fails with that message rather than with KNLMeansCL's own
    /// `CL_INVALID_VALUE`. Defaults to "not checked"; callers set it from
    /// `DependencyLocator::knlm_runtime()`. (`knlm_available` above is a
    /// different question: whether QTGMC's KNLMeansCL call, which havsfunc makes
    /// with the plugin's default device, works.)
    knlm: std::result::Result<String, String>,
    /// AnimeJaNai's installed model directory, or why it is missing. The
    /// models are an add-on (see `animejanai.rs`), so this is checked in
    /// addition to `upscale`. Defaults to "not checked"; callers set it from
    /// `DependencyLocator::animejanai_runtime()`.
    animejanai: std::result::Result<PathBuf, String>,
    /// The add-ons directory and this platform's id, for the manifest add-ons
    /// a job's passes need (`ProcessingPipeline::required_addons`, see
    /// `addons.rs`). `None` ("not checked") refuses any job that needs one.
    addons: Option<(PathBuf, String)>,
    /// For a variable-frame-rate source, where the decoded window's stored
    /// frames fall on the grid (see `source_timing`). `None` for a
    /// constant-rate source, whose script is unchanged.
    timeline: Option<TimelineWindow>,
    /// Where a preview's own files (its script, a Stabilize file-mode job's
    /// pitch factors) are written. The worker's preview gives each run a
    /// directory of its own (task #93): keyed by `job.id` alone, three
    /// previews of one job at once deleted and rewrote each other's script.
    /// `None` is the system temp directory.
    scratch_dir: Option<PathBuf>,
}

/// Parameters for preview script generation.
pub struct PreviewParams {
    /// Input video width
    pub width: i32,
    /// Input video height
    pub height: i32,
    /// FFmpeg pixel format string (e.g. "yuv420p")
    pub pix_fmt: String,
    /// Number of frames being piped
    pub num_frames: i32,
    /// FPS numerator
    pub fps_num: i32,
    /// FPS denominator
    pub fps_den: i32,
    /// Output frame index to emit as the preview (after the pipeline runs on
    /// the decoded window). Accounts for any frame-rate change in the pipeline.
    pub output_index: i32,
    /// Copies of the first frame to put in front of the Frame Rate pass, so
    /// its retime runs in the encode's phase (`PreviewOutput::rate_pad`).
    pub rate_pad: u64,
    /// The same for the Unblend pass, and where its real frames start
    /// (`PreviewOutput::unblend_pad` / `unblend_origin`).
    pub unblend_pad: u64,
    pub unblend_origin: u64,
    /// How the preview runs a decimation in the encode's phase, and the
    /// output to show if it dropped a frame of the target's cycle at or
    /// before the target (`PreviewOutput::decimate`, task #46).
    pub decimate: Option<DecimatePreview>,
    /// Source frame number of the first decoded frame (the window start).
    /// Anything that looks frames up by source number — the stabiliser's
    /// pitch factor file — must add it, or every preview frame gets the
    /// factor of the wrong frame.
    pub source_frame_offset: i32,
}

/// The preview's decimation values (task #46): the window's frames before the
/// in-point to drop, the copies of the first frame that put VDecimate's cycles
/// in the encode's phase, where the encode's clip ends, the target's index in
/// that clip, and the output to show when its cycle lost a frame at or before
/// it. Without a decimation every value is 0 and the alternative output is the
/// output itself.
fn preview_decimate_values(script: String, p: &PreviewParams) -> String {
    let d = p.decimate;
    let v = |f: fn(&DecimatePreview) -> u64| d.as_ref().map_or(0, f).to_string();
    script
        .replace("{{PREVIEW_DECIMATE_CYCLE}}", &v(|d| d.cycle))
        .replace("{{PREVIEW_DECIMATE_SKIP}}", &v(|d| d.skip))
        .replace("{{PREVIEW_DECIMATE_PAD}}", &v(|d| d.pad))
        .replace("{{PREVIEW_DECIMATE_TARGET}}", &v(|d| d.target))
        .replace("{{PREVIEW_DECIMATE_REAL}}", &v(|d| d.real_len))
        .replace("{{PREVIEW_DECIMATE_LEN}}", &v(|d| d.len))
        .replace(
            "{{PREVIEW_OUTPUT_INDEX_AFTER_DROP}}",
            &d.map_or(p.output_index as u64, |d| d.after_drop.0).to_string(),
        )
}

/// Per-script inputs to the Stabilize pass that aren't pipeline settings.
struct StabilizeContext {
    /// Source frame number of clip frame 0 (trim start / preview window start).
    frame_offset: i64,
    /// The worker's validated, normalised copy of the job's factor file.
    factors_path: Option<PathBuf>,
}

/// `pipe_source`'s temporal window: frames it keeps behind the oldest frame
/// not yet served, and behind where that stood when the oldest output frame
/// still in flight was requested (task #120). The whole radius either side
/// plus a margin for VapourSynth starting requests out of order. Too few and
/// a frame asked for after it was dropped fails the job (task #58). Never
/// below the 40 it was fixed at before it was sized from the pipeline.
pub fn pipe_cache_frames(pipeline: &ProcessingPipeline) -> u32 {
    (2 * pipeline.total_radius() + 24).max(40)
}

impl ScriptGenerator {
    /// Create a new script generator, loading the templates.
    pub fn new() -> Result<Self> {
        let raw = Self::load_template_by_name(TEMPLATE_FILE)?;
        let template = select_side(&raw, ScriptKind::Encode);
        let preview_template = select_side(&raw, ScriptKind::Preview);
        Ok(Self {
            template,
            preview_template,
            opencl_available: true,
            knlm_available: true,
            rife: Err("RIFE was not checked for this job.".to_string()),
            upscale: Err("AI upscaling was not checked for this job.".to_string()),
            knlm: Err("KNLMeansCL was not checked for this job.".to_string()),
            animejanai: Err("AnimeJaNai was not checked for this job.".to_string()),
            addons: None,
            timeline: None,
            scratch_dir: None,
        })
    }

    /// Write the preview's script and pitch factors into `dir`, a directory
    /// private to this preview (task #93), instead of the system temp
    /// directory.
    pub fn with_scratch_dir(mut self, dir: PathBuf) -> Self {
        self.scratch_dir = Some(dir);
        self
    }

    /// The directory a preview's files go in: its scratch directory, else the
    /// system temp directory.
    fn preview_dir(&self) -> PathBuf {
        self.scratch_dir.clone().unwrap_or_else(env::temp_dir)
    }

    /// Set the add-ons directory and platform id the job's add-ons are
    /// checked against and loaded from (`DependencyLocator::addons_dir`,
    /// `platform_suffix`).
    pub fn with_addons(mut self, addons_dir: PathBuf, platform: &str) -> Self {
        self.addons = Some((addons_dir, platform.to_string()));
        self
    }

    /// Set whether OpenCL is available (probe result from `DependencyLocator`).
    /// When false, the GPU NNEDI3CL path is suppressed and QTGMC uses CPU NNEDI3.
    pub fn with_opencl_available(mut self, available: bool) -> Self {
        self.opencl_available = available;
        self
    }

    /// Set whether the knlmeanscl denoiser is usable (probe result from
    /// `DependencyLocator`). When false, a `Denoiser="knlmeanscl"` selection is
    /// downgraded to `"dfttest"` so QTGMC denoising doesn't crash.
    pub fn with_knlm_available(mut self, available: bool) -> Self {
        self.knlm_available = available;
        self
    }

    /// Set RIFE's files, or why it cannot run here (see `self.rife`).
    pub fn with_rife(mut self, rife: std::result::Result<GpuPluginFiles, String>) -> Self {
        self.rife = rife;
        self
    }

    /// Set AI upscaling's files, or why it cannot run here (see `self.upscale`).
    pub fn with_upscale(mut self, upscale: std::result::Result<GpuPluginFiles, String>) -> Self {
        self.upscale = upscale;
        self
    }

    /// Set AnimeJaNai's model directory, or why it is missing (see `self.animejanai`).
    pub fn with_animejanai(mut self, animejanai: std::result::Result<PathBuf, String>) -> Self {
        self.animejanai = animejanai;
        self
    }

    /// Set the variable-frame-rate timeline window this script decodes (see
    /// `self.timeline`). The decoder must be built from the same window.
    pub fn with_timeline(mut self, timeline: Option<TimelineWindow>) -> Self {
        self.timeline = timeline;
        self
    }

    /// Whether a VFR source's gap slots are interpolated rather than repeated:
    /// only when the Frame Rate pass is inventing frames anyway (FlowFPS, RIFE),
    /// and only for progressive pictures — interpolating a woven interlaced
    /// frame would blend its fields. Anything else keeps the repeat, so no other
    /// job gains pixels that were never photographed.
    pub fn interpolates_gaps(job: &VideoJob, pipeline: &ProcessingPipeline) -> bool {
        pipeline.frame_rate.enabled
            && pipeline.frame_rate.method.synthesizes()
            && !matches!(
                job.detected_field_order,
                Some(FieldOrder::TopFieldFirst) | Some(FieldOrder::BottomFieldFirst)
            )
    }

    /// Set the device KNLMeans runs on, or why it cannot run (see `self.knlm`).
    pub fn with_knlm(mut self, knlm: std::result::Result<String, String>) -> Self {
        self.knlm = knlm;
        self
    }

    /// Refuse a job that chose a GPU-only method (RIFE, AI upscaling, KNLMeans) on a machine
    /// where it cannot run, with the reason the app also shows.
    fn ensure_methods_ready(&self, pipeline: &ProcessingPipeline) -> Result<()> {
        if pipeline.frame_rate.enabled && pipeline.frame_rate.method == FrameRateMethod::Rife {
            if let Err(message) = &self.rife {
                anyhow::bail!("{message}");
            }
        }
        if pipeline.uses_ai_upscale() {
            if let Err(message) = &self.upscale {
                anyhow::bail!("{message}");
            }
        }
        if pipeline.uses_animejanai() {
            if let Err(message) = &self.animejanai {
                anyhow::bail!("{message}");
            }
        }
        if pipeline.uses_knlm() {
            if let Err(message) = &self.knlm {
                anyhow::bail!("{message}");
            }
        }
        // Unblend only lowers the rate, and only to a ratio srestore reaches
        // exactly; the script would raise on anything else.
        if pipeline.unblend.enabled {
            match pipeline.unblend_ratio() {
                Some(Ok(_)) => {}
                Some(Err(message)) => anyhow::bail!("{message}"),
                None => anyhow::bail!("Unblend needs the source frame rate."),
            }
        }
        for need in pipeline.required_addons() {
            match &self.addons {
                Some((dir, platform)) => crate::addons::require(dir, &need.ids, need.feature, platform)?,
                None => anyhow::bail!("{} needs add-ons, which were not checked for this job.", need.feature),
            }
        }
        Ok(())
    }

    /// Emit or drop the `{{#AI_RUNTIME}}` block: emitted, with the add-on's
    /// directory, when a pass needs an add-on that requires the AI runtime.
    fn substitute_addons(&self, script: String, pipeline: &ProcessingPipeline) -> String {
        let ids: Vec<&str> = pipeline.required_addons().iter().flat_map(|n| n.ids.clone()).collect();
        let dir = match &self.addons {
            Some((root, _)) if crate::addons::needs_ai_runtime(&ids) => {
                Some(crate::addons::addon_dir(root, crate::addons::AI_RUNTIME))
            }
            _ => None,
        };
        ai_runtime_block(script, dir.as_deref())
    }

    /// Emit or drop the `{{#FACE_RESTORE}}` block (both templates), with the
    /// model paths from the add-ons directory. A job that gets here with the
    /// pass on has passed `ensure_methods_ready`, so its add-ons are installed.
    fn substitute_face_restore(&self, script: String, job: &VideoJob, pipeline: &ProcessingPipeline) -> String {
        use crate::models::{FACE_DETECTOR_FILE, FACE_PARSER_FILE, FACE_RESTORATION_ADDON};
        let fr = &pipeline.face_restore;
        if !fr.enabled {
            return remove_block("{{#FACE_RESTORE}}", "{{/FACE_RESTORE}}", script);
        }
        let path = |id: &str, file: &str| match &self.addons {
            Some((root, _)) => py_str(&crate::addons::addon_dir(root, id).join(file)),
            None => "''".to_string(),
        };
        // After Crop & Resize, so the samples are in the output's colour.
        let color = job.output_color_metadata();
        script
            .replace("{{#FACE_RESTORE}}", "")
            .replace("{{/FACE_RESTORE}}", "")
            .replace("{{FR_DETECTOR}}", &path(FACE_RESTORATION_ADDON, FACE_DETECTOR_FILE))
            .replace("{{FR_PARSER}}", &path(FACE_RESTORATION_ADDON, FACE_PARSER_FILE))
            .replace("{{FR_RESTORER}}", &path(fr.model.addon(), fr.model.file()))
            .replace("{{FR_MODEL}}", fr.model.script_name())
            .replace("{{FR_STRENGTH}}", &format!("{:.3}", fr.clamped_strength()))
            .replace("{{FR_FIDELITY}}", &format!("{:.3}", fr.clamped_fidelity()))
            .replace("{{FR_THRESHOLD}}", &format!("{:.3}", fr.clamped_threshold()))
            .replace("{{FR_MIN_FACE}}", &fr.clamped_min_face().to_string())
            .replace("{{FR_MAX_FACES}}", &fr.clamped_max_faces().to_string())
            .replace("{{FR_RADIUS}}", &fr.temporal_radius().to_string())
            .replace("{{FR_MATRIX}}", &color.zimg_colorspace(job.input_height).py_literal())
            .replace("{{FR_RANGE}}", if color.is_full_range() { "full" } else { "limited" })
    }

    /// Emit or drop the `{{#COLORIZE}}` block (both templates), with the
    /// chosen model's path from the add-ons directory. A job that gets here
    /// with the pass on has passed `ensure_methods_ready`, so its add-on is
    /// installed.
    fn substitute_colorize(&self, script: String, job: &VideoJob, pipeline: &ProcessingPipeline) -> String {
        let cz = &pipeline.colorize;
        if !cz.enabled {
            return remove_block("{{#COLORIZE}}", "{{/COLORIZE}}", script);
        }
        let model_path = match &self.addons {
            Some((root, _)) => py_str(&crate::addons::addon_dir(root, cz.model.addon()).join(cz.model.file())),
            None => "''".to_string(),
        };
        let color = job.color_metadata();
        script
            .replace("{{#COLORIZE}}", "")
            .replace("{{/COLORIZE}}", "")
            .replace("{{CZ_MODEL_PATH}}", &model_path)
            .replace("{{CZ_MODEL}}", cz.model.script_name())
            .replace("{{CZ_RENDER_SIZE}}", &cz.render_size().to_string())
            .replace("{{CZ_STRENGTH}}", &format!("{:.3}", cz.clamped_strength()))
            .replace("{{CZ_RADIUS}}", &cz.temporal_radius().to_string())
            .replace("{{CZ_MATRIX}}", &color.zimg_colorspace(job.input_height).py_literal())
            .replace("{{CZ_RANGE}}", if color.is_full_range() { "full" } else { "limited" })
    }

    /// Generate a .vpy script file for the given job.
    pub fn generate(&self, job: &VideoJob) -> Result<PathBuf> {
        let pipeline = job.effective_pipeline();
        self.ensure_methods_ready(&pipeline)?;

        // A trimmed encode seeks the decoder, so clip frame 0 is start_frame.
        let offset = job.start_frame.unwrap_or(0).max(0) as i64;
        let stab = Self::stabilize_context(job, &pipeline, offset, "encode", &env::temp_dir())?;
        let script = self.substitute_parameters(&self.template, job, &pipeline, &stab);

        // Write to temp file
        let temp_dir = env::temp_dir();
        let script_path = temp_dir.join(format!("{}.vpy", job.id));

        fs::write(&script_path, &script)
            .with_context(|| format!("Failed to write script to {:?}", script_path))?;

        Ok(script_path)
    }

    /// Generate a preview .vpy script that reads raw frames from stdin pipe.
    /// Returns the path to the generated script.
    pub fn generate_preview(&self, job: &VideoJob, preview_params: &PreviewParams) -> Result<PathBuf> {
        let pipeline = job.effective_pipeline();
        self.ensure_methods_ready(&pipeline)?;
        let stab = Self::stabilize_context(
            job, &pipeline, preview_params.source_frame_offset.max(0) as i64, "preview",
            &self.preview_dir())?;

        // Start with preview template and substitute preview-specific params.
        // A still preview never stacks the original (task #169's composite).
        let mut script = remove_block(
            "{{#PREVIEW_CLIP}}", "{{/PREVIEW_CLIP}}", self.preview_template.clone());

        // Pipe source directory (same as main pipeline)
        let pipe_source_dir = Self::pipe_source_dir().unwrap_or_else(|_| env::temp_dir());
        let dir_str = pipe_source_dir.to_string_lossy().to_string();
        script = script.replace("{{PIPE_SOURCE_DIR}}", &dir_str);

        // Input video properties
        script = script.replace("{{INPUT_WIDTH}}", &preview_params.width.to_string());
        script = script.replace("{{INPUT_HEIGHT}}", &preview_params.height.to_string());
        script = script.replace("{{INPUT_PIX_FMT}}", &preview_params.pix_fmt);
        // With a timeline the pipe carries the window's stored frames; the
        // VFR_TIMELINE block turns them into `num_frames` slots.
        let piped = self.timeline.as_ref().map(|t| t.src_count as i32).unwrap_or(preview_params.num_frames);
        script = script.replace("{{TOTAL_FRAMES}}", &piped.to_string());
        script = script.replace("{{INPUT_FPS_NUM}}", &preview_params.fps_num.to_string());
        script = script.replace("{{INPUT_FPS_DEN}}", &preview_params.fps_den.to_string());
        script = script.replace("{{PREVIEW_OUTPUT_INDEX}}", &preview_params.output_index.to_string());
        script = script.replace("{{PREVIEW_RATE_PAD}}", &preview_params.rate_pad.to_string());
        script = script.replace("{{PREVIEW_UNBLEND_PAD}}", &preview_params.unblend_pad.to_string());
        script = script.replace("{{PREVIEW_UNBLEND_ORIGIN}}", &preview_params.unblend_origin.to_string());
        script = preview_decimate_values(script, preview_params);
        script = script.replace("{{PIPE_CACHE_FRAMES}}", &pipe_cache_frames(&pipeline).to_string());
        // Field-based: same derivation as the encode path, so the preview can't
        // deinterlace at a different field order than the final render.
        if let Some(fb) = Self::field_based_for(job, &pipeline) {
            script = script.replace("{{#SET_FIELD_BASED}}", "");
            script = script.replace("{{/SET_FIELD_BASED}}", "");
            script = script.replace("{{FIELD_BASED}}", &fb.to_string());
        } else {
            script = remove_block("{{#SET_FIELD_BASED}}", "{{/SET_FIELD_BASED}}", script);
        }

        // Now apply the same pipeline substitutions
        script = self.substitute_parameters_on(&script, job, &pipeline, &stab);

        // Write to the preview's own directory: named by the job alone, the
        // file is shared by every preview of that job running at once (task
        // #93). The encode's `<id>.vpy` is one worker's per job.
        let script_path = self.preview_dir().join(format!("{}_preview.vpy", job.id));

        fs::write(&script_path, &script)
            .with_context(|| format!("Failed to write preview script to {:?}", script_path))?;

        Ok(script_path)
    }

    /// The template text `kind`'s script is generated from: the one template
    /// file with that side's blocks selected. What tests that inspect "both
    /// templates" read.
    pub fn template_for(kind: ScriptKind) -> Result<String> {
        Ok(select_side(&Self::load_template_by_name(TEMPLATE_FILE)?, kind))
    }

    /// Load a template by name from various locations.
    fn load_template_by_name(name: &str) -> Result<String> {
        let exe_path = env::current_exe()?;
        let exe_dir = exe_path.parent().unwrap_or(Path::new("."));

        let search_paths = [
            // Next to executable (production: Contents/MacOS/)
            exe_dir.join("templates").join(name),
            exe_dir.join("Templates").join(name),
            // In Resources (macOS app bundle: Contents/Resources/templates/)
            exe_dir.join("..").join("Resources").join("templates").join(name),
            exe_dir.join("..").join("Resources").join("Templates").join(name),
            // In parent (development: worker/target/debug -> worker/templates)
            exe_dir.join("..").join("..").join("templates").join(name),
            exe_dir.join("..").join("..").join("..").join("templates").join(name),
            // Relative to current dir
            PathBuf::from("templates").join(name),
            PathBuf::from("worker").join("templates").join(name),
        ];

        for path in &search_paths {
            if path.exists() {
                if let Ok(content) = fs::read_to_string(path) {
                    eprintln!("Loaded template from: {:?}", path);
                    // Normalize to LF. A Windows checkout gives the .vpy
                    // templates CRLF endings, so any substitution whose pattern
                    // spans more than one line stops matching there — silently,
                    // because a missed replace leaves valid-looking script
                    // behind rather than an error. That shipped once: the
                    // SmoothLevels path elides the plain std.Levels call with
                    // `replace("core.std.Levels(\n    clip,\n)", "clip")`, and
                    // on Windows alone both calls survived into the script.
                    // Normalizing here fixes the whole class rather than that
                    // one pattern; Python does not care about the endings.
                    return Ok(content.replace("\r\n", "\n"));
                }
            }
        }

        let searched: Vec<String> = search_paths.iter()
            .map(|p| p.display().to_string())
            .collect();
        anyhow::bail!(
            "Could not find template '{}'. Searched paths:\n  {}",
            name,
            searched.join("\n  ")
        )
    }

    /// The `_FieldBased` value to mark the source clip with, or `None` to leave
    /// it unmarked.
    ///
    /// This is the single derivation used by both the encode and the preview
    /// path. It must stay that way: `std.SeparateFields` ignores its `tff`
    /// argument whenever `_FieldBased` is set, so the property — not QTGMC's
    /// `TFF=` parameter — decides the field order that is actually used. Two
    /// derivations that can disagree means the user's field-order choice can be
    /// silently overridden, and preview can disagree with the encode (issue #49).
    ///
    /// Soft Telecine is never marked (task #33): its stored frames are
    /// progressive film, `vivtc.VDecimate` copies the property through without
    /// reading it, and a marked film frame had its 4:2:0 chroma resampled as
    /// two fields by every later zimg resize (docs/reports/issue-33-soft-telecine-field-based).
    pub fn field_based_for(job: &VideoJob, pipeline: &ProcessingPipeline) -> Option<i32> {
        if pipeline.deinterlace.enabled {
            if pipeline.deinterlace.method == DeinterlaceMethod::SoftTelecine {
                return None;
            }
            // Deinterlacing: the pass's own field order is authoritative.
            Some(if pipeline.deinterlace.tff.unwrap_or(true) { 2 } else { 1 })
        } else {
            // Not deinterlacing: still mark what was detected, so field-aware
            // chroma resampling in any later resize stays correct.
            match job.detected_field_order {
                Some(FieldOrder::TopFieldFirst) => Some(2),
                Some(FieldOrder::BottomFieldFirst) => Some(1),
                _ => None,
            }
        }
    }

    /// Whether the picture is still interlaced when it reaches the passes after
    /// Deinterlace, and if so whether it is top field first: deinterlacing is
    /// off and a field order was detected. Derived from `field_based_for`, so
    /// it agrees with the `_FieldBased` the script stamps.
    pub fn still_interlaced_tff(job: &VideoJob, pipeline: &ProcessingPipeline) -> Option<bool> {
        if pipeline.deinterlace.enabled {
            return None;
        }
        Self::field_based_for(job, pipeline).map(|fb| fb == 2)
    }

    /// The field order the encoded picture actually has: `Some(true)` for top
    /// field first, `Some(false)` for bottom, `None` for progressive.
    ///
    /// The Y4M pipe cannot say (vspipe writes `Ip` whatever `_FieldBased` is),
    /// so the encoder is told on its input (`-top`) for codecs that flag it
    /// (`VideoCodec::flags_field_order`). Starts from [`still_interlaced_tff`]
    /// and drops to progressive wherever a pass after Deinterlace makes the
    /// frames progressive. Every `SetFieldBased(…, 0)` in the templates is
    /// accounted for by `template_field_based_sites_are_all_accounted_for`, so
    /// a new pass that does this fails until it is taught here.
    ///
    /// [`still_interlaced_tff`]: Self::still_interlaced_tff
    pub fn output_field_order(job: &VideoJob, pipeline: &ProcessingPipeline) -> Option<bool> {
        let tff = Self::field_order_at_framing(job, pipeline)?;
        // A retimed woven frame is an interpolated picture, not a field pair.
        if pipeline.frame_rate.enabled {
            return None;
        }
        Some(tff)
    }

    /// The field order of the picture leaving Rotate / Flip, i.e. what Crop &
    /// Resize, the borders and everything up to the Frame Rate pass see:
    /// `Some(true)` top field first, `Some(false)` bottom, `None` progressive
    /// (task #56). The passes run Deblock → … → Stabilize → Rotate / Flip →
    /// Crop & Resize → … → Frame Rate, so this is [`still_interlaced_tff`]
    /// less the passes ahead of framing that make the picture progressive,
    /// then what Rotate / Flip does to it
    /// ([`GeometryParameters::field_order_after`]: a quarter turn makes it
    /// progressive, a vertical mirror swaps the order). Anything that reads
    /// the field order *after* Rotate / Flip must use this, not
    /// `still_interlaced_tff`.
    ///
    /// [`still_interlaced_tff`]: Self::still_interlaced_tff
    /// [`GeometryParameters::field_order_after`]: crate::models::GeometryParameters::field_order_after
    pub fn field_order_at_framing(job: &VideoJob, pipeline: &ProcessingPipeline) -> Option<bool> {
        let tff = Self::field_order_before_geometry(job, pipeline)?;
        pipeline.geometry.field_order_after(tff, job.input_height.unwrap_or(480))
    }

    /// The field order of the picture arriving at Rotate / Flip: still
    /// interlaced, less the passes ahead of it that make it progressive.
    fn field_order_before_geometry(job: &VideoJob, pipeline: &ProcessingPipeline) -> Option<bool> {
        let tff = Self::still_interlaced_tff(job, pipeline)?;
        // mpeg2stinx is a cross-field filter for film DVDs encoded as
        // interlaced MPEG-2, and marks its output progressive.
        if pipeline.deblock.enabled && pipeline.deblock.method == DeblockMethod::Mpeg2Stinx {
            return None;
        }
        // Stabilize's pitch correction resamples vertically and clears
        // _FieldBased first ({{#STAB_CLEAR_FIELD_BASED}}).
        if pipeline.stabilize.pitch_active() {
            return None;
        }
        Some(tff)
    }

    /// The steps a crop and a resized height move in, in the orientation of
    /// the Crop & Resize pass: (2, 2), or (2, 4) for a 4:2:0 picture that is
    /// still interlaced there, whose fields each need a whole chroma height
    /// (task #56; the crop detector's rounding before it). One rule for the
    /// crop detector (`crop_detect::steps`) and the resize's rounding.
    pub fn framing_steps(job: &VideoJob, pipeline: &ProcessingPipeline) -> (i32, i32) {
        let pipe = crate::pixel_format::decode_pixel_format(job.input_pixel_format.as_deref());
        let (class, _) = crate::pixel_format::chroma_and_depth(&pipe.name);
        let interlaced = Self::field_order_at_framing(job, pipeline).is_some();
        if interlaced && class == crate::pixel_format::ChromaClass::C420 { (2, 4) } else { (2, 2) }
    }

    /// Validate and normalise the job's pitch factor file when the Stabilize
    /// pass needs it, writing a clean one-factor-per-line copy to the temp
    /// directory for the script to read.
    ///
    /// File mode without a usable file is an error rather than a silent
    /// no-op: the user asked for that correction, and an encode without it is
    /// indistinguishable from one with it until someone looks closely.
    fn stabilize_context(
        job: &VideoJob,
        pipeline: &ProcessingPipeline,
        frame_offset: i64,
        purpose: &str,
        dir: &Path,
    ) -> Result<StabilizeContext> {
        let stab = &pipeline.stabilize;
        if !(stab.pitch_active() && stab.pitch_mode == PitchMode::File) {
            return Ok(StabilizeContext { frame_offset, factors_path: None });
        }
        let source = job
            .pitch_factors_path
            .as_deref()
            .filter(|p| !p.trim().is_empty())
            .ok_or_else(|| anyhow::anyhow!(
                "Stabilize: pitch correction is set to 'From file', but no pitch factor file is selected for this video"
            ))?;
        let text = fs::read_to_string(source)
            .with_context(|| format!("Stabilize: cannot read pitch factor file {}", source))?;
        let factors = parse_pitch_factors(&text)
            .with_context(|| format!("Stabilize: invalid pitch factor file {}", source))?;

        let mut normalised = String::with_capacity(factors.len() * 12);
        for f in &factors {
            normalised.push_str(&format!("{:.8}\n", f));
        }
        let path = dir.join(format!("{}_{}_pitch_factors.txt", job.id, purpose));
        fs::write(&path, normalised)
            .with_context(|| format!("Failed to write pitch factors to {:?}", path))?;
        Ok(StabilizeContext { frame_offset, factors_path: Some(path) })
    }

    /// Substitute parameters in a script string.
    fn substitute_parameters(&self, template: &str, job: &VideoJob, pipeline: &ProcessingPipeline, stab: &StabilizeContext) -> String {
        let mut script = template.to_string();

        // Pipe source parameters — FFmpeg decodes, pipes raw frames to VapourSynth via stdin
        let pipe_source_dir = Self::pipe_source_dir().unwrap_or_else(|_| env::temp_dir());
        // Template uses r"..." raw string, so backslashes are literal — no escaping needed
        let dir_str = pipe_source_dir.to_string_lossy().to_string();
        script = script.replace("{{PIPE_SOURCE_DIR}}", &dir_str);

        // Input video properties (from ffprobe, passed via job)
        script = script.replace("{{INPUT_WIDTH}}", &job.input_width.unwrap_or(720).to_string());
        script = script.replace("{{INPUT_HEIGHT}}", &job.input_height.unwrap_or(480).to_string());
        // Must be the format the decoder is actually told to emit — see
        // pixel_format.rs, which both paths derive from the job.
        let pipe_format = crate::pixel_format::decode_pixel_format(job.input_pixel_format.as_deref());
        script = script.replace("{{INPUT_PIX_FMT}}", &pipe_format.name);

        // Total frames — use job value or fallback
        // With a timeline the pipe carries the window's stored frames; the
        // VFR_TIMELINE block turns them into the job's slots.
        let total_frames = match &self.timeline {
            Some(t) => t.src_count as i32,
            None => pipeline.pipe_frames(job.total_frames.unwrap_or(1)),
        };
        script = script.replace("{{TOTAL_FRAMES}}", &total_frames.to_string());
        script = script.replace("{{PIPE_CACHE_FRAMES}}", &pipe_cache_frames(pipeline).to_string());

        // FPS as rational number
        let (fps_num, fps_den) = self.frame_rate_to_rational(job.input_frame_rate.unwrap_or(29.97));
        script = script.replace("{{INPUT_FPS_NUM}}", &fps_num.to_string());
        script = script.replace("{{INPUT_FPS_DEN}}", &fps_den.to_string());

        // Field order.
        //
        // When deinterlacing, this MUST come from the same value as the
        // deinterlacer's TFF argument: std.SeparateFields ignores its `tff`
        // argument whenever _FieldBased is set, so deriving the two from
        // different sources lets the property silently override the user's
        // field-order choice (issue #49). `field_based_for` is the single
        // derivation shared with the preview path.
        let field_based = ScriptGenerator::field_based_for(job, pipeline);
        if let Some(fb) = field_based {
            script = script.replace("{{#SET_FIELD_BASED}}", "");
            script = script.replace("{{/SET_FIELD_BASED}}", "");
            script = script.replace("{{FIELD_BASED}}", &fb.to_string());
        } else {
            script = remove_block("{{#SET_FIELD_BASED}}", "{{/SET_FIELD_BASED}}", script);
        }

        self.substitute_parameters_on(&script, job, pipeline, stab)
    }

    /// The chroma-grid blocks of the template (task #97); see the call site.
    fn substitute_grid(mut script: String, job: &VideoJob, pipeline: &ProcessingPipeline) -> String {
        let py = |b: bool| if b { "True" } else { "False" };
        let (pw, ph) = job.source_grid_pad();
        if pw > 0 || ph > 0 {
            script = keep_block_lines("PIPE_GRID_PAD", script);
            script = script.replace("{{PIPE_PAD_RIGHT}}", &pw.to_string());
            script = script.replace("{{PIPE_PAD_BOTTOM}}", &ph.to_string());
            script = script.replace(
                "{{PIPE_PAD_FIELDS}}",
                py(Self::field_based_for(job, pipeline).is_some()),
            );
        } else {
            script = remove_block("{{#PIPE_GRID_PAD}}", "{{/PIPE_GRID_PAD}}", script);
        }

        // The repeated column / row is still where pipe_source put it when the
        // standard resize runs: no Rotate / Flip, and no crop on that side.
        let cr = &pipeline.crop_resize;
        let crops = cr.enabled && cr.crop_enabled;
        let live = (
            if crops && cr.crop_right > 0 { 0 } else { pw },
            if crops && cr.crop_bottom > 0 { 0 } else { ph },
        );
        let standard_resize = cr.enabled && (cr.resize_enabled || cr.squares_pixels());
        if standard_resize && !pipeline.geometry.has_effect() && (live.0 > 0 || live.1 > 0) {
            script = keep_block_lines("GRID_PAD_RESIZE", script);
            script = script.replace("{{GRID_PAD_W}}", &live.0.to_string());
            script = script.replace("{{GRID_PAD_H}}", &live.1.to_string());
            script = script.replace("{{RESIZE_SRC_W}}", "_grid_real_w");
            script = script.replace("{{RESIZE_SRC_H}}", "_grid_real_h");
        } else {
            script = remove_block("{{#GRID_PAD_RESIZE}}", "{{/GRID_PAD_RESIZE}}", script);
            script = script.replace("{{RESIZE_SRC_W}}", "clip.width");
            script = script.replace("{{RESIZE_SRC_H}}", "clip.height");
        }

        match job.grid_output() {
            Some(g) => {
                script = keep_block_lines("GRID_PAD_TO", script);
                for (key, (w, h)) in [("IN", g.script_in), ("SCRIPT", g.script), ("ENCODED", g.encoded)] {
                    script = script.replace(&format!("{{{{GRID_{key}_W}}}}"), &w.to_string());
                    script = script.replace(&format!("{{{{GRID_{key}_H}}}}"), &h.to_string());
                }
                script = script.replace(
                    "{{GRID_PAD_FIELDS}}",
                    py(Self::output_field_order(job, pipeline).is_some()),
                );
            }
            None => {
                script = remove_block("{{#GRID_PAD_TO}}", "{{/GRID_PAD_TO}}", script);
            }
        }
        script
    }

    /// Get the directory where pipe_source.py lives (same search as templates).
    pub fn pipe_source_dir() -> Result<PathBuf> {
        let exe_path = env::current_exe()?;
        let exe_dir = exe_path.parent().unwrap_or(Path::new("."));

        let search_paths = [
            exe_dir.join("templates"),
            exe_dir.join("Templates"),
            exe_dir.join("..").join("Resources").join("templates"),
            exe_dir.join("..").join("Resources").join("Templates"),
            exe_dir.join("..").join("..").join("templates"),
            exe_dir.join("..").join("..").join("..").join("templates"),
            PathBuf::from("templates"),
            PathBuf::from("worker").join("templates"),
        ];

        for path in &search_paths {
            if path.join("pipe_source.py").exists() {
                // Use canonicalize for a clean absolute path, but strip the \\?\ prefix
                // that Windows adds — Python can't handle extended-length path syntax.
                let canonical = fs::canonicalize(path)?;
                let path_str = canonical.to_string_lossy();
                if path_str.starts_with(r"\\?\") {
                    return Ok(PathBuf::from(&path_str[4..]));
                }
                return Ok(canonical);
            }
        }

        anyhow::bail!("Could not find pipe_source.py in template search paths")
    }

    /// Convert a floating-point frame rate to a rational number (num/den).
    pub fn frame_rate_to_rational(&self, fps: f64) -> (i32, i32) {
        crate::models::fps_to_rational(fps)
    }

    /// Substitute pipeline parameters on an already-prepared script.
    fn substitute_parameters_on(&self, script: &str, job: &VideoJob, pipeline: &ProcessingPipeline, stab_ctx: &StabilizeContext) -> String {
        let mut script = self.substitute_addons(script.to_string(), pipeline);
        let params = &pipeline.deinterlace;

        // ====================================================================
        // VARIABLE FRAME RATE TIMELINE (issue #137)
        // ====================================================================
        match &self.timeline {
            Some(t) => {
                script = script.replace("{{#VFR_TIMELINE}}", "");
                script = script.replace("{{/VFR_TIMELINE}}", "");
                script = script.replace("{{VFR_SLOT_COUNT}}", &t.slots.len().to_string());
                script = script.replace("{{VFR_JUMPS}}", &t.python_jumps());
                let gaps = if Self::interpolates_gaps(job, pipeline) {
                    t.python_gap_times()
                } else {
                    "{}".to_string()
                };
                script = script.replace("{{VFR_GAP_TIMES}}", &gaps);
                // Gaps are found with the Frame Rate pass's own motion settings.
                // Substituted here because that pass only fills them in for
                // FlowFPS, and a RIFE job interpolates its gaps too.
                let fr = &pipeline.frame_rate;
                script = script.replace("{{FPS_BLOCK_SIZE}}", &fr.block_size.to_string());
                script = script.replace("{{FPS_OVERLAP}}", &fr.effective_overlap().to_string());
            }
            None => {
                script = remove_block("{{#VFR_TIMELINE}}", "{{/VFR_TIMELINE}}", script);
            }
        }

        // ====================================================================
        // A SOURCE OFF ITS CHROMA GRID (task #97)
        // ====================================================================
        // pipe_source pads it onto the grid (VideoJob::source_grid_pad); a
        // standard resize reads only the real picture; GRID_PAD_TO pads the
        // delivered picture to every grid it must sit on, for the encoder's
        // crop (VideoJob::grid_output). Every block goes when the sizes are
        // on their grids, so those scripts are unchanged.
        script = Self::substitute_grid(script, job, pipeline);

        // ====================================================================
        // CROP PASS (its block sits after Stabilize and Rotate / Flip, directly
        // before the resize — the template's position is what orders it)
        // ====================================================================
        let crop = &pipeline.crop_resize;
        if crop.enabled && crop.crop_enabled &&
           (crop.crop_left > 0 || crop.crop_right > 0 || crop.crop_top > 0 || crop.crop_bottom > 0) {
            script = script.replace("{{#CROP}}", "");
            script = script.replace("{{/CROP}}", "");
            script = script.replace("{{CROP_LEFT}}", &crop.crop_left.to_string());
            script = script.replace("{{CROP_RIGHT}}", &crop.crop_right.to_string());
            script = script.replace("{{CROP_TOP}}", &crop.crop_top.to_string());
            script = script.replace("{{CROP_BOTTOM}}", &crop.crop_bottom.to_string());
        } else {
            script = remove_block("{{#CROP}}", "{{/CROP}}", script);
        }

        // ====================================================================
        // DEINTERLACE PASS
        // ====================================================================
        if pipeline.deinterlace.enabled {
            script = script.replace("{{#DEINTERLACE}}", "");
            script = script.replace("{{/DEINTERLACE}}", "");

            // Keep the selected method's block and drop every other one, in one
            // place. Each arm used to remove the others by hand, and the Soft
            // Telecine arm missed Bwdif's — leaving its raw placeholders in the
            // script as a Python SyntaxError (issue #108).
            // Soft Telecine at a film rate has nothing to remove (issue #174).
            let keeps = |method: DeinterlaceMethod| {
                method == params.method
                    && (method != DeinterlaceMethod::SoftTelecine || pipeline.soft_telecine_decimates())
            };
            if params.method == DeinterlaceMethod::SoftTelecine && !pipeline.soft_telecine_decimates() {
                eprintln!(
                    "Soft Telecine: the source is already at its film rate; no frames to remove"
                );
            }
            for (method, name) in DEINT_METHOD_BLOCKS {
                let open = format!("{{{{#{name}}}}}");
                let close = format!("{{{{/{name}}}}}");
                if keeps(method) {
                    script = script.replace(&open, "");
                    script = script.replace(&close, "");
                } else {
                    script = remove_block(&open, &close, script);
                }
            }

            match params.method {
                DeinterlaceMethod::Bwdif => {
                    // field: 0/1 keep one field per input frame (single rate),
                    // 2/3 emit one per field (double rate). The parity half is
                    // the same TFF value QTGMC uses, so the two methods cannot
                    // disagree about field order.
                    let tff = params.tff.unwrap_or(true);
                    let double_rate = params.fps_divisor.unwrap_or(1) == 1;
                    let field = match (double_rate, tff) {
                        (true, true) => 3,
                        (true, false) => 2,
                        (false, true) => 1,
                        (false, false) => 0,
                    };
                    script = script.replace("{{BWDIF_FIELD}}", &field.to_string());

                    if params.bwdif_edeint {
                        script = script.replace("{{#DEINT_BWDIF_EDEINT}}", "");
                        script = script.replace("{{/DEINT_BWDIF_EDEINT}}", "");
                        script = remove_block("{{#DEINT_BWDIF_PLAIN}}", "{{/DEINT_BWDIF_PLAIN}}", script);
                    } else {
                        script = remove_block("{{#DEINT_BWDIF_EDEINT}}", "{{/DEINT_BWDIF_EDEINT}}", script);
                        script = script.replace("{{#DEINT_BWDIF_PLAIN}}", "");
                        script = script.replace("{{/DEINT_BWDIF_PLAIN}}", "");
                    }
                }
                DeinterlaceMethod::Qtgmc => {
                    // Working format around the QTGMC call (issue #49): 4:2:2
                    // chroma and/or 16-bit, restored to the source format after.
                    // Only emitted when at least one of them is on, so the
                    // common case generates exactly the script it did before.
                    let chroma_fix = params.chroma_upsample_fix_enabled();
                    let high_precision = params.high_precision_enabled();
                    if chroma_fix || high_precision {
                        script = script.replace("{{#DEINT_WORKING_FORMAT}}", "");
                        script = script.replace("{{/DEINT_WORKING_FORMAT}}", "");
                        script = script.replace("{{#DEINT_RESTORE_FORMAT}}", "");
                        script = script.replace("{{/DEINT_RESTORE_FORMAT}}", "");
                        if chroma_fix {
                            script = script.replace("{{#DEINT_WF_CHROMA}}", "");
                            script = script.replace("{{/DEINT_WF_CHROMA}}", "");
                        } else {
                            script = remove_block("{{#DEINT_WF_CHROMA}}", "{{/DEINT_WF_CHROMA}}", script);
                        }
                        if high_precision {
                            script = script.replace("{{#DEINT_WF_BITS}}", "");
                            script = script.replace("{{/DEINT_WF_BITS}}", "");
                        } else {
                            script = remove_block("{{#DEINT_WF_BITS}}", "{{/DEINT_WF_BITS}}", script);
                        }
                    } else {
                        script = remove_block("{{#DEINT_WORKING_FORMAT}}", "{{/DEINT_WORKING_FORMAT}}", script);
                        script = remove_block("{{#DEINT_RESTORE_FORMAT}}", "{{/DEINT_RESTORE_FORMAT}}", script);
                    }

                    // Preset (required)
                    script = script.replace("{{PRESET}}", params.preset.as_str());

                    // Process optional QTGMC parameters
                    script = process_optional_bool("TFF", params.tff, script);
                    script = process_optional_int("INPUT_TYPE", params.input_type, script);
                    script = process_optional_int("FPS_DIVISOR", params.fps_divisor, script);

                    // Quality parameters
                    script = process_optional_int("TR0", params.tr0, script);
                    script = process_optional_int("TR1", params.tr1, script);
                    script = process_optional_int("TR2", params.tr2, script);
                    script = process_optional_int("REP0", params.rep0, script);
                    script = process_optional_int("REP1", params.rep1, script);
                    script = process_optional_int("REP2", params.rep2, script);
                    script = process_optional_bool("REP_CHROMA", params.rep_chroma, script);

                    // Interpolation
                    script = process_optional_string("EDI_MODE", params.edi_mode.as_deref(), script);
                    script = process_optional_int("NN_SIZE", params.nn_size, script);
                    script = process_optional_int("NN_NEURONS", params.nn_neurons, script);
                    script = process_optional_int("EDI_QUAL", params.edi_qual, script);
                    script = process_optional_int("EDI_MAX_D", params.edi_max_d, script);
                    // Only values havsfunc implements — anything else silently
                    // breaks chroma (issue #49). See normalized_chroma_edi.
                    script = process_optional_string("CHROMA_EDI", params.normalized_chroma_edi().as_deref(), script);

                    // Motion analysis
                    script = process_optional_int("BLOCK_SIZE", params.block_size, script);
                    script = process_optional_int("OVERLAP", params.overlap, script);
                    script = process_optional_int("SEARCH", params.search, script);
                    script = process_optional_int("SEARCH_PARAM", params.search_param, script);
                    script = process_optional_int("PEL_SEARCH", params.pel_search, script);
                    script = process_optional_bool("CHROMA_MOTION", params.chroma_motion, script);
                    script = process_optional_bool("TRUE_MOTION", params.true_motion, script);
                    script = process_optional_int("LAMBDA", params.lambda, script);
                    script = process_optional_int("LSAD", params.lsad, script);
                    script = process_optional_int("P_NEW", params.p_new, script);
                    script = process_optional_int("P_LEVEL", params.p_level, script);
                    script = process_optional_bool("GLOBAL_MOTION", params.global_motion, script);
                    script = process_optional_int("DCT", params.dct, script);
                    script = process_optional_int("SUB_PEL", params.sub_pel, script);
                    script = process_optional_int("SUB_PEL_INTERP", params.sub_pel_interp, script);

                    // Thresholds
                    script = process_optional_int("TH_SAD1", params.th_sad1, script);
                    script = process_optional_int("TH_SAD2", params.th_sad2, script);
                    script = process_optional_int("TH_SCD1", params.th_scd1, script);
                    script = process_optional_int("TH_SCD2", params.th_scd2, script);

                    // Sharpening
                    script = process_optional_double("SHARPNESS", params.sharpness, script);
                    script = process_optional_int("S_MODE", params.s_mode, script);
                    script = process_optional_int("SL_MODE", params.sl_mode, script);
                    script = process_optional_int("SL_RAD", params.sl_rad, script);
                    script = process_optional_int("S_OVS", params.s_ovs, script);
                    script = process_optional_double("SV_THIN", params.sv_thin, script);
                    script = process_optional_int("SBB", params.sbb, script);
                    script = process_optional_int("SRCH_CLIP_PP", params.srch_clip_pp, script);
                    script = script.replace(
                        "{{QTGMC_HALVES_SEARCH}}",
                        if params.effective_srch_clip_pp() == 1 { "True" } else { "False" },
                    );
                    script = script.replace(
                        "{{QTGMC_MASK_COLS}}",
                        &params
                            .prog_sad_mask_blocks()
                            .map(|(b, o)| format!("min_cols=_pf.mvtools_mask_cols(clip.width, clip.height, {b}, {o}), "))
                            .unwrap_or_default(),
                    );
                    script = if params.prog_sad_mask_blocks().is_some() {
                        keep_block_lines("QTGMC_MASK_ANY_DEPTH", script)
                    } else {
                        remove_block("{{#QTGMC_MASK_ANY_DEPTH}}", "{{/QTGMC_MASK_ANY_DEPTH}}", script)
                    };

                    // Noise processing
                    // When noise reduction is set to QTGMC built-in, use the noise
                    // reduction model's values (which the user set in the NR panel)
                    // instead of the QTGMC model's values.
                    let nr = &pipeline.noise_reduction;
                    let (ez_denoise, ez_keep_grain) = if nr.enabled
                        && nr.method == NoiseReductionMethod::QtgmcBuiltin
                        && (nr.qtgmc_ez_denoise > 0.0 || nr.qtgmc_ez_keep_grain > 0.0)
                    {
                        (Some(nr.qtgmc_ez_denoise), Some(nr.qtgmc_ez_keep_grain))
                    } else {
                        (params.ez_denoise, params.ez_keep_grain)
                    };
                    script = process_optional_int("NOISE_PROCESS", params.noise_process, script);
                    script = process_optional_double("EZ_DENOISE", ez_denoise, script);
                    script = process_optional_double("EZ_KEEP_GRAIN", ez_keep_grain, script);
                    script = process_optional_string("NOISE_PRESET", params.noise_preset.as_deref(), script);
                    // Gate the knlmeanscl denoiser on actual availability: if it's
                    // selected but KNLMeansCL can't run here (plugin missing or no
                    // usable OpenCL device), fall back to dfttest so the job
                    // doesn't crash with a missing-namespace / CL_INVALID_VALUE
                    // error. Any other denoiser passes through unchanged.
                    let denoiser = gate_knlm_denoiser(params.denoiser.as_deref(), self.knlm_available);
                    if params.denoiser.as_deref() == Some("knlmeanscl")
                        && denoiser.as_deref() == Some("dfttest")
                    {
                        eprintln!(
                            "knlmeanscl denoiser selected but KNLMeansCL is unavailable \
                             here (plugin missing or no usable OpenCL device) — falling \
                             back to dfttest"
                        );
                    }
                    script = process_optional_string("DENOISER", denoiser.as_deref(), script);
                    script = process_optional_int("FFT_THREADS", params.fft_threads, script);
                    script = process_optional_bool("DENOISE_MC", params.denoise_mc, script);
                    script = process_optional_int("NOISE_TR", params.noise_tr, script);
                    script = process_optional_double("SIGMA", params.sigma, script);
                    script = process_optional_bool("CHROMA_NOISE", params.chroma_noise, script);
                    script = process_optional_double("SHOW_NOISE", params.show_noise, script);
                    script = process_optional_double("GRAIN_RESTORE", params.grain_restore, script);
                    script = process_optional_double("NOISE_RESTORE", params.noise_restore, script);
                    script = process_optional_string("NOISE_DEINT", params.noise_deint.as_deref(), script);
                    script = process_optional_bool("STABILIZE_NOISE", params.stabilize_noise, script);

                    // Source matching
                    script = process_optional_int("SOURCE_MATCH", params.source_match, script);
                    script = process_optional_string("MATCH_PRESET", params.match_preset.as_deref(), script);
                    script = process_optional_string("MATCH_EDI", params.match_edi.as_deref(), script);
                    script = process_optional_string("MATCH_PRESET2", params.match_preset2.as_deref(), script);
                    script = process_optional_string("MATCH_EDI2", params.match_edi2.as_deref(), script);
                    script = process_optional_int("MATCH_TR2", params.match_tr2, script);
                    script = process_optional_double("MATCH_ENHANCE", params.match_enhance, script);
                    script = process_optional_int("LOSSLESS", params.lossless, script);

                    // Advanced
                    script = process_optional_bool("BORDER", params.border, script);
                    script = process_optional_bool("PRECISE", params.precise, script);
                    script = process_optional_int("FORCE_TR", params.force_tr, script);

                    // GPU — default to OpenCL on macOS where ZNEDI3/NNEDI3
                    // lack NEON optimisations and run pure scalar C.
                    // Only auto-enable when EdiMode is compatible (unset or "nnedi3")
                    // because our eedi3m plugin lacks EEDI3CL.
                    let desired_opencl;
                    #[cfg(target_os = "macos")]
                    {
                        let edi_ok = match params.edi_mode.as_deref() {
                            None | Some("nnedi3") => true,
                            _ => false,
                        };
                        // Treat Some(false) as unset — the Dart UI serializes null
                        // as false, so only explicit Some(true) means user opted in.
                        let user_set = params.opencl.unwrap_or(false);
                        desired_opencl = if user_set {
                            Some(true)
                        } else if edi_ok {
                            Some(true)
                        } else {
                            params.opencl
                        };
                    }
                    #[cfg(not(target_os = "macos"))]
                    {
                        desired_opencl = params.opencl;
                    }
                    // Gate auto-enabled OpenCL on detected availability: if we'd
                    // enable the GPU NNEDI3CL path but no usable OpenCL device
                    // exists (headless CI, VM, remote desktop), fall back to CPU
                    // NNEDI3 so the script doesn't fail with "NNEDI3CL: Invalid
                    // Value". A user who *explicitly* enabled OpenCL overrides the
                    // probe — their choice wins (it will error if no device, by
                    // design). The Dart UI serializes an unset toggle as false, so
                    // only Some(true) counts as an explicit opt-in.
                    let user_forced_opencl = params.opencl == Some(true);
                    let opencl =
                        gate_opencl(desired_opencl, self.opencl_available, user_forced_opencl);
                    if !user_forced_opencl && desired_opencl == Some(true) && opencl == Some(false) {
                        eprintln!(
                            "OpenCL auto-enabled but no usable device detected — \
                             falling back to CPU NNEDI3 (set the OpenCL option to \
                             force it)"
                        );
                    }
                    script = process_optional_bool("OPENCL", opencl, script);
                    script = process_optional_int("DEVICE", params.device, script);
                }
                DeinterlaceMethod::Ivtc => {
                    // Derive IVTC_ORDER from tff field (TFF→1, BFF→0), falling back to ivtc_order
                    let order = match params.tff {
                        Some(true) => 1,
                        Some(false) => 0,
                        None => params.ivtc_order.unwrap_or(1),
                    };
                    script = script.replace("{{IVTC_ORDER}}", &order.to_string());

                    // Fades added after telecine (vs-jetpack's FixInterlacedFades).
                    if params.ivtc_fix_fades {
                        script = script.replace("{{#DEINT_IVTC_FIX_FADES}}", "");
                        script = script.replace("{{/DEINT_IVTC_FIX_FADES}}", "");
                        script = script.replace("{{IVTC_FADE_MODE}}", params.effective_ivtc_fade_mode());
                    } else {
                        script = remove_block("{{#DEINT_IVTC_FIX_FADES}}", "{{/DEINT_IVTC_FIX_FADES}}", script);
                    }

                    // VFM parameters
                    script = process_optional_int("IVTC_MODE", params.ivtc_mode, script);
                    script = process_optional_int("IVTC_CTHRESH", params.ivtc_cthresh, script);
                    script = process_optional_int("IVTC_MI", params.ivtc_mi, script);
                    script = process_optional_int("IVTC_BLOCK_X", params.ivtc_block_x, script);
                    script = process_optional_int("IVTC_BLOCK_Y", params.ivtc_block_y, script);

                    // VDecimate parameters
                    script = process_optional_int("IVTC_CYCLE", params.ivtc_cycle, script);
                    script = process_optional_double("IVTC_DUPTHRESH", params.ivtc_dupthresh, script);
                    script = process_optional_double("IVTC_SCTHRESH", params.ivtc_scthresh, script);
                }
                // No parameters: the block is a bare VDecimate.
                DeinterlaceMethod::SoftTelecine => {}
            }
        } else {
            script = remove_block("{{#DEINTERLACE}}", "{{/DEINTERLACE}}", script);
        }

        // ====================================================================
        // DESCRATCH PASS
        // ====================================================================
        let descratch = &pipeline.descratch;
        if descratch.enabled {
            script = script.replace("{{#DESCRATCH}}", "");
            script = script.replace("{{/DESCRATCH}}", "");

            script = process_optional_int("DESCRATCH_MINDIF", Some(descratch.mindif), script);
            script = process_optional_int("DESCRATCH_ASYM", Some(descratch.asym), script);
            script = process_optional_int("DESCRATCH_MAXGAP", Some(descratch.maxgap), script);
            script = process_optional_int("DESCRATCH_MAXWIDTH", Some(descratch.maxwidth), script);
            script = process_optional_int("DESCRATCH_MINWIDTH", Some(descratch.minwidth), script);
            script = process_optional_int("DESCRATCH_MINLEN", Some(descratch.minlen), script);
            script = process_optional_int("DESCRATCH_MAXLEN", Some(descratch.maxlen), script);
            script = process_optional_int("DESCRATCH_MAXANGLE", Some(descratch.maxangle), script);
            script = process_optional_int("DESCRATCH_BLURLEN", Some(descratch.blurlen), script);
            script = process_optional_int("DESCRATCH_KEEP", Some(descratch.keep), script);
            script = process_optional_int("DESCRATCH_BORDER", Some(descratch.border), script);
            script = process_optional_int("DESCRATCH_MODEY", Some(descratch.mode_y), script);
            script = process_optional_int("DESCRATCH_MODEU", Some(descratch.mode_u), script);
            script = process_optional_int("DESCRATCH_MODEV", Some(descratch.mode_v), script);
            script = process_optional_int("DESCRATCH_MINDIFUV", Some(descratch.mindif_uv), script);
            // 4:2:0 runs the luma on a 4:2:2 carrier with blank
            // chroma (task #29); the chroma needs its own call only when a
            // chroma mode is on.
            if descratch.mode_u != 0 || descratch.mode_v != 0 {
                script = keep_block_lines("DESCRATCH_CHROMA_MODES", script);
            } else {
                script = remove_block("{{#DESCRATCH_CHROMA_MODES}}", "{{/DESCRATCH_CHROMA_MODES}}", script);
            }
        } else {
            script = remove_block("{{#DESCRATCH}}", "{{/DESCRATCH}}", script);
        }

        // ====================================================================
        // SPOTLESS PASS
        // ====================================================================
        let spotless = &pipeline.spotless;
        if spotless.enabled {
            match pipeline.spotless.method {
                SpotLessMethod::SpotLess => {
                    script = script.replace("{{#SPOTLESS_CLASSIC}}", "");
                    script = script.replace("{{/SPOTLESS_CLASSIC}}", "");
                    script = remove_block("{{#SPOTLESS_REMOVEDIRT}}", "{{/SPOTLESS_REMOVEDIRT}}", script);
                }
                SpotLessMethod::RemoveDirt => {
                    script = remove_block("{{#SPOTLESS_CLASSIC}}", "{{/SPOTLESS_CLASSIC}}", script);
                    script = script.replace("{{#SPOTLESS_REMOVEDIRT}}", "");
                    script = script.replace("{{/SPOTLESS_REMOVEDIRT}}", "");
                    let sl = &pipeline.spotless;
                    script = script.replace("{{RD_GMTHRESHOLD}}", &sl.rd_gmthreshold.clamp(0, 255).to_string());
                    script = script.replace("{{RD_NOISE}}", &sl.rd_noise.clamp(0, 255).to_string());
                    script = script.replace("{{RD_NOISY}}", &sl.rd_noisy.clamp(0, 255).to_string());
                    script = script.replace("{{RD_DIST}}", &sl.rd_dist.clamp(0, 8).to_string());
                    script = script.replace("{{RD_POST_DENOISE}}", if sl.rd_post_denoise { "True" } else { "False" });
                }
            }
            script = script.replace("{{#SPOTLESS}}", "");
            script = script.replace("{{/SPOTLESS}}", "");

            script = process_optional_bool("SPOTLESS_CHROMA", Some(spotless.chroma), script);
            script = process_optional_bool("SPOTLESS_REC", Some(spotless.rec), script);
            script = process_optional_int("SPOTLESS_BLKSIZE", Some(spotless.blksize), script);
            script = process_optional_int("SPOTLESS_OVERLAP", Some(spotless.overlap), script);
            script = process_optional_int("SPOTLESS_PEL", Some(spotless.pel), script);
        } else {
            script = remove_block("{{#SPOTLESS}}", "{{/SPOTLESS}}", script);
        }

        // ====================================================================
        // DESCALE PASS
        // ====================================================================
        let ds = &pipeline.descale;
        if ds.enabled {
            script = script.replace("{{#DESCALE}}", "");
            script = script.replace("{{/DESCALE}}", "");
            let (inverse, forward) = ds.kernel_calls();
            script = script.replace("{{DESCALE_INVERSE}}", &inverse);
            script = script.replace("{{DESCALE_FORWARD}}", &forward);
            script = script.replace("{{DESCALE_HEIGHT}}", &ds.effective_native_height().to_string());
            script = script.replace("{{DESCALE_WIDTH}}", &ds.native_width.max(0).to_string());
            if ds.protect_detail {
                script = script.replace("{{#DESCALE_PROTECT}}", "");
                script = script.replace("{{/DESCALE_PROTECT}}", "");
                script = script.replace(
                    "{{DESCALE_THRESHOLD}}",
                    &format_double(ds.effective_detail_threshold()),
                );
            } else {
                script = remove_block("{{#DESCALE_PROTECT}}", "{{/DESCALE_PROTECT}}", script);
            }
        } else {
            script = remove_block("{{#DESCALE}}", "{{/DESCALE}}", script);
        }

        // ====================================================================
        // NOISE REDUCTION PASS
        // ====================================================================
        let nr = &pipeline.noise_reduction;
        if nr.enabled {
            // ContraSharpening brackets the denoise, so it is emitted as two blocks
            // around it rather than as a method.
            if nr.contra_sharpen {
                script = script.replace("{{#NR_POST_CONTRASHARP}}", "");
                script = script.replace("{{/NR_POST_CONTRASHARP}}", "");
                script = script.replace(
                    "{{NR_POST_CONTRASHARP_REP}}",
                    &nr.contra_sharpen_effective_rep().to_string(),
                );
            } else {
                script = remove_block("{{#NR_POST_CONTRASHARP}}", "{{/NR_POST_CONTRASHARP}}", script);
            }
            script = script.replace("{{#NOISE_REDUCTION}}", "");
            script = script.replace("{{/NOISE_REDUCTION}}", "");

            // BM3D, KNLMeans and NLMeans are removed here rather than in every
            // other method's arm below.
            if nr.method != NoiseReductionMethod::Bm3d {
                script = remove_block("{{#NR_BM3D}}", "{{/NR_BM3D}}", script);
            }
            if nr.method != NoiseReductionMethod::KnlMeans {
                script = remove_block("{{#NR_KNLM}}", "{{/NR_KNLM}}", script);
            }
            if nr.method != NoiseReductionMethod::NlMeans {
                script = remove_block("{{#NR_NLM}}", "{{/NR_NLM}}", script);
            }

            match nr.method {
                NoiseReductionMethod::Bm3d | NoiseReductionMethod::KnlMeans | NoiseReductionMethod::NlMeans => {
                    for other in [
                        "NR_SMDEGRAIN", "NR_MCTD", "NR_MCDEGRAINSHARP", "NR_CTMF",
                        "NR_FLUXSMOOTH_T", "NR_FLUXSMOOTH_ST", "NR_STPRESSO", "NR_MCLEAN",
                        "NR_TD2", "NR_DFTTEST", "NR_FFT3D", "NR_TTEMPSMOOTH",
                    ] {
                        script = remove_block(&format!("{{{{#{other}}}}}"), &format!("{{{{/{other}}}}}"), script);
                    }
                    if nr.method == NoiseReductionMethod::Bm3d {
                        let (luma, chroma) = nr.bm3d_effective_sigmas();
                        script = script.replace("{{#NR_BM3D}}", "");
                        script = script.replace("{{/NR_BM3D}}", "");
                        script = script.replace("{{NR_BM3D_SIGMA}}", &format!("{luma:.2}"));
                        script = script.replace("{{NR_BM3D_CHROMA_SIGMA}}", &format!("{chroma:.2}"));
                        script = script.replace("{{NR_BM3D_RADIUS}}", &nr.bm3d_effective_radius().to_string());
                        script = script.replace("{{NR_BM3D_FINAL}}", if nr.bm3d_final { "True" } else { "False" });
                        script = script.replace("{{NR_BM3D_PROFILE}}", nr.bm3d_effective_profile());
                    } else if nr.method == NoiseReductionMethod::NlMeans {
                        // The same arguments as KNLMeansCL (vszip's port takes
                        // its argument names and defaults), on the CPU.
                        let (h, d, a, s) = nr.knlm_effective();
                        script = script.replace("{{#NR_NLM}}", "");
                        script = script.replace("{{/NR_NLM}}", "");
                        script = script.replace("{{NR_NLM_H}}", &format!("{h:.2}"));
                        script = script.replace("{{NR_NLM_D}}", &d.to_string());
                        script = script.replace("{{NR_NLM_A}}", &a.to_string());
                        script = script.replace("{{NR_NLM_S}}", &s.to_string());
                        script = script.replace("{{NR_NLM_CHROMA}}", if nr.knlm_chroma { "True" } else { "False" });
                    } else {
                        let (h, d, a, s) = nr.knlm_effective();
                        // ensure_methods_ready has already refused a job without one.
                        let device = self.knlm.as_deref().unwrap_or("gpu");
                        script = script.replace("{{#NR_KNLM}}", "");
                        script = script.replace("{{/NR_KNLM}}", "");
                        script = script.replace("{{NR_KNLM_H}}", &format!("{h:.2}"));
                        script = script.replace("{{NR_KNLM_D}}", &d.to_string());
                        script = script.replace("{{NR_KNLM_A}}", &a.to_string());
                        script = script.replace("{{NR_KNLM_S}}", &s.to_string());
                        script = script.replace("{{NR_KNLM_CHROMA}}", if nr.knlm_chroma { "True" } else { "False" });
                        script = script.replace("{{NR_KNLM_DEVICE}}", device);
                    }
                }
                NoiseReductionMethod::SmDegrain => {
                    script = script.replace("{{#NR_SMDEGRAIN}}", "");
                    script = script.replace("{{/NR_SMDEGRAIN}}", "");
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);

                    script = process_optional_int("NR_TR", Some(nr.sm_degrain_tr), script);
                    script = process_optional_int("NR_TH_SAD", Some(nr.sm_degrain_th_sad), script);
                    script = process_optional_int("NR_TH_SADC", if nr.sm_degrain_th_sadc != nr.sm_degrain_th_sad { Some(nr.sm_degrain_th_sadc) } else { None }, script);
                    script = process_optional_bool("NR_REFINE_MOTION", Some(nr.sm_degrain_refine), script);
                    script = process_optional_int("NR_PREFILTER", if nr.sm_degrain_prefilter != 2 { Some(nr.sm_degrain_prefilter) } else { None }, script);
                    // havsfunc's own default (400) is left out, so a job that
                    // doesn't raise it keeps its script byte for byte.
                    script = process_optional_int("NR_TH_SCD1", if nr.sm_degrain_th_scd1 != 400 { Some(nr.sm_degrain_th_scd1.clamp(1, 1_000_000)) } else { None }, script);
                    script = process_optional_bool("NR_CONTRASHARP", None, script); // Not in current model
                }
                NoiseReductionMethod::McTemporalDenoise => {
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = script.replace("{{#NR_MCTD}}", "");
                    script = script.replace("{{/NR_MCTD}}", "");
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);

                    script = process_optional_string("NR_SETTINGS", Some(&nr.mc_temporal_profile), script);
                    // `post` (FFT3D after the denoise) only when asked for: 0
                    // leaves the call as havsfunc's default (task #141).
                    let post = if nr.mc_temporal_post.is_finite() && nr.mc_temporal_post > 0.0 {
                        Some(nr.mc_temporal_post.min(16.0))
                    } else {
                        None
                    };
                    script = process_optional_double("NR_POST", post, script);
                    script = process_optional_int("NR_RADIUS", Some(nr.mc_temporal_radius), script);
                }
                NoiseReductionMethod::McDegrainSharp => {
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = script.replace("{{#NR_MCDEGRAINSHARP}}", "");
                    script = script.replace("{{/NR_MCDEGRAINSHARP}}", "");
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);

                    // The blur/sharpen references must cover the same planes the
                    // degrain does, so both derive from one selector.
                    script = script.replace("{{NR_MCDS_PLANES}}", &nr.mcds_planes_literal());
                    script = script.replace("{{NR_MCDS_PLANE}}", &nr.mcds_plane.to_string());
                    script = script.replace(
                        "{{NR_MCDS_BLUR_SIGMA}}",
                        &format_double(nr.mcds_blur_sigma()),
                    );
                    script = script.replace(
                        "{{NR_MCDS_SHARP_SIGMA}}",
                        &format_double(nr.mcds_sharp_sigma()),
                    );
                    script = script.replace("{{NR_MCDS_TH_SAD}}", &nr.mcds_th_sad.to_string());
                    script = script.replace(
                        "{{NR_MCDS_SEARCH_CLIP}}",
                        if nr.mcds_blur_search { "_mcds_blurred" } else { "clip" },
                    );

                    // mvtools has a separate function per frame count.
                    for n in 1..=3 {
                        let block = format!("NR_MCDS_DEGRAIN{}", n);
                        let open = format!("{{{{#{}}}}}", block);
                        let close = format!("{{{{/{}}}}}", block);
                        if n == nr.mcds_effective_frames() {
                            script = script.replace(&open, "");
                            script = script.replace(&close, "");
                        } else {
                            script = remove_block(&open, &close, script);
                        }
                    }
                }
                NoiseReductionMethod::DfTtest => {
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);
                    script = script.replace("{{#NR_DFTTEST}}", "");
                    script = script.replace("{{/NR_DFTTEST}}", "");

                    script = script.replace(
                        "{{NR_DFTTEST_SIGMA}}",
                        &format_double(nr.dfttest_sigma),
                    );
                    // Forced odd, so the temporal window stays centred on the
                    // current frame.
                    script = script.replace(
                        "{{NR_DFTTEST_TBSIZE}}",
                        &nr.dfttest_effective_tbsize().to_string(),
                    );
                    script = script.replace(
                        "{{NR_DFTTEST_SBSIZE}}",
                        &nr.dfttest_sbsize.to_string(),
                    );
                }
                NoiseReductionMethod::Fft3dFilter => {
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);
                    script = script.replace("{{#NR_FFT3D}}", "");
                    script = script.replace("{{/NR_FFT3D}}", "");

                    script = script.replace(
                        "{{NR_FFT3D_SIGMA}}",
                        &format_double(nr.fft3d_sigma),
                    );
                    script = script.replace(
                        "{{NR_FFT3D_BT}}",
                        &nr.fft3d_effective_bt().to_string(),
                    );
                    // Omitted at 0 so the plugin's own default applies rather
                    // than an explicit no-op argument.
                    script = process_optional_double(
                        "NR_FFT3D_SHARPEN",
                        if nr.fft3d_sharpen > 0.0 { Some(nr.fft3d_sharpen) } else { None },
                        script,
                    );
                }
                NoiseReductionMethod::TTempSmooth => {
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = script.replace("{{#NR_TTEMPSMOOTH}}", "");
                    script = script.replace("{{/NR_TTEMPSMOOTH}}", "");

                    script = script.replace(
                        "{{NR_TTEMP_MAXR}}",
                        &nr.ttemp_effective_maxr().to_string(),
                    );
                    script = script.replace(
                        "{{NR_TTEMP_THRESH}}",
                        &nr.ttemp_effective_thresh().to_string(),
                    );
                    // Held below thresh: equal or greater is accepted by the
                    // plugin but silently disables its motion protection.
                    script = script.replace(
                        "{{NR_TTEMP_MDIFF}}",
                        &nr.ttemp_effective_mdiff().to_string(),
                    );
                    script = script.replace(
                        "{{NR_TTEMP_STRENGTH}}",
                        &nr.ttemp_strength.to_string(),
                    );
                }
                NoiseReductionMethod::FluxSmoothT | NoiseReductionMethod::FluxSmoothSt => {
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);

                    let spatial = nr.method == NoiseReductionMethod::FluxSmoothSt;
                    let (keep, drop) = if spatial {
                        ("NR_FLUXSMOOTH_ST", "NR_FLUXSMOOTH_T")
                    } else {
                        ("NR_FLUXSMOOTH_T", "NR_FLUXSMOOTH_ST")
                    };
                    script = script.replace(&format!("{{{{#{}}}}}", keep), "");
                    script = script.replace(&format!("{{{{/{}}}}}", keep), "");
                    script = remove_block(
                        &format!("{{{{#{}}}}}", drop),
                        &format!("{{{{/{}}}}}", drop),
                        script,
                    );

                    script = script.replace(
                        "{{NR_FLUX_TEMPORAL}}",
                        &nr.flux_effective_temporal().to_string(),
                    );
                    script = script.replace(
                        "{{NR_FLUX_SPATIAL}}",
                        &nr.flux_effective_spatial().to_string(),
                    );
                }
                NoiseReductionMethod::StPresso => {
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = script.replace("{{#NR_STPRESSO}}", "");
                    script = script.replace("{{/NR_STPRESSO}}", "");

                    script = script.replace("{{NR_STPRESSO_LIMIT}}", &nr.stpresso_limit.to_string());
                    script = script.replace("{{NR_STPRESSO_BIAS}}", &nr.stpresso_bias.to_string());
                    script = script.replace("{{NR_STPRESSO_TTHR}}", &nr.stpresso_tthr.to_string());
                }
                NoiseReductionMethod::MClean => {
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = script.replace("{{#NR_MCLEAN}}", "");
                    script = script.replace("{{/NR_MCLEAN}}", "");
                    script = script.replace("{{NR_MCLEAN_THSAD}}", &nr.mclean_thsad.clamp(0, 10000).to_string());
                    script = script.replace("{{NR_MCLEAN_CHROMA}}", if nr.mclean_chroma { "True" } else { "False" });
                    script = script.replace("{{NR_MCLEAN_SHARP}}", &nr.mclean_sharp.clamp(0, 24).to_string());
                    script = script.replace("{{NR_MCLEAN_RN}}", &nr.mclean_rn.clamp(0, 20).to_string());
                    script = script.replace("{{NR_MCLEAN_STRENGTH}}", &nr.mclean_strength.clamp(0, 20).to_string());
                }
                NoiseReductionMethod::TemporalDegrain2 => {
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = script.replace("{{#NR_TD2}}", "");
                    script = script.replace("{{/NR_TD2}}", "");
                    script = script.replace("{{NR_TD2_TR}}", &nr.td2_degrain_tr.clamp(1, 3).to_string());
                    script = script.replace("{{NR_TD2_GRAIN_LEVEL}}", &nr.td2_grain_level.clamp(-2, 3).to_string());
                    // 4 and 5 abort the process rather than raising; the
                    // module clamps too, but never send them.
                    script = script.replace("{{NR_TD2_POST_FFT}}", &nr.td2_post_fft.clamp(0, 3).to_string());
                    script = script.replace("{{NR_TD2_POST_SIGMA}}", &format_double(nr.td2_post_sigma.clamp(0.0, 16.0)));
                    script = script.replace("{{NR_TD2_POST_MIX}}", &nr.td2_post_mix.clamp(0, 100).to_string());
                    script = script.replace("{{NR_TD2_CHROMA_MOTION}}", if nr.td2_chroma_motion { "True" } else { "False" });
                }
                NoiseReductionMethod::Ctmf => {
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);
                    script = script.replace("{{#NR_CTMF}}", "");
                    script = script.replace("{{/NR_CTMF}}", "");

                    script = script.replace(
                        "{{NR_CTMF_RADIUS}}",
                        &nr.ctmf_effective_radius().to_string(),
                    );
                    script = script.replace("{{NR_CTMF_PLANES}}", nr.ctmf_planes_literal());
                    script = script.replace("{{NR_CTMF_OPT}}", &ctmf_opt().to_string());
                }
                NoiseReductionMethod::QtgmcBuiltin => {
                    // QTGMC built-in denoising is handled in the QTGMC pass itself
                    script = remove_block("{{#NR_SMDEGRAIN}}", "{{/NR_SMDEGRAIN}}", script);
                    script = remove_block("{{#NR_MCTD}}", "{{/NR_MCTD}}", script);
                    script = remove_block("{{#NR_MCDEGRAINSHARP}}", "{{/NR_MCDEGRAINSHARP}}", script);
                    script = remove_block("{{#NR_CTMF}}", "{{/NR_CTMF}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_T}}", "{{/NR_FLUXSMOOTH_T}}", script);
                    script = remove_block("{{#NR_FLUXSMOOTH_ST}}", "{{/NR_FLUXSMOOTH_ST}}", script);
                    script = remove_block("{{#NR_STPRESSO}}", "{{/NR_STPRESSO}}", script);
                    script = remove_block("{{#NR_MCLEAN}}", "{{/NR_MCLEAN}}", script);
                    script = remove_block("{{#NR_TD2}}", "{{/NR_TD2}}", script);
                    script = remove_block("{{#NR_DFTTEST}}", "{{/NR_DFTTEST}}", script);
                    script = remove_block("{{#NR_FFT3D}}", "{{/NR_FFT3D}}", script);
                    script = remove_block("{{#NR_TTEMPSMOOTH}}", "{{/NR_TTEMPSMOOTH}}", script);
                }
            }
        } else {
            script = remove_block("{{#NOISE_REDUCTION}}", "{{/NOISE_REDUCTION}}", script);
        }

        // ====================================================================
        // EDGE REPAIR / GHOST REMOVAL PASSES
        // ====================================================================
        let er = &pipeline.edge_repair;
        if er.has_effect() {
            script = script.replace("{{#EDGE_REPAIR}}", "");
            script = script.replace("{{/EDGE_REPAIR}}", "");
            script = script.replace("{{ER_LEFT}}", &EdgeRepairParameters::even(er.left).to_string());
            script = script.replace("{{ER_RIGHT}}", &EdgeRepairParameters::even(er.right).to_string());
            script = script.replace("{{ER_TOP}}", &EdgeRepairParameters::even(er.top).to_string());
            script = script.replace("{{ER_BOTTOM}}", &EdgeRepairParameters::even(er.bottom).to_string());
            script = script.replace("{{ER_MODE}}", er.effective_mode());
        } else {
            script = remove_block("{{#EDGE_REPAIR}}", "{{/EDGE_REPAIR}}", script);
        }

        let gr = &pipeline.ghost_removal;
        if gr.has_effect() {
            let (modes, shifts, intensities) = gr.literals();
            script = script.replace("{{#GHOST_REMOVAL}}", "");
            script = script.replace("{{/GHOST_REMOVAL}}", "");
            script = script.replace("{{LG_MODE}}", &modes);
            script = script.replace("{{LG_SHIFT}}", &shifts);
            script = script.replace("{{LG_INTENSITY}}", &intensities);
        } else {
            script = remove_block("{{#GHOST_REMOVAL}}", "{{/GHOST_REMOVAL}}", script);
        }

        // ====================================================================
        // DEFLICKER PASS
        // ====================================================================
        let dfl = &pipeline.deflicker;
        if dfl.enabled {
            script = script.replace("{{#DEFLICKER}}", "");
            script = script.replace("{{/DEFLICKER}}", "");
            match dfl.method {
                DeflickerMethod::Global => {
                    script = script.replace("{{#DEFLICKER_GLOBAL}}", "");
                    script = script.replace("{{/DEFLICKER_GLOBAL}}", "");
                    script = remove_block("{{#DEFLICKER_LOCAL}}", "{{/DEFLICKER_LOCAL}}", script);
                    script = script.replace("{{DEFLICKER_STRENGTH}}", &format_double(dfl.strength.clamp(0.0, 1.0)));
                    script = script.replace("{{DEFLICKER_WINDOW}}", &dfl.effective_window().to_string());
                }
                DeflickerMethod::Local => {
                    script = remove_block("{{#DEFLICKER_GLOBAL}}", "{{/DEFLICKER_GLOBAL}}", script);
                    script = script.replace("{{#DEFLICKER_LOCAL}}", "");
                    script = script.replace("{{/DEFLICKER_LOCAL}}", "");
                    script = script.replace("{{DEFLICKER_LOCAL_STRENGTH}}", &dfl.effective_local_strength().to_string());
                    script = script.replace("{{DEFLICKER_AGGRESSIVE}}", if dfl.aggressive { "True" } else { "False" });
                }
            }
        } else {
            script = remove_block("{{#DEFLICKER}}", "{{/DEFLICKER}}", script);
        }

        // ====================================================================
        // CHROMA DENOISE PASS (CCD)
        // ====================================================================
        let chroma_denoise = &pipeline.chroma_denoise;
        if chroma_denoise.enabled {
            script = script.replace("{{#CHROMA_DENOISE}}", "");
            script = script.replace("{{/CHROMA_DENOISE}}", "");

            // One method runs; the other block is removed entirely rather than
            // left with unsubstituted placeholders.
            match chroma_denoise.method {
                ChromaDenoiseMethod::Ccd => {
                    script = script.replace("{{#CHROMA_DENOISE_CCD}}", "");
                    script = script.replace("{{/CHROMA_DENOISE_CCD}}", "");
                    script = remove_block(
                        "{{#CHROMA_DENOISE_CNR4}}",
                        "{{/CHROMA_DENOISE_CNR4}}",
                        script,
                    );
                }
                ChromaDenoiseMethod::Cnr4 => {
                    script = remove_block(
                        "{{#CHROMA_DENOISE_CCD}}",
                        "{{/CHROMA_DENOISE_CCD}}",
                        script,
                    );
                    script = script.replace("{{#CHROMA_DENOISE_CNR4}}", "");
                    script = script.replace("{{/CHROMA_DENOISE_CNR4}}", "");
                    script = script
                        .replace("{{CNR4_SENSE}}", &chroma_denoise.cnr4_sense_literal());
                    script = script
                        .replace("{{CNR4_STRENGTH}}", &chroma_denoise.cnr4_strength_literal());
                    script = script.replace(
                        "{{CNR4_RADIUS}}",
                        &chroma_denoise.effective_cnr4_radius().to_string(),
                    );
                    script = script
                        .replace("{{CNR4_TMODE}}", &chroma_denoise.cnr4_tmode.clamp(0, 3).to_string());
                    script = script
                        .replace("{{CNR4_WMODE}}", &chroma_denoise.cnr4_wmode.clamp(0, 2).to_string());
                }
            }

            script = script.replace("{{CCD_THRESHOLD}}", &format_double(chroma_denoise.threshold));
            script = script.replace(
                "{{CCD_TEMPORAL_RADIUS}}",
                &chroma_denoise.temporal_radius.to_string(),
            );
            script = script.replace("{{CCD_POINTS}}", &chroma_denoise.points_literal());

            // An explicit scale wins; otherwise derive it from the frame height
            // at runtime, which is the only place the height is known.
            if let Some(scale) = chroma_denoise.scale {
                script = remove_block("{{#CCD_SCALE_AUTO}}", "{{/CCD_SCALE_AUTO}}", script);
                script = script.replace("{{#CCD_SCALE_EXPLICIT}}", "");
                script = script.replace("{{/CCD_SCALE_EXPLICIT}}", "");
                script = script.replace("{{CCD_SCALE}}", &format_double(scale));
            } else {
                script = script.replace("{{#CCD_SCALE_AUTO}}", "");
                script = script.replace("{{/CCD_SCALE_AUTO}}", "");
                script = remove_block("{{#CCD_SCALE_EXPLICIT}}", "{{/CCD_SCALE_EXPLICIT}}", script);
                script = script.replace(
                    "{{CCD_REFERENCE_HEIGHT}}",
                    &CCD_REFERENCE_HEIGHT.to_string(),
                );
            }
        } else {
            script = remove_block("{{#CHROMA_DENOISE}}", "{{/CHROMA_DENOISE}}", script);
        }

        // ====================================================================
        // DEHALO PASS
        // ====================================================================
        let dehalo = &pipeline.dehalo;
        if dehalo.enabled {
            script = script.replace("{{#DEHALO}}", "");
            script = script.replace("{{/DEHALO}}", "");

            // Exactly one method block survives; the rest are removed. Listing
            // every block per arm is what the other passes do, but with seven
            // methods it stops being readable — so keep the block the method
            // selects and drop the others by difference.
            const DEHALO_BLOCKS: [&str; 8] = [
                "DEHALO_DEHALO_ALPHA",
                "DEHALO_FINE_DEHALO",
                "DEHALO_FINE_DEHALO2",
                "DEHALO_YAHR",
                "DEHALO_EDGE_CLEANER",
                "DEHALO_VINVERSE",
                "DEHALO_HQDERING",
                "DEHALO_VINE",
            ];

            let selected = match dehalo.method {
                DehaloMethod::DehaloAlpha => "DEHALO_DEHALO_ALPHA",
                DehaloMethod::FineDehalo => "DEHALO_FINE_DEHALO",
                DehaloMethod::FineDehalo2 => "DEHALO_FINE_DEHALO2",
                DehaloMethod::Yahr => "DEHALO_YAHR",
                DehaloMethod::EdgeCleaner => "DEHALO_EDGE_CLEANER",
                // Both Vinverse variants share one block; only the function
                // name differs.
                DehaloMethod::Vinverse | DehaloMethod::Vinverse2 => "DEHALO_VINVERSE",
                DehaloMethod::HqDeringmod => "DEHALO_HQDERING",
                DehaloMethod::Vine => "DEHALO_VINE",
            };

            for block in DEHALO_BLOCKS {
                let open = format!("{{{{#{}}}}}", block);
                let close = format!("{{{{/{}}}}}", block);
                if block == selected {
                    script = script.replace(&open, "");
                    script = script.replace(&close, "");
                } else {
                    script = remove_block(&open, &close, script);
                }
            }

            match dehalo.method {
                DehaloMethod::DehaloAlpha => {
                    script = process_optional_int("DEHALO_LOWSENS", dehalo.low_sens, script);
                    script = process_optional_int("DEHALO_HIGHSENS", dehalo.high_sens, script);
                    script = process_optional_double("DEHALO_SS", dehalo.super_sample, script);
                }
                DehaloMethod::FineDehalo => {
                    script = process_optional_int("DEHALO_LOW_THRESHOLD", Some(dehalo.low_threshold), script);
                    script = process_optional_int("DEHALO_HIGH_THRESHOLD", Some(dehalo.high_threshold), script);
                    script = process_optional_int("DEHALO_THLIMI", dehalo.limit_low, script);
                    script = process_optional_int("DEHALO_THLIMA", dehalo.limit_high, script);
                    script = process_optional_double("DEHALO_CONTRA", dehalo.contra, script);
                    script = process_optional_bool("DEHALO_EXCL", dehalo.exclude_close_edges, script);
                    script = process_optional_double("DEHALO_EDGEPROC", dehalo.edge_proc, script);
                }
                DehaloMethod::FineDehalo2 => {}
                DehaloMethod::Yahr => {
                    script = process_optional_int("DEHALO_YAHR_BLUR", Some(dehalo.yahr_blur), script);
                    script = process_optional_int("DEHALO_YAHR_DEPTH", Some(dehalo.yahr_depth), script);
                }
                DehaloMethod::EdgeCleaner => {
                    script = process_optional_int("DEHALO_EDGE_STRENGTH", dehalo.edge_strength, script);
                    script = process_optional_bool("DEHALO_EDGE_REPAIR", dehalo.edge_repair, script);
                    script = process_optional_int("DEHALO_EDGE_RMODE", dehalo.edge_repair_mode, script);
                    script = process_optional_int("DEHALO_EDGE_SMODE", dehalo.edge_small_mode, script);
                    script = process_optional_bool("DEHALO_EDGE_HOT", dehalo.edge_hot_pixels, script);
                }
                DehaloMethod::Vinverse | DehaloMethod::Vinverse2 => {
                    script = script.replace("{{DEHALO_VINVERSE_FN}}", dehalo.method.as_str());
                    script = process_optional_double("DEHALO_VINVERSE_SSTR", dehalo.vinverse_strength, script);
                    script = process_optional_int("DEHALO_VINVERSE_AMNT", dehalo.vinverse_amount, script);
                    script = process_optional_bool("DEHALO_VINVERSE_CHROMA", dehalo.vinverse_chroma, script);
                }
                DehaloMethod::HqDeringmod => {
                    script = process_optional_int("DEHALO_DERING_MRAD", dehalo.dering_mrad, script);
                    script = process_optional_int("DEHALO_DERING_MSMOOTH", dehalo.dering_msmooth, script);
                    script = process_optional_int("DEHALO_DERING_MTHR", dehalo.dering_mthr, script);
                    script = process_optional_double("DEHALO_DERING_THR", dehalo.dering_thr, script);
                    script = process_optional_double("DEHALO_DERING_DARKTHR", dehalo.dering_darkthr, script);
                }
                DehaloMethod::Vine => {
                    let (strength, sharp, sigma) = dehalo.vine_effective();
                    script = script.replace("{{DEHALO_VINE_STRENGTH}}", &format!("{strength:.3}"));
                    script = script.replace("{{DEHALO_VINE_SHARP}}", &format!("{sharp:.3}"));
                    script = script.replace("{{DEHALO_VINE_SIGMA}}", &format!("{sigma:.3}"));
                }
            }

            // Radius and strength are shared by DeHalo_alpha and FineDehalo only.
            if dehalo.method.uses_halo_radius() {
                script = process_optional_double("DEHALO_RX", Some(dehalo.rx), script);
                script = process_optional_double("DEHALO_RY", Some(dehalo.ry), script);
                script = process_optional_double("DEHALO_DARKSTR", Some(dehalo.dark_str), script);
                script = process_optional_double("DEHALO_BRIGHTSTR", Some(dehalo.bright_str), script);
            }
        } else {
            script = remove_block("{{#DEHALO}}", "{{/DEHALO}}", script);
        }

        // ====================================================================
        // DEBLOCK PASS
        // ====================================================================
        let deblock = &pipeline.deblock;
        if deblock.enabled {
            script = script.replace("{{#DEBLOCK}}", "");
            script = script.replace("{{/DEBLOCK}}", "");

            match deblock.method {
                DeblockMethod::Mpeg2Stinx => {
                    for other in ["DEBLOCK_QED", "DEBLOCK_SIMPLE", "DEBLOCK_DCTFILTER"] {
                        script = remove_block(&format!("{{{{#{other}}}}}"), &format!("{{{{/{other}}}}}"), script);
                    }
                    script = script.replace("{{#DEBLOCK_MPEG2STINX}}", "");
                    script = script.replace("{{/DEBLOCK_MPEG2STINX}}", "");
                    // The field order the frames were ENCODED with: the
                    // deinterlace pass's (IVTC) when it runs, else what was
                    // detected, else top field first (DVD's usual order;
                    // also Soft Telecine, which is never marked).
                    let tff = Self::field_based_for(job, pipeline).map_or(true, |fb| fb == 2);
                    script = script.replace("{{DEBLOCK_STINX_TFF}}", if tff { "True" } else { "False" });
                }
                DeblockMethod::DeblockQed => {
                    script = remove_block("{{#DEBLOCK_MPEG2STINX}}", "{{/DEBLOCK_MPEG2STINX}}", script);
                    script = script.replace("{{#DEBLOCK_QED}}", "");
                    script = script.replace("{{/DEBLOCK_QED}}", "");
                    script = remove_block("{{#DEBLOCK_SIMPLE}}", "{{/DEBLOCK_SIMPLE}}", script);
                    script = remove_block("{{#DEBLOCK_DCTFILTER}}", "{{/DEBLOCK_DCTFILTER}}", script);

                    script = process_optional_int("DEBLOCK_QUANT1", Some(deblock.quant1), script);
                    script = process_optional_int("DEBLOCK_QUANT2", Some(deblock.quant2), script);
                    script = process_optional_int("DEBLOCK_AOFFSET1", Some(deblock.a_offset1), script);
                    script = process_optional_int("DEBLOCK_AOFFSET2", Some(deblock.a_offset2), script);
                }
                DeblockMethod::Deblock => {
                    script = remove_block("{{#DEBLOCK_MPEG2STINX}}", "{{/DEBLOCK_MPEG2STINX}}", script);
                    script = remove_block("{{#DEBLOCK_QED}}", "{{/DEBLOCK_QED}}", script);
                    script = script.replace("{{#DEBLOCK_SIMPLE}}", "");
                    script = script.replace("{{/DEBLOCK_SIMPLE}}", "");
                    script = remove_block("{{#DEBLOCK_DCTFILTER}}", "{{/DEBLOCK_DCTFILTER}}", script);

                    script = process_optional_int("DEBLOCK_QUANT1", Some(deblock.quant1), script);
                }
                DeblockMethod::DctFilter => {
                    script = remove_block("{{#DEBLOCK_MPEG2STINX}}", "{{/DEBLOCK_MPEG2STINX}}", script);
                    script = remove_block("{{#DEBLOCK_QED}}", "{{/DEBLOCK_QED}}", script);
                    script = remove_block("{{#DEBLOCK_SIMPLE}}", "{{/DEBLOCK_SIMPLE}}", script);
                    script = script.replace("{{#DEBLOCK_DCTFILTER}}", "");
                    script = script.replace("{{/DEBLOCK_DCTFILTER}}", "");

                    script = script.replace(
                        "{{DEBLOCK_DCT_FACTORS}}",
                        &deblock.dct_factors_literal(),
                    );
                    script = script.replace(
                        "{{DEBLOCK_DCT_PLANES}}",
                        deblock.dct_planes_literal(),
                    );
                }
            }
        } else {
            script = remove_block("{{#DEBLOCK}}", "{{/DEBLOCK}}", script);
        }

        // ====================================================================
        // DEBAND PASS (f3kdb)
        // ====================================================================
        let deband = &pipeline.deband;
        if deband.enabled {
            script = script.replace("{{#DEBAND}}", "");
            script = script.replace("{{/DEBAND}}", "");

            script = process_optional_int("DEBAND_RANGE", Some(deband.range), script);
            script = process_optional_int("DEBAND_Y", Some(deband.y), script);
            script = process_optional_int("DEBAND_CB", Some(deband.cb), script);
            script = process_optional_int("DEBAND_CR", Some(deband.cr), script);
            script = process_optional_int("DEBAND_GRAINY", Some(deband.grain_y), script);
            script = process_optional_int("DEBAND_GRAINC", Some(deband.grain_c), script);
            script = process_optional_bool("DEBAND_DYNAMIC_GRAIN", Some(deband.dynamic_grain), script);
            script = process_optional_int("DEBAND_OUTPUT_DEPTH", Some(deband.output_depth), script);
        } else {
            script = remove_block("{{#DEBAND}}", "{{/DEBAND}}", script);
        }

        // ====================================================================
        // ANTI-ALIASING PASS
        // ====================================================================
        let anti_alias = &pipeline.anti_alias;
        if anti_alias.enabled {
            script = script.replace("{{#ANTI_ALIAS}}", "");
            script = script.replace("{{/ANTI_ALIAS}}", "");

            // znedi3's double-rate mode REQUIRES the _FieldBased property and
            // fails the job with "znedi3: _FieldBased" without it — measured
            // against the bundled plugin, field=3 errors when it is absent and
            // is fine at either 0 or 2. havsfunc's daa uses field=3, and the
            // property is only set upstream when a field order is known, so an
            // ordinary source with none killed the pass on the x86 bundles.
            //
            // Always mark the clip rather than depending on an upstream pass:
            // 0 once deinterlacing has run (its output is progressive) or when
            // nothing was detected, the detected order otherwise. Uses its own
            // placeholder rather than {{FIELD_BASED}} so it does not depend on
            // the outer substitution having run first.
            //
            // Inside the per-field wrapper (issue #330) each clip is one parity
            // of fields, which is progressive: 0.
            let aa_field_based = if pipeline.deinterlace.enabled
                || Self::per_field_tff(job, pipeline, PerFieldPass::AntiAlias).is_some()
            {
                0
            } else {
                Self::field_based_for(job, pipeline).unwrap_or(0)
            };
            script = script.replace("{{AA_FIELD_BASED_VALUE}}", &aa_field_based.to_string());

            match anti_alias.method {
                AntiAliasMethod::Daa => {
                    script = script.replace("{{#AA_DAA}}", "");
                    script = script.replace("{{/AA_DAA}}", "");
                    script = remove_block("{{#AA_SANTIAG}}", "{{/AA_SANTIAG}}", script);
                    script = remove_block("{{#AA_SANGNOM}}", "{{/AA_SANGNOM}}", script);
                }
                AntiAliasMethod::SangNom => {
                    script = remove_block("{{#AA_DAA}}", "{{/AA_DAA}}", script);
                    script = remove_block("{{#AA_SANTIAG}}", "{{/AA_SANTIAG}}", script);
                    script = script.replace("{{#AA_SANGNOM}}", "");
                    script = script.replace("{{/AA_SANGNOM}}", "");
                    script = script.replace("{{AA_SANGNOM_AA}}", &anti_alias.effective_sangnom_aa().to_string());
                }
                AntiAliasMethod::Santiag => {
                    script = remove_block("{{#AA_DAA}}", "{{/AA_DAA}}", script);
                    script = remove_block("{{#AA_SANGNOM}}", "{{/AA_SANGNOM}}", script);
                    script = script.replace("{{#AA_SANTIAG}}", "");
                    script = script.replace("{{/AA_SANTIAG}}", "");

                    script = script.replace("{{AA_STRH}}", &anti_alias.effective_strh().to_string());
                    script = script.replace("{{AA_STRV}}", &anti_alias.effective_strv().to_string());
                    // Restricted to what the bundle actually ships.
                    script = script.replace("{{AA_TYPE}}", anti_alias.effective_santiag_type());
                }
            }
        } else {
            script = remove_block("{{#ANTI_ALIAS}}", "{{/ANTI_ALIAS}}", script);
        }

        // ====================================================================
        // STABILIZE PASS
        // ====================================================================
        let stabilize = &pipeline.stabilize;
        if stabilize.is_active() {
            script = script.replace("{{#STABILIZE}}", "");
            script = script.replace("{{/STABILIZE}}", "");

            // Weave (havsfunc Stab). Its inner tags go with their whole lines,
            // so a weave-only pass — every pipeline saved before pitch
            // correction existed — gets the block it always got.
            if stabilize.weave_active() {
                script = keep_block_lines("STAB_WEAVE", script);
                script = script.replace("{{STAB_DXMAX}}", &stabilize.effective_dxmax().to_string());
                script = script.replace("{{STAB_DYMAX}}", &stabilize.effective_dymax().to_string());
                script = script.replace("{{STAB_MIRROR}}", &stabilize.effective_mirror().to_string());
            } else {
                script = remove_block("{{#STAB_WEAVE}}", "{{/STAB_WEAVE}}", script);
            }

            // Pitch (issue #150). File mode only reaches the script with a
            // validated file (see stabilize_context, which errors otherwise).
            let pitch_mode = match (stabilize.pitch_mode, &stab_ctx.factors_path) {
                (PitchMode::File, None) => PitchMode::Off,
                (m, _) if stabilize.pitch_active() => m,
                _ => PitchMode::Off,
            };
            if pitch_mode != PitchMode::Off {
                script = keep_block_lines("STAB_PITCH", script);
                // Not deinterlaced but marked field-based: a vertical resample
                // would mix the two fields, so treat the clip as progressive
                // (film scans are) from here on.
                if Self::still_interlaced_tff(job, pipeline).is_some() {
                    script = keep_block_lines("STAB_CLEAR_FIELD_BASED", script);
                } else {
                    script = remove_block("{{#STAB_CLEAR_FIELD_BASED}}", "{{/STAB_CLEAR_FIELD_BASED}}", script);
                }
                let py_bool = |b: bool| if b { "True" } else { "False" };
                let factors = stab_ctx.factors_path.as_ref().map(|p| p.to_string_lossy().to_string());
                if factors.is_some() {
                    script = keep_block_lines("STAB_FACTORS_PATH", script);
                    script = script.replace("{{STAB_FACTORS_PATH}}", factors.as_deref().unwrap_or(""));
                } else {
                    script = remove_block("{{#STAB_FACTORS_PATH}}", "{{/STAB_FACTORS_PATH}}", script);
                }
                let (rate_num, rate_den) = pipeline.rate_before_stabilize();
                script = script.replace("{{STAB_PITCH_MODE}}", pitch_mode.script_value());
                script = script.replace("{{STAB_FRAME_OFFSET}}", &stab_ctx.frame_offset.to_string());
                script = script.replace("{{STAB_RATE_NUM}}", &rate_num.to_string());
                script = script.replace("{{STAB_RATE_DEN}}", &rate_den.to_string());
                script = script.replace("{{STAB_INVERT}}", py_bool(stabilize.invert_factors));
                script = script.replace("{{STAB_MAX_DEVIATION}}", &format_double(stabilize.effective_max_deviation()));
                script = script.replace("{{STAB_RADIUS}}", &stabilize.effective_smoothing_radius().to_string());
                script = script.replace("{{STAB_BLACK}}", py_bool(stabilize.pitch_edge_fill == EdgeFill::Black));
            } else {
                script = remove_block("{{#STAB_PITCH}}", "{{/STAB_PITCH}}", script);
            }
        } else {
            script = remove_block("{{#STABILIZE}}", "{{/STABILIZE}}", script);
        }

        // ====================================================================
        // FILM GRAIN PASS
        // ====================================================================
        let grain = &pipeline.grain;
        if grain.has_effect() {
            script = script.replace("{{#GRAIN}}", "");
            script = script.replace("{{/GRAIN}}", "");

            match grain.method {
                GrainMethod::AddGrain => {
                    script = script.replace("{{#GRAIN_ADD}}", "");
                    script = script.replace("{{/GRAIN_ADD}}", "");
                    script = remove_block("{{#GRAIN_FACTORY3}}", "{{/GRAIN_FACTORY3}}", script);

                    script = script.replace("{{GRAIN_VAR}}", &format_double(grain.var));
                    script = script.replace("{{GRAIN_UVAR}}", &format_double(grain.uvar));
                    // Capped below 1.0, which the plugin accepts but which wraps
                    // back to uncorrelated noise at full amplitude.
                    script = script.replace(
                        "{{GRAIN_CORR}}",
                        &format_double(grain.effective_corr()),
                    );
                    script = script.replace(
                        "{{GRAIN_CONSTANT}}",
                        if grain.constant { "True" } else { "False" },
                    );
                }
                GrainMethod::GrainFactory3 => {
                    script = remove_block("{{#GRAIN_ADD}}", "{{/GRAIN_ADD}}", script);
                    script = script.replace("{{#GRAIN_FACTORY3}}", "");
                    script = script.replace("{{/GRAIN_FACTORY3}}", "");

                    script = script.replace("{{GRAIN_G1}}", &format_double(grain.g1str));
                    script = script.replace("{{GRAIN_G2}}", &format_double(grain.g2str));
                    script = script.replace("{{GRAIN_G3}}", &format_double(grain.g3str));
                    // Omitted at 0 so havsfunc's own default applies.
                    script = process_optional_int(
                        "GRAIN_TEMP_AVG",
                        if grain.effective_temp_avg() > 0 {
                            Some(grain.effective_temp_avg())
                        } else {
                            None
                        },
                        script,
                    );
                }
            }
        } else {
            script = remove_block("{{#GRAIN}}", "{{/GRAIN}}", script);
        }

        // ====================================================================
        // ROTATE / FLIP PASS
        // ====================================================================
        let geometry = &pipeline.geometry;
        if geometry.has_effect() {
            script = script.replace("{{#GEOMETRY}}", "");
            script = script.replace("{{/GEOMETRY}}", "");

            match geometry.rotation.function() {
                Some(func) => {
                    script = script.replace("{{#GEOM_ROTATE}}", "");
                    script = script.replace("{{/GEOM_ROTATE}}", "");
                    script = script.replace("{{GEOM_ROTATE_FN}}", func);
                }
                None => {
                    script = remove_block("{{#GEOM_ROTATE}}", "{{/GEOM_ROTATE}}", script);
                }
            }

            // A quarter turn makes a still-interlaced picture progressive, and a
            // vertical mirror swaps its field order (task #56): stamp what the
            // picture now is, before the format restore resamples it.
            let before = Self::field_order_before_geometry(job, pipeline);
            let after = Self::field_order_at_framing(job, pipeline);
            match before {
                Some(_) if after != before => {
                    let value = match after {
                        None => "0",
                        Some(true) => "2",
                        Some(false) => "1",
                    };
                    script = keep_block_lines("GEOM_SET_FIELD_BASED", script);
                    script = script.replace("{{GEOM_FIELD_BASED}}", value);
                }
                _ => {
                    script = remove_block("{{#GEOM_SET_FIELD_BASED}}", "{{/GEOM_SET_FIELD_BASED}}", script);
                }
            }

            for (flag, block) in [
                (geometry.flip_horizontal, "GEOM_FLIP_H"),
                (geometry.flip_vertical, "GEOM_FLIP_V"),
            ] {
                let open = format!("{{{{#{}}}}}", block);
                let close = format!("{{{{/{}}}}}", block);
                if flag {
                    script = script.replace(&open, "");
                    script = script.replace(&close, "");
                } else {
                    script = remove_block(&open, &close, script);
                }
            }
        } else {
            // Enabled with nothing chosen emits nothing, so the script says what
            // actually runs.
            script = remove_block("{{#GEOMETRY}}", "{{/GEOMETRY}}", script);
        }

        // ====================================================================
        // FACE RESTORATION PASS
        // ====================================================================
        script = self.substitute_face_restore(script, job, pipeline);

        // ====================================================================
        // SHARPEN PASS
        // ====================================================================
        let sharpen = &pipeline.sharpen;
        if sharpen.enabled {
            script = script.replace("{{#SHARPEN}}", "");
            script = script.replace("{{/SHARPEN}}", "");

            match sharpen.method {
                SharpenMethod::LSFmod => {
                    script = script.replace("{{#SHARPEN_LSFMOD}}", "");
                    script = script.replace("{{/SHARPEN_LSFMOD}}", "");
                    script = remove_block("{{#SHARPEN_CAS}}", "{{/SHARPEN_CAS}}", script);
                    script = remove_block("{{#SHARPEN_AWARPSHARP2}}", "{{/SHARPEN_AWARPSHARP2}}", script);

                    script = process_optional_int("SHARPEN_STRENGTH", Some(sharpen.strength), script);
                    script = process_optional_int("SHARPEN_OVERSHOOT", Some(sharpen.overshoot), script);
                    script = process_optional_int("SHARPEN_UNDERSHOOT", Some(sharpen.undershoot), script);
                    script = process_optional_int("SHARPEN_SOFT_EDGE", Some(sharpen.soft_edge), script);
                }
                SharpenMethod::CAS => {
                    script = remove_block("{{#SHARPEN_LSFMOD}}", "{{/SHARPEN_LSFMOD}}", script);
                    script = script.replace("{{#SHARPEN_CAS}}", "");
                    script = script.replace("{{/SHARPEN_CAS}}", "");
                    script = remove_block("{{#SHARPEN_AWARPSHARP2}}", "{{/SHARPEN_AWARPSHARP2}}", script);

                    script = process_optional_double("SHARPEN_CAS_SHARPNESS", Some(sharpen.cas_sharpness), script);
                }
                SharpenMethod::AWarpSharp2 => {
                    script = remove_block("{{#SHARPEN_LSFMOD}}", "{{/SHARPEN_LSFMOD}}", script);
                    script = remove_block("{{#SHARPEN_CAS}}", "{{/SHARPEN_CAS}}", script);
                    script = script.replace("{{#SHARPEN_AWARPSHARP2}}", "");
                    script = script.replace("{{/SHARPEN_AWARPSHARP2}}", "");

                    script = script.replace("{{SHARPEN_WARP_THRESH}}", &sharpen.warp_thresh.to_string());
                    script = script.replace(
                        "{{SHARPEN_WARP_BLUR}}",
                        &sharpen.warp_effective_blur().to_string(),
                    );
                    script = script.replace("{{SHARPEN_WARP_TYPE}}", &sharpen.warp_type.to_string());
                    script = script.replace("{{SHARPEN_WARP_DEPTH}}", &sharpen.warp_depth.to_string());
                }
            }
        } else {
            script = remove_block("{{#SHARPEN}}", "{{/SHARPEN}}", script);
        }

        // ====================================================================
        // CHROMA FIXES PASS
        // ====================================================================
        let chroma = &pipeline.chroma_fixes;
        if chroma.enabled {
            if chroma.apply_auto_chroma {
                script = script.replace("{{#CF_AUTO_CHROMA}}", "");
                script = script.replace("{{/CF_AUTO_CHROMA}}", "");
                script = script.replace("{{ACF_MAX_SHIFT}}", &chroma.auto_chroma_max_shift.clamp(1, 16).to_string());
                script = script.replace("{{ACF_ACCURACY}}", &format_double(chroma.auto_chroma_accuracy.clamp(0.05, 1.0)));
                script = script.replace("{{ACF_REFERENCE_FRAME}}", &chroma.auto_chroma_reference_frame.max(-1).to_string());
            } else {
                script = remove_block("{{#CF_AUTO_CHROMA}}", "{{/CF_AUTO_CHROMA}}", script);
            }
            if chroma.apply_dedot {
                script = script.replace("{{#CF_DEDOT}}", "");
                script = script.replace("{{/CF_DEDOT}}", "");
                script = script.replace("{{DEDOT_LUMA_2D}}", &chroma.dedot_luma_2d.clamp(0, 510).to_string());
                script = script.replace("{{DEDOT_LUMA_T}}", &chroma.dedot_luma_t.clamp(0, 255).to_string());
                script = script.replace("{{DEDOT_CHROMA_T1}}", &chroma.dedot_chroma_t1.clamp(0, 255).to_string());
                script = script.replace("{{DEDOT_CHROMA_T2}}", &chroma.dedot_chroma_t2.clamp(0, 255).to_string());
            } else {
                script = remove_block("{{#CF_DEDOT}}", "{{/CF_DEDOT}}", script);
            }
            script = script.replace("{{#CHROMA_FIXES}}", "");
            script = script.replace("{{/CHROMA_FIXES}}", "");

            // Chroma Shift (Y/C Delay). Skipped when automatic alignment is on —
            // that block above has already measured and applied the shift, so a
            // manual one on top double-corrects. See
            // ChromaFixParameters::effective_apply_chroma_shift.
            if chroma.effective_apply_chroma_shift()
                && (chroma.chroma_shift_h != 0.0 || chroma.chroma_shift_v != 0.0)
            {
                script = script.replace("{{#CHROMA_SHIFT}}", "");
                script = script.replace("{{/CHROMA_SHIFT}}", "");
                script = process_optional_double("CHROMA_SHIFT_H", Some(chroma.chroma_shift_h), script);
                script = process_optional_double("CHROMA_SHIFT_V", Some(chroma.chroma_shift_v), script);
            } else {
                script = remove_block("{{#CHROMA_SHIFT}}", "{{/CHROMA_SHIFT}}", script);
            }

            // FixChromaBleedingMod
            if chroma.apply_chroma_bleeding_fix {
                script = script.replace("{{#CHROMA_FIX_BLEEDING}}", "");
                script = script.replace("{{/CHROMA_FIX_BLEEDING}}", "");
                script = process_optional_int("CHROMA_CX", Some(chroma.chroma_bleed_cx), script);
                script = process_optional_int("CHROMA_CY", Some(chroma.chroma_bleed_cy), script);
                // havsfunc uses thr (threshold) and strength parameters
                script = process_optional_double("CHROMA_THR", Some(chroma.chroma_bleed_c_blur), script);
                script = process_optional_double("CHROMA_STRENGTH", Some(chroma.chroma_bleed_strength), script);
            } else {
                script = remove_block("{{#CHROMA_FIX_BLEEDING}}", "{{/CHROMA_FIX_BLEEDING}}", script);
            }

            // LUTDeCrawl
            if chroma.apply_de_crawl {
                script = script.replace("{{#CHROMA_DECRAWL}}", "");
                script = script.replace("{{/CHROMA_DECRAWL}}", "");
                script = process_optional_int("DECRAWL_YTHRESH", Some(chroma.de_crawl_y_thresh), script);
                script = process_optional_int("DECRAWL_CTHRESH", Some(chroma.de_crawl_c_thresh), script);
                script = process_optional_int("DECRAWL_MAXDIFF", Some(chroma.de_crawl_max_diff), script);
            } else {
                script = remove_block("{{#CHROMA_DECRAWL}}", "{{/CHROMA_DECRAWL}}", script);
            }

            // LUTDeRainbow
            if chroma.apply_de_rainbow {
                script = script.replace("{{#CHROMA_DERAINBOW}}", "");
                script = script.replace("{{/CHROMA_DERAINBOW}}", "");
                script = process_optional_int("DERAINBOW_CTHRESH", Some(chroma.de_rainbow_c_thresh), script);
                script = process_optional_int("DERAINBOW_YTHRESH", Some(chroma.de_rainbow_y_thresh), script);
                script = process_optional_bool("DERAINBOW_Y", Some(chroma.de_rainbow_use_luma), script);
                script = process_optional_bool("DERAINBOW_LINKUV", Some(chroma.de_rainbow_link_uv), script);
            } else {
                script = remove_block("{{#CHROMA_DERAINBOW}}", "{{/CHROMA_DERAINBOW}}", script);
            }

            // Bifrost
            if chroma.apply_bifrost {
                script = script.replace("{{#CHROMA_BIFROST}}", "");
                script = script.replace("{{/CHROMA_BIFROST}}", "");
                script = script.replace(
                    "{{BIFROST_LUMA_THRESH}}",
                    &format_double(chroma.bifrost_luma_thresh),
                );
                script = script.replace(
                    "{{BIFROST_VARIATION}}",
                    &chroma.bifrost_effective_variation().to_string(),
                );
                script = script.replace(
                    "{{BIFROST_INTERLACED}}",
                    if chroma.bifrost_interlaced { "True" } else { "False" },
                );
            } else {
                script = remove_block("{{#CHROMA_BIFROST}}", "{{/CHROMA_BIFROST}}", script);
            }

            // Vinverse
            if chroma.apply_vinverse {
                script = script.replace("{{#CHROMA_VINVERSE}}", "");
                script = script.replace("{{/CHROMA_VINVERSE}}", "");
                script = process_optional_double("VINVERSE_SSTR", Some(chroma.vinverse_sstr), script);
                script = process_optional_int("VINVERSE_AMNT", Some(chroma.vinverse_amnt), script);
                // Note: havsfunc Vinverse doesn't have scl parameter, only sstr, amnt, chroma
            } else {
                script = remove_block("{{#CHROMA_VINVERSE}}", "{{/CHROMA_VINVERSE}}", script);
            }
        } else {
            script = remove_block("{{#CHROMA_FIXES}}", "{{/CHROMA_FIXES}}", script);
        }

        // ====================================================================
        // FRAME CACHE OVERRIDE
        // ====================================================================
        match job.encoding_settings.effective_max_cache_size_mb() {
            Some(mb) => {
                script = script.replace("{{#MAX_CACHE_SIZE}}", "");
                script = script.replace("{{/MAX_CACHE_SIZE}}", "");
                script = script.replace("{{MAX_CACHE_SIZE}}", &mb.to_string());
            }
            None => {
                script = remove_block("{{#MAX_CACHE_SIZE}}", "{{/MAX_CACHE_SIZE}}", script);
            }
        }

        // ====================================================================
        // CUSTOM VAPOURSYNTH
        // ====================================================================
        match Some(job.encoding_settings.custom_vapoursynth.trim()) {
            Some(code) if !code.is_empty() => {
                script = script.replace("{{#CUSTOM_VS}}", "");
                script = script.replace("{{/CUSTOM_VS}}", "");
                script = script.replace("{{CUSTOM_VS_CODE}}", code);
            }
            _ => {
                script = remove_block("{{#CUSTOM_VS}}", "{{/CUSTOM_VS}}", script);
            }
        }

        // ====================================================================
        // UNBLEND PASS (SRestore)
        // ====================================================================
        match pipeline.unblend_ratio() {
            Some(Ok(_)) if pipeline.unblend.enabled => {
                // The script is given the target rate itself; it derives the
                // same ratio from the clip's rate and raises if they differ.
                let (num, den) = pipeline.unblend.target_fraction();
                script = script
                    .replace("{{#UNBLEND}}", "")
                    .replace("{{/UNBLEND}}", "")
                    .replace("{{UNBLEND_NUM}}", &num.to_string())
                    .replace("{{UNBLEND_DEN}}", &den.to_string())
                    .replace("{{UNBLEND_WINDOW}}", &crate::models::UNBLEND_WINDOW.to_string());
            }
            _ => script = remove_block("{{#UNBLEND}}", "{{/UNBLEND}}", script),
        }

        // ====================================================================
        // FRAME RATE PASS
        // ====================================================================
        let fr = &pipeline.frame_rate;
        if fr.enabled {
            script = script.replace("{{#FRAME_RATE}}", "");
            script = script.replace("{{/FRAME_RATE}}", "");
            let (num, den) = fr.target_fraction();
            script = script.replace("{{FPS_TARGET_NUM}}", &num.to_string());
            script = script.replace("{{FPS_TARGET_DEN}}", &den.to_string());
            match fr.method {
                FrameRateMethod::FlowFps => {
                    script = script.replace("{{#FRAME_RATE_FLOWFPS}}", "");
                    script = script.replace("{{/FRAME_RATE_FLOWFPS}}", "");
                    script = remove_block("{{#FRAME_RATE_DUPLICATE}}", "{{/FRAME_RATE_DUPLICATE}}", script);
                    script = script.replace("{{FPS_BLOCK_SIZE}}", &fr.block_size.to_string());
                    script = script.replace("{{FPS_OVERLAP}}", &fr.effective_overlap().to_string());
                }
                FrameRateMethod::Duplicate => {
                    script = remove_block("{{#FRAME_RATE_FLOWFPS}}", "{{/FRAME_RATE_FLOWFPS}}", script);
                    script = script.replace("{{#FRAME_RATE_DUPLICATE}}", "");
                    script = script.replace("{{/FRAME_RATE_DUPLICATE}}", "");
                }
                FrameRateMethod::Rife => {
                    script = remove_block("{{#FRAME_RATE_FLOWFPS}}", "{{/FRAME_RATE_FLOWFPS}}", script);
                    script = remove_block("{{#FRAME_RATE_DUPLICATE}}", "{{/FRAME_RATE_DUPLICATE}}", script);
                    script = script.replace("{{#FRAME_RATE_RIFE}}", "");
                    script = script.replace("{{/FRAME_RATE_RIFE}}", "");
                    // generate()/generate_preview() refuse a RIFE job without
                    // the plugin or the model add-on, so the fallbacks here
                    // are never reached by a job.
                    let (plugin, preload) = match &self.rife {
                        Ok(f) => (
                            py_str(&f.plugin),
                            f.preload.as_deref().map(py_str).unwrap_or_else(|| "None".into()),
                        ),
                        Err(_) => ("''".into(), "None".into()),
                    };
                    let model = match &self.addons {
                        Some((root, _)) => py_str(&crate::gpu_plugin::rife_model_dir(root)),
                        None => "''".into(),
                    };
                    script = script.replace("{{RIFE_PLUGIN}}", &plugin);
                    script = script.replace("{{RIFE_MODEL_DIR}}", &model);
                    script = script.replace("{{RIFE_PRELOAD}}", &preload);
                    // Frame Rate runs after Crop & Resize: the output's colour.
                    let color = job.output_color_metadata();
                    let cs = color.zimg_colorspace(job.input_height);
                    script = script.replace("{{RIFE_MATRIX_IN_ARGS}}", &cs.from_yuv_args());
                    script = script.replace("{{RIFE_MATRIX_ARGS}}", &cs.to_yuv_args());
                    script = script.replace(
                        "{{RIFE_RANGE}}",
                        if color.is_full_range() { "full" } else { "limited" },
                    );
                }
            }
            if fr.method != FrameRateMethod::Rife {
                script = remove_block("{{#FRAME_RATE_RIFE}}", "{{/FRAME_RATE_RIFE}}", script);
            }
        } else {
            script = remove_block("{{#FRAME_RATE}}", "{{/FRAME_RATE}}", script);
        }

        // ====================================================================
        // COLOURISATION PASS
        // ====================================================================
        script = self.substitute_colorize(script, job, pipeline);

        // ====================================================================
        // COLOR CORRECTION PASS
        // ====================================================================
        let color = &pipeline.color_correction;
        if color.enabled {
            if color.apply_auto_levels {
                script = script.replace("{{#CC_AUTO_LEVELS}}", "");
                script = script.replace("{{/CC_AUTO_LEVELS}}", "");
                script = script.replace("{{CC_AUTO_LEVELS_BLACK}}", &color.auto_levels_black.clamp(0, 255).to_string());
                script = script.replace("{{CC_AUTO_LEVELS_WHITE}}", &color.auto_levels_white.clamp(0, 255).to_string());
                script = script.replace("{{CC_AUTO_LEVELS_STRENGTH}}", &format_double(color.auto_levels_strength.clamp(0.0, 1.0)));
            } else {
                script = remove_block("{{#CC_AUTO_LEVELS}}", "{{/CC_AUTO_LEVELS}}", script);
            }
            if color.apply_auto_white_balance {
                script = script.replace("{{#CC_AUTO_WHITE}}", "");
                script = script.replace("{{/CC_AUTO_WHITE}}", "");
                script = script.replace("{{CC_AUTO_WHITE_STRENGTH}}", &format_double(color.auto_white_balance_strength.clamp(0.0, 1.0)));
            } else {
                script = remove_block("{{#CC_AUTO_WHITE}}", "{{/CC_AUTO_WHITE}}", script);
            }
            script = script.replace("{{#COLOR_CORRECTION}}", "");
            script = script.replace("{{/COLOR_CORRECTION}}", "");

            // Tweak (brightness, contrast, saturation, hue)
            let has_tweak = (color.brightness - 0.0).abs() > 0.001
                || (color.contrast - 1.0).abs() > 0.001
                || (color.saturation - 1.0).abs() > 0.001
                || (color.hue - 0.0).abs() > 0.001;

            if has_tweak {
                script = script.replace("{{#COLOR_TWEAK}}", "");
                script = script.replace("{{/COLOR_TWEAK}}", "");
                script = process_optional_double("COLOR_BRIGHTNESS", if color.brightness != 0.0 { Some(color.brightness) } else { None }, script);
                script = process_optional_double("COLOR_CONTRAST", if color.contrast != 1.0 { Some(color.contrast) } else { None }, script);
                script = process_optional_double("COLOR_SATURATION", if color.saturation != 1.0 { Some(color.saturation) } else { None }, script);
                script = process_optional_double("COLOR_HUE", if color.hue != 0.0 { Some(color.hue) } else { None }, script);
            } else {
                script = remove_block("{{#COLOR_TWEAK}}", "{{/COLOR_TWEAK}}", script);
            }

            // Levels. The switch decides whether this runs, and automatic
            // levels supersedes the input/output points — see
            // ColorCorrectionParameters::{effective_apply_levels,
            // effective_levels_points}.
            let levels = color.effective_levels_points();
            let has_levels = color.effective_apply_levels();

            if has_levels && !color.smooth_levels {
                script = script.replace("{{#COLOR_LEVELS}}", "");
                script = script.replace("{{/COLOR_LEVELS}}", "");
                script = remove_block("{{#COLOR_SMOOTH_LEVELS}}", "{{/COLOR_SMOOTH_LEVELS}}", script);
                script = process_optional_int("LEVELS_INPUT_LOW", if levels.input_low != 0 { Some(levels.input_low) } else { None }, script);
                script = process_optional_int("LEVELS_INPUT_HIGH", if levels.input_high != 255 { Some(levels.input_high) } else { None }, script);
                script = process_optional_int("LEVELS_OUTPUT_LOW", if levels.output_low != 0 { Some(levels.output_low) } else { None }, script);
                script = process_optional_int("LEVELS_OUTPUT_HIGH", if levels.output_high != 255 { Some(levels.output_high) } else { None }, script);
                script = process_optional_double("LEVELS_GAMMA", if (color.gamma - 1.0).abs() > 0.001 { Some(color.gamma) } else { None }, script);
            } else if has_levels {
                // SmoothLevels reuses the _levels_8bit() helper defined in the
                // plain block, so that block's scaffolding stays emitted while
                // its std.Levels call does not.
                script = script.replace("{{#COLOR_LEVELS}}", "");
                script = script.replace("{{/COLOR_LEVELS}}", "");
                script = process_optional_int("LEVELS_INPUT_LOW", None, script);
                script = process_optional_int("LEVELS_INPUT_HIGH", None, script);
                script = process_optional_int("LEVELS_OUTPUT_LOW", None, script);
                script = process_optional_int("LEVELS_OUTPUT_HIGH", None, script);
                script = process_optional_double("LEVELS_GAMMA", None, script);
                script = script.replace("core.std.Levels(\n    clip,\n)", "clip");

                script = script.replace("{{#COLOR_SMOOTH_LEVELS}}", "");
                script = script.replace("{{/COLOR_SMOOTH_LEVELS}}", "");
                // The black point is dropped when gamma is not 1.0 — havsfunc's
                // LUT goes complex below input_low and fails outright.
                script = script.replace(
                    "{{SMOOTH_INPUT_LOW}}",
                    &color.smooth_levels_input_low().to_string(),
                );
                script = script.replace("{{SMOOTH_INPUT_HIGH}}", &levels.input_high.to_string());
                script = script.replace("{{SMOOTH_OUTPUT_LOW}}", &levels.output_low.to_string());
                script = script.replace("{{SMOOTH_OUTPUT_HIGH}}", &levels.output_high.to_string());
                script = script.replace("{{SMOOTH_GAMMA}}", &format_double(color.gamma));
                // -2 is havsfunc's own default and the best-measured setting.
                script = script.replace("{{SMOOTH_MODE}}", "-2");
            } else {
                script = remove_block("{{#COLOR_LEVELS}}", "{{/COLOR_LEVELS}}", script);
                script = remove_block("{{#COLOR_SMOOTH_LEVELS}}", "{{/COLOR_SMOOTH_LEVELS}}", script);
            }

            // Shadow detail (Retinex)
            if color.apply_shadow_detail {
                script = script.replace("{{#COLOR_SHADOW_DETAIL}}", "");
                script = script.replace("{{/COLOR_SHADOW_DETAIL}}", "");
                script = script.replace(
                    "{{SHADOW_SIGMA}}",
                    &format_double(color.shadow_effective_sigma()),
                );
                script = script.replace(
                    "{{SHADOW_LOWER}}",
                    &format_double(color.shadow_effective_lower()),
                );
                script = script.replace(
                    "{{SHADOW_UPPER}}",
                    &format_double(color.shadow_effective_upper()),
                );
            } else {
                script = remove_block("{{#COLOR_SHADOW_DETAIL}}", "{{/COLOR_SHADOW_DETAIL}}", script);
            }

            // Local contrast (CLAHE)
            if color.apply_local_contrast {
                script = script.replace("{{#COLOR_LOCAL_CONTRAST}}", "");
                script = script.replace("{{/COLOR_LOCAL_CONTRAST}}", "");
                script = script.replace(
                    "{{LOCAL_CONTRAST_STRENGTH}}",
                    &color.local_contrast_effective_strength().to_string(),
                );
                script = script.replace(
                    "{{LOCAL_CONTRAST_TILES}}",
                    &color.local_contrast_effective_tiles().to_string(),
                );
            } else {
                script = remove_block("{{#COLOR_LOCAL_CONTRAST}}", "{{/COLOR_LOCAL_CONTRAST}}", script);
            }

            // White balance (temperature / tint)
            if color.has_white_balance() {
                script = script.replace("{{#COLOR_WHITE_BALANCE}}", "");
                script = script.replace("{{/COLOR_WHITE_BALANCE}}", "");
                let (u, v) = color.chroma_offsets();
                script = script.replace("{{COLOR_WB_U}}", &format_double(u));
                script = script.replace("{{COLOR_WB_V}}", &format_double(v));
            } else {
                script = remove_block("{{#COLOR_WHITE_BALANCE}}", "{{/COLOR_WHITE_BALANCE}}", script);
            }
        } else {
            script = remove_block("{{#COLOR_CORRECTION}}", "{{/COLOR_CORRECTION}}", script);
        }

        // ====================================================================
        // RESIZE PASS
        // ====================================================================
        let resize = &pipeline.crop_resize;
        // Squaring the pixels resamples the grid, so it needs the resize pass
        // even with no target size — "make this anamorphic source square" is a
        // resize in its own right.
        let squares_pixels = resize.squares_pixels();
        if resize.enabled
            && (resize.resize_enabled || resize.use_integer_upscale || squares_pixels)
        {
            script = script.replace("{{#RESIZE}}", "");
            script = script.replace("{{/RESIZE}}", "");

            // Integer upscale
            if resize.use_integer_upscale {
                script = script.replace("{{#RESIZE_INTEGER_UPSCALE}}", "");
                script = script.replace("{{/RESIZE_INTEGER_UPSCALE}}", "");
                script = script.replace("{{UPSCALE_FACTOR}}", &resize.upscale_factor.to_string());

                // Two of the methods are edge-directed and share the doubling
                // loop and shift correction; Spline36 is plain resampling and
                // the AI methods run a network, so they skip all of it.
                let edge_directed = matches!(
                    resize.upscale_method,
                    UpscaleMethod::Nnedi3Rpow2 | UpscaleMethod::Eedi3Rpow2
                );
                if resize.upscale_method.is_ai() {
                    script = remove_block("{{#UPSCALE_EDGE_DIRECTED}}", "{{/UPSCALE_EDGE_DIRECTED}}", script);
                    script = remove_block("{{#UPSCALE_SPLINE36}}", "{{/UPSCALE_SPLINE36}}", script);
                    script = script.replace("{{#UPSCALE_AI}}", "");
                    script = script.replace("{{/UPSCALE_AI}}", "");
                    // generate()/generate_preview() refuse such a job without
                    // files, so the fallbacks here are never reached by a job.
                    let (plugin, preload, models) = match &self.upscale {
                        Ok(f) => (
                            py_str(&f.plugin),
                            f.preload.as_deref().map(py_str).unwrap_or_else(|| "None".into()),
                            resize
                                .ai_upscale_models()
                                .iter()
                                .map(|m| match *m {
                                    // A pair the script chooses from by height.
                                    AiModel::AnimeJanai { sd, hd } => {
                                        let dir = self.animejanai.as_deref().unwrap_or(Path::new(""));
                                        format!("({}, {})", py_str(&dir.join(sd)), py_str(&dir.join(hd)))
                                    }
                                    // ensure_methods_ready has refused the job
                                    // unless the add-on is installed here.
                                    AiModel::Addon { addon, file } => {
                                        let root = self.addons.as_ref().map(|(r, _)| r.as_path());
                                        let dir = crate::addons::addon_dir(root.unwrap_or(Path::new("")), addon);
                                        py_str(&dir.join(file))
                                    }
                                })
                                .collect::<Vec<_>>()
                                .join(", "),
                        ),
                        Err(_) => ("''".into(), "None".into(), String::new()),
                    };
                    script = script.replace("{{AI_PLUGIN}}", &plugin);
                    script = script.replace("{{AI_PRELOAD}}", &preload);
                    script = script.replace("{{AI_MODELS}}", &models);
                    script = script.replace(
                        "{{AI_SD_MAX_HEIGHT}}",
                        &crate::animejanai::SD_MAX_HEIGHT.to_string(),
                    );
                    let (tile_above, tile) = resize.ai_tiling();
                    script = script.replace("{{AI_TILE_ABOVE}}", tile_above);
                    script = script.replace("{{AI_TILE}}", &tile.to_string());
                    match resize.ai_resample_to() {
                        Some(factor) => {
                            script = script.replace("{{#AI_RESAMPLE}}", "");
                            script = script.replace("{{/AI_RESAMPLE}}", "");
                            script = script.replace("{{AI_FACTOR}}", &factor.to_string());
                        }
                        None => script = remove_block("{{#AI_RESAMPLE}}", "{{/AI_RESAMPLE}}", script),
                    }
                    // Full strength emits nothing: the script is exactly the
                    // one from before the setting existed.
                    match resize.ai_blend_weight() {
                        Some(weight) => {
                            script = script.replace("{{#AI_STRENGTH}}", "");
                            script = script.replace("{{/AI_STRENGTH}}", "");
                            script = script.replace("{{AI_STRENGTH}}", &format!("{weight:.3}"));
                        }
                        None => script = remove_block("{{#AI_STRENGTH}}", "{{/AI_STRENGTH}}", script),
                    }
                    let color = job.color_metadata();
                    let cs = color.zimg_colorspace(job.input_height);
                    script = script.replace("{{AI_MATRIX_IN_ARGS}}", &cs.from_yuv_args());
                    script = script.replace("{{AI_MATRIX_ARGS}}", &cs.to_yuv_args());
                    script = script.replace(
                        "{{AI_RANGE}}",
                        if color.is_full_range() { "full" } else { "limited" },
                    );
                } else {
                    script = remove_block("{{#UPSCALE_AI}}", "{{/UPSCALE_AI}}", script);
                }
                if edge_directed {
                    script = script.replace("{{#UPSCALE_EDGE_DIRECTED}}", "");
                    script = script.replace("{{/UPSCALE_EDGE_DIRECTED}}", "");
                    script = remove_block("{{#UPSCALE_SPLINE36}}", "{{/UPSCALE_SPLINE36}}", script);
                } else if resize.upscale_method == UpscaleMethod::Spline36 {
                    script = remove_block("{{#UPSCALE_EDGE_DIRECTED}}", "{{/UPSCALE_EDGE_DIRECTED}}", script);
                    script = script.replace("{{#UPSCALE_SPLINE36}}", "");
                    script = script.replace("{{/UPSCALE_SPLINE36}}", "");
                }

                match resize.upscale_method {
                    UpscaleMethod::Nnedi3Rpow2 => {
                        script = script.replace("{{#UPSCALE_NNEDI3}}", "");
                        script = script.replace("{{/UPSCALE_NNEDI3}}", "");
                        script = remove_block("{{#UPSCALE_EEDI3}}", "{{/UPSCALE_EEDI3}}", script);
                    }
                    UpscaleMethod::Eedi3Rpow2 => {
                        script = remove_block("{{#UPSCALE_NNEDI3}}", "{{/UPSCALE_NNEDI3}}", script);
                        script = script.replace("{{#UPSCALE_EEDI3}}", "");
                        script = script.replace("{{/UPSCALE_EEDI3}}", "");
                        // EEDI3's own controls only exist on this path.
                        script = process_optional_double("UPSCALE_ALPHA", resize.upscale_alpha, script);
                        script = process_optional_double("UPSCALE_BETA", resize.upscale_beta, script);
                        script = process_optional_double("UPSCALE_GAMMA", resize.upscale_gamma, script);
                        script = process_optional_int("UPSCALE_NRAD", resize.upscale_nrad, script);
                        script = process_optional_int("UPSCALE_MDIS", resize.upscale_mdis, script);
                    }
                    UpscaleMethod::Spline36
                    | UpscaleMethod::RealEsrgan
                    | UpscaleMethod::RealCugan
                    | UpscaleMethod::AnimeJanai
                    | UpscaleMethod::RealEsrganGeneral
                    | UpscaleMethod::LiveAction
                    | UpscaleMethod::RealEsrganPlus => {
                        script = remove_block("{{#UPSCALE_NNEDI3}}", "{{/UPSCALE_NNEDI3}}", script);
                        script = remove_block("{{#UPSCALE_EEDI3}}", "{{/UPSCALE_EEDI3}}", script);
                    }
                }

                // The nnedi3 controls apply to both edge-directed methods: on
                // the EEDI3 path they shape the sclip that guides it.
                if edge_directed {
                    script = process_optional_int("UPSCALE_NSIZE", resize.upscale_nsize, script);
                    script = process_optional_int("UPSCALE_NNS", resize.upscale_neurons, script);
                    script = process_optional_int("UPSCALE_QUAL", resize.upscale_qual, script);
                    script = process_optional_int("UPSCALE_ETYPE", resize.upscale_etype, script);
                    script = process_optional_int("UPSCALE_PSCRN", resize.upscale_pscrn, script);
                }
            } else {
                script = remove_block("{{#RESIZE_INTEGER_UPSCALE}}", "{{/RESIZE_INTEGER_UPSCALE}}", script);
            }

            // Standard resize, which also covers a pixel-aspect squaring with no
            // target size of its own.
            if resize.resize_enabled || squares_pixels {
                script = script.replace("{{#RESIZE_STANDARD}}", "");
                script = script.replace("{{/RESIZE_STANDARD}}", "");

                // Use -1 for unspecified dimensions (maintain aspect will calculate)
                let width = if resize.resize_enabled { resize.target_width.unwrap_or(-1) } else { -1 };
                let height = if resize.resize_enabled { resize.target_height.unwrap_or(-1) } else { -1 };
                script = script.replace("{{TARGET_WIDTH}}", &width.to_string());
                script = script.replace("{{TARGET_HEIGHT}}", &height.to_string());
                script = script.replace(
                    "{{RESIZE_HEIGHT_STEP}}",
                    &Self::framing_steps(job, pipeline).1.to_string(),
                );

                // Squaring with no target size has nothing to fit, so the
                // aspect logic has to run regardless of the user's choice.
                if resize.maintain_aspect || (squares_pixels && width <= 0 && height <= 0) {
                    script = script.replace("{{#MAINTAIN_ASPECT}}", "");
                    script = script.replace("{{/MAINTAIN_ASPECT}}", "");
                } else {
                    script = remove_block("{{#MAINTAIN_ASPECT}}", "{{/MAINTAIN_ASPECT}}", script);
                }

                // Display aspect: an explicit override, else derived from the
                // source's dimensions and SAR inside the script.
                if let Some(dar) = resize.display_aspect_ratio() {
                    script = script.replace("{{#ASPECT_DAR_OVERRIDE}}", "");
                    script = script.replace("{{/ASPECT_DAR_OVERRIDE}}", "");
                    script = script.replace("{{ASPECT_DAR}}", &format_double(dar));
                    script = remove_block(
                        "{{#ASPECT_DAR_FROM_SOURCE}}",
                        "{{/ASPECT_DAR_FROM_SOURCE}}",
                        script,
                    );
                } else {
                    script = remove_block(
                        "{{#ASPECT_DAR_OVERRIDE}}",
                        "{{/ASPECT_DAR_OVERRIDE}}",
                        script,
                    );
                    script = script.replace("{{#ASPECT_DAR_FROM_SOURCE}}", "");
                    script = script.replace("{{/ASPECT_DAR_FROM_SOURCE}}", "");
                    // The rotate pass runs before this, so the source SAR no
                    // longer describes the frame if it turned. Same adjustment
                    // as the encode-side declaration, or the square-pixel
                    // fitting path computes the display aspect upside down.
                    let source_sar = pipeline
                        .geometry
                        .adjusted_sar(job.input_sar.as_deref())
                        .as_deref()
                        .and_then(parse_ratio)
                        .unwrap_or(1.0);
                    script = script.replace("{{SOURCE_SAR}}", &format_double(source_sar));
                }

                // Fit by display aspect when squaring the grid, by storage
                // aspect when leaving it alone.
                if squares_pixels {
                    script = script.replace("{{#ASPECT_SQUARE_PIXELS}}", "");
                    script = script.replace("{{/ASPECT_SQUARE_PIXELS}}", "");
                    script = remove_block("{{#ASPECT_KEEP_PIXELS}}", "{{/ASPECT_KEEP_PIXELS}}", script);
                } else {
                    script = remove_block("{{#ASPECT_SQUARE_PIXELS}}", "{{/ASPECT_SQUARE_PIXELS}}", script);
                    script = script.replace("{{#ASPECT_KEEP_PIXELS}}", "");
                    script = script.replace("{{/ASPECT_KEEP_PIXELS}}", "");
                }

                // Padding only means anything when there is a box to pad out to.
                // This only records the box; the BORDERS step adds the bars.
                if resize.pads_to_aspect() {
                    script = script.replace("{{#ASPECT_PAD}}", "");
                    script = script.replace("{{/ASPECT_PAD}}", "");
                } else {
                    script = remove_block("{{#ASPECT_PAD}}", "{{/ASPECT_PAD}}", script);
                }

                // One call, with the kernel substituted in — the alternative is
                // one template block per kernel, which does not scale past a
                // handful.
                script = script.replace("{{RESIZE_KERNEL}}", resize.kernel.resize_function());

                // filter_param_a/b mean different things per kernel, so only
                // emit them for the kernel that reads them. Passing Bicubic's b
                // to Lanczos would silently change the tap count.
                let (filter_a, filter_b) = if resize.kernel.takes_bicubic_params() {
                    (resize.bicubic_b, resize.bicubic_c)
                } else if resize.kernel.takes_taps() {
                    (resize.lanczos_taps.map(f64::from), None)
                } else {
                    (None, None)
                };
                script = process_optional_double("RESIZE_FILTER_A", filter_a, script);
                script = process_optional_double("RESIZE_FILTER_B", filter_b, script);
            } else {
                script = remove_block("{{#RESIZE_STANDARD}}", "{{/RESIZE_STANDARD}}", script);
            }
        } else {
            script = remove_block("{{#RESIZE}}", "{{/RESIZE}}", script);
        }

        // ====================================================================
        // BT.601 -> BT.709 (app 1.7.0)
        // ====================================================================
        // Decided once, by the job (`VideoJob::converts_to_bt709`), because the
        // encoder's colour flags and the preview's display conversion have to
        // follow the same answer.
        if job.converts_to_bt709() {
            let source = job.color_metadata();
            script = script.replace("{{#COLOR_709}}", "");
            script = script.replace("{{/COLOR_709}}", "");
            script = script.replace("{{C709_MATRIX_IN}}", source.zimg_matrix(job.input_height));
            script = script.replace(
                "{{C709_RANGE}}",
                if source.is_full_range() { "full" } else { "limited" },
            );
        } else {
            script = remove_block("{{#COLOR_709}}", "{{/COLOR_709}}", script);
        }

        // ====================================================================
        // OUTPUT CHROMA SUBSAMPLING CONVERSION
        // ====================================================================
        // The target format is the enum's own business (ChromaSubsampling::
        // vapoursynth_format), so adding an output format is one line there
        // rather than another arm here. `None` means "keep the source format",
        // bit depth included.
        // `output_chroma_subsampling` also limits AV1 to 4:2:0 at 8/10 bits.
        match job.output_chroma_subsampling().vapoursynth_format() {
            // "Original": the source's format, depth included, whatever depth a
            // pass left the clip at (Deband's working depth; task #56).
            None => {
                script = remove_block("{{#CHROMA_CONVERT}}", "{{/CHROMA_CONVERT}}", script);
                script = keep_block_lines("DEPTH_RESTORE", script);
            }
            Some(format) => {
                script = script.replace("{{#CHROMA_CONVERT}}", "");
                script = script.replace("{{/CHROMA_CONVERT}}", "");
                script = script.replace("{{CHROMA_FORMAT}}", format);
                script = remove_block("{{#DEPTH_RESTORE}}", "{{/DEPTH_RESTORE}}", script);
            }
        }

        // ====================================================================
        // BORDERS (issue #86)
        // ====================================================================
        // Last in the script, after the output format conversion, so the bars
        // are exact values in the encoded format. Pad to Fill's box was
        // recorded by the resize step; the fixed canvas is independent of it.
        if resize.adds_borders() {
            script = script.replace("{{#BORDERS}}", "");
            script = script.replace("{{/BORDERS}}", "");

            let [r, g, b] = resize.border_rgb();
            script = script.replace("{{BORDER_RGB}}", &format!("({r}, {g}, {b})"));
            // The bars go on last, in the colour the samples are delivered in.
            let color = job.output_color_metadata();
            script = script.replace(
                "{{BORDER_MATRIX_ARGS}}",
                &color.zimg_colorspace(job.input_height).to_yuv_args(),
            );
            script = script.replace(
                "{{BORDER_RANGE}}",
                if color.is_full_range() { "full" } else { "limited" },
            );

            // A picture that is still interlaced must move down by whole field
            // pairs. Conservative: it is only off-centre by a line or two if
            // something else (IVTC) already made it progressive.
            script = script.replace(
                "{{BORDER_FIELD_ALIGN}}",
                if Self::field_order_at_framing(job, pipeline).is_some() { "2" } else { "1" },
            );

            if resize.pads_to_aspect() {
                script = script.replace("{{#BORDER_ASPECT_BOX}}", "");
                script = script.replace("{{/BORDER_ASPECT_BOX}}", "");
            } else {
                script = remove_block("{{#BORDER_ASPECT_BOX}}", "{{/BORDER_ASPECT_BOX}}", script);
            }

            match resize.pad_canvas() {
                Some((w, h)) => {
                    script = script.replace("{{#BORDER_CANVAS}}", "");
                    script = script.replace("{{/BORDER_CANVAS}}", "");
                    script = script.replace("{{PAD_WIDTH}}", &w.to_string());
                    script = script.replace("{{PAD_HEIGHT}}", &h.to_string());
                }
                None => {
                    script = remove_block("{{#BORDER_CANVAS}}", "{{/BORDER_CANVAS}}", script);
                }
            }
        } else {
            script = remove_block("{{#BORDERS}}", "{{/BORDERS}}", script);
        }

        let script = Self::substitute_preview_clip(script, job, pipeline);
        Self::substitute_per_field(script, job, pipeline)
    }

    /// Whether `pass` runs per field (issue #330), and if so the field order:
    /// the picture is still interlaced where the pass runs. Before Rotate /
    /// Flip that is [`still_interlaced_tff`]; Sharpen runs after it, so it
    /// reads [`field_order_at_framing`]. mpeg2stinx is a cross-field filter
    /// by design and always takes the whole frame, and its output is
    /// progressive, so the passes after Deblock (Deband, Anti-aliasing) run
    /// whole frames after it. The one decision both the script
    /// (`substitute_per_field`) and Anti-aliasing's field flag read.
    ///
    /// [`still_interlaced_tff`]: Self::still_interlaced_tff
    /// [`field_order_at_framing`]: Self::field_order_at_framing
    pub fn per_field_tff(job: &VideoJob, pipeline: &ProcessingPipeline, pass: PerFieldPass) -> Option<bool> {
        let stinx = pipeline.deblock.enabled && pipeline.deblock.method == DeblockMethod::Mpeg2Stinx;
        match pass {
            PerFieldPass::Sharpen => Self::field_order_at_framing(job, pipeline),
            PerFieldPass::Deblock if pipeline.deblock.method == DeblockMethod::Mpeg2Stinx => None,
            PerFieldPass::Deband | PerFieldPass::AntiAlias if stinx => None,
            _ => Self::still_interlaced_tff(job, pipeline),
        }
    }

    /// Wrap each [`PerFieldPass`]'s block in `plugin_formats.per_field()`
    /// when it runs on a still-interlaced picture (issue #330): the block,
    /// already substituted, is indented into a function and called once a
    /// parity of fields. Otherwise only its two tag lines go, so the script
    /// is byte for byte what it was. Runs last, after every placeholder
    /// inside the blocks is filled; a disabled pass took its tags with it.
    fn substitute_per_field(mut script: String, job: &VideoJob, pipeline: &ProcessingPipeline) -> String {
        for pass in PerFieldPass::ALL {
            let tag = pass.tag();
            let tff = Self::per_field_tff(job, pipeline, pass);
            script = match tff {
                Some(tff) => wrap_per_field(script, &tag, &pass.function_name(), pass.label(), tff),
                None => keep_block_lines(&tag, script),
            };
        }
        script
    }

    /// The timed preview's composite (task #169): the original beside the
    /// processed picture, only in a job marked `preview_clip`. Every other
    /// script is exactly as it was without the block.
    fn substitute_preview_clip(script: String, job: &VideoJob, pipeline: &ProcessingPipeline) -> String {
        if !job.preview_clip {
            return remove_block("{{#PREVIEW_CLIP}}", "{{/PREVIEW_CLIP}}", script);
        }
        let mut script = keep_block_lines("PREVIEW_CLIP", script);
        // Full precision (format_double keeps 4 places): these fit a picture.
        let (num, den) = pipeline.rate_ratio();
        script = script.replace("{{PREVIEW_CLIP_RATE_NUM}}", &num.to_string());
        script = script.replace("{{PREVIEW_CLIP_RATE_DEN}}", &den.to_string());
        // The processed half's pixel aspect is what the encoder stamps
        // (the one decision, `output_aspect`); a forced display aspect
        // gives it from the frame size, which only the script knows.
        let out_sar = match pipeline.output_aspect(job.input_sar.as_deref()) {
            AspectDeclaration::Sar(sar) => format!("{:?}", parse_ratio(&sar).unwrap_or(1.0)),
            AspectDeclaration::Dar(dar) => match parse_ratio(&dar) {
                Some(d) => format!("{d:?} * proc.height / proc.width"),
                None => "1.0".to_string(),
            },
            AspectDeclaration::None => "1.0".to_string(),
        };
        script = script.replace("{{PREVIEW_CLIP_OUT_SAR}}", &out_sar);
        let source_sar = job.input_sar.as_deref().and_then(parse_ratio).unwrap_or(1.0);
        script = script.replace("{{PREVIEW_CLIP_SOURCE_SAR}}", &format!("{source_sar:?}"));
        // The original goes out in the colour space the processed half is
        // delivered in: only the BT.709 conversion changes it (the matrix).
        let matrix = if job.converts_to_bt709() {
            let source = job.color_metadata();
            let range = if source.is_full_range() { "full" } else { "limited" };
            format!(
                "matrix_in_s=\"{}\", matrix_s=\"709\", range_in_s=\"{range}\", range_s=\"{range}\", ",
                source.zimg_matrix(job.input_height)
            )
        } else {
            String::new()
        };
        script = script.replace("{{PREVIEW_CLIP_MATRIX_ARGS}}", &matrix);
        script.replace(
            "{{PREVIEW_CLIP_FULL_RANGE}}",
            if job.output_color_metadata().is_full_range() { "True" } else { "False" },
        )
    }
}

/// Process an optional integer parameter.
fn process_optional_int(name: &str, value: Option<i32>, mut script: String) -> String {
    let start_tag = format!("{{{{#{}}}}}", name);
    let end_tag = format!("{{{{/{}}}}}", name);
    let placeholder = format!("{{{{{}}}}}", name);

    if let Some(val) = value {
        // Include the block with substituted value
        script = script.replace(&start_tag, "");
        script = script.replace(&end_tag, "");
        script = script.replace(&placeholder, &val.to_string());
    } else {
        // Remove the entire block
        script = remove_block(&start_tag, &end_tag, script);
    }
    script
}

/// Process an optional double parameter.
/// Render a float for the script: minimal precision, but always with a decimal
/// point so it stays a Python float.
fn format_double(val: f64) -> String {
    if val.fract() == 0.0 {
        format!("{:.1}", val)
    } else {
        format!("{:.4}", val).trim_end_matches('0').trim_end_matches('.').to_string()
    }
}

fn process_optional_double(name: &str, value: Option<f64>, mut script: String) -> String {
    let start_tag = format!("{{{{#{}}}}}", name);
    let end_tag = format!("{{{{/{}}}}}", name);
    let placeholder = format!("{{{{{}}}}}", name);

    if let Some(val) = value {
        script = script.replace(&start_tag, "");
        script = script.replace(&end_tag, "");
        script = script.replace(&placeholder, &format_double(val));
    } else {
        script = remove_block(&start_tag, &end_tag, script);
    }
    script
}

/// Process an optional boolean parameter.
/// Resolve the final OpenCL setting.
///
/// `desired` is what we'd otherwise use (macOS auto-enable or the user's choice).
/// When `user_forced` is true the user explicitly opted in, so we honor `desired`
/// as-is (their choice overrides the probe — it errors if no device, by design).
/// Otherwise, if OpenCL would be on (`Some(true)`) but no usable device is
/// detected, we downgrade to `Some(false)` (CPU NNEDI3). All other cases pass
/// through unchanged.
fn gate_opencl(desired: Option<bool>, opencl_available: bool, user_forced: bool) -> Option<bool> {
    if user_forced {
        return desired;
    }
    match desired {
        Some(true) if !opencl_available => Some(false),
        other => other,
    }
}

/// Resolve the final QTGMC denoiser, downgrading the OpenCL-only `knlmeanscl`
/// to `dfttest` when KNLMeansCL can't run here. Every other value (including
/// `None` ⇒ QTGMC's own default, and the empty string) passes through unchanged.
/// Returned as an owned `Option<String>` because the fallback replaces the
/// borrowed input with a new literal.
fn gate_knlm_denoiser(desired: Option<&str>, knlm_available: bool) -> Option<String> {
    match desired {
        Some("knlmeanscl") if !knlm_available => Some("dfttest".to_string()),
        other => other.map(|s| s.to_string()),
    }
}

fn process_optional_bool(name: &str, value: Option<bool>, mut script: String) -> String {
    let start_tag = format!("{{{{#{}}}}}", name);
    let end_tag = format!("{{{{/{}}}}}", name);
    let placeholder = format!("{{{{{}}}}}", name);

    if let Some(val) = value {
        script = script.replace(&start_tag, "");
        script = script.replace(&end_tag, "");
        script = script.replace(&placeholder, if val { "True" } else { "False" });
    } else {
        script = remove_block(&start_tag, &end_tag, script);
    }
    script
}

/// Process an optional string parameter.
fn process_optional_string(name: &str, value: Option<&str>, mut script: String) -> String {
    let start_tag = format!("{{{{#{}}}}}", name);
    let end_tag = format!("{{{{/{}}}}}", name);
    let placeholder = format!("{{{{{}}}}}", name);

    if let Some(val) = value {
        script = script.replace(&start_tag, "");
        script = script.replace(&end_tag, "");
        script = script.replace(&placeholder, val);
    } else {
        script = remove_block(&start_tag, &end_tag, script);
    }
    script
}

/// The template block each deinterlace method owns. Exactly one survives into
/// a script; `every_deinterlace_method_owns_a_block` keeps this complete.
const DEINT_METHOD_BLOCKS: [(DeinterlaceMethod, &str); 4] = [
    (DeinterlaceMethod::Qtgmc, "DEINT_QTGMC"),
    (DeinterlaceMethod::Ivtc, "DEINT_IVTC"),
    (DeinterlaceMethod::SoftTelecine, "DEINT_SOFT_TELECINE"),
    (DeinterlaceMethod::Bwdif, "DEINT_BWDIF"),
];

/// The `{{#AI_RUNTIME}}` block with `{{AI_RUNTIME_DIR}}` set to the AI runtime
/// add-on's directory, or removed when `dir` is `None`. The block imports
/// `ai_runtime.py` (beside `pipe_source.py`) and calls its `setup()`, after
/// which any later block can use `ai_runtime.session(...)` and friends.
pub(crate) fn ai_runtime_block(script: String, dir: Option<&Path>) -> String {
    match dir {
        Some(dir) => script
            .replace("{{#AI_RUNTIME}}", "")
            .replace("{{/AI_RUNTIME}}", "")
            .replace("{{AI_RUNTIME_DIR}}", &py_str(dir)),
        None => remove_block("{{#AI_RUNTIME}}", "{{/AI_RUNTIME}}", script),
    }
}

/// Keep a block's contents, removing its `{{#NAME}}` / `{{/NAME}}` tags
/// together with the newline after each, so a tag on a line of its own leaves
/// no blank line behind. (Plain `replace(tag, "")` leaves one.)
fn keep_block_lines(name: &str, script: String) -> String {
    let start_tag = format!("{{{{#{}}}}}", name);
    let end_tag = format!("{{{{/{}}}}}", name);
    script
        .replace(&format!("{}\n", start_tag), "")
        .replace(&format!("{}\n", end_tag), "")
        .replace(&start_tag, "")
        .replace(&end_tag, "")
}

/// The passes that run per field on a still-interlaced picture (issue #330),
/// each a `{{#PER_FIELD_<NAME>}}` block inside its pass's block in the
/// template. A pass that filters vertically or across time belongs here; one
/// that is field-aware already (Edge Repair, DeScratch, every resize) or
/// works per sample does not (CLAUDE.md, "Field Order").
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PerFieldPass {
    SpotLess,
    NoiseReduction,
    ChromaDenoise,
    Dehalo,
    Deblock,
    Deband,
    AntiAlias,
    Sharpen,
}

impl PerFieldPass {
    pub const ALL: [PerFieldPass; 8] = [
        PerFieldPass::SpotLess,
        PerFieldPass::NoiseReduction,
        PerFieldPass::ChromaDenoise,
        PerFieldPass::Dehalo,
        PerFieldPass::Deblock,
        PerFieldPass::Deband,
        PerFieldPass::AntiAlias,
        PerFieldPass::Sharpen,
    ];

    /// The pass's block name in the template (`{{#NAME}}`).
    pub fn block(self) -> &'static str {
        match self {
            PerFieldPass::SpotLess => "SPOTLESS",
            PerFieldPass::NoiseReduction => "NOISE_REDUCTION",
            PerFieldPass::ChromaDenoise => "CHROMA_DENOISE",
            PerFieldPass::Dehalo => "DEHALO",
            PerFieldPass::Deblock => "DEBLOCK",
            PerFieldPass::Deband => "DEBAND",
            PerFieldPass::AntiAlias => "ANTI_ALIAS",
            PerFieldPass::Sharpen => "SHARPEN",
        }
    }

    /// The tag of its per-field block: `PER_FIELD_<block>`.
    pub fn tag(self) -> String {
        format!("PER_FIELD_{}", self.block())
    }

    /// The function its block becomes in a per-field script.
    pub fn function_name(self) -> String {
        format!("_per_field_{}", self.block().to_lowercase())
    }

    /// The pass's name, for per_field()'s errors.
    pub fn label(self) -> &'static str {
        match self {
            PerFieldPass::SpotLess => "SpotLess",
            PerFieldPass::NoiseReduction => "Noise Reduction",
            PerFieldPass::ChromaDenoise => "Chroma Denoise",
            PerFieldPass::Dehalo => "Dehalo",
            PerFieldPass::Deblock => "Deblock",
            PerFieldPass::Deband => "Deband",
            PerFieldPass::AntiAlias => "Anti-aliasing",
            PerFieldPass::Sharpen => "Sharpen",
        }
    }
}

/// The `{{#tag}}` … `{{/tag}}` block (tag lines of their own) turned into a
/// function of `clip` run through `_pf.per_field()`: every line of the block
/// indented four spaces (empty lines kept empty), `return clip` added. A
/// block absent from the script (its pass is off) is left alone.
fn wrap_per_field(script: String, tag: &str, function: &str, label: &str, tff: bool) -> String {
    let start = format!("{{{{#{}}}}}\n", tag);
    let end = format!("{{{{/{}}}}}\n", tag);
    let Some(s) = script.find(&start) else { return script };
    let Some(e_rel) = script[s + start.len()..].find(&end) else { return script };
    let body_start = s + start.len();
    let body_end = body_start + e_rel;
    let body: String = script[body_start..body_end]
        .split_inclusive('\n')
        .map(|line| if line.trim().is_empty() { "\n".to_string() } else { format!("    {}", line) })
        .collect();
    let wrapped = format!(
        "def {function}(clip):\n{body}    return clip\n\n\n\
         # Still interlaced: the pass runs on each field, never the woven frame\n\
         # (issue #330, plugin_formats.per_field).\n\
         clip = _pf.per_field(clip, {function}, tff={tff}, label='{label}')\n",
        tff = if tff { "True" } else { "False" },
    );
    format!("{}{}{}", &script[..s], wrapped, &script[body_end + end.len()..])
}

/// Remove a block from start tag to end tag (including the line).
fn remove_block(start_tag: &str, end_tag: &str, mut script: String) -> String {
    while let Some(start_pos) = script.find(start_tag) {
        if let Some(end_offset) = script[start_pos..].find(end_tag) {
            let end_pos = start_pos + end_offset + end_tag.len();
            // Try to remove the whole line including newline
            let remove_end = if script[end_pos..].starts_with('\n') {
                end_pos + 1
            } else {
                end_pos
            };
            script = format!("{}{}", &script[..start_pos], &script[remove_end..]);
        } else {
            break;
        }
    }
    script
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Both templates carry the AI runtime block once, before any pass, and
    /// it imports the helper and sets it up from the substituted directory.
    #[test]
    fn ai_runtime_block_in_both_templates() {
        for kind in [ScriptKind::Encode, ScriptKind::Preview] {
            let name = format!("{kind:?}");
            let t = ScriptGenerator::template_for(kind).unwrap();
            assert_eq!(t.matches("{{#AI_RUNTIME}}").count(), 1, "{name}");
            let block_at = t.find("{{#AI_RUNTIME}}").unwrap();
            assert!(block_at > t.find("from pipe_source import").unwrap(), "{name}: after the pipe source");
            assert!(block_at < t.find("{{#DEINTERLACE}}").unwrap(), "{name}: before the passes");

            let on = ai_runtime_block(t.clone(), Some(Path::new("/x/addons/ai-runtime")));
            assert!(on.contains("import ai_runtime\n"), "{name}");
            assert!(on.contains("ai_runtime.setup('/x/addons/ai-runtime')"), "{name}");
            assert!(!on.contains("AI_RUNTIME}}"), "{name}");

            let off = ai_runtime_block(t, None);
            assert!(!off.contains("import ai_runtime"), "{name}");
            assert!(!off.contains("AI_RUNTIME"), "{name}");
        }
    }

    /// A job whose passes need no add-on (the default pipeline) never has the
    /// block, whatever the generator was told about add-ons.
    #[test]
    fn a_job_without_addon_passes_has_no_ai_runtime_block() {
        let gen = ScriptGenerator::new().unwrap().with_addons(PathBuf::from("/nonexistent"), "macos-arm64");
        let pipeline = ProcessingPipeline::default();
        assert!(pipeline.required_addons().is_empty());
        gen.ensure_methods_ready(&pipeline).unwrap();
        let script = gen.substitute_addons(gen.template.clone(), &pipeline);
        assert!(!script.contains("ai_runtime"));
    }

    /// A method missing from DEINT_METHOD_BLOCKS keeps every other method's
    /// block in its script (issue #108). The match has no catch-all, so a new
    /// variant fails to compile here until it is listed.
    #[test]
    fn every_deinterlace_method_owns_a_block() {
        for method in [
            DeinterlaceMethod::Qtgmc,
            DeinterlaceMethod::Ivtc,
            DeinterlaceMethod::SoftTelecine,
            DeinterlaceMethod::Bwdif,
        ] {
            match method {
                DeinterlaceMethod::Qtgmc
                | DeinterlaceMethod::Ivtc
                | DeinterlaceMethod::SoftTelecine
                | DeinterlaceMethod::Bwdif => {}
            }
            assert_eq!(
                DEINT_METHOD_BLOCKS.iter().filter(|(m, _)| *m == method).count(),
                1,
                "{method:?} must own exactly one block"
            );
        }
    }

    #[test]
    fn templates_load_with_lf_endings_only() {
        // Guards the CRLF normalization in load_template_by_name. Without it,
        // any substitution spanning a line break stops matching on a Windows
        // checkout — and does so silently, leaving a plausible-looking script.
        // This assertion is the cheap counterpart to test_132, which only
        // catches it on the platform that has the problem.
        {
            let name = TEMPLATE_FILE;
            let t = ScriptGenerator::load_template_by_name(name)
                .unwrap_or_else(|e| panic!("load {name}: {e}"));
            assert!(
                !t.contains('\r'),
                "{name} kept CR characters — CRLF normalization was dropped"
            );
        }
    }

    #[test]
    fn test_remove_block() {
        let input = "before\n{{#TEST}}content{{/TEST}}\nafter";
        let result = remove_block("{{#TEST}}", "{{/TEST}}", input.to_string());
        assert_eq!(result, "before\nafter");
    }

    #[test]
    fn test_process_optional_int_with_value() {
        let input = "prefix{{#NUM}}value={{NUM}},{{/NUM}}suffix";
        let result = process_optional_int("NUM", Some(42), input.to_string());
        assert_eq!(result, "prefixvalue=42,suffix");
    }

    #[test]
    fn test_process_optional_int_without_value() {
        let input = "prefix{{#NUM}}value={{NUM}},{{/NUM}}suffix";
        let result = process_optional_int("NUM", None, input.to_string());
        assert_eq!(result, "prefixsuffix");
    }

    #[test]
    fn test_gate_opencl_disables_auto_when_unavailable() {
        // Auto-enabled OpenCL with no device → CPU fallback.
        assert_eq!(gate_opencl(Some(true), false, false), Some(false));
    }

    #[test]
    fn test_gate_opencl_user_forced_overrides_probe() {
        // User explicitly enabled OpenCL → honored even if the probe found nothing.
        assert_eq!(gate_opencl(Some(true), false, true), Some(true));
        assert_eq!(gate_opencl(Some(true), true, true), Some(true));
    }

    #[test]
    fn test_gate_opencl_passthrough() {
        assert_eq!(gate_opencl(Some(true), true, false), Some(true));
        assert_eq!(gate_opencl(Some(false), false, false), Some(false));
        assert_eq!(gate_opencl(None, false, false), None);
        assert_eq!(gate_opencl(None, true, false), None);
    }

    #[test]
    fn test_gate_knlm_denoiser_falls_back_when_unavailable() {
        // knlmeanscl selected but unusable → dfttest.
        assert_eq!(
            gate_knlm_denoiser(Some("knlmeanscl"), false),
            Some("dfttest".to_string())
        );
    }

    #[test]
    fn test_gate_knlm_denoiser_passthrough() {
        // knlmeanscl kept when usable.
        assert_eq!(
            gate_knlm_denoiser(Some("knlmeanscl"), true),
            Some("knlmeanscl".to_string())
        );
        // Other denoisers untouched regardless of knlm availability.
        assert_eq!(
            gate_knlm_denoiser(Some("dfttest"), false),
            Some("dfttest".to_string())
        );
        assert_eq!(
            gate_knlm_denoiser(Some("fft3dfilter"), false),
            Some("fft3dfilter".to_string())
        );
        // Unset → QTGMC's own default (no override).
        assert_eq!(gate_knlm_denoiser(None, false), None);
    }
}
