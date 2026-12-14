//! Noise reduction parameters for video processing.

use serde::{Deserialize, Serialize};

/// Noise reduction method options.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum NoiseReductionMethod {
    #[default]
    SmDegrain,
    McTemporalDenoise,
    /// Didée's MCDegrainSharp: motion-compensated degrain that sharpens where
    /// the motion match is good and blurs where it is poor.
    McDegrainSharp,
    QtgmcBuiltin,
    /// Frequency-domain (DFT) denoiser. Very clean on fine, even grain.
    DfTtest,
    /// Classic 3D FFT spatio-temporal denoiser. Fast and aggressive.
    Fft3dFilter,
    /// Motion-adaptive temporal smoother. Very gentle — a finishing pass.
    TTempSmooth,
    /// FluxSmooth temporal-only: averages a pixel with its neighbours in time,
    /// but only where they bracket it in value. Cheap and motion-safe.
    FluxSmoothT,
    /// FluxSmooth spatio-temporal: as above plus the eight spatial neighbours.
    FluxSmoothSt,
    /// STPresso (havsfunc): limits how far any pixel may move, so detail
    /// survives almost intact. Calls FluxSmoothT internally.
    StPresso,
    /// Constant-time median filter. Large-radius median for blotches and
    /// impulse noise, at a cost that barely moves with radius.
    Ctmf,
    /// mClean: an opinionated all-in-one — denoise, then restore detail and
    /// grain so the result does not look plastic. The only candidate that is a
    /// goal rather than a mechanism, which is why it gets the last simple slot.
    MClean,
    /// TemporalDegrain2: the heavyweight multi-pass motion-compensated
    /// denoiser. Slow (about 21 fps) and the most capable thing here.
    TemporalDegrain2,
    /// BM3D (block-matching 3D). Groups similar blocks across the frame (and,
    /// with a radius, across frames) and filters each group together, so flat
    /// areas come out clean without smearing edges — why anime encoders favour
    /// it. CPU, ~14 fps at SD with the defaults.
    Bm3d,
    /// KNLMeansCL: non-local means on the GPU (OpenCL). Fast where a device
    /// works; refused with a reason where none does (see
    /// `DependencyLocator::knlm_device`).
    KnlMeans,
    /// vszip's NLMeans: KNLMeansCL's algorithm, arguments and defaults on the
    /// CPU, so it runs anywhere (app 1.7.0, deps 1.16.0). Shares the `knlm_*`
    /// parameters with KnlMeans: the two take the same arguments and give the
    /// same picture.
    NlMeans,
}

/// Noise reduction preset levels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum NoiseReductionPreset {
    #[default]
    Off,
    Light,
    Moderate,
    Heavy,
    Custom,
}

