//! Processing pipeline containing all video processing passes.

use serde::{Deserialize, Serialize};

use super::frame_rate_parameters::gcd;

use super::{
    AntiAliasParameters, GeometryParameters, GrainParameters, StabilizeParameters,
    ChromaDenoiseParameters, ChromaFixParameters, ColorCorrectionParameters, CropResizeParameters,
    DebandParameters, DeblockParameters, DehaloParameters, DeinterlaceMethod, DeScratchParameters,
    SpotLessParameters, SharpenParameters, NoiseReductionParameters, QTGMCParameters, FrameRateParameters, FrameRateMethod, NoiseReductionMethod, DeflickerParameters, EdgeRepairParameters, GhostRemovalParameters, DescaleParameters, FaceRestoreParameters, ColorizeParameters, AudioRestorationParameters, UnblendParameters, UNBLEND_WINDOW, UNBLEND_REACH,};
use super::AspectDeclaration;

/// Minimum temporal context (frames on each side of the target) a windowed
/// preview decodes, regardless of which filters are enabled. Motion-compensated
/// filters (QTGMC) need neighbours; this floor preserves the old fixed 11-frame
/// (5-per-side) window so preview quality never regresses when a pipeline's
/// declared radius is small.
pub const MIN_PREVIEW_RADIUS: u32 = 5;

/// A span of *source* (input-side) frames, with whether the mapping that
/// produced it is frame-exact. `exact = false` means the span is the best
/// available estimate (data-dependent decimation, or a synthesized/interpolated
/// output frame with no single source origin) and a consumer should treat the
/// result as approximate.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub struct SourceSpan {
    pub start: u64,
    pub end: u64,
    pub exact: bool,
}

/// Which output frame a preview of one source frame renders, and how the
/// preview script has to be set up to render exactly that frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PreviewOutput {
    /// The frame to take from the preview script's output clip.
    pub local_index: u64,
    /// Copies of the window's first frame to put in front of the Frame Rate
    /// pass's input, so its retime runs in the same phase as the encode's.
    pub rate_pad: u64,
    /// Which of the source frame's output frames this is (from 0), and how
    /// many it has: 2 under a ×2 frame rate or double-rate deinterlacing.
    pub sub_frame: u64,
    pub sub_frames: u64,
    /// Made by interpolation rather than taken from a source frame.
    pub generated: bool,
    /// The encode's output index of this frame (0 at the in-point; negative
    /// for a frame before it), counted at the end of the pipeline. Under a
    /// decimation it assumes the target's cycle dropped a frame after the
    /// target; [`DecimatePreview::after_drop_encode_index`] is the other case.
    pub encode_index: i64,
    /// The same as `rate_pad`, for the Unblend pass: copies of its input's
    /// first frame so its phase (srestore's `n mod denm`) is the encode's.
    pub unblend_pad: u64,
    /// Index, in Unblend's padded input, of the encode's first frame (or of
    /// the window's first real frame when the encode started earlier). Its
    /// detector never reads frames before it, so the padding — and frames
    /// before an in-point — never feed a decision the encode doesn't make.
    pub unblend_origin: u64,
    /// How the preview runs a decimation (IVTC, Soft Telecine at 29.97) in
    /// the encode's phase, and the output to show if VDecimate dropped a
    /// frame of the target's cycle at or before it (task #46).
    pub decimate: Option<DecimatePreview>,
}

/// A decimation in the preview (task #46). VDecimate drops one frame of every
/// `cycle`, counting cycles from its clip's first frame, and decides each
/// cycle from that cycle's frames and the frame before it (a clip's frame 0
/// gets a fixed metric instead). So the preview runs it on a clip arranged as
/// the encode's: the window's frames before the in-point dropped, copies of
/// the first frame in front to put the cycles in the encode's phase, and the
/// clip ended where the encode's does. Which frame of the target's cycle goes
/// depends on the picture, so the script reads it and picks between the two
/// outputs `preview_output` computed (`corr` 0: the drop is after the target,
/// 1: at or before it).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DecimatePreview {
    pub cycle: u64,
    /// Window frames before the in-point, dropped before the pass.
    pub skip: u64,
    /// Copies of the (first kept) first frame put in front.
    pub pad: u64,
    /// The target's index in that clip.
    pub target: u64,
    /// How many of that clip's frames are real, when the encode ends inside
    /// the window (0: it doesn't, keep them all).
    pub real_len: u64,
    /// The clip's length after its last cycle is filled with copies of its
    /// last real frame, as the encode's pipe does for Soft Telecine
    /// (`pipe_frames`); equal to `real_len` otherwise.
    pub len: u64,
    /// `local_index`, `sub_frame`, `sub_frames` and `generated` when the
    /// target's cycle lost a frame at or before the target.
    pub after_drop: (u64, u64, u64, bool),
    /// `encode_index` in that case.
    pub after_drop_encode_index: i64,
}

/// How one pass relates its *input* clip to its *output* clip on the frame
/// timeline. Two operations matter to the rest of the system: a forward count
/// (the progress total) and an inverse window (which source frames produce a
/// given output frame, for preview/seek). See `ProcessingPipeline::output_count`
/// / `invert` for how these compose across a pipeline.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub enum FrameMap {
    /// Count and index unchanged. `radius` = temporal neighbours the filter
    /// reads to compute one frame (denoise, sharpen, single-rate QTGMC…).
    Identity { radius: u32 },

    /// Each input frame fans out to `factor` contiguous output frames.
    /// QTGMC FPSDivisor=1 → factor 2 (one output frame per field). Exact.
    Fanout { factor: u32, radius: u32 },

    /// Drop frames on a fixed cycle: keep `keep` of every `cycle`
    /// (VDecimate / IVTC, cycle 5 keep 4 → 30→24). The count is exact, but
    /// *which* frame is dropped is data-dependent, so the inverse is approximate.
    Decimate { cycle: u32, keep: u32 },

    /// Rational retime of the timeline (frame-rate conversion / interpolation).
    /// `synthesizes` = output frames may have no single source origin (motion
    /// interpolation) → inverse is a blended, inexact range.
    Retime { num: u32, den: u32, synthesizes: bool, radius: u32 },
}

#[allow(dead_code)]
impl FrameMap {
    /// Output frame count given an input frame count. (Progress / total.)
    pub fn output_count(&self, n_in: u64) -> u64 {
        match *self {
            FrameMap::Identity { .. } => n_in,
            FrameMap::Fanout { factor, .. } => n_in * factor as u64,
            FrameMap::Decimate { cycle, keep } => n_in * keep as u64 / cycle as u64,
            FrameMap::Retime { num, den, .. } => n_in * num as u64 / den as u64,
        }
    }

    /// How the map scales the frame rate, as num/den: a pass that emits more
    /// frames over the same duration raises the rate by the same factor.
    pub fn rate_factor(&self) -> (u64, u64) {
        match *self {
            FrameMap::Identity { .. } => (1, 1),
            FrameMap::Fanout { factor, .. } => (factor as u64, 1),
            FrameMap::Decimate { cycle, keep } => (keep as u64, cycle as u64),
            FrameMap::Retime { num, den, .. } => (num as u64, den as u64),
        }
    }

    /// Map an output frame index back to the input-side source frames that
    /// produce it. (Preview / seek.)
    pub fn inverse(&self, m: u64) -> SourceSpan {
        match *self {
            FrameMap::Identity { .. } => SourceSpan { start: m, end: m, exact: true },

            // output frames [k*factor .. k*factor+factor) all come from source k
            FrameMap::Fanout { factor, .. } => {
                let s = m / factor as u64;
                SourceSpan { start: s, end: s, exact: true }
            }

            // best-effort: assume kept frames are evenly spaced within each cycle.
            // Off by ≤1 from the true kept frame, and the dropped one is a
            // near-duplicate, so visually negligible — but mark it inexact.
            FrameMap::Decimate { cycle, keep } => {
                let c = m / keep as u64;
                let i = m % keep as u64;
                let s = c * cycle as u64 + i * cycle as u64 / keep as u64;
                SourceSpan { start: s, end: s, exact: false }
            }

            FrameMap::Retime { num, den, synthesizes, .. } => {
                let lo = m * den as u64 / num as u64;
                let hi = (m * den as u64 + num as u64 - 1) / num as u64; // ceil
                SourceSpan { start: lo, end: hi.max(lo), exact: !synthesizes }
            }
        }
    }

    /// Temporal neighbours (each side) the filter reads to compute one frame.
    pub fn radius(&self) -> u32 {
        match *self {
            FrameMap::Identity { radius }
            | FrameMap::Fanout { radius, .. }
            | FrameMap::Retime { radius, .. } => radius,
            // The preview runs the decimation on the target's whole cycle,
            // the frame before it (VDecimate compares each frame with the
            // previous one) and that frame's field-match neighbour (task #46).
            FrameMap::Decimate { cycle, .. } => cycle + 1,
        }
    }
}

/// Defines the type of each processing pass.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
pub enum PassType {
    Deinterlace,
    /// Recover the original frames of a blended frame-rate conversion.
    Unblend,
    DeScratch,
    SpotLess,
    /// Undo a studio's upscale and upscale again properly.
    Descale,
    NoiseReduction,
    ChromaDenoise,
    Dehalo,
    Deblock,
    Deband,
    Sharpen,
    AntiAlias,
    Stabilize,
    Geometry,
    Grain,
    /// Remove brightness pulsing between frames.
    Deflicker,
    /// Remove the displaced echo RF and cable distribution leave behind.
    GhostRemoval,
    /// Rebuild the dirty rows and columns at the frame border.
    EdgeRepair,
    /// Frame-rate conversion (standards conversion, not smoothing).
    FrameRate,
    ColorCorrection,
    ChromaFixes,
    CropResize,
    /// Restore faces with a neural network (an add-on).
    FaceRestore,
    /// Colour black-and-white footage with a neural network (an add-on).
    Colorize,
}

#[allow(dead_code)]
impl PassType {
    /// Get display name for the pass.
    pub fn display_name(&self) -> &'static str {
        match self {
            PassType::Deinterlace => "Deinterlace",
            PassType::Unblend => "Unblend (SRestore)",
            PassType::DeScratch => "DeScratch",
            PassType::SpotLess => "SpotLess",
            PassType::NoiseReduction => "Noise Reduction",
            PassType::ChromaDenoise => "Chroma Denoise",
            PassType::Dehalo => "Dehalo",
            PassType::Deblock => "Deblock",
            PassType::Deband => "Deband",
            PassType::Sharpen => "Sharpen",
            PassType::AntiAlias => "Anti-Aliasing",
            PassType::Stabilize => "Stabilize",
            PassType::Geometry => "Rotate / Flip",
            PassType::Grain => "Film Grain",
            PassType::Deflicker => "Deflicker",
            PassType::GhostRemoval => "Ghost Removal",
            PassType::Descale => "Descale",
            PassType::EdgeRepair => "Edge Repair",
            PassType::FrameRate => "Frame Rate",
            PassType::ColorCorrection => "Color Correction",
            PassType::ChromaFixes => "Chroma Fixes",
            PassType::CropResize => "Crop / Resize",
            PassType::FaceRestore => "Face Restoration",
            PassType::Colorize => "Colourisation",
        }
    }

    /// Get description for the pass.
    pub fn description(&self) -> &'static str {
        match self {
            PassType::Deinterlace => "Deinterlace (QTGMC) or inverse telecine (IVTC)",
            PassType::Unblend => "Recover the original frames of a blended frame-rate conversion",
            PassType::DeScratch => "Remove vertical scratches from scanned film",
            PassType::SpotLess => "Remove dust, dirt, and temporal spots from film",
            PassType::NoiseReduction => "Reduce video noise and grain",
            PassType::ChromaDenoise => "Remove blotchy colour noise (CCD)",
            PassType::Dehalo => "Remove halo artifacts around edges",
            PassType::Deblock => "Remove compression block artifacts",
            PassType::Deband => "Remove color banding from gradients",
            PassType::Sharpen => "Sharpen edges and enhance detail",
            PassType::AntiAlias => "Smooth stair-stepping on diagonal edges",
            PassType::Stabilize => "Remove shake, gate weave and frame-height breathing",
            PassType::Geometry => "Rotate or mirror the picture",
            PassType::Grain => "Add film grain back after denoising",
            PassType::Deflicker => "Even out brightness pulsing between frames",
            PassType::GhostRemoval => "Remove the displaced echo RF and cable distribution leave behind",
            PassType::Descale => "Undo a studio's upscale, then upscale again cleanly",
            PassType::EdgeRepair => "Rebuild the dirty rows and columns at the frame border",
            PassType::FrameRate => "Convert between PAL and NTSC, or to any frame rate",
            PassType::ColorCorrection => "Adjust brightness, contrast, and colors",
            PassType::ChromaFixes => "Fix chroma bleeding and crawl artifacts",
            PassType::CropResize => "Crop borders and resize output",
            PassType::FaceRestore => "Restore detail in blurry, low-resolution faces with AI",
            PassType::Colorize => "Colour black-and-white footage with AI",
        }
    }
}

/// Container for all processing pass parameters.
/// Defines the complete video processing pipeline.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProcessingPipeline {
    /// Deinterlacing pass parameters (QTGMC).
    #[serde(default)]
    pub deinterlace: QTGMCParameters,

    /// DeScratch pass parameters (scratch removal).
    #[serde(default)]
    pub descratch: DeScratchParameters,

    /// SpotLess pass parameters (spot/dirt removal).
    #[serde(default)]
    pub spotless: SpotLessParameters,

    /// Noise reduction pass parameters.
    #[serde(default)]
    pub noise_reduction: NoiseReductionParameters,

    /// Chroma denoise pass parameters (CCD).
    #[serde(default)]
    pub chroma_denoise: ChromaDenoiseParameters,

    /// Dehalo pass parameters.
    #[serde(default)]
    pub dehalo: DehaloParameters,

    /// Deblock pass parameters.
    #[serde(default)]
    pub deblock: DeblockParameters,

    /// Deband pass parameters (f3kdb).
    #[serde(default)]
    pub deband: DebandParameters,

    /// Sharpening pass parameters.
    #[serde(default)]
    pub sharpen: SharpenParameters,

    /// Anti-aliasing pass parameters.
    #[serde(default)]
    pub anti_alias: AntiAliasParameters,

    /// Stabilisation pass parameters.
    #[serde(default)]
    pub stabilize: StabilizeParameters,

    /// Rotate/flip pass parameters.
    #[serde(default)]
    pub geometry: GeometryParameters,

    /// Film grain pass parameters.
    #[serde(default)]
    pub grain: GrainParameters,

    /// Brightness flicker removal. Off by default.
    #[serde(default)]
    pub deflicker: DeflickerParameters,

    #[serde(default)]
    pub ghost_removal: GhostRemovalParameters,

    #[serde(default)]
    pub descale: DescaleParameters,

    #[serde(default)]
    pub edge_repair: EdgeRepairParameters,

    /// Frame-rate conversion. Off by default.
    #[serde(default)]
    pub frame_rate: FrameRateParameters,

    /// Unblend (SRestore), right after deinterlacing. Off by default.
    #[serde(default)]
    pub unblend: UnblendParameters,

    /// Color correction pass parameters.
    #[serde(default)]
    pub color_correction: ColorCorrectionParameters,

    /// Chroma fix pass parameters.
    #[serde(default)]
    pub chroma_fixes: ChromaFixParameters,

    /// Crop and resize pass parameters.
    #[serde(default)]
    pub crop_resize: CropResizeParameters,

    /// Face restoration (RestoreFormer++ / GFPGAN / CodeFormer). Off by default.
    #[serde(default)]
    pub face_restore: FaceRestoreParameters,

    /// Colourisation (DDColor / DeOldify Video). Off by default.
    #[serde(default)]
    pub colorize: ColorizeParameters,
    /// Audio restoration. Not a VapourSynth pass — it is rendered by ffmpeg
    /// before the encode (`audio_restoration.rs`) — so it is not in
    /// `PassType` or `enabled_passes`, which describe the picture.
    #[serde(default)]
    pub audio: AudioRestorationParameters,
}

impl Default for ProcessingPipeline {
    fn default() -> Self {
        Self {
            deinterlace: QTGMCParameters::default(),
            descratch: DeScratchParameters::default(),
            spotless: SpotLessParameters::default(),
            noise_reduction: NoiseReductionParameters::default(),
            chroma_denoise: ChromaDenoiseParameters::default(),
            dehalo: DehaloParameters::default(),
            deblock: DeblockParameters::default(),
            deband: DebandParameters::default(),
            sharpen: SharpenParameters::default(),
            anti_alias: AntiAliasParameters::default(),
            stabilize: StabilizeParameters::default(),
            geometry: GeometryParameters::default(),
            grain: GrainParameters::default(),
            deflicker: DeflickerParameters::default(),
            ghost_removal: GhostRemovalParameters::default(),
            descale: DescaleParameters::default(),
            edge_repair: EdgeRepairParameters::default(),
            frame_rate: FrameRateParameters::default(),
            unblend: UnblendParameters::default(),
            color_correction: ColorCorrectionParameters::default(),
            chroma_fixes: ChromaFixParameters::default(),
            crop_resize: CropResizeParameters::default(),
            face_restore: FaceRestoreParameters::default(),
            colorize: ColorizeParameters::default(),
            audio: AudioRestorationParameters::default(),
        }
    }
}

#[allow(dead_code)]
/// Whether a soft-telecine source decoded at `fps` carries 3:2 pulldown
/// repeats for the Soft Telecine method to remove (issue #174): only at
/// 29.97 or 30 fps. A DVD's MPEG-2 header says 29.97, and the decode then
/// holds 5 slots for every 4 film frames. A stream stored at its film rate
/// (23.976 or 24, its repeat flags only in the bitstream) decodes to the film
/// frames themselves, and removing one in five drops real frames. Any other
/// rate (PAL's 24 -> 25 pulldown would need a cycle of 25) is left alone.
/// The app's twin is `VideoInfo.softTelecineDecimates`.
pub fn soft_telecine_decimates_at(fps: f64) -> bool {
    (fps - 30000.0 / 1001.0).abs() < 0.05 || (fps - 30.0).abs() < 0.05
}

impl ProcessingPipeline {
    /// Create a pipeline from legacy QTGMC-only parameters.
    pub fn from_legacy(qtgmc_params: &QTGMCParameters) -> Self {
        Self {
            deinterlace: qtgmc_params.clone(),
            descratch: DeScratchParameters { enabled: false, ..Default::default() },
            spotless: SpotLessParameters { enabled: false, ..Default::default() },
            noise_reduction: NoiseReductionParameters { enabled: false, ..Default::default() },
            chroma_denoise: ChromaDenoiseParameters { enabled: false, ..Default::default() },
            dehalo: DehaloParameters { enabled: false, ..Default::default() },
            deblock: DeblockParameters { enabled: false, ..Default::default() },
            deband: DebandParameters { enabled: false, ..Default::default() },
            sharpen: SharpenParameters { enabled: false, ..Default::default() },
            anti_alias: AntiAliasParameters { enabled: false, ..Default::default() },
            stabilize: StabilizeParameters { enabled: false, ..Default::default() },
            geometry: GeometryParameters { enabled: false, ..Default::default() },
            grain: GrainParameters { enabled: false, ..Default::default() },
            deflicker: DeflickerParameters { enabled: false, ..Default::default() },
            ghost_removal: GhostRemovalParameters { enabled: false, ..Default::default() },
            descale: DescaleParameters::default(),
            edge_repair: EdgeRepairParameters { enabled: false, ..Default::default() },
            frame_rate: FrameRateParameters { enabled: false, ..Default::default() },
            unblend: UnblendParameters::default(),
            color_correction: ColorCorrectionParameters { enabled: false, ..Default::default() },
            chroma_fixes: ChromaFixParameters { enabled: false, ..Default::default() },
            crop_resize: CropResizeParameters { enabled: false, ..Default::default() },
            face_restore: FaceRestoreParameters::default(),
            colorize: ColorizeParameters::default(),
            audio: AudioRestorationParameters::default(),
        }
    }