/// Parameters for the noise reduction pass.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NoiseReductionParameters {
    /// Whether this pass is enabled.
    #[serde(default)]
    pub enabled: bool,

    /// Restore the fine detail the denoiser removed, by bracketing the pass
    /// with havsfunc's ContraSharpening. Not a Sharpen method: it needs the
    /// pre- and post-denoise clip, so it cannot sit in the linear chain.
    #[serde(default)]
    pub contra_sharpen: bool,

    // ---- mClean -----------------------------------------------------------
    /// Overall denoise strength, 0-20.
    #[serde(default = "default_mclean_strength")]
    pub mclean_strength: i32,
    /// Detail restore, 0-20 (21-24 overboosts).
    #[serde(default = "default_mclean_sharp")]
    pub mclean_sharp: i32,
    /// Grain restore, 0-20.
    #[serde(default = "default_mclean_rn")]
    pub mclean_rn: i32,
    /// Motion search threshold.
    #[serde(default = "default_mclean_thsad")]
    pub mclean_thsad: i32,
    /// Also denoise chroma.
    #[serde(default = "default_true_nr")]
    pub mclean_chroma: bool,

    // ---- TemporalDegrain2 -------------------------------------------------
    /// Temporal radius, 1-3.
    #[serde(default = "default_td2_tr")]
    pub td2_degrain_tr: i32,
    /// How noisy the source is, -2..3.
    #[serde(default = "default_td2_grain_level")]
    pub td2_grain_level: i32,
    /// Post-processing denoiser: 0 none, 1-3 progressively stronger.
    /// Clamped in the module too — 4 and 5 abort the process.
    #[serde(default)]
    pub td2_post_fft: i32,
    /// Post-processing strength.
    #[serde(default = "default_td2_post_sigma")]
    pub td2_post_sigma: f64,
    /// Blend the post-processed result back, 0-100.
    #[serde(default)]
    pub td2_post_mix: i32,
    /// Use chroma for motion estimation.
    #[serde(default = "default_true_nr")]
    pub td2_chroma_motion: bool,

    /// ContraSharpening's Repair mode. 13 is havsfunc's own default.
    #[serde(default = "default_contra_sharpen_rep")]
    pub contra_sharpen_rep: i32,

    /// Preset level for simple mode.
    #[serde(default)]
    pub preset: NoiseReductionPreset,

    /// Which noise reduction method to use.
    #[serde(default)]
    pub method: NoiseReductionMethod,

    // --- SMDegrain Parameters ---

    /// Temporal radius (1-6). Higher = more temporal smoothing.
    #[serde(default = "default_sm_degrain_tr", rename = "smDegrainTr")]
    pub sm_degrain_tr: i32,

    /// SAD threshold for luma. Higher = more denoising.
    #[serde(default = "default_sm_degrain_th_sad", rename = "smDegrainThSAD")]
    pub sm_degrain_th_sad: i32,

    /// SAD threshold for chroma. Higher = more chroma denoising.
    #[serde(default = "default_sm_degrain_th_sadc", rename = "smDegrainThSADC")]
    pub sm_degrain_th_sadc: i32,

    /// Refine motion vectors for better accuracy.
    #[serde(default = "default_true", rename = "smDegrainRefine")]
    pub sm_degrain_refine: bool,

    /// Prefilter mode (0-4). Higher = stronger prefiltering.
    #[serde(default = "default_sm_degrain_prefilter", rename = "smDegrainPrefilter")]
    pub sm_degrain_prefilter: i32,

    /// MVTools' scene-change threshold (`thSCD1`): a block whose SAD is over it
    /// counts as changed, and a frame with enough changed blocks is treated as
    /// a cut, where SMDegrain does nothing. havsfunc's 400 is below the SAD of
    /// heavy noise alone, so on a noisy source every frame read as a cut and
    /// SMDegrain switched itself off (issue #177: sigma 9 noise, 29.1 dB in,
    /// 29.1 dB out). The Strong and Very strong Strength steps raise it.
    #[serde(default = "default_sm_degrain_th_scd1", rename = "smDegrainThSCD1")]
    pub sm_degrain_th_scd1: i32,

    // --- MCTemporalDenoise Parameters ---

    /// havsfunc's `post`: an FFT3DFilter pass after the temporal denoise, at
    /// this sigma (8-bit units). 0 (the default) leaves it out of the script.
    /// It replaced `mcTemporalSigma`, which havsfunc reads only with
    /// `pfMode=0` (never passed), so it changed nothing (task #141). Old JSON
    /// that still carries `mcTemporalSigma` loads; the key is ignored.
    #[serde(default)]
    pub mc_temporal_post: f64,

    /// Temporal radius for MCTemporalDenoise.
    #[serde(default = "default_mc_temporal_radius")]
    pub mc_temporal_radius: i32,

    /// Profile setting for MCTemporalDenoise.
    #[serde(default = "default_mc_temporal_profile")]
    pub mc_temporal_profile: String,

    // --- MCDegrainSharp Parameters ---

    /// Number of neighbouring frames on each side to degrain against (1-3).
    #[serde(default = "default_mcds_frames")]
    pub mcds_frames: i32,

    /// Blur strength for the poorly-matched areas (0.0-1.58).
    #[serde(default = "default_mcds_blur")]
    pub mcds_blur: f64,

    /// Sharpening strength for the well-matched areas (0.0-1.0).
    #[serde(default = "default_mcds_sharp")]
    pub mcds_sharp: f64,

    /// Run the motion search on the blurred clip, which finds steadier vectors
    /// on noisy sources.
    #[serde(default = "default_true")]
    pub mcds_blur_search: bool,

    /// Block SAD threshold. Low staggers the denoising, high brings ghosting.
    #[serde(default = "default_mcds_th_sad")]
    pub mcds_th_sad: i32,

    /// Planes to process (0 luma, 1 U, 2 V, 3 both chroma, 4 all).
    #[serde(default = "default_mcds_plane")]
    pub mcds_plane: i32,

    // --- QTGMC Built-in Parameters ---

    /// EZDenoise strength (0 = off). Defaults to 5, the Strength step Medium
    /// measured in issue #177; it was 0, so the method did nothing until set.
    #[serde(default = "default_qtgmc_ez_denoise")]
    pub qtgmc_ez_denoise: f64,

    /// EZKeepGrain amount (0.0 to 1.0).
    #[serde(default)]
    pub qtgmc_ez_keep_grain: f64,

    // --- DFTTest Parameters ---

    /// Denoising strength. DFTTest's own default is 8.0.
    #[serde(default = "default_dfttest_sigma")]
    pub dfttest_sigma: f64,

    /// Temporal window in frames; must be odd. 1 makes it purely spatial.
    #[serde(default = "default_dfttest_tbsize")]
    pub dfttest_tbsize: i32,

    /// Spatial block size. Larger separates frequencies better but is slower.
    #[serde(default = "default_dfttest_sbsize")]
    pub dfttest_sbsize: i32,

    // --- FFT3DFilter Parameters ---

    /// Denoising strength.
    #[serde(default = "default_fft3d_sigma")]
    pub fft3d_sigma: f64,

    /// Temporal window in frames (1-5). 1 makes it purely spatial.
    #[serde(default = "default_fft3d_bt")]
    pub fft3d_bt: i32,

    /// Post-denoise sharpening (0.0-1.0), applied inside the same transform.
    #[serde(default)]
    pub fft3d_sharpen: f64,

    // --- TTempSmooth Parameters ---

    /// Temporal radius (1-7).
    #[serde(default = "default_ttemp_maxr")]
    pub ttemp_maxr: i32,

    /// Per-pixel difference threshold, above which a pixel is left alone.
    #[serde(default = "default_ttemp_thresh")]
    pub ttemp_thresh: i32,

    /// Motion-difference threshold. Must stay below [`Self::ttemp_thresh`].
    #[serde(default = "default_ttemp_mdiff")]
    pub ttemp_mdiff: i32,

    /// Weighting strength (1-8). Higher weights the current frame more.
    #[serde(default = "default_ttemp_strength")]
    pub ttemp_strength: i32,

    // --- FluxSmooth Parameters ---

    /// Temporal threshold: a pixel is averaged only when its neighbours in time
    /// differ by no more than this. Higher smooths more and risks motion.
    #[serde(default = "default_flux_temporal")]
    pub flux_temporal_threshold: i32,

    /// Spatial threshold for the ST variant. -1 disables the spatial half.
    #[serde(default = "default_flux_spatial")]
    pub flux_spatial_threshold: i32,

    // --- STPresso Parameters ---

    /// How far a pixel may move, in 8-bit levels. The whole point of the filter.
    #[serde(default = "default_stpresso_limit")]
    pub stpresso_limit: i32,

    /// Bias toward the original pixel (0-100). Higher keeps more of it.
    #[serde(default = "default_stpresso_bias")]
    pub stpresso_bias: i32,

    /// Temporal threshold handed to the FluxSmoothT it runs internally.
    #[serde(default = "default_stpresso_tthr")]
    pub stpresso_tthr: i32,

    // --- CTMF Parameters ---

    /// Median window radius. The filter is constant-time, so this costs almost
    /// nothing — measured, radius 1 to 127 is a ~20% difference.
    #[serde(default = "default_ctmf_radius")]
    pub ctmf_radius: i32,

    /// Planes to filter: 0 luma only, 1 chroma only, 2 both.
    #[serde(default = "default_ctmf_planes")]
    pub ctmf_planes: i32,

    // --- BM3D Parameters ---

    /// Luma strength, in 8-bit units at every depth (the plugin normalises it).
    #[serde(default = "default_bm3d_sigma")]
    pub bm3d_sigma: f64,

    /// Chroma strength; 0 leaves chroma alone.
    #[serde(default)]
    pub bm3d_chroma_sigma: f64,

    /// Temporal radius in frames each side; 0 is spatial-only BM3D, more uses
    /// V-BM3D across 2r+1 frames.
    #[serde(default = "default_bm3d_radius")]
    pub bm3d_radius: i32,

    /// Run the second (Wiener) estimate on top of the basic one: roughly half
    /// the speed for noticeably cleaner flat areas.
    #[serde(default = "default_true")]
    pub bm3d_final: bool,

    /// The plugin's speed/quality profile: fast, lc, np (its default), high, vn.
    #[serde(default = "default_bm3d_profile")]
    pub bm3d_profile: String,

    // --- KNLMeansCL Parameters ---

    /// Strength.
    #[serde(default = "default_knlm_h")]
    pub knlm_h: f64,

    /// Temporal radius in frames each side; 0 is spatial-only.
    #[serde(default = "default_knlm_d")]
    pub knlm_d: i32,

    /// Search window radius.
    #[serde(default = "default_knlm_a")]
    pub knlm_a: i32,

    /// Similarity neighbourhood radius.
    #[serde(default = "default_knlm_s")]
    pub knlm_s: i32,

    /// Denoise chroma too, in a second pass (4:2:0 cannot take `channels="YUV"`).
    #[serde(default = "default_true")]
    pub knlm_chroma: bool,
}