    /// Get the ordered list of enabled passes.
    pub fn enabled_passes(&self) -> Vec<PassType> {
        let mut passes = Vec::new();

        // Order: deinterlace, damage, noise, dehalo, deblock, deband, anti-alias,
        // chroma, colourisation, color, stabilize, rotate, crop + resize, face
        // restoration, then sharpen, grain, frame rate.
        if self.deinterlace_enabled() {
            passes.push(PassType::Deinterlace);
        }
        // Unblend reads the blends exactly as the deinterlacer leaves them:
        // every later pass that averages frames (denoising, deflicker), adds
        // frame-to-frame differences (grain, sharpening) or resizes changes
        // what its detector measures.
        if self.unblend.enabled {
            passes.push(PassType::Unblend);
        }
        // Edge repair must precede every spatial filter, or denoising and
        // sharpening smear the bad rows inward — and it must precede the resize,
        // or resampling spreads them. After deinterlacing rather than first, so
        // it works on progressive output when deinterlacing is on.
        if self.edge_repair.has_effect() {
            passes.push(PassType::EdgeRepair);
        }
        // Ghosting is a per-line echo in luma; removing it before the denoise
        // stops the denoiser averaging the echo into the picture.
        if self.ghost_removal.has_effect() {
            passes.push(PassType::GhostRemoval);
        }
        // Deflicker must follow deinterlacing — field-doubled frames break
        // every temporal comparison it makes — and precede the dirt and
        // denoise passes, which all assume a stable exposure.
        if self.deflicker.enabled {
            passes.push(PassType::Deflicker);
        }
        if self.descratch.enabled {
            passes.push(PassType::DeScratch);
        }
        if self.spotless.enabled {
            passes.push(PassType::SpotLess);
        }
        // Descale needs the studio's upscale exactly as it was: before any
        // denoise, deblock or sharpen changes the picture it inverts.
        if self.descale.enabled {
            passes.push(PassType::Descale);
        }
        if self.noise_reduction.enabled {
            passes.push(PassType::NoiseReduction);
        }
        // Chroma noise is removed with the rest of the denoising, before the
        // deband/sharpen steps that would otherwise amplify it.
        if self.chroma_denoise.enabled {
            passes.push(PassType::ChromaDenoise);
        }
        if self.dehalo.enabled {
            passes.push(PassType::Dehalo);
        }
        if self.deblock.enabled {
            passes.push(PassType::Deblock);
        }
        if self.deband.enabled {
            passes.push(PassType::Deband);
        }
        // Anti-aliasing before sharpening: sharpening stair-stepped edges
        // makes the stepping more visible, not less.
        if self.anti_alias.enabled {
            passes.push(PassType::AntiAlias);
        }
        if self.chroma_fixes.enabled {
            passes.push(PassType::ChromaFixes);
        }
        // Colourisation follows the cleanup (a denoised, deblocked grey picture
        // is what the model should judge, and its colour should not be
        // denoised or deblocked again) and Chroma Fixes (which repair the
        // source's chroma, which colourisation replaces), and precedes Colour
        // Correction, so the result can be graded. Before the resize: the
        // model sees a fixed-size copy either way, and the chroma is rebuilt
        // at the source's size, so the resize then treats it as any chroma.
        if self.colorize.enabled {
            passes.push(PassType::Colorize);
        }
        if self.color_correction.enabled {
            passes.push(PassType::ColorCorrection);
        }
        // Stabilisation shifts the picture within the frame, so it runs last
        // before framing — that way a crop can remove the edges it exposes.
        if self.stabilize.enabled {
            passes.push(PassType::Stabilize);
        }
        // Rotation swaps width and height, so it has to settle before any
        // framing decision is made. It also must follow deinterlacing: fields
        // run horizontally, so turning a still-interlaced clip shears them.
        if self.geometry.has_effect() {
            passes.push(PassType::Geometry);
        }
        // Crop and resize are one pass and run together, crop first. The crop
        // used to run ahead of everything else, which meant it could not
        // remove the edges Stabilize exposes (issue #109). Listed whenever it
        // is on, not only when it crops or resizes: it also upscales, pads,
        // squares pixels and converts BT.601 to BT.709 at any size, and the
        // app decides subtitle-only mode from this list.
        if self.crop_resize.enabled {
            passes.push(PassType::CropResize);
        }

        // Faces are restored at the delivered resolution, after the resize:
        // an upscale gives the restorer more pixels per face, and a downscale
        // after it would soften the detail it recovered. Before sharpening,
        // which would otherwise sharpen the VHS face only to have it replaced,
        // and before grain, which puts texture back over the smooth result.
        if self.face_restore.enabled {
            passes.push(PassType::FaceRestore);
        }

        // Sharpening follows the resize (issue #109), so it works on the
        // delivered pixels: sharpened earlier, a downscale softens the edges
        // again and an upscale enlarges the halos. It still follows
        // anti-aliasing, and precedes the grain it would otherwise exaggerate.
        if self.sharpen.enabled {
            passes.push(PassType::Sharpen);
        }

        // Grain goes last of the video passes. Added before the resize it is
        // resampled away; before the deband it is smoothed away. Measured, and
        // the reason this pass sits after framing rather than with the other
        // enhancement steps.
        if self.grain.has_effect() {
            passes.push(PassType::Grain);
        }

        // Frame rate conversion is genuinely last. It resamples the timeline, so
        // running it before anything temporal would have every later pass work
        // on invented frames rather than photographed ones.
        if self.frame_rate.enabled {
            passes.push(PassType::FrameRate);
        }

        passes
    }

    /// Check if deinterlacing is enabled.
    fn deinterlace_enabled(&self) -> bool {
        self.deinterlace.enabled
    }

    /// Get count of enabled passes.
    pub fn enabled_pass_count(&self) -> usize {
        let mut count = 0;
        if self.deinterlace.enabled { count += 1; }
        if self.unblend.enabled { count += 1; }
        if self.descratch.enabled { count += 1; }
        if self.spotless.enabled { count += 1; }
        if self.noise_reduction.enabled { count += 1; }
        if self.dehalo.enabled { count += 1; }
        if self.deblock.enabled { count += 1; }
        if self.deband.enabled { count += 1; }
        if self.sharpen.enabled { count += 1; }
        if self.color_correction.enabled { count += 1; }
        if self.chroma_fixes.enabled { count += 1; }
        if self.crop_resize.enabled { count += 1; }
        if self.face_restore.enabled { count += 1; }
        if self.colorize.enabled { count += 1; }
        count
    }

    /// Whether this pipeline interpolates with RIFE, which needs a GPU probe
    /// before its script can be generated.
    pub fn uses_rife(&self) -> bool {
        self.frame_rate.enabled && self.frame_rate.method == FrameRateMethod::Rife
    }

    /// Whether this pipeline upscales with a neural model (Real-ESRGAN /
    /// Real-CUGAN), which needs a GPU probe before its script can be generated.
    pub fn uses_ai_upscale(&self) -> bool {
        self.crop_resize.uses_ai_upscale()
    }

    /// Whether that model is AnimeJaNai, whose models are an add-on that must
    /// also be installed.
    pub fn uses_animejanai(&self) -> bool {
        self.crop_resize.uses_animejanai()
    }

    /// The manifest add-ons (`app/assets/addons/`, see `addons.rs`) each
    /// enabled feature of this pipeline needs. `ScriptGenerator` refuses the
    /// job, naming them and Settings → Add-ons, unless all are installed, and
    /// emits the `{{#AI_RUNTIME}}` block when any of them needs the AI runtime.
    ///
    /// A pass that runs a model from an add-on adds an entry here when
    /// enabled (a model add-on whose manifest `requires` `ai-runtime`).
    ///
    /// Picture passes only. Audio restoration's DeepFilterNet add-on is
    /// checked by `audio_restoration` when the track is rendered: a preview
    /// never touches the audio, so it must not be refused for it.
    pub fn required_addons(&self) -> Vec<crate::addons::AddonNeed> {
        let mut needs = Vec::new();
        if self.face_restore.enabled {
            needs.push(crate::addons::AddonNeed {
                feature: "Face restoration",
                ids: self.face_restore.required_addons(),
            });
        }
        if self.colorize.enabled {
            needs.push(crate::addons::AddonNeed {
                feature: "Colourisation",
                ids: self.colorize.required_addons(),
            });
        }
        // Crop & Resize's add-on upscalers (`upscale_addons.rs`).
        if let Some((id, feature)) = self.crop_resize.upscale_addon() {
            needs.push(crate::addons::AddonNeed { feature, ids: vec![id] });
        }
        // RIFE's model (the plugin is in the deps bundle; see `gpu_plugin.rs`).
        if self.uses_rife() {
            needs.push(crate::addons::AddonNeed {
                feature: "AI interpolation (RIFE)",
                ids: vec![crate::gpu_plugin::RIFE_ADDON],
            });
        }
        needs
    }

    /// Whether this pipeline denoises with KNLMeans, which needs a working
    /// OpenCL device before its script can be generated.
    pub fn uses_knlm(&self) -> bool {
        self.noise_reduction.enabled
            && self.noise_reduction.method == NoiseReductionMethod::KnlMeans
    }

    /// The frame-timeline map each enabled pass imposes, in application order.
    /// Only the deinterlace pass changes the count today; the rest are identity
    /// (with a small temporal radius for context-sensitive filters).
    pub fn frame_maps(&self) -> Vec<FrameMap> {
        self.enabled_passes()
            .into_iter()
            .map(|p| self.frame_map_for(p))
            .collect()
    }

    /// The `FrameMap` for a single pass, derived from its parameters.
    fn frame_map_for(&self, pass: PassType) -> FrameMap {
        match pass {
            PassType::Deinterlace => self.deinterlace_frame_map(),
            // Temporal filters need neighbours for a correct windowed preview,
            // but don't change the frame count.
            PassType::NoiseReduction => FrameMap::Identity {
                radius: self.noise_reduction.temporal_radius(),
            },
            // CCD is spatial at temporal_radius 0, temporal above it.
            PassType::ChromaDenoise => FrameMap::Identity {
                radius: self.chroma_denoise.radius(),
            },
            PassType::SpotLess => FrameMap::Identity { radius: 2 },
            // Stab's temporal average plus, for auto pitch, the measured pairs
            // either side (issue #150).
            PassType::Stabilize => FrameMap::Identity { radius: self.stabilize.radius() },
            PassType::DeScratch => FrameMap::Identity { radius: 1 },
            PassType::Deflicker => FrameMap::Identity { radius: self.deflicker.radius() },
            PassType::EdgeRepair => FrameMap::Identity { radius: 0 },
            PassType::GhostRemoval => FrameMap::Identity { radius: 0 },
            PassType::Descale => FrameMap::Identity { radius: 0 },
            // mpeg2stinx limits each change by the neighbouring frames.
            PassType::Deblock => FrameMap::Identity {
                radius: if self.deblock.method == super::DeblockMethod::Mpeg2Stinx { 1 } else { 0 },
            },
            // Restored faces are blended with their neighbours', whose landmarks
            // are smoothed over theirs: twice the smoothing radius.
            PassType::FaceRestore => FrameMap::Identity { radius: self.face_restore.frames_read_either_side() },
            // Each frame's colour is averaged with the predictions r frames
            // either side.
            PassType::Colorize => FrameMap::Identity { radius: self.colorize.temporal_radius() },
            // The one pass that emits a Retime. The ratio is known up front, so
            // the count is exact; `synthesizes` is true only for the
            // interpolating method, where an output frame has no single source.
            PassType::FrameRate => self.frame_rate_frame_map(),
            // Decimates to its target. Its decisions replay UNBLEND_WINDOW
            // frames, so a preview must decode that far back.
            PassType::Unblend => self.unblend_frame_map(),
            // Purely spatial passes.
            _ => FrameMap::Identity { radius: 0 },
        }
    }

    /// Frame mapping for the frame rate pass.
    ///
    /// Needs the source rate, which `VideoJob::effective_pipeline` fills in;
    /// a pipeline built without one reports the identity. Reporting a wrong
    /// fixed ratio here would make the progress total and the preview seek
    /// disagree with the output.
    fn frame_rate_frame_map(&self) -> FrameMap {
        // Without a source rate we cannot know the ratio, and a wrong fixed
        // ratio is worse than none: it would make the progress total and the
        // preview index disagree with what the encoder actually receives.
        match self.frame_rate_input_fps().and_then(|(n, d)| self.frame_rate.ratio_against(n, d)) {
            Some((num, den)) => FrameMap::Retime {
                num,
                den,
                // Interpolated frames have no single source origin, so the
                // preview's inverse mapping is a blended range, not a frame.
                synthesizes: self.frame_rate.method.synthesizes(),
                radius: 1,
            },
            None => FrameMap::Identity { radius: 1 },
        }
    }

    /// The rate the frame rate pass converts *from*: the source rate as
    /// changed by every pass ahead of it. Double-rate deinterlacing hands it
    /// 50p from a 25i source, and its target is absolute, so the ratio has to
    /// be taken against that, not against the source.
    fn frame_rate_input_fps(&self) -> Option<(u32, u32)> {
        let (num, den) = self.rate_before(PassType::FrameRate);
        let (num, den) = (
            self.frame_rate.source_fps_num? as u64 * num,
            self.frame_rate.source_fps_den? as u64 * den,
        );
        let g = gcd(num, den);
        Some((u32::try_from(num / g).ok()?, u32::try_from(den / g).ok()?))
    }

    /// The rate Unblend converts from: the source rate as changed by the
    /// passes ahead of it (×2 after double-rate deinterlacing).
    pub fn unblend_input_fps(&self) -> Option<(u32, u32)> {
        let (num, den) = self.rate_before(PassType::Unblend);
        let (num, den) = (
            self.unblend.source_fps_num? as u64 * num,
            self.unblend.source_fps_den? as u64 * den,
        );
        let g = gcd(num, den);
        Some((u32::try_from(num / g).ok()?, u32::try_from(den / g).ok()?))
    }

    /// Unblend's ratio, or why it cannot run (`None` without a source rate,
    /// which `VideoJob::effective_pipeline` always fills).
    pub fn unblend_ratio(&self) -> Option<Result<(u32, u32), String>> {
        let (n, d) = self.unblend_input_fps()?;
        Some(self.unblend.ratio_at(n, d))
    }

    fn unblend_frame_map(&self) -> FrameMap {
        // The radius is in source frames, like every pass's: the window is
        // counted at the pass's input, which runs faster after double-rate
        // deinterlacing.
        let (r_num, r_den) = self.rate_before(PassType::Unblend);
        let reach = (UNBLEND_WINDOW + UNBLEND_REACH) as u64;
        let radius = (reach * r_den).div_ceil(r_num.max(1)) as u32;
        match self.unblend_ratio() {
            Some(Ok((num, den))) => FrameMap::Retime { num, den, synthesizes: false, radius },
            // Refused at script generation; nothing to count.
            _ => FrameMap::Identity { radius },
        }
    }

    /// Frame mapping for the deinterlace pass. QTGMC double-rate (FPSDivisor=1,
    /// the default when unset) doubles the frame count; IVTC/soft-telecine
    /// decimate on a cycle. Mirrors the count logic the progress reporter and
    /// VapourSynth pipeline actually produce.
    fn deinterlace_frame_map(&self) -> FrameMap {
        let d = &self.deinterlace;
        match d.method {
            DeinterlaceMethod::Qtgmc => {
                if d.fps_divisor.unwrap_or(1) == 1 {
                    FrameMap::Fanout { factor: 2, radius: 3 }
                } else {
                    FrameMap::Identity { radius: 3 }
                }
            }
            // Bwdif's field argument decides this exactly as QTGMC's
            // fps_divisor does: double rate emits one frame per field.
            // Radius 1 rather than 3 — it reads one neighbour each side, not
            // QTGMC's temporal window.
            DeinterlaceMethod::Bwdif => {
                if d.fps_divisor.unwrap_or(1) == 1 {
                    FrameMap::Fanout { factor: 2, radius: 1 }
                } else {
                    FrameMap::Identity { radius: 1 }
                }
            }
            DeinterlaceMethod::Ivtc => {
                let cycle = d.ivtc_cycle.unwrap_or(5).max(2) as u32;
                FrameMap::Decimate { cycle, keep: cycle - 1 }
            }
            // Only a decode at a pulldown rate holds repeats to remove; at the
            // film rate the stored frames already are the film (issue #174).
            DeinterlaceMethod::SoftTelecine if self.soft_telecine_decimates() => {
                FrameMap::Decimate { cycle: 5, keep: 4 }
            }
            DeinterlaceMethod::SoftTelecine => FrameMap::Identity { radius: 0 },
        }
    }

    /// How many frames the encode script's pipe source presents for a
    /// decode of `decoded` frames. Soft Telecine's VDecimate removes one
    /// frame from every cycle of 5, including a last, partial one, where it
    /// can only take a real film frame: a DVD-shaped 120-frame film decodes to
    /// 149 slots, and frame 118 went missing. So the clip is rounded up to a
    /// whole cycle; `pipe_source` repeats the last frame into the extra slots,
    /// and VDecimate removes those repeats instead (issue #174).
    pub fn pipe_frames(&self, decoded: i32) -> i32 {
        if self.deinterlace.enabled
            && self.deinterlace.method == DeinterlaceMethod::SoftTelecine
            && self.soft_telecine_decimates()
        {
            (decoded.max(1) + 4) / 5 * 5
        } else {
            decoded
        }
    }

    /// Whether the Soft Telecine method removes pulldown repeats: only when
    /// the source rate (filled by `VideoJob::effective_pipeline`) is a
    /// pulldown rate. Unknown rate: as it always did.
    pub fn soft_telecine_decimates(&self) -> bool {
        match (self.frame_rate.source_fps_num, self.frame_rate.source_fps_den) {
            (Some(n), Some(d)) if n > 0 && d > 0 => soft_telecine_decimates_at(n as f64 / d as f64),
            _ => true,
        }
    }

    /// Frame-rate change, as `(num, den)` output/input, of the passes that run
    /// before Stabilize (in practice deinterlacing: double rate or IVTC). The
    /// pass's per-source-frame lookup — the pitch factor file — maps its clip
    /// frame `n` back to source frame `offset + n * den / num` (issue #150).
    pub fn rate_before_stabilize(&self) -> (u64, u64) {
        self.rate_before(PassType::Stabilize)
    }

    /// Frame-rate change, as `(num, den)` output/input, of the enabled passes
    /// that run before `pass` (all of them if it is not enabled).
    pub fn rate_before(&self, pass: PassType) -> (u64, u64) {
        let (mut num, mut den) = (1u64, 1u64);
        for p in self.enabled_passes() {
            if p == pass {
                break;
            }
            let (n, d) = self.frame_map_for(p).rate_factor();
            num *= n;
            den *= d;
            let g = gcd(num, den).max(1);
            num /= g;
            den /= g;
        }
        (num, den)
    }

    /// The whole pipeline's frame-rate change, as `(num, den)` output/input,
    /// reduced: the product of every enabled pass's [`FrameMap::rate_factor`].
    /// Double-rate deinterlacing is 2/1, 24 -> 60 is 5/2, IVTC is 4/5.
    pub fn rate_ratio(&self) -> (u64, u64) {
        let (mut num, mut den) = (1u64, 1u64);
        for m in self.frame_maps() {
            let (n, d) = m.rate_factor();
            num *= n;
            den *= d;
            let g = gcd(num, den).max(1);
            num /= g;
            den /= g;
        }
        (num, den)
    }

    /// Total output frame count for a given source frame count, composing every
    /// enabled pass's forward map. Replaces ad-hoc double-rate / IVTC scaling.
    pub fn output_count(&self, source_frames: u64) -> u64 {
        self.frame_maps()
            .iter()
            .fold(source_frames, |n, m| m.output_count(n))
    }

    /// How long the encoded picture is, in seconds, for `source_frames` at
    /// `source_fps`: the output frame count over the output rate, both
    /// composed from every pass's `FrameMap`. Double-rate deinterlacing and
    /// IVTC change the count and the rate together, so the length stays the
    /// source's; a frame-rate conversion's count is floored, so it can be up
    /// to one output frame short. Audio restoration fits the sound to this.
    /// The count is of what the script pipes ([`Self::pipe_frames`]): Soft
    /// Telecine's whole last cycle keeps its last film frame.
    pub fn output_duration_secs(&self, source_frames: u64, source_fps: f64) -> Option<f64> {
        if !(source_fps > 0.0) {
            return None;
        }
        let (mut num, mut den) = (1u64, 1u64);
        for m in self.frame_maps() {
            let (a, b) = m.rate_factor();
            num *= a;
            den *= b;
            let g = gcd(num, den);
            num /= g;
            den /= g;
        }
        let out_rate = source_fps * num as f64 / den as f64;
        let piped = i32::try_from(source_frames).map_or(source_frames, |n| self.pipe_frames(n) as u64);
        Some(self.output_count(piped) as f64 / out_rate)
    }

    /// Map a final output frame index back to the source frame span that
    /// produces it, composing every enabled pass's inverse in reverse order.
    pub fn invert(&self, output_frame: u64) -> SourceSpan {
        self.frame_maps().iter().rev().fold(
            SourceSpan { start: output_frame, end: output_frame, exact: true },
            |span, m| {
                let a = m.inverse(span.start);
                let b = m.inverse(span.end);
                SourceSpan {
                    start: a.start,
                    end: b.end.max(a.start),
                    exact: span.exact && a.exact && b.exact,
                }
            },
        )
    }

    /// The output frame a preview of source frame `target` renders, given the
    /// window starts at source frame `first` and the encode at `origin` (its
    /// in-point). `sub_frame` picks among the output frames that fall in
    /// `target`'s time span, `[target, target + 1)`, and is clamped to them.
    ///
    /// A retime's phase depends on where its clip starts: 24 → 60 puts output
    /// frames at 0, 0.4, 0.8, … source frames from the start. The preview's
    /// clip starts at `first`, so left alone it generates frames at different
    /// moments than the encode does whenever `first` is not a whole number of
    /// the ratio's periods from `origin` (issue #129). `rate_pad` frames in
    /// front of the pass move its start back to such a point. They are copies
    /// of a frame that has already been through every other pass, and the one
    /// requested frame only reads its own two neighbours, so they cost nothing.
    ///
    /// Without a frame rate pass, the frame's outputs are its share of the
    /// local window's count, as before (double-rate deinterlacing gives two).
    /// A source frame a decimation or down-conversion leaves no output of
    /// its own shows the output just before it.
    ///
    /// A decimation (IVTC, Soft Telecine at 29.97) runs in the encode's phase
    /// too; see [`DecimatePreview`] and [`Self::preview_output_in`], which the
    /// worker uses so the preview's clip also ends where the encode's does.
    pub fn preview_output(&self, origin: u64, first: u64, target: u64, sub_frame: u64) -> PreviewOutput {
        self.preview_output_in(origin, first, target, sub_frame, None)
    }