fn default_sm_degrain_tr() -> i32 { 2 }
fn default_sm_degrain_th_sad() -> i32 { 300 }
fn default_sm_degrain_th_sadc() -> i32 { 150 }
fn default_true() -> bool { true }
fn default_sm_degrain_prefilter() -> i32 { 2 }
fn default_sm_degrain_th_scd1() -> i32 { 400 }
fn default_qtgmc_ez_denoise() -> f64 { 5.0 }
fn default_mc_temporal_radius() -> i32 { 2 }
fn default_mc_temporal_profile() -> String { "medium".to_string() }
fn default_mcds_frames() -> i32 { 2 }
fn default_mcds_blur() -> f64 { 0.3 }
fn default_mcds_sharp() -> f64 { 0.3 }
fn default_mcds_th_sad() -> i32 { 400 }
fn default_mcds_plane() -> i32 { 4 }
fn default_dfttest_sigma() -> f64 { 8.0 }
fn default_dfttest_tbsize() -> i32 { 3 }
fn default_dfttest_sbsize() -> i32 { 16 }
fn default_fft3d_sigma() -> f64 { 2.0 }
fn default_fft3d_bt() -> i32 { 3 }
fn default_ttemp_maxr() -> i32 { 3 }
fn default_ttemp_thresh() -> i32 { 4 }
fn default_ttemp_mdiff() -> i32 { 2 }
fn default_ttemp_strength() -> i32 { 2 }
fn default_flux_temporal() -> i32 { 7 }
fn default_flux_spatial() -> i32 { 7 }
fn default_stpresso_limit() -> i32 { 3 }
fn default_stpresso_bias() -> i32 { 24 }
fn default_stpresso_tthr() -> i32 { 12 }
fn default_bm3d_sigma() -> f64 { 3.0 }
fn default_bm3d_radius() -> i32 { 1 }
fn default_bm3d_profile() -> String { "np".to_string() }
fn default_knlm_h() -> f64 { 1.2 }
fn default_knlm_d() -> i32 { 1 }
fn default_knlm_a() -> i32 { 2 }
fn default_knlm_s() -> i32 { 4 }
fn default_ctmf_radius() -> i32 { 2 }
fn default_ctmf_planes() -> i32 { 2 }

fn default_contra_sharpen_rep() -> i32 { 13 }
fn default_true_nr() -> bool { true }
fn default_mclean_strength() -> i32 { 20 }
fn default_mclean_sharp() -> i32 { 10 }
fn default_mclean_rn() -> i32 { 14 }
fn default_mclean_thsad() -> i32 { 400 }
fn default_td2_tr() -> i32 { 1 }
fn default_td2_grain_level() -> i32 { 2 }
fn default_td2_post_sigma() -> f64 { 1.0 }

impl Default for NoiseReductionParameters {
    fn default() -> Self {
        Self {
            enabled: false,
            contra_sharpen: false,
            contra_sharpen_rep: default_contra_sharpen_rep(),
            mclean_strength: default_mclean_strength(),
            mclean_sharp: default_mclean_sharp(),
            mclean_rn: default_mclean_rn(),
            mclean_thsad: default_mclean_thsad(),
            mclean_chroma: true,
            td2_degrain_tr: default_td2_tr(),
            td2_grain_level: default_td2_grain_level(),
            td2_post_fft: 0,
            td2_post_sigma: default_td2_post_sigma(),
            td2_post_mix: 0,
            td2_chroma_motion: true,
            preset: NoiseReductionPreset::default(),
            method: NoiseReductionMethod::default(),
            sm_degrain_tr: default_sm_degrain_tr(),
            sm_degrain_th_sad: default_sm_degrain_th_sad(),
            sm_degrain_th_sadc: default_sm_degrain_th_sadc(),
            sm_degrain_refine: true,
            sm_degrain_prefilter: default_sm_degrain_prefilter(),
            sm_degrain_th_scd1: default_sm_degrain_th_scd1(),
            mc_temporal_post: 0.0,
            mc_temporal_radius: default_mc_temporal_radius(),
            mc_temporal_profile: default_mc_temporal_profile(),
            mcds_frames: default_mcds_frames(),
            mcds_blur: default_mcds_blur(),
            mcds_sharp: default_mcds_sharp(),
            mcds_blur_search: true,
            mcds_th_sad: default_mcds_th_sad(),
            mcds_plane: default_mcds_plane(),
            qtgmc_ez_denoise: default_qtgmc_ez_denoise(),
            qtgmc_ez_keep_grain: 0.0,
            dfttest_sigma: default_dfttest_sigma(),
            dfttest_tbsize: default_dfttest_tbsize(),
            dfttest_sbsize: default_dfttest_sbsize(),
            fft3d_sigma: default_fft3d_sigma(),
            fft3d_bt: default_fft3d_bt(),
            fft3d_sharpen: 0.0,
            ttemp_maxr: default_ttemp_maxr(),
            ttemp_thresh: default_ttemp_thresh(),
            ttemp_mdiff: default_ttemp_mdiff(),
            ttemp_strength: default_ttemp_strength(),
            flux_temporal_threshold: default_flux_temporal(),
            flux_spatial_threshold: default_flux_spatial(),
            stpresso_limit: default_stpresso_limit(),
            stpresso_bias: default_stpresso_bias(),
            stpresso_tthr: default_stpresso_tthr(),
            ctmf_radius: default_ctmf_radius(),
            ctmf_planes: default_ctmf_planes(),
            bm3d_sigma: default_bm3d_sigma(),
            bm3d_chroma_sigma: 0.0,
            bm3d_radius: default_bm3d_radius(),
            bm3d_final: true,
            bm3d_profile: default_bm3d_profile(),
            knlm_h: default_knlm_h(),
            knlm_d: default_knlm_d(),
            knlm_a: default_knlm_a(),
            knlm_s: default_knlm_s(),
            knlm_chroma: true,
        }
    }
}

impl NoiseReductionParameters {
    /// TCanny sigma for the blur step.
    ///
    /// The user-facing 0.0-1.58 range maps onto TCanny's sigma scale, matching
    /// the published MCDegrainSharp so a setting means the same thing here as in
    /// the scripts people copy their numbers from.
    pub fn mcds_blur_sigma(&self) -> f64 {
        self.mcds_blur * MCDS_SIGMA_MAX / MCDS_BLUR_MAX
    }