    /// [`Self::preview_output`] for a window of `ends.0` decoded frames, when
    /// the encode's picture ends before source frame `ends.1` (its out-point
    /// plus one, or the source's length). A decimation's last cycle is then
    /// cut there, as the encode's is, instead of running on into frames the
    /// encode never sees (task #46).
    pub fn preview_output_in(
        &self,
        origin: u64,
        first: u64,
        target: u64,
        sub_frame: u64,
        ends: Option<(u64, u64)>,
    ) -> PreviewOutput {
        let mut out = self.preview_walk(origin, first, target, sub_frame, ends, 0);
        if let Some(d) = out.decimate.as_mut() {
            let dropped = self.preview_walk(origin, first, target, sub_frame, ends, 1);
            d.after_drop = (dropped.local_index, dropped.sub_frame, dropped.sub_frames, dropped.generated);
            d.after_drop_encode_index = dropped.encode_index;
        }
        out
    }

    /// One walk of `preview_output_in`, with `corr` frames of the target's
    /// decimation cycle dropped at or before it (0 or 1).
    fn preview_walk(
        &self,
        origin: u64,
        first: u64,
        target: u64,
        sub_frame: u64,
        ends: Option<(u64, u64)>,
        corr: i64,
    ) -> PreviewOutput {
        // Walk the passes in order, keeping
        //   e0: the encode's index (at this point in the pipeline) of the
        //       preview clip's frame 0 — negative when the window starts
        //       before the in-point;
        //   (la, lb): the target's span in the preview clip's own frames.
        // Passes that don't retime map both like the window's own counts, as
        // the preview always has. A retime first gets padding that puts e0 on
        // a whole period of its ratio, so it runs in the encode's phase; its
        // span is then taken in encode terms, where outputs fall at
        // ceil(p * num / den). A decimation is set up the same way, and the
        // target's place after it depends on `corr`.
        let mut e0 = first as i64 - origin as i64;
        let local = target.saturating_sub(first) as i64;
        let (mut la, mut lb) = (local, local + 1);
        let mut out = PreviewOutput {
            local_index: 0,
            rate_pad: 0,
            sub_frame: 0,
            sub_frames: 1,
            generated: false,
            encode_index: 0,
            unblend_pad: 0,
            unblend_origin: 0,
            decimate: None,
        };
        let mut frame_rate_ratio: Option<(i64, i64, bool)> = None;
        for pass in self.enabled_passes() {
            match self.frame_map_for(pass) {
                FrameMap::Retime { num, den, synthesizes, .. } => {
                    let (num, den) = (num as i64, den as i64);
                    let pad = e0.rem_euclid(den);
                    let ceil = |x: i64| (x * num).div_euclid(den) + i64::from((x * num).rem_euclid(den) != 0);
                    let (pa, pb) = (e0 + la, e0 + lb);
                    if pass == PassType::Unblend {
                        out.unblend_pad = pad as u64;
                        out.unblend_origin = (pad + (-e0).max(0)) as u64;
                    } else {
                        out.rate_pad = pad as u64;
                        frame_rate_ratio = Some((num, den, synthesizes));
                    }
                    e0 = (e0 - pad) / den * num;
                    let (lo, hi) = (ceil(pa), ceil(pb));
                    // A span with no output of its own shows the one before.
                    let (lo, hi) = if hi > lo { (lo, hi) } else { (lo - 1, lo) };
                    la = lo - e0;
                    lb = hi - e0;
                }
                FrameMap::Decimate { cycle, keep } => {
                    let (cycle, keep) = (cycle as i64, keep as i64);
                    // The window's frames before the in-point never reach the
                    // encode's VDecimate, whose first cycle starts there (and
                    // whose frame 0 has no frame before it to compare with).
                    // A target before the in-point has no encode frame; it is
                    // shown from the window as it is.
                    let skip = if e0 < 0 && la >= -e0 { -e0 } else { 0 };
                    e0 += skip;
                    la -= skip;
                    // Copies of the first frame put its cycles in the encode's.
                    let pad = e0.rem_euclid(cycle);
                    let t = pad + la;
                    // Where the encode's clip ends, in this clip's frames.
                    let (mut real_len, mut len) = (0i64, 0i64);
                    if let Some((window_frames, end)) = ends {
                        let in_clip = pad + window_frames as i64 - skip;
                        let real = pad + (end as i64 - first as i64) - skip;
                        if target < end && real < in_clip {
                            real_len = real;
                            len = if self.deinterlace.method == DeinterlaceMethod::SoftTelecine {
                                // The encode's pipe fills Soft Telecine's last
                                // cycle with copies of the last frame
                                // (`pipe_frames`).
                                (real + cycle - 1) / cycle * cycle
                            } else {
                                real
                            };
                        }
                    }
                    out.decimate = Some(DecimatePreview {
                        cycle: cycle as u64,
                        skip: skip as u64,
                        pad: pad as u64,
                        target: t.max(0) as u64,
                        real_len: real_len as u64,
                        len: len as u64,
                        after_drop: (0, 0, 1, false),
                        after_drop_encode_index: 0,
                    });
                    e0 = (e0 - pad) / cycle * keep;
                    la = (t / cycle * keep + t % cycle - corr).max(0);
                    lb = la + 1;
                }
                map => {
                    let fwd = |n: i64| map.output_count(n.max(0) as u64) as i64;
                    e0 = if e0 >= 0 { fwd(e0) } else { -fwd(-e0) };
                    let (a, b) = (fwd(la), fwd(lb));
                    la = a;
                    lb = b.max(a + 1);
                }
            }
        }
        let n = (lb - la).max(1) as u64;
        let k = sub_frame.min(n - 1);
        let m = la + k as i64;
        out.local_index = m.max(0) as u64;
        out.sub_frame = k;
        out.sub_frames = n;
        out.encode_index = m + e0;
        if let Some((num, den, synthesizes)) = frame_rate_ratio {
            // In encode terms, at the Frame Rate pass's output (the last pass).
            out.generated = synthesizes && ((m + e0) * den).rem_euclid(num) != 0;
        }
        out
    }

    /// Source frame number of frame 0 of the clip the Stabilize pass looks
    /// its pitch factors up from, in a preview whose window starts at
    /// `first`: `first` itself, unless a decimation ahead of it dropped the
    /// frames before the in-point and padded the clip into the encode's phase
    /// (task #46). Its clip index `n` is then encode index `n + e0`, a whole
    /// number of cycles from the in-point, so `first + skip - pad` keeps the
    /// encode's `offset + n * den / num` lookup exact.
    pub fn preview_source_offset(out: &PreviewOutput, first: u64) -> u64 {
        match out.decimate {
            Some(d) => (first + d.skip).saturating_sub(d.pad),
            None => first,
        }
    }

    /// Conservative temporal padding (frames each side) a windowed preview
    /// should decode so every enabled filter has the context it needs. Floored
    /// at `MIN_PREVIEW_RADIUS` so motion-compensated filters never starve.
    pub fn total_radius(&self) -> u32 {
        let declared: u32 = self.frame_maps().iter().map(|m| m.radius()).sum();
        declared.max(MIN_PREVIEW_RADIUS)
    }

    /// How the output's aspect is declared, given the source's SAR as ffprobe
    /// reports it ("16:15", or `None` for square pixels).
    ///
    /// The single decision used by both the encode (which stamps it with
    /// `setsar`/`setdar`, because the Y4M pipe strips aspect) and the preview
    /// (which reports it so the app can draw the processed frame at the shape
    /// the encode will have — issue #149). A quarter turn exchanges pixel width
    /// and height, so the source SAR is adjusted for rotation first, or a
    /// rotated anamorphic source is stretched by the square of its own aspect.
    pub fn output_aspect(&self, input_sar: Option<&str>) -> AspectDeclaration {
        let rotated_sar = self.geometry.adjusted_sar(input_sar);
        self.crop_resize.aspect_declaration(rotated_sar.as_deref())
    }

    /// Check if a specific pass is enabled.
    pub fn is_pass_enabled(&self, pass: PassType) -> bool {
        match pass {
            PassType::Deinterlace => self.deinterlace_enabled(),
            PassType::Unblend => self.unblend.enabled,
            PassType::DeScratch => self.descratch.enabled,
            PassType::SpotLess => self.spotless.enabled,
            PassType::NoiseReduction => self.noise_reduction.enabled,
            PassType::ChromaDenoise => self.chroma_denoise.enabled,
            PassType::Dehalo => self.dehalo.enabled,
            PassType::Deblock => self.deblock.enabled,
            PassType::Deband => self.deband.enabled,
            PassType::Sharpen => self.sharpen.enabled,
            PassType::AntiAlias => self.anti_alias.enabled,
            PassType::Stabilize => self.stabilize.enabled,
            PassType::Geometry => self.geometry.has_effect(),
            PassType::Grain => self.grain.has_effect(),
            PassType::Deflicker => self.deflicker.enabled,
            PassType::GhostRemoval => self.ghost_removal.has_effect(),
            PassType::Descale => self.descale.enabled,
            PassType::EdgeRepair => self.edge_repair.has_effect(),
            PassType::FrameRate => self.frame_rate.enabled,
            PassType::ColorCorrection => self.color_correction.enabled,
            PassType::ChromaFixes => self.chroma_fixes.enabled,
            PassType::CropResize => self.crop_resize.enabled,
            PassType::FaceRestore => self.face_restore.enabled,
            PassType::Colorize => self.colorize.enabled,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The audio add-ons are checked by `AudioRestorer::plan`, never here:
    /// this list gates the script generator, so a preview (picture only)
    /// would be refused for a sound add-on.
    #[test]
    fn audio_addons_never_gate_the_script() {
        let p = ProcessingPipeline {
            audio: crate::models::AudioRestorationParameters {
                enabled: true,
                uvr_denoise: true,
                deep_filter: true,
                ..Default::default()
            },
            ..ProcessingPipeline::default()
        };
        assert!(p.required_addons().is_empty());
    }

    #[test]
    fn test_output_aspect_carries_the_source_sar_through() {
        let p = ProcessingPipeline::default();
        assert_eq!(p.output_aspect(Some("16:15")), AspectDeclaration::Sar("16:15".into()));
        assert_eq!(p.output_aspect(None), AspectDeclaration::None);
    }

    #[test]
    fn test_output_aspect_adjusts_the_sar_for_a_quarter_turn() {
        let p = ProcessingPipeline {
            geometry: GeometryParameters {
                enabled: true,
                rotation: crate::models::Rotation::Cw90,
                ..Default::default()
            },
            ..Default::default()
        };
        assert_eq!(p.output_aspect(Some("16:15")), AspectDeclaration::Sar("15:16".into()));
    }

    #[test]
    fn test_output_aspect_follows_the_crop_resize_decision() {
        let square = ProcessingPipeline {
            crop_resize: CropResizeParameters {
                enabled: true,
                pixel_aspect: crate::models::PixelAspectMode::Square,
                ..Default::default()
            },
            ..Default::default()
        };
        assert_eq!(square.output_aspect(Some("16:15")), AspectDeclaration::None);

        let forced = ProcessingPipeline {
            crop_resize: CropResizeParameters {
                enabled: true,
                display_aspect: Some("16:9".into()),
                ..Default::default()
            },
            ..Default::default()
        };
        assert_eq!(forced.output_aspect(Some("16:15")), AspectDeclaration::Dar("16/9".into()));
    }

    fn retimed(target: (u32, u32), src: (u32, u32), method: FrameRateMethod, deinterlace: bool) -> ProcessingPipeline {
        ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: deinterlace, ..Default::default() },
            frame_rate: FrameRateParameters {
                enabled: true,
                target: crate::models::FrameRateTarget::Custom,
                custom_fps: target.0 as f64 / target.1 as f64,
                method,
                source_fps_num: Some(src.0),
                source_fps_den: Some(src.1),
                ..Default::default()
            },
            ..Default::default()
        }
    }

    /// The frame the preview renders, as an encode output index: what the
    /// preview script's clip index stands for once its padding is counted.
    fn encode_index(p: &ProcessingPipeline, origin: u64, first: u64, out: PreviewOutput) -> u64 {
        // Every case here retimes straight from the source.
        let (num, den) = match p.frame_maps().last() {
            Some(FrameMap::Retime { num, den, .. }) => (*num as u64, *den as u64),
            _ => unreachable!(),
        };
        let start = first - origin;
        out.local_index + (start - out.rate_pad) * num / den
    }

    #[test]
    fn a_preview_steps_through_every_output_frame_in_the_encodes_phase() {
        // 24 -> 60 is 5/2: every pair of source frames has five outputs, at
        // 0, 0.4, 0.8, 1.2, 1.6. Whatever the window, the frames a source
        // frame previews are exactly the encode's frames in its time span.
        let p = retimed((60, 1), (24, 1), FrameRateMethod::Rife, false);
        for origin in [0u64, 3] {
            for target in origin..origin + 12 {
                for first in target.saturating_sub(4).max(origin)..=target {
                    let mut seen = vec![];
                    for k in 0..4 {
                        let out = p.preview_output(origin, first, target, k);
                        seen.push(encode_index(&p, origin, first, out));
                    }
                    seen.dedup();
                    let t = (target - origin) as f64;
                    let want: Vec<u64> = (0..200u64)
                        .filter(|m| { let pos = *m as f64 * 0.4; pos >= t - 1e-9 && pos < t + 1.0 - 1e-9 })
                        .collect();
                    assert_eq!(seen, want, "origin {origin}, first {first}, target {target}");
                }
            }
        }
    }

    #[test]
    fn a_preview_reports_which_frames_are_generated() {
        let p = retimed((60, 1), (24, 1), FrameRateMethod::Rife, false);
        // Source frame 2 spans outputs 5, 6 and 7, at 2.0 (real), 2.4 and 2.8.
        let real = p.preview_output(0, 1, 2, 0);
        assert_eq!((real.sub_frame, real.sub_frames, real.generated), (0, 3, false));
        let made = p.preview_output(0, 1, 2, 1);
        assert_eq!((made.sub_frame, made.generated), (1, true));
        let last = p.preview_output(0, 1, 2, 2);
        assert_eq!((last.sub_frame, last.generated), (2, true));
        // Asking past the end clamps to the last.
        assert_eq!(p.preview_output(0, 1, 2, 9), last);
        // Source frame 3 (3.2, 3.6) has no real frame of its own.
        let odd = p.preview_output(0, 1, 3, 0);
        assert_eq!((odd.sub_frames, odd.generated), (2, true));
        // Repeating frames generates nothing.
        let dup = retimed((60, 1), (24, 1), FrameRateMethod::Duplicate, false);
        assert!(!dup.preview_output(0, 1, 2, 1).generated);
    }

    #[test]
    fn a_doubling_needs_no_padding_and_keeps_the_old_index() {
        // ×2: what the preview has always shown (output 2·local) is sub-frame
        // 0; sub-frame 1 is the frame RIFE makes between.
        let p = retimed((50, 1), (25, 1), FrameRateMethod::Rife, false);
        let out = p.preview_output(0, 7, 10, 0);
        assert_eq!((out.local_index, out.rate_pad, out.generated), (6, 0, false));
        let out = p.preview_output(0, 7, 10, 1);
        assert_eq!((out.local_index, out.generated), (7, true));
    }

    #[test]
    fn padding_aligns_the_window_to_the_ratio() {
        // 24 -> 60: period 2 source frames. A window starting at 7 is half a
        // period out, so one frame of padding.
        let p = retimed((60, 1), (24, 1), FrameRateMethod::FlowFps, false);
        assert_eq!(p.preview_output(0, 7, 10, 0).rate_pad, 1);
        assert_eq!(p.preview_output(0, 8, 10, 0).rate_pad, 0);
        // From an in-point at 3, 7 is 4 frames in: aligned.
        assert_eq!(p.preview_output(3, 7, 10, 0).rate_pad, 0);
    }

    #[test]
    fn a_frame_rate_after_double_rate_deinterlacing_counts_fields() {
        // 25i doubled to 50p, then to 60: one source frame spans two field
        // frames, so 60/25 = 2.4 outputs, two or three per source frame.
        let p = retimed((60, 1), (25, 1), FrameRateMethod::Rife, true);
        let n: Vec<u64> = (0..5).map(|t| p.preview_output(0, t.max(1) - 1, t, 0).sub_frames).collect();
        assert_eq!(n.iter().sum::<u64>(), 12, "{n:?}");
    }

    #[test]
    fn without_a_retime_double_rate_deinterlacing_has_two_frames() {
        let p = ProcessingPipeline::default();
        let out = p.preview_output(0, 7, 10, 0);
        assert_eq!((out.local_index, out.sub_frames, out.generated), (6, 2, false));
        assert_eq!(p.preview_output(0, 7, 10, 1).local_index, 7);
        let progressive = ProcessingPipeline {
            deinterlace: QTGMCParameters { enabled: false, ..Default::default() },
            ..Default::default()
        };
        assert_eq!(progressive.preview_output(0, 7, 10, 5).sub_frames, 1);
    }

    /// The app's output timeline and the preview agree on which output a
    /// source frame shows, and the preview reports the encode index it shows
    /// (task #146).
    #[test]
    fn the_output_timeline_agrees_with_the_preview() {
        let cases = [
            ProcessingPipeline::default(),
            retimed((60, 1), (24, 1), FrameRateMethod::Rife, false),
            retimed((25, 1), (50, 1), FrameRateMethod::Duplicate, false),
            retimed((24, 1), (25, 1), FrameRateMethod::FlowFps, false),
            retimed((60, 1), (25, 1), FrameRateMethod::Rife, true),
            retimed((30000, 1001), (24000, 1001), FrameRateMethod::Rife, false),
        ];
        for p in &cases {
            for origin in [0u64, 3, 7] {
                let tl = crate::models::OutputTimeline::new(p, origin, 60);
                for target in 0..50u64 {
                    let first = target.saturating_sub(5);
                    let out = p.preview_output(origin, first, target, 0);
                    assert_eq!(
                        // An output before the source's start is shown as output 0.
                        tl.output_number(out.encode_index).max(0),
                        tl.output_for_source_frame(target) as i64,
                        "{:?} origin {origin} target {target}", p.rate_ratio()
                    );
                    // Every output of the frame is the next encode index.
                    for k in 0..out.sub_frames {
                        let o = p.preview_output(origin, first, target, k);
                        assert_eq!(o.encode_index, out.encode_index + k as i64);
                    }
                }
            }
        }
    }

    #[test]
    fn a_down_conversion_shows_the_frame_before() {
        // 50 -> 25 leaves odd source frames with no output of their own.
        let p = retimed((25, 1), (50, 1), FrameRateMethod::Duplicate, false);
        let out = p.preview_output(0, 4, 5, 0);
        assert_eq!(out.sub_frames, 1);
        assert_eq!(encode_index(&p, 0, 4, out), 2);
    }

    /// 25i double-rate deinterlaced (50p) then unblended to `target`.
    fn unblended(target: crate::models::FrameRateTarget, frame_rate: Option<(f64, FrameRateMethod)>) -> ProcessingPipeline {
        ProcessingPipeline {
            unblend: UnblendParameters {
                enabled: true,
                target,
                source_fps_num: Some(25),
                source_fps_den: Some(1),
                ..Default::default()
            },
            frame_rate: match frame_rate {
                Some((fps, method)) => FrameRateParameters {
                    enabled: true,
                    target: crate::models::FrameRateTarget::Custom,
                    custom_fps: fps,
                    method,
                    source_fps_num: Some(25),
                    source_fps_den: Some(1),
                    ..Default::default()
                },
                None => FrameRateParameters::default(),
            },
            ..Default::default()
        }
    }

    #[test]
    fn unblend_runs_right_after_deinterlacing_at_the_doubled_rate() {
        let p = ProcessingPipeline {
            noise_reduction: NoiseReductionParameters { enabled: true, ..Default::default() },
            ..unblended(crate::models::FrameRateTarget::Film23976, None)
        };
        let passes = p.enabled_passes();
        assert_eq!(&passes[..3], &[PassType::Deinterlace, PassType::Unblend, PassType::NoiseReduction]);
        assert_eq!(p.unblend_input_fps(), Some((50, 1)));
        // 50 -> 23.976 is 480/1001; the radius is the window in source frames.
        match p.frame_maps()[1] {
            FrameMap::Retime { num, den, synthesizes, radius } => {
                assert_eq!((num, den, synthesizes), (480, 1001, false));
                assert_eq!(radius, (UNBLEND_WINDOW + UNBLEND_REACH).div_ceil(2));
            }
            ref m => panic!("{m:?}"),
        }
        // 1000 fields-frames of 25i: 2000 at 50p, floor(2000 * 480/1001) out.
        assert_eq!(p.output_count(1000), 959);
        let secs = p.output_duration_secs(1000, 25.0).unwrap();
        assert!((secs - 40.0).abs() < 0.05, "{secs}");
        // The Frame Rate pass after it converts from what Unblend delivered.
        let both = unblended(crate::models::FrameRateTarget::Film23976, Some((30000.0 / 1001.0, FrameRateMethod::FlowFps)));
        assert_eq!(both.frame_rate_input_fps(), Some((24000, 1001)));
        assert_eq!(both.output_count(1000), 959 * 5 / 4);
    }