    /// TCanny sigma for the unsharp-mask step, from the 0.0-1.0 range.
    pub fn mcds_sharp_sigma(&self) -> f64 {
        self.mcds_sharp * MCDS_SIGMA_MAX
    }

    /// The `planes` list literal matching `mcds_plane`.
    ///
    /// mvtools takes a single `plane` selector but the blur takes a list, so the
    /// two have to agree or the blur/sharpen references would cover different
    /// planes than the degrain does.
    pub fn mcds_planes_literal(&self) -> String {
        match self.mcds_plane {
            0 => "[0]".to_string(),
            1 => "[1]".to_string(),
            2 => "[2]".to_string(),
            3 => "[1, 2]".to_string(),
            _ => "[0, 1, 2]".to_string(),
        }
    }

    /// Frames each side the method reads, for the preview's decode window. 3
    /// covers every motion-compensated method but MCTemporalDenoise's
    /// stronger profiles (`mctd_reach`); BM3D's Final step re-reads its
    /// basic estimate's neighbours, so it reaches twice its radius.
    pub fn temporal_radius(&self) -> u32 {
        let own = match self.method {
            NoiseReductionMethod::McTemporalDenoise => self.mctd_reach(),
            NoiseReductionMethod::Bm3d => {
                let r = self.bm3d_effective_radius();
                if self.bm3d_final { 2 * r } else { r }
            }
            NoiseReductionMethod::KnlMeans | NoiseReductionMethod::NlMeans => self.knlm_effective().1,
            _ => 0,
        };
        own.max(3) as u32
    }

    /// MCTemporalDenoise's reach in frames each side, from havsfunc r31's
    /// profile defaults: MDegrain at `radius`, run twice (each pass reads the
    /// first's neighbours) by high / very high, whose stabilizing TTempSmooth
    /// reads `maxr` more; `post` (task #141) adds FFT3DFilter's `bt` window
    /// (bt 2 and 3 read one frame back, 4 two). The default window of 3 was
    /// short at high, so its preview was up to 2 levels off its encode.
    pub fn mctd_reach(&self) -> i32 {
        let profile = ["very low", "low", "medium", "high", "very high"]
            .iter()
            .position(|p| p.eq_ignore_ascii_case(self.mc_temporal_profile.trim()))
            .unwrap_or(1); // havsfunc's own default, "low"
        let twopass = [false, false, false, true, true][profile];
        let stabilize = [false, false, false, true, true][profile];
        let maxr = [1, 1, 2, 2, 2][profile];
        let bt = [1, 3, 3, 3, 4][profile];
        let radius = self.mc_temporal_radius.max(1);
        let mut reach = if twopass { 2 * radius } else { radius };
        if stabilize {
            reach += maxr;
        }
        if self.mc_temporal_post.is_finite() && self.mc_temporal_post > 0.0 {
            reach += match bt { 1 => 0, 4 => 2, _ => 1 };
        }
        reach
    }

    /// BM3D's luma and chroma strengths, clamped to 0-50 (8-bit units).
    pub fn bm3d_effective_sigmas(&self) -> (f64, f64) {
        (self.bm3d_sigma.clamp(0.0, 50.0), self.bm3d_chroma_sigma.clamp(0.0, 50.0))
    }

    /// BM3D's temporal radius, clamped to 0-3: each step costs about a third
    /// more time, and past 3 the frames are too far apart to match.
    pub fn bm3d_effective_radius(&self) -> i32 {
        self.bm3d_radius.clamp(0, 3)
    }

    /// A profile the plugin knows, else its own default `np`. An unknown name
    /// is a hard error in the plugin, so a hand-edited preset falls back here.
    pub fn bm3d_effective_profile(&self) -> &str {
        match self.bm3d_profile.as_str() {
            p @ ("fast" | "lc" | "np" | "high" | "vn") => p,
            _ => "np",
        }
    }

    /// KNLMeansCL's (h, d, a, s), clamped to what it accepts and what is
    /// sensible: h > 0 (0 is rejected), radii within the plugin's limits.
    pub fn knlm_effective(&self) -> (f64, i32, i32, i32) {
        (
            self.knlm_h.clamp(0.1, 20.0),
            self.knlm_d.clamp(0, 4),
            self.knlm_a.clamp(1, 4),
            self.knlm_s.clamp(0, 4),
        )
    }

    /// Degrain frames, clamped to the 1-3 mvtools provides.
    pub fn mcds_effective_frames(&self) -> i32 {
        self.mcds_frames.clamp(1, 3)
    }

    /// DFTTest's temporal window, forced odd.
    ///
    /// `tbsize` must be odd — the window is centred on the current frame. An
    /// even value is not rejected, it just makes DFTTest process a window that
    /// isn't centred, so the fix has to happen here rather than being left to
    /// the plugin.
    pub fn dfttest_effective_tbsize(&self) -> i32 {
        let clamped = self.dfttest_tbsize.clamp(1, 15);
        if clamped % 2 == 0 {
            clamped - 1
        } else {
            clamped
        }
    }