    #[test]
    fn a_refused_unblend_target_counts_as_the_identity() {
        let p = unblended(crate::models::FrameRateTarget::Ntsc5994, None);
        assert!(matches!(p.unblend_ratio(), Some(Err(_))));
        assert_eq!(p.output_count(100), 200);
    }

    /// The preview pads Unblend's input so its phase is the encode's, and
    /// points the detector at the first real frame; the frame it shows is
    /// the encode's for that source frame.
    #[test]
    fn an_unblend_preview_shows_the_encodes_frames_in_its_phase() {
        let p = unblended(crate::models::FrameRateTarget::Film23976, None);
        for origin in [0u64, 7] {
            for target in origin..origin + 30 {
                for first in target.saturating_sub(40)..=target {
                    let out = p.preview_output(origin, first, target, 0);
                    // At Unblend's input (50p) the window starts at encode
                    // index e0, which may be before the in-point.
                    let e0 = 2 * (first as i64 - origin as i64);
                    assert_eq!(out.unblend_pad as i64, e0.rem_euclid(1001));
                    assert_eq!(out.unblend_origin as i64, out.unblend_pad as i64 + (-e0).max(0));
                    assert_eq!(out.rate_pad, 0);
                    // The encode frame the preview's index stands for.
                    let base = (e0 - out.unblend_pad as i64) / 1001 * 480;
                    let m = out.local_index as i64 + base;
                    // Output m is taken from 50p frame floor(m * 1001/480)
                    // (the script's SelectEvery). Source frame t's outputs are
                    // those taken from [2t, 2t + 2); with none, the one before.
                    let t = 2 * (target as i64 - origin as i64);
                    let pos = |m: i64| (m * 1001).div_euclid(480);
                    let first_out = (0..).map(|k| (t * 480).div_euclid(1001) - 2 + k).find(|&m| pos(m) >= t).unwrap();
                    let want = if pos(first_out) < t + 2 { first_out } else { first_out - 1 };
                    assert_eq!(m, want, "origin {origin} first {first} target {target}");
                }
            }
        }
    }

    #[test]
    fn unblend_then_frame_rate_pads_both_in_the_encodes_phase() {
        // 25i -> 50p -> Unblend 23.976 -> FlowFPS 29.97 (5/4).
        let p = unblended(crate::models::FrameRateTarget::Film23976, Some((30000.0 / 1001.0, FrameRateMethod::FlowFps)));
        for first in [0u64, 3, 500, 501, 1234] {
            let out = p.preview_output(0, first, first + 20, 0);
            let e0 = 2 * first as i64;
            let pad_u = e0.rem_euclid(1001);
            assert_eq!(out.unblend_pad as i64, pad_u);
            // The Frame Rate pass sees Unblend's output, which starts at
            // encode index (e0 - pad) * 480 / 1001.
            let e1 = (e0 - pad_u) / 1001 * 480;
            assert_eq!(out.rate_pad as i64, e1.rem_euclid(4));
        }
    }

    #[test]
    fn test_default_pipeline() {
        let pipeline = ProcessingPipeline::default();
        assert!(!pipeline.noise_reduction.enabled);
        assert!(!pipeline.color_correction.enabled);
        assert!(!pipeline.chroma_fixes.enabled);
        assert!(!pipeline.crop_resize.enabled);
    }

    #[test]
    fn test_enabled_passes() {
        let mut pipeline = ProcessingPipeline::default();
        pipeline.noise_reduction.enabled = true;
        pipeline.color_correction.enabled = true;

        let passes = pipeline.enabled_passes();
        assert!(passes.contains(&PassType::Deinterlace));
        assert!(passes.contains(&PassType::NoiseReduction));
        assert!(passes.contains(&PassType::ColorCorrection));
        assert!(!passes.contains(&PassType::ChromaFixes));
    }

    #[test]
    fn crop_resize_is_a_pass_whenever_it_is_on() {
        let mut pipeline = ProcessingPipeline::default();
        pipeline.deinterlace.enabled = false;
        pipeline.crop_resize.enabled = true;
        pipeline.crop_resize.convert_to_bt709 = crate::models::Bt709Conversion::On;
        assert_eq!(pipeline.enabled_passes(), vec![PassType::CropResize], "colour conversion only");
        pipeline.crop_resize.convert_to_bt709 = crate::models::Bt709Conversion::Auto;
        pipeline.crop_resize.pad_enabled = true;
        assert_eq!(pipeline.enabled_passes(), vec![PassType::CropResize], "borders only");
        pipeline.crop_resize.enabled = false;
        assert!(pipeline.enabled_passes().is_empty());
    }

    #[test]
    fn test_serialization() {
        let pipeline = ProcessingPipeline::default();
        let json = serde_json::to_string(&pipeline).unwrap();
        assert!(json.contains("\"noiseReduction\""));
        assert!(json.contains("\"colorCorrection\""));
    }

    // ---- FrameMap descriptor ----

    #[test]
    fn test_framemap_output_count() {
        assert_eq!(FrameMap::Identity { radius: 0 }.output_count(100), 100);
        assert_eq!(FrameMap::Fanout { factor: 2, radius: 0 }.output_count(100), 200);
        // cycle 5, keep 4 → 30fps→24fps
        assert_eq!(FrameMap::Decimate { cycle: 5, keep: 4 }.output_count(100), 80);
        // 24→25 retime
        assert_eq!(FrameMap::Retime { num: 25, den: 24, synthesizes: false, radius: 0 }.output_count(240), 250);
    }

    #[test]
    fn test_framemap_inverse() {
        assert_eq!(FrameMap::Identity { radius: 0 }.inverse(42),
            SourceSpan { start: 42, end: 42, exact: true });
        // double-rate: output 10 and 11 both come from source 5
        assert_eq!(FrameMap::Fanout { factor: 2, radius: 0 }.inverse(10),
            SourceSpan { start: 5, end: 5, exact: true });
        assert_eq!(FrameMap::Fanout { factor: 2, radius: 0 }.inverse(11),
            SourceSpan { start: 5, end: 5, exact: true });
        // decimation inverse is approximate (data-dependent drop)
        assert!(!FrameMap::Decimate { cycle: 5, keep: 4 }.inverse(8).exact);
        // interpolation: synthesized frames are inexact, blended span
        let s = FrameMap::Retime { num: 2, den: 1, synthesizes: true, radius: 0 }.inverse(7);
        assert!(!s.exact);
    }

    #[test]
    fn test_pipeline_output_count_matches_old_ladder() {
        // Single-rate QTGMC (FPSDivisor=2): unchanged count.
        let mut p = ProcessingPipeline::default();
        p.deinterlace.enabled = true;
        p.deinterlace.method = DeinterlaceMethod::Qtgmc;
        p.deinterlace.fps_divisor = Some(2);
        assert_eq!(p.output_count(1000), 1000);

        // Double-rate QTGMC (FPSDivisor=1, and the unset default): ×2.
        p.deinterlace.fps_divisor = Some(1);
        assert_eq!(p.output_count(1000), 2000);
        p.deinterlace.fps_divisor = None;
        assert_eq!(p.output_count(1000), 2000);

        // IVTC cycle 5: ×(cycle-1)/cycle, matching vspipe_total*(cycle-1)/cycle.
        p.deinterlace.method = DeinterlaceMethod::Ivtc;
        p.deinterlace.fps_divisor = None;
        p.deinterlace.ivtc_cycle = Some(5);
        assert_eq!(p.output_count(1000), 800);

        // Disabled deinterlace: identity.
        p.deinterlace.enabled = false;
        assert_eq!(p.output_count(1000), 1000);
    }

    #[test]
    fn test_pipeline_invert_double_rate() {
        let mut p = ProcessingPipeline::default();
        p.deinterlace.enabled = true;
        p.deinterlace.method = DeinterlaceMethod::Qtgmc;
        p.deinterlace.fps_divisor = Some(1); // double-rate
        // output frame 20 ← source frame 10
        let span = p.invert(20);
        assert_eq!(span.start, 10);
        assert!(span.exact);
    }

    #[test]
    fn test_stabilize_radius_and_rate_before_it() {
        let mut p = ProcessingPipeline::default();
        p.deinterlace.enabled = false;
        p.stabilize.enabled = true;
        // Weave only: Stab's measured reach is declared, so a windowed
        // preview decodes enough context (it used to be treated as spatial).
        assert_eq!(p.frame_map_for(PassType::Stabilize).radius(), 9);
        p.stabilize.pitch_mode = crate::models::PitchMode::Auto;
        assert_eq!(p.frame_map_for(PassType::Stabilize).radius(), 20);
        // Identity map: the frame count is unchanged.
        assert_eq!(p.output_count(500), 500);
        assert_eq!(p.rate_before_stabilize(), (1, 1));

        p.deinterlace.enabled = true;
        p.deinterlace.method = DeinterlaceMethod::Qtgmc;
        p.deinterlace.fps_divisor = None; // double rate
        assert_eq!(p.rate_before_stabilize(), (2, 1));
        p.deinterlace.fps_divisor = Some(2);
        assert_eq!(p.rate_before_stabilize(), (1, 1));
        p.deinterlace.method = DeinterlaceMethod::Ivtc;
        p.deinterlace.ivtc_cycle = Some(5);
        assert_eq!(p.rate_before_stabilize(), (4, 5));
    }

    #[test]
    fn test_total_radius_floored() {
        // Even an all-identity pipeline gets the minimum preview window.
        let p = ProcessingPipeline::default();
        assert!(p.total_radius() >= MIN_PREVIEW_RADIUS);
    }

    /// The Soft Telecine method decimates only at a pulldown rate (issue #174).
    /// `soft_telecine_rates.json` holds the table; the app's
    /// `VideoInfo.softTelecineDecimates` test reads the same file.
    #[test]
    fn soft_telecine_decimates_only_at_a_pulldown_rate() {
        let table: serde_json::Value = serde_json::from_str(include_str!(
            "../../../Tests/TestResources/soft_telecine_rates.json"
        ))
        .unwrap();
        for row in table["rates"].as_array().unwrap() {
            let fps = row["fps"].as_f64().unwrap();
            let want = row["decimates"].as_bool().unwrap();
            assert_eq!(soft_telecine_decimates_at(fps), want, "{fps}");
            let mut p = ProcessingPipeline::default();
            p.deinterlace.enabled = true;
            p.deinterlace.method = DeinterlaceMethod::SoftTelecine;
            let (n, d) = crate::models::fps_to_rational(fps);
            p.frame_rate.source_fps_num = Some(n as u32);
            p.frame_rate.source_fps_den = Some(d as u32);
            assert_eq!(p.output_count(120), if want { 96 } else { 120 }, "{fps}");
        }
    }