    /// ContraSharpening's Repair mode, clamped to 1-24 (issue #312).
    ///
    /// `rgvs.Repair` refuses a mode above 24, and mode 0 copies the
    /// sharpening difference unlimited, which is the opposite of what
    /// "Restore detail" promises (it adds back no more than the denoise
    /// removed). The panel offers 1-24; this keeps an old preset or a
    /// hand-edited job within it too.
    pub fn contra_sharpen_effective_rep(&self) -> i32 {
        self.contra_sharpen_rep.clamp(1, 24)
    }

    /// FFT3DFilter's temporal window, clamped to the 1-5 it implements.
    pub fn fft3d_effective_bt(&self) -> i32 {
        self.fft3d_bt.clamp(1, 5)
    }

    /// TTempSmooth's `mdiff`, kept below `thresh`.
    ///
    /// The plugin requires `mdiff < thresh`; equal or greater is accepted but
    /// disables the motion protection the parameter exists for, so a wrong
    /// pairing smooths through motion instead of erroring.
    pub fn ttemp_effective_mdiff(&self) -> i32 {
        let thresh = self.ttemp_effective_thresh();
        self.ttemp_mdiff.clamp(0, (thresh - 1).max(0))
    }

    /// TTempSmooth's `thresh`, clamped to the 1-256 it accepts.
    pub fn ttemp_effective_thresh(&self) -> i32 {
        self.ttemp_thresh.clamp(1, 256)
    }

    /// TTempSmooth's temporal radius, clamped to the 1-7 it implements.
    pub fn ttemp_effective_maxr(&self) -> i32 {
        self.ttemp_maxr.clamp(1, 7)
    }

    /// FluxSmooth's temporal threshold, clamped to the -1..255 it accepts.
    ///
    /// -1 disables that half of the filter; below that the plugin errors.
    pub fn flux_effective_temporal(&self) -> i32 {
        self.flux_temporal_threshold.clamp(-1, 255)
    }

    /// FluxSmooth's spatial threshold, same range.
    pub fn flux_effective_spatial(&self) -> i32 {
        self.flux_spatial_threshold.clamp(-1, 255)
    }

    /// CTMF's radius, clamped to what the plugin accepts.
    ///
    /// The plugin's own limit is 1-127, but `2*radius+1` must also fit inside
    /// every processed plane — on a 4:2:0 clip that is the half-size chroma
    /// plane. 12 is well inside both for any real video and past the point of
    /// visual usefulness.
    pub fn ctmf_effective_radius(&self) -> i32 {
        self.ctmf_radius.clamp(1, 12)
    }

    /// The `planes` list literal for CTMF.
    pub fn ctmf_planes_literal(&self) -> &'static str {
        match self.ctmf_planes {
            0 => "[0]",
            1 => "[1, 2]",
            _ => "[0, 1, 2]",
        }
    }
}