    #[test]
    fn soft_telecine_pipes_whole_cycles() {
        let mut p = ProcessingPipeline::default();
        p.deinterlace.enabled = true;
        p.deinterlace.method = DeinterlaceMethod::SoftTelecine;
        p.frame_rate.source_fps_num = Some(30000);
        p.frame_rate.source_fps_den = Some(1001);
        assert_eq!(p.pipe_frames(149), 150);
        assert_eq!(p.pipe_frames(150), 150);
        // The picture's length counts the padded cycle's 120th film frame,
        // so Audio Restoration fits the sound to all of it.
        let secs = p.output_duration_secs(149, 30000.0 / 1001.0).unwrap();
        assert!((secs - 120.0 * 1001.0 / 24000.0).abs() < 1e-9, "{secs}");
        p.frame_rate.source_fps_num = Some(24000);
        assert_eq!(p.pipe_frames(149), 149, "nothing removed at the film rate");
        p.deinterlace.method = DeinterlaceMethod::Ivtc;
        assert_eq!(p.pipe_frames(149), 149);
    }

    // ----------------------------------------------------------------------
    // Task #46: a decimation previews the frame the encode keeps.
    // ----------------------------------------------------------------------

    /// VDecimate, modelled on what the bundled vivtc does: cycles count from
    /// the clip's first frame (a short last one included), each frame's
    /// metric is its difference from the frame before it (a clip's frame 0
    /// gets a fixed large one), and the frame with the smallest metric in a
    /// cycle goes. Frames are source ids; the metric of two different ids is
    /// a fixed pseudo-random 1..1000, so the drop depends on the picture as
    /// it does for real, and a copy of a frame differs from it by 0.
    fn model_vdecimate(clip: &[u64], cycle: usize) -> Vec<usize> {
        let metric = |i: usize| -> u64 {
            if i == 0 {
                return u64::MAX;
            }
            let (a, b) = (clip[i - 1], clip[i]);
            if a == b {
                0
            } else {
                // splitmix64 of the pair
                let mut z = (a << 32 | b).wrapping_add(0x9E37_79B9_7F4A_7C15);
                z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
                z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
                (z ^ (z >> 31)) % 1000 + 1
            }
        };
        let mut kept = Vec::new();
        for cs in (0..clip.len()).step_by(cycle) {
            let ce = (cs + cycle).min(clip.len());
            let drop = (cs..ce).min_by_key(|&i| metric(i)).unwrap();
            kept.extend((cs..ce).filter(|&i| i != drop));
        }
        kept
    }

    /// The source frame the encode shows for source frame `t`: the frame
    /// itself if VDecimate kept it, else the kept frame before it.
    fn encode_shows(p: &ProcessingPipeline, cycle: usize, origin: u64, end: u64, t: u64) -> u64 {
        let decoded: Vec<u64> = (origin..end).collect();
        let piped = p.pipe_frames(decoded.len() as i32) as usize;
        let mut clip = decoded.clone();
        clip.resize(piped, *decoded.last().unwrap());
        let kept = model_vdecimate(&clip, cycle);
        let mut shown = clip[kept[0]];
        for &i in &kept {
            if i as u64 + origin > t {
                break;
            }
            shown = clip[i];
        }
        shown
    }

    /// What the preview script shows for `t`, run as the template runs it.
    fn preview_shows(p: &ProcessingPipeline, src_len: u64, origin: u64, end: u64, t: u64) -> (u64, PreviewOutput) {
        let radius = p.total_radius() as u64;
        let first = t.saturating_sub(radius);
        let num_frames = (t - first) + radius + 1;
        let out = p.preview_output_in(origin, first, t, 0, Some((num_frames, end)));
        let d = out.decimate.expect("a decimating pipeline previews through VDecimate");
        // pipe_source repeats the last frame past the source's end.
        let mut clip: Vec<u64> = (first..first + num_frames).map(|n| n.min(src_len - 1)).collect();
        clip.drain(..d.skip as usize);
        let head = clip[0];
        clip.splice(0..0, std::iter::repeat_n(head, d.pad as usize));
        if d.real_len > 0 {
            clip.truncate(d.real_len as usize);
            let last = *clip.last().unwrap();
            clip.resize(d.len as usize, last);
        }
        let kept = model_vdecimate(&clip, d.cycle as usize);
        let (tc, c) = (d.target as usize, d.cycle as usize);
        let j = tc / c * (c - 1) + tc % c;
        let corr = tc % c == c - 1 || j >= kept.len() || kept[j] != tc;
        let index = if corr { d.after_drop.0 } else { out.local_index } as usize;
        (clip[kept[index.min(kept.len() - 1)]], out)
    }

    fn decimating(method: DeinterlaceMethod, cycle: i32) -> ProcessingPipeline {
        let mut p = ProcessingPipeline::default();
        p.deinterlace.enabled = true;
        p.deinterlace.method = method;
        p.deinterlace.ivtc_cycle = Some(cycle);
        p.frame_rate.source_fps_num = Some(30000);
        p.frame_rate.source_fps_den = Some(1001);
        p
    }

    #[test]
    fn a_decimation_previews_the_frame_the_encode_keeps() {
        const SRC: u64 = 47;
        let cases = [
            (DeinterlaceMethod::Ivtc, 5),
            (DeinterlaceMethod::Ivtc, 4),
            (DeinterlaceMethod::Ivtc, 6),
            (DeinterlaceMethod::SoftTelecine, 5),
        ];
        for (method, cycle) in cases {
            let p = decimating(method, cycle);
            for origin in 0..8u64 {
                for end in [SRC, SRC - 3, 31, 29] {
                    if end <= origin + 1 {
                        continue;
                    }
                    for t in origin..end {
                        let want = encode_shows(&p, cycle as usize, origin, end, t);
                        let (got, out) = preview_shows(&p, SRC, origin, end, t);
                        assert_eq!(
                            got, want,
                            "{method:?} cycle {cycle}, encode {origin}..{end}, target {t}: {out:?}"
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn the_old_walk_showed_a_frame_early() {
        // Without running VDecimate the preview took local * 4/5 from the
        // undecimated window: one frame early at radius 5 (task #46). The
        // walk now leaves the target where VDecimate's clip has it.
        let p = decimating(DeinterlaceMethod::Ivtc, 5);
        let out = p.preview_output(0, 34, 40, 0);
        let d = out.decimate.unwrap();
        assert_eq!((d.skip, d.pad, d.target), (0, 4, 10));
        assert_eq!(out.local_index, 8, "kept before it: none of its cycle");
        assert_eq!(d.after_drop.0, 7, "its cycle lost a frame at or before it");
    }

    #[test]
    fn a_decimation_reads_its_cycle_and_the_frames_before() {
        assert_eq!(FrameMap::Decimate { cycle: 5, keep: 4 }.radius(), 6);
        assert_eq!(decimating(DeinterlaceMethod::Ivtc, 5).total_radius(), 6);
        assert_eq!(decimating(DeinterlaceMethod::Ivtc, 8).total_radius(), 9);
        assert_eq!(decimating(DeinterlaceMethod::SoftTelecine, 5).total_radius(), 6);
        let mut film = decimating(DeinterlaceMethod::SoftTelecine, 5);
        film.frame_rate.source_fps_num = Some(24000);
        assert!(film.preview_output(0, 0, 10, 0).decimate.is_none(), "nothing decimates at the film rate");
        assert_eq!(film.total_radius(), MIN_PREVIEW_RADIUS);
    }

    #[test]
    fn a_retime_after_a_decimation_takes_both_outcomes() {
        // IVTC then 23.976 -> 59.94 (x5/2): the target's place after the
        // decimation moves by one when its cycle lost a frame before it, and
        // the retime's outputs for it follow.
        let mut p = decimating(DeinterlaceMethod::Ivtc, 5);
        p.frame_rate.enabled = true;
        p.frame_rate.target = crate::models::FrameRateTarget::Ntsc5994;
        p.frame_rate.method = FrameRateMethod::FlowFps;
        // Outputs of decimated frame j (encode terms) start at ceil(5j/2).
        let ceil = |x: i64| (5 * x + 1).div_euclid(2);
        for first in 30..40u64 {
            for t in first..first + 7 {
                let out = p.preview_output(0, first, t, 0);
                let d = out.decimate.unwrap();
                let e0_dec = (first - d.pad) as i64 / 5 * 4;
                let e0_out = (e0_dec - out.rate_pad as i64) / 2 * 5;
                let at = |corr: i64| e0_dec + d.target as i64 / 5 * 4 + d.target as i64 % 5 - corr;
                for (corr, (index, sub_frames)) in
                    [(0, (out.local_index, out.sub_frames)), (1, (d.after_drop.0, d.after_drop.2))]
                {
                    if corr == 1 && d.target == 0 {
                        continue; // a clip's frame 0 is never dropped
                    }
                    assert_eq!(index as i64 + e0_out, ceil(at(corr)), "window {first}, target {t}, corr {corr}");
                    assert_eq!(sub_frames as i64, ceil(at(corr) + 1) - ceil(at(corr)));
                }
            }
        }
    }

    #[test]
    fn stabilize_looks_up_the_decimated_clip_from_its_encode_offset() {
        let p = decimating(DeinterlaceMethod::Ivtc, 5);
        // Window from 34, encode from 3: e0 = 31, padded by 1 to 30 = 6 cycles.
        let out = p.preview_output(3, 34, 40, 0);
        assert_eq!(out.decimate.unwrap().pad, 1);
        assert_eq!(ProcessingPipeline::preview_source_offset(&out, 34), 33);
        // Encode index n + 24 of the decimated clip is source 3 + (n+24)*5/4
        // = 33 + n*5/4 for whole cycles of n.
        // Window from 0, encode from 4: the first 4 frames are dropped.
        let out = p.preview_output(4, 0, 6, 0);
        assert_eq!(out.decimate.unwrap().skip, 4);
        assert_eq!(ProcessingPipeline::preview_source_offset(&out, 0), 4);
        let plain = ProcessingPipeline::default();
        assert_eq!(ProcessingPipeline::preview_source_offset(&plain.preview_output(0, 7, 10, 0), 7), 7);
    }
}