/// Top of TCanny's useful sigma range for these two steps.
const MCDS_SIGMA_MAX: f64 = 2.83;
/// Top of the user-facing blur range.
const MCDS_BLUR_MAX: f64 = 1.58;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn contra_sharpen_rep_is_clamped_to_the_limited_repair_modes() {
        let mut p = NoiseReductionParameters::default();
        assert_eq!(p.contra_sharpen_effective_rep(), 13);
        p.contra_sharpen_rep = 0;
        assert_eq!(p.contra_sharpen_effective_rep(), 1);
        p.contra_sharpen_rep = -3;
        assert_eq!(p.contra_sharpen_effective_rep(), 1);
        p.contra_sharpen_rep = 24;
        assert_eq!(p.contra_sharpen_effective_rep(), 24);
        p.contra_sharpen_rep = 99;
        assert_eq!(p.contra_sharpen_effective_rep(), 24);
    }

    #[test]
    fn test_default_parameters() {
        let params = NoiseReductionParameters::default();
        assert!(!params.enabled);
        assert_eq!(params.preset, NoiseReductionPreset::Off);
        assert_eq!(params.method, NoiseReductionMethod::SmDegrain);
    }

    #[test]
    fn test_mcdegrainsharp_defaults() {
        let params = NoiseReductionParameters::default();
        assert_eq!(params.mcds_frames, 2);
        assert_eq!(params.mcds_th_sad, 400);
        assert_eq!(params.mcds_plane, 4);
        assert!(params.mcds_blur_search);
        // 0.3 of the way up each range.
        assert!((params.mcds_blur_sigma() - 0.537_341_772).abs() < 1e-6);
        assert!((params.mcds_sharp_sigma() - 0.849).abs() < 1e-9);
    }

    #[test]
    fn test_mcdegrainsharp_planes_literal_matches_plane_selector() {
        let with_plane = |plane: i32| NoiseReductionParameters {
            mcds_plane: plane,
            ..Default::default()
        };
        assert_eq!(with_plane(0).mcds_planes_literal(), "[0]");
        assert_eq!(with_plane(1).mcds_planes_literal(), "[1]");
        assert_eq!(with_plane(2).mcds_planes_literal(), "[2]");
        assert_eq!(with_plane(3).mcds_planes_literal(), "[1, 2]");
        assert_eq!(with_plane(4).mcds_planes_literal(), "[0, 1, 2]");
        // Anything unexpected falls back to all planes rather than none.
        assert_eq!(with_plane(9).mcds_planes_literal(), "[0, 1, 2]");
    }

    #[test]
    fn test_mcdegrainsharp_frames_are_clamped_to_mvtools_range() {
        let with_frames = |frames: i32| NoiseReductionParameters {
            mcds_frames: frames,
            ..Default::default()
        };
        assert_eq!(with_frames(0).mcds_effective_frames(), 1);
        assert_eq!(with_frames(2).mcds_effective_frames(), 2);
        assert_eq!(with_frames(7).mcds_effective_frames(), 3);
    }

    #[test]
    fn test_serialization() {
        let params = NoiseReductionParameters::default();
        let json = serde_json::to_string(&params).unwrap();
        assert!(json.contains("\"enabled\":false"));
        assert!(json.contains("\"smDegrainTr\":2"));
        // The added methods' parameters have to reach the worker under the same
        // camelCase names the Dart side writes.
        assert!(json.contains("\"dfttestSigma\":8.0"));
        assert!(json.contains("\"fft3dSigma\":2.0"));
        assert!(json.contains("\"ttempMaxr\":3"));
    }

    /// Task #141: `mcTemporalSigma` did nothing and was removed. JSON saved
    /// before still loads (serde ignores the key), and `post` stays off.
    #[test]
    fn mc_temporal_sigma_in_old_json_is_ignored_and_post_defaults_off() {
        let p: NoiseReductionParameters = serde_json::from_str(
            r#"{"enabled":true,"method":"mcTemporalDenoise","mcTemporalSigma":6.0}"#,
        )
        .unwrap();
        assert_eq!(p.mc_temporal_post, 0.0);
        assert_eq!(NoiseReductionParameters::default().mc_temporal_post, 0.0);
        let json = serde_json::to_string(&NoiseReductionParameters {
            mc_temporal_post: 6.0,
            ..Default::default()
        })
        .unwrap();
        assert!(json.contains("\"mcTemporalPost\":6.0"), "{json}");
        assert!(!json.contains("mcTemporalSigma"), "{json}");
    }

    /// Task #141: MCTD's high / very high profiles read past the default
    /// window of 3, and `post` adds its FFT3D window.
    #[test]
    fn mctd_reach_follows_the_profile_and_post() {
        let reach = |profile: &str, radius: i32, post: f64| {
            NoiseReductionParameters {
                method: NoiseReductionMethod::McTemporalDenoise,
                mc_temporal_profile: profile.to_string(),
                mc_temporal_radius: radius,
                mc_temporal_post: post,
                ..Default::default()
            }
            .temporal_radius()
        };
        assert_eq!(reach("medium", 2, 0.0), 3, "within the old window");
        assert_eq!(reach("very low", 1, 4.0), 3);
        assert_eq!(reach("high", 2, 0.0), 6);
        assert_eq!(reach("high", 2, 4.0), 7);
        assert_eq!(reach("very high", 2, 4.0), 8);
        assert_eq!(reach("very high", 4, 0.0), 10);
        assert_eq!(reach("medium", 4, 2.0), 5);
    }

    #[test]
    fn test_method_wire_names_match_the_dart_enum() {
        // These strings are the wire format between the app and the worker. A
        // mismatch does not error — serde falls back to the default method — so
        // the job silently runs SMDegrain instead of what the user picked.
        let name = |m: NoiseReductionMethod| {
            serde_json::to_string(&NoiseReductionParameters {
                method: m,
                ..Default::default()
            })
            .unwrap()
        };
        for (method, expected) in [
            (NoiseReductionMethod::SmDegrain, "smDegrain"),
            (NoiseReductionMethod::McTemporalDenoise, "mcTemporalDenoise"),
            (NoiseReductionMethod::McDegrainSharp, "mcDegrainSharp"),
            (NoiseReductionMethod::QtgmcBuiltin, "qtgmcBuiltin"),
            (NoiseReductionMethod::DfTtest, "dfTtest"),
            (NoiseReductionMethod::Fft3dFilter, "fft3dFilter"),
            (NoiseReductionMethod::TTempSmooth, "tTempSmooth"),
            (NoiseReductionMethod::FluxSmoothT, "fluxSmoothT"),
            (NoiseReductionMethod::FluxSmoothSt, "fluxSmoothSt"),
            (NoiseReductionMethod::StPresso, "stPresso"),
            (NoiseReductionMethod::Ctmf, "ctmf"),
            (NoiseReductionMethod::Bm3d, "bm3d"),
            (NoiseReductionMethod::KnlMeans, "knlMeans"),
            (NoiseReductionMethod::NlMeans, "nlMeans"),
        ] {
            let json = name(method);
            assert!(
                json.contains(&format!("\"method\":\"{expected}\"")),
                "expected method {expected:?} in {json}"
            );
        }
    }

    #[test]
    fn test_ctmf_radius_is_clamped_to_what_fits_a_chroma_plane() {
        // The plugin's own limit is 1-127, but 2*radius+1 must also fit inside
        // every processed plane, and on 4:2:0 that is the half-size chroma one.
        let with = |r: i32| NoiseReductionParameters {
            ctmf_radius: r,
            ..Default::default()
        };
        assert_eq!(with(0).ctmf_effective_radius(), 1);
        assert_eq!(with(2).ctmf_effective_radius(), 2);
        assert_eq!(with(99).ctmf_effective_radius(), 12);
    }

    #[test]
    fn test_ctmf_planes_literal() {
        let with = |p: i32| NoiseReductionParameters {
            ctmf_planes: p,
            ..Default::default()
        };
        assert_eq!(with(0).ctmf_planes_literal(), "[0]");
        assert_eq!(with(1).ctmf_planes_literal(), "[1, 2]");
        assert_eq!(with(2).ctmf_planes_literal(), "[0, 1, 2]");
        // Anything unexpected filters everything rather than nothing.
        assert_eq!(with(9).ctmf_planes_literal(), "[0, 1, 2]");
    }

    #[test]
    fn test_dfttest_tbsize_is_forced_odd() {
        // An even window isn't rejected by DFTTest, it just isn't centred on the
        // current frame — so it has to be fixed here.
        let with_tbsize = |tbsize: i32| NoiseReductionParameters {
            dfttest_tbsize: tbsize,
            ..Default::default()
        };
        assert_eq!(with_tbsize(1).dfttest_effective_tbsize(), 1);
        assert_eq!(with_tbsize(3).dfttest_effective_tbsize(), 3);
        assert_eq!(with_tbsize(4).dfttest_effective_tbsize(), 3);
        assert_eq!(with_tbsize(6).dfttest_effective_tbsize(), 5);
        assert_eq!(with_tbsize(0).dfttest_effective_tbsize(), 1);
        assert_eq!(with_tbsize(99).dfttest_effective_tbsize(), 15);
    }

    #[test]
    fn test_fft3d_bt_is_clamped() {
        let with_bt = |bt: i32| NoiseReductionParameters {
            fft3d_bt: bt,
            ..Default::default()
        };
        assert_eq!(with_bt(0).fft3d_effective_bt(), 1);
        assert_eq!(with_bt(3).fft3d_effective_bt(), 3);
        assert_eq!(with_bt(9).fft3d_effective_bt(), 5);
    }

    #[test]
    fn test_ttempsmooth_mdiff_stays_below_thresh() {
        // mdiff >= thresh is accepted by the plugin but disables the motion
        // protection the parameter exists for.
        let with = |thresh: i32, mdiff: i32| NoiseReductionParameters {
            ttemp_thresh: thresh,
            ttemp_mdiff: mdiff,
            ..Default::default()
        };
        assert_eq!(with(4, 2).ttemp_effective_mdiff(), 2);
        assert_eq!(with(4, 4).ttemp_effective_mdiff(), 3);
        assert_eq!(with(4, 9).ttemp_effective_mdiff(), 3);
        assert_eq!(with(1, 5).ttemp_effective_mdiff(), 0);
    }

    #[test]
    fn test_ttempsmooth_maxr_is_clamped() {
        let with_maxr = |maxr: i32| NoiseReductionParameters {
            ttemp_maxr: maxr,
            ..Default::default()
        };
        assert_eq!(with_maxr(0).ttemp_effective_maxr(), 1);
        assert_eq!(with_maxr(3).ttemp_effective_maxr(), 3);
        assert_eq!(with_maxr(12).ttemp_effective_maxr(), 7);
    }

    #[test]
    fn test_bm3d_and_knlm_values_are_clamped_to_what_the_plugins_take() {
        let p = NoiseReductionParameters {
            bm3d_sigma: -2.0,
            bm3d_chroma_sigma: 99.0,
            bm3d_radius: 9,
            bm3d_profile: "turbo".into(),
            knlm_h: 0.0,
            knlm_d: 7,
            knlm_a: 0,
            knlm_s: -1,
            ..Default::default()
        };
        assert_eq!(p.bm3d_effective_sigmas(), (0.0, 50.0));
        assert_eq!(p.bm3d_effective_radius(), 3);
        assert_eq!(p.bm3d_effective_profile(), "np");
        assert_eq!(p.knlm_effective(), (0.1, 4, 1, 0));
        let d = NoiseReductionParameters::default();
        assert_eq!(d.bm3d_effective_profile(), "np");
        assert_eq!(d.bm3d_effective_radius(), 1);
    }

    #[test]
    fn test_temporal_radius_covers_bm3d_final_and_knlm() {
        let with = |m, r, f, d| NoiseReductionParameters {
            method: m, bm3d_radius: r, bm3d_final: f, knlm_d: d, ..Default::default()
        };
        assert_eq!(with(NoiseReductionMethod::SmDegrain, 3, true, 4).temporal_radius(), 3);
        assert_eq!(with(NoiseReductionMethod::Bm3d, 3, true, 0).temporal_radius(), 6);
        assert_eq!(with(NoiseReductionMethod::Bm3d, 3, false, 0).temporal_radius(), 3);
        assert_eq!(with(NoiseReductionMethod::KnlMeans, 0, true, 4).temporal_radius(), 4);
    }
}
