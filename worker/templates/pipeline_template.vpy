"""
VapourBox Multi-Pass Restoration Pipeline Template
Supports: Crop, Deinterlace (QTGMC), Noise Reduction, Dehalo, Deblock, Deband, Sharpen, Chroma Fixes, Color Correction, Resize
Placeholders use the format: {{PARAMETER_NAME}}
Conditional blocks use: {{#BLOCK_NAME}}...{{/BLOCK_NAME}}

The one template for both the encode and the preview (task #42). When it loads
this file the worker keeps the ENCODE_ONLY blocks and drops the PREVIEW_ONLY
ones for an encode, and the reverse for a preview (script_generator.rs,
select_side); everything else is shared, so a pass cannot be written for one
side and forgotten on the other. Keep the side blocks to what genuinely
differs, never nest them, and never write their tags anywhere else.
"""

import functools
import vapoursynth as vs
import sys

core = vs.core

# VapourSynth sizes its own frame cache from the machine's memory. Only an
# explicit override (Settings -> Output) replaces it: a fixed cap starved
# QTGMC's threads on HD sources (issue #107).
{{#MAX_CACHE_SIZE}}
core.max_cache_size = {{MAX_CACHE_SIZE}}
{{/MAX_CACHE_SIZE}}

# Load input video from stdin pipe (FFmpeg decodes → raw frames → VapourSynth)
# This eliminates FFMS2 indexing which blocks on large/NAS files.
import os
sys.path.insert(0, r"{{PIPE_SOURCE_DIR}}")
from pipe_source import create_pipe_clip
# Each plugin's format limits, measured against the bundle, and run_within(),
# the one way a pass runs a plugin outside them (task #48).
import plugin_formats as _pf
# akarin or std.Expr for every expression, the one decision (task #192).
import expr_backend as _eb

{{#AI_RUNTIME}}
# ONNX Runtime from the ai-runtime add-on (Settings -> Add-ons), for passes
# that run a model through ai_runtime.session() / ai_runtime.map_frames().
# ai_runtime.py sits beside pipe_source.py and puts the add-on's packages on
# sys.path itself: Windows' embeddable Python ignores PYTHONPATH.
import ai_runtime
ai_runtime.setup({{AI_RUNTIME_DIR}})
{{/AI_RUNTIME}}

clip = create_pipe_clip(
    width={{INPUT_WIDTH}},
    height={{INPUT_HEIGHT}},
    num_frames={{TOTAL_FRAMES}},
    fps_num={{INPUT_FPS_NUM}},
    fps_den={{INPUT_FPS_DEN}},
    pix_fmt="{{INPUT_PIX_FMT}}",
    cache_frames={{PIPE_CACHE_FRAMES}},
{{#PIPE_GRID_PAD}}
    # Stored off its chroma grid (task #97): read at that size, padded onto
    # the grid with the last column / row repeated (VideoJob::source_grid_pad).
    pad_right={{PIPE_PAD_RIGHT}},
    pad_bottom={{PIPE_PAD_BOTTOM}},
    pad_fields={{PIPE_PAD_FIELDS}},
{{/PIPE_GRID_PAD}}
)
{{#PREVIEW_ONLY}}

# Preview only: a decimation (IVTC, Soft Telecine at 29.97) runs as the encode
# runs it (task #46). VDecimate drops one frame of every cycle, counting cycles
# from its clip's first frame, and decides each from that cycle and the frame
# before it, so the clip it sees is arranged as the encode's: the window's
# frames before the in-point dropped, copies of the first frame in front to put
# the cycles in the encode's phase, and the clip ended where the encode's ends
# (ProcessingPipeline::preview_output_in). Which frame of the target's cycle
# goes depends on the picture: each frame is tagged with its index, and the
# tag of the frame where the target would be says whether one went at or
# before it. The worker computed the output for both cases.
#
# That tag is read inside the graph (_preview_decimate_pick, at the end), when
# vspipe asks for the preview frame, never with get_frame() while the script
# is evaluated (task #65): that computed the target's graph in advance, so
# vspipe's one frame came back at once, and R78's vspipe can then tear the
# script down while its frame callback is still writing (it counts the frame
# done before writing it). It segfaulted in 2-3% of x86 IVTC previews under
# load; 0 in 2640 with the read in the graph.
_dec_probe = None
_dec_target = -1
_dec_corr = 0


def _preview_decimate_skip(c):
    _skip = {{PREVIEW_DECIMATE_SKIP}}
    return c[_skip:] if _skip else c


def _preview_decimate_in(c):
    _pad, _real, _len = {{PREVIEW_DECIMATE_PAD}}, {{PREVIEW_DECIMATE_REAL}}, {{PREVIEW_DECIMATE_LEN}}
    if _pad:
        c = c[0] * _pad + c
    if _real:
        c = c[:_real]
        if _len > _real:
            c = c + c[-1] * (_len - _real)

    def _tag(n, f):
        fout = f.copy()
        fout.props['_PreviewSlot'] = n
        return fout
    return core.std.ModifyFrame(c, c, _tag)


def _preview_decimate_out(c):
    global _dec_probe, _dec_target, _dec_corr
    _t, _cycle = {{PREVIEW_DECIMATE_TARGET}}, {{PREVIEW_DECIMATE_CYCLE}}
    _j = _t // _cycle * (_cycle - 1) + _t % _cycle
    if _t % _cycle == _cycle - 1 or _j >= c.num_frames:
        # The cycle's last frame, or past the clip's end: a frame went before
        # it whatever the picture.
        _dec_corr = 1
        print(f'PREVIEW_DECIMATE:corr={_dec_corr}', file=sys.stderr)
    else:
        _dec_probe, _dec_target = c[_j], _t
    return core.std.RemoveFrameProps(c, '_PreviewSlot')


def _preview_decimate_pick(c, keep, after_drop):
    # The frame to show: c[keep] if the frame at the target's place is the
    # target (nothing dropped at or before it), else c[after_drop]. Decided
    # from _dec_probe's tag when the frame is requested.
    if _dec_probe is None:
        return c[after_drop if _dec_corr else keep]
    _shown = (c[keep], c[after_drop])

    def _pick(n, f):
        corr = 0 if f.props['_PreviewSlot'] == _dec_target else 1
        print(f'PREVIEW_DECIMATE:corr={corr}', file=sys.stderr, flush=True)
        return _shown[corr]
    return core.std.FrameEval(_shown[0], _pick, prop_src=_dec_probe)
{{/PREVIEW_ONLY}}

# 4:1:1 (NTSC DV) becomes 4:2:2 before anything else, losslessly: horizontal
# only, so it is the same with or without a field flag. Several plugins refuse
# 4:1:1 (mvtools, zsmooth's Cnr4, removedirt, DeScratch; see
# Tests/TestResources/plugin_format_table.json), and no pass sees it after
# this, so none needs a 4:1:1 guard of its own (task #48). test_252 keeps this
# ahead of the first pass.
if clip.format.subsampling_w > 1:
    clip = core.resize.Bicubic(clip, format=vs.YUV422P8 if clip.format.bits_per_sample == 8 else vs.YUV422P16)

{{#VFR_TIMELINE}}
# Variable frame rate source (issue #137). The decoder passed the stored frames
# through as they are; this places them on the constant-rate grid everything
# after it assumes. A slot with no frame of its own -- a gap where the camera
# slowed down -- repeats the frame before it, which is what a constant-rate
# decode always did. When the Frame Rate pass synthesizes frames anyway, a gap
# is instead interpolated at its true position between its neighbours, so the
# retime never animates between two identical frames (a stall, then a jump).
# The worker computes the map (source_timing.rs); only the slots where it does
# not simply advance by one frame are listed.
_vfr_src = clip
_vfr_slots = {{VFR_SLOT_COUNT}}
_vfr_jumps = {{VFR_JUMPS}}
_vfr_gaps = {{VFR_GAP_TIMES}}
_vfr_map = []
_vfr_k = -1
for _vfr_i in range(_vfr_slots):
    _vfr_k = _vfr_jumps.get(_vfr_i, _vfr_k + 1)
    _vfr_map.append(_vfr_k)
_vfr_inter = {}
if _vfr_gaps:
    _vfr_super = core.mv.Super(_vfr_src, pel=2)
    _vfr_bw = core.mv.Analyse(_vfr_super, isb=True, blksize={{FPS_BLOCK_SIZE}}, overlap={{FPS_OVERLAP}})
    _vfr_fw = core.mv.Analyse(_vfr_super, isb=False, blksize={{FPS_BLOCK_SIZE}}, overlap={{FPS_OVERLAP}})
    # One FlowInter per distinct position: frame k of it lies that percentage
    # of the way from stored frame k to k + 1.
    for _vfr_t in sorted(set(_vfr_gaps.values())):
        _vfr_inter[_vfr_t] = core.mv.FlowInter(
            _vfr_src, _vfr_super, _vfr_bw, _vfr_fw, time=_vfr_t,
            # MVTools' AVX2 upsizer corrupts the heap below 8 block columns (task #69).
            opt=_pf.mvtools_flow_opt(_vfr_src.width, {{FPS_BLOCK_SIZE}}, {{FPS_OVERLAP}}),
        )
def _vfr_pick(n):
    _t = _vfr_gaps.get(n)
    _c = _vfr_src if _t is None else _vfr_inter[_t]
    return _c[_vfr_map[n]] * (n + 1)
clip = core.std.FrameEval(core.std.BlankClip(_vfr_src, length=_vfr_slots), _vfr_pick)
{{/VFR_TIMELINE}}

# Mark field order for interlaced content (pipe source loses container metadata)
{{#SET_FIELD_BASED}}
clip = core.std.SetFieldBased(clip, {{FIELD_BASED}})
{{/SET_FIELD_BASED}}

{{#PREVIEW_CLIP}}
# Timed preview (task #169): the source as the passes receive it, for the
# original half of the composite at the end of the script.
_pc_source = clip
{{/PREVIEW_CLIP}}
# The format every pass starts from (after the 4:1:1 conversion above). Color
# Format "original" delivers its depth at the end (task #56).
_source_format = clip.format

# Get input properties for progress tracking
input_fps_num = clip.fps.numerator
input_fps_den = clip.fps.denominator
total_frames = clip.num_frames
print(f"INPUT_INFO:frames={total_frames},fps_num={input_fps_num},fps_den={input_fps_den}", file=sys.stderr, flush=True)

# Import havsfunc for various filters (QTGMC, SMDegrain, chroma fixes)
import havsfunc as haf
_eb.route_havsfunc(haf)

# znedi3 carries x86-only SIMD, so on ARM it is built with X86=0 and runs fully
# scalar — measured 6.3x slower than the bundled nnedi3, which ships real NEON
# kernels. Both implement the same network from the same weights file and their
# signatures are identical for every argument used here, so preferring nnedi3 on
# ARM is a drop-in swap (measured mean difference 0.045/255). Route every
# interpolator call through this helper rather than naming a plugin directly.
# havsfunc's own three call sites get the same treatment via its patch 6.
import platform as _platform

_IS_ARM = _platform.machine().lower() in ('arm64', 'aarch64')


def _nnedi3(clip, **kwargs):
    def _nnedi3_plugin(c):
        if _IS_ARM and hasattr(core, 'nnedi3'):
            return core.nnedi3.nnedi3(c, **kwargs)
        return core.znedi3.nnedi3(c, **kwargs)
    if kwargs.get('dh'):
        # Doubling the height never leaves a plane with an odd row count.
        return _nnedi3_plugin(clip)
    # znedi3 (x86) refuses a plane with an odd number of rows unless dh=True,
    # when the graph is built and whatever _FieldBased says: a 4:2:0 frame 2
    # mod 4 high (720x486) has 243 chroma rows. nnedi3 (arm64) takes it, but
    # the frame is padded on every platform so both run one graph (task #81;
    # plugin_formats.CONTRACTS['nnedi3.nnedi3']). A frame that fits gets no node.
    return _pf.run_within(clip, 'nnedi3.nnedi3', _nnedi3_plugin, delta_only=False, label='NNEDI3')


# VapourSynth's std.Expr JIT is wrapped in #ifdef VS_TARGET_CPU_X86, so on ARM
# every expression is walked once per pixel by a scalar interpreter -- by far the
# dominant cost in an arm64 filter graph. akarin has a real LLVM JIT that works
# on aarch64 and is bit-identical to std.Expr for every expression used here.
# Falls back to std.Expr wherever akarin is absent (notably macos-x64, whose
# only wheel would raise the Intel floor to macOS 14) and on Windows, where
# akarin can crash (expr_backend.py, task #192). havsfunc's own 116 call
# sites get the same treatment via its patch 7. Route every expression through
# this helper rather than calling core.std.Expr directly.
_akarin_expr = getattr(_eb.akarin(core), 'Expr', None)


def _expr(clips, expr, **kwargs):
    if _akarin_expr is not None:
        return _akarin_expr(clips, expr, **kwargs)
    return core.std.Expr(clips, expr, **kwargs)


# ============================================================================
# PASS 2: DEINTERLACING
# ============================================================================
{{#DEINTERLACE}}
{{#DEINT_QTGMC}}
# QTGMC runs through run_within() for its frame-size contract
# (plugin_formats.CONTRACTS): a 4:2:0 frame whose height is 2 mod 4 (720x486)
# has an odd number of chroma rows, and QTGMC's SeparateFields refuses it (task
# #57); at a 4:2:x width 2 mod 4, Super/Ultra Fast halve the frame to an odd
# chroma width for the motion search (task #56 F2), so for them the width is
# padded too. The frame is padded and cropped back after. The working-format
# conversion below is inside the padding, since a field-aware zimg conversion
# refuses the same frames.
def _deinterlace_qtgmc(clip):
{{#DEINT_WORKING_FORMAT}}
    # Working format for the deinterlace pass (issue #49).
    #  - Interlaced 4:2:0 stores chroma per field, so interpolating it at 4:2:0
    #    mixes the two fields' chroma. Upsampling to 4:2:2 first is field-aware
    #    because zimg honours the _FieldBased prop set above.
    #  - QTGMC runs many merge/expr steps that round at the working depth, so 16-bit
    #    avoids accumulating 8-bit rounding error.
    # The source format is restored immediately after the pass, so nothing
    # downstream sees a different format than it did before.
    _deint_src_format = clip.format
    if clip.format.color_family == vs.YUV:
        _deint_ss_h = clip.format.subsampling_h
        _deint_bits = clip.format.bits_per_sample
{{#DEINT_WF_CHROMA}}
        _deint_ss_h = 0
{{/DEINT_WF_CHROMA}}
{{#DEINT_WF_BITS}}
        _deint_bits = max(_deint_bits, 16)
{{/DEINT_WF_BITS}}
        if _deint_ss_h != clip.format.subsampling_h or _deint_bits != clip.format.bits_per_sample:
            clip = core.resize.Bicubic(clip, format=clip.format.replace(
                subsampling_h=_deint_ss_h, bits_per_sample=_deint_bits).id)
{{/DEINT_WORKING_FORMAT}}
    clip = haf.QTGMC(
        clip,
        Preset="{{PRESET}}",
{{#TFF}}
        TFF={{TFF}},
{{/TFF}}
{{#INPUT_TYPE}}
        InputType={{INPUT_TYPE}},
{{/INPUT_TYPE}}
{{#FPS_DIVISOR}}
        FPSDivisor={{FPS_DIVISOR}},
{{/FPS_DIVISOR}}
{{#TR0}}
        TR0={{TR0}},
{{/TR0}}
{{#TR1}}
        TR1={{TR1}},
{{/TR1}}
{{#TR2}}
        TR2={{TR2}},
{{/TR2}}
{{#REP0}}
        Rep0={{REP0}},
{{/REP0}}
{{#REP1}}
        Rep1={{REP1}},
{{/REP1}}
{{#REP2}}
        Rep2={{REP2}},
{{/REP2}}
{{#REP_CHROMA}}
        RepChroma={{REP_CHROMA}},
{{/REP_CHROMA}}
{{#EDI_MODE}}
        EdiMode="{{EDI_MODE}}",
{{/EDI_MODE}}
{{#NN_SIZE}}
        NNSize={{NN_SIZE}},
{{/NN_SIZE}}
{{#NN_NEURONS}}
        NNeurons={{NN_NEURONS}},
{{/NN_NEURONS}}
{{#EDI_QUAL}}
        EdiQual={{EDI_QUAL}},
{{/EDI_QUAL}}
{{#EDI_MAX_D}}
        EdiMaxD={{EDI_MAX_D}},
{{/EDI_MAX_D}}
{{#CHROMA_EDI}}
        ChromaEdi="{{CHROMA_EDI}}",
{{/CHROMA_EDI}}
{{#BLOCK_SIZE}}
        BlockSize={{BLOCK_SIZE}},
{{/BLOCK_SIZE}}
{{#OVERLAP}}
        Overlap={{OVERLAP}},
{{/OVERLAP}}
{{#SEARCH}}
        Search={{SEARCH}},
{{/SEARCH}}
{{#SEARCH_PARAM}}
        SearchParam={{SEARCH_PARAM}},
{{/SEARCH_PARAM}}
{{#PEL_SEARCH}}
        PelSearch={{PEL_SEARCH}},
{{/PEL_SEARCH}}
{{#CHROMA_MOTION}}
        ChromaMotion={{CHROMA_MOTION}},
{{/CHROMA_MOTION}}
{{#TRUE_MOTION}}
        TrueMotion={{TRUE_MOTION}},
{{/TRUE_MOTION}}
{{#LAMBDA}}
        Lambda={{LAMBDA}},
{{/LAMBDA}}
{{#LSAD}}
        LSAD={{LSAD}},
{{/LSAD}}
{{#P_NEW}}
        PNew={{P_NEW}},
{{/P_NEW}}
{{#P_LEVEL}}
        PLevel={{P_LEVEL}},
{{/P_LEVEL}}
{{#GLOBAL_MOTION}}
        GlobalMotion={{GLOBAL_MOTION}},
{{/GLOBAL_MOTION}}
{{#DCT}}
        DCT={{DCT}},
{{/DCT}}
{{#SUB_PEL}}
        SubPel={{SUB_PEL}},
{{/SUB_PEL}}
{{#SUB_PEL_INTERP}}
        SubPelInterp={{SUB_PEL_INTERP}},
{{/SUB_PEL_INTERP}}
{{#TH_SAD1}}
        ThSAD1={{TH_SAD1}},
{{/TH_SAD1}}
{{#TH_SAD2}}
        ThSAD2={{TH_SAD2}},
{{/TH_SAD2}}
{{#TH_SCD1}}
        ThSCD1={{TH_SCD1}},
{{/TH_SCD1}}
{{#TH_SCD2}}
        ThSCD2={{TH_SCD2}},
{{/TH_SCD2}}
{{#SHARPNESS}}
        Sharpness={{SHARPNESS}},
{{/SHARPNESS}}
{{#S_MODE}}
        SMode={{S_MODE}},
{{/S_MODE}}
{{#SL_MODE}}
        SLMode={{SL_MODE}},
{{/SL_MODE}}
{{#SL_RAD}}
        SLRad={{SL_RAD}},
{{/SL_RAD}}
{{#S_OVS}}
        SOvs={{S_OVS}},
{{/S_OVS}}
{{#SV_THIN}}
        SVThin={{SV_THIN}},
{{/SV_THIN}}
{{#SBB}}
        Sbb={{SBB}},
{{/SBB}}
{{#SRCH_CLIP_PP}}
        SrchClipPP={{SRCH_CLIP_PP}},
{{/SRCH_CLIP_PP}}
{{#NOISE_PROCESS}}
        NoiseProcess={{NOISE_PROCESS}},
{{/NOISE_PROCESS}}
{{#EZ_DENOISE}}
        EZDenoise={{EZ_DENOISE}},
{{/EZ_DENOISE}}
{{#EZ_KEEP_GRAIN}}
        EZKeepGrain={{EZ_KEEP_GRAIN}},
{{/EZ_KEEP_GRAIN}}
{{#NOISE_PRESET}}
        NoisePreset="{{NOISE_PRESET}}",
{{/NOISE_PRESET}}
{{#DENOISER}}
        Denoiser="{{DENOISER}}",
{{/DENOISER}}
{{#FFT_THREADS}}
        FftThreads={{FFT_THREADS}},
{{/FFT_THREADS}}
{{#DENOISE_MC}}
        DenoiseMC={{DENOISE_MC}},
{{/DENOISE_MC}}
{{#NOISE_TR}}
        NoiseTR={{NOISE_TR}},
{{/NOISE_TR}}
{{#SIGMA}}
        Sigma={{SIGMA}},
{{/SIGMA}}
{{#CHROMA_NOISE}}
        ChromaNoise={{CHROMA_NOISE}},
{{/CHROMA_NOISE}}
{{#SHOW_NOISE}}
        ShowNoise={{SHOW_NOISE}},
{{/SHOW_NOISE}}
{{#GRAIN_RESTORE}}
        GrainRestore={{GRAIN_RESTORE}},
{{/GRAIN_RESTORE}}
{{#NOISE_RESTORE}}
        NoiseRestore={{NOISE_RESTORE}},
{{/NOISE_RESTORE}}
{{#NOISE_DEINT}}
        NoiseDeint="{{NOISE_DEINT}}",
{{/NOISE_DEINT}}
{{#STABILIZE_NOISE}}
        StabilizeNoise={{STABILIZE_NOISE}},
{{/STABILIZE_NOISE}}
{{#SOURCE_MATCH}}
        SourceMatch={{SOURCE_MATCH}},
{{/SOURCE_MATCH}}
{{#MATCH_PRESET}}
        MatchPreset="{{MATCH_PRESET}}",
{{/MATCH_PRESET}}
{{#MATCH_EDI}}
        MatchEdi="{{MATCH_EDI}}",
{{/MATCH_EDI}}
{{#MATCH_PRESET2}}
        MatchPreset2="{{MATCH_PRESET2}}",
{{/MATCH_PRESET2}}
{{#MATCH_EDI2}}
        MatchEdi2="{{MATCH_EDI2}}",
{{/MATCH_EDI2}}
{{#MATCH_TR2}}
        MatchTR2={{MATCH_TR2}},
{{/MATCH_TR2}}
{{#MATCH_ENHANCE}}
        MatchEnhance={{MATCH_ENHANCE}},
{{/MATCH_ENHANCE}}
{{#LOSSLESS}}
        Lossless={{LOSSLESS}},
{{/LOSSLESS}}
{{#BORDER}}
        Border={{BORDER}},
{{/BORDER}}
{{#PRECISE}}
        Precise={{PRECISE}},
{{/PRECISE}}
{{#FORCE_TR}}
        ForceTR={{FORCE_TR}},
{{/FORCE_TR}}
{{#OPENCL}}
        opencl={{OPENCL}},
{{/OPENCL}}
{{#DEVICE}}
        device={{DEVICE}},
{{/DEVICE}}
    )
{{#DEINT_RESTORE_FORMAT}}
    # Back to the source format. QTGMC has already reset _FieldBased to 0, so this
    # downsample is progressive — which is correct for the now-deinterlaced frames.
    if clip.format.id != _deint_src_format.id:
        clip = core.resize.Bicubic(clip, format=_deint_src_format.id,
                                   dither_type="error_diffusion")
{{/DEINT_RESTORE_FORMAT}}
    return clip


{{#QTGMC_MASK_ANY_DEPTH}}
# InputType 2 and 3 at Placebo..Medium run MVTools' Mask inside QTGMC, and
# Mask refuses a clip above 8 bits: for them every Mask havsfunc makes while
# QTGMC builds its graph runs on an 8-bit stand-in with ml scaled (task #89;
# High Precision's 16-bit call included).
_deinterlace_qtgmc = _pf.havsfunc_mask_any_depth(haf, _deinterlace_qtgmc)


{{/QTGMC_MASK_ANY_DEPTH}}
def _deinterlace_qtgmc_rows(clip):
    # MVTools inside QTGMC divides by zero on a picture two block rows tall
    # (Very Fast..Draft: 32-px blocks, overlap 8, so 56..79 rows; task #56 F9).
    # InputType 2 and 3 at Placebo..Medium also run MVTools' Mask inside
    # QTGMC, which writes before its buffer on x86 under 4 block columns and
    # garbles its bottom rows when a row fills its stride: the width is padded
    # by mvtools_mask_cols() for them (task #79).
    return _pf.mvtools_blocks(clip, _deinterlace_qtgmc, {{QTGMC_MASK_COLS}}label='Deinterlace')


# SrchClipPP 1 (Super / Ultra Fast) halves the frame for the motion search, so
# a 4:2:x width 2 mod 4 is padded too (task #56 F2); the other values resample
# the whole frame at a size that follows the width, so they are left unpadded.
if {{QTGMC_HALVES_SEARCH}}:
    clip = _pf.run_within(clip, 'havsfunc.QTGMC[SrchClipPP=1]', _deinterlace_qtgmc_rows, delta_only=False, label='Deinterlace')
else:
    clip = _pf.run_within(clip, 'havsfunc.QTGMC', _deinterlace_qtgmc_rows, delta_only=False, label='Deinterlace')
{{/DEINT_QTGMC}}
{{#DEINT_BWDIF}}
# Bwdif — the fast tier. Roughly 4-5x QTGMC Fast on the same clip, for long
# captures where QTGMC's hours are not justified.
#
# Measured against the bundled plugin:
#   * It refuses no format: 8/9/10/12/16-bit, 4:2:0/4:2:2/4:4:4, GRAY, RGB
#     and even 4:1:1 all pass. NNEDI3 as its edeint does refuse one (znedi3
#     on x86 refuses a 4:2:0 frame 2 mod 4 high): _nnedi3() pads it (task #81).
#   * No _FieldBased sensitivity. field=1 and field=3 both work with the
#     property absent, 0, 1 or 2, so it does NOT repeat the znedi3 trap that
#     cost two nightly cycles.
#   * But on a plane with an odd number of rows (the chroma of a 4:2:0 frame
#     2 mod 4 high, 720x486) it never writes the last row, and raises
#     nothing: the row keeps whatever the frame buffer held, so the bottom
#     chroma row was garbage and changed from run to run (task #87). So it
#     runs on a frame padded to whole field chroma rows (each field's own
#     last row repeated) and is cropped back; a frame that fits gets no
#     padding, so its output is unchanged. Not field_based_only: Bwdif splits
#     by `field`, not by the flag. The padded frame fits _nnedi3() too.
#
# `field` is required, not optional: 0/1 keep the bottom/top field (single
# rate), 2/3 double the rate. The parity half comes from the same field-order
# derivation QTGMC uses, so the two methods cannot disagree about it.
def _deint_bwdif(clip):
{{#DEINT_BWDIF_EDEINT}}
    # An external interpolator. Bwdif accepts one directly, which is why
    # Yadifmod is not a separate method: measured, Bwdif+nnedi3 (0.524) beats
    # Yadifmod+nnedi3 (0.532) at the same cost. EEDI3 here is 11x slower for
    # no gain.
    _bwdif_edi = _nnedi3(clip, field={{BWDIF_FIELD}}, dh=False)
    return core.bwdif.Bwdif(clip, field={{BWDIF_FIELD}}, edeint=_bwdif_edi)
{{/DEINT_BWDIF_EDEINT}}
{{#DEINT_BWDIF_PLAIN}}
    return core.bwdif.Bwdif(clip, field={{BWDIF_FIELD}})
{{/DEINT_BWDIF_PLAIN}}


clip = _pf.pad_around(clip, _deint_bwdif, height_step=_pf.CHROMA, label='Deinterlace')
{{/DEINT_BWDIF}}
{{#DEINT_IVTC}}
# IVTC: Inverse Telecine (VFM field matching + VDecimate)
# VFM only accepts 8-bit YUV/GRAY. For higher bit-depth sources (e.g. 10-bit
# ProRes 422, yuv422p10le) run the field-matching/decimation decisions on an
# 8-bit copy but take the output pixels from the full-depth clip via clip2, so
# no precision is lost.
{{#PREVIEW_ONLY}}
clip = _preview_decimate_skip(clip)
{{/PREVIEW_ONLY}}
_ivtc_src = clip
# The 8-bit copy is a zimg conversion of a field-flagged clip, which refuses a
# 4:2:0 frame whose height is 2 mod 4: made on a padded copy (task #57).
_ivtc_metrics = clip if clip.format.bits_per_sample == 8 else _pf.pad_around(
    clip, lambda c: core.resize.Bilinear(c, format=c.format.replace(bits_per_sample=8, sample_type=vs.INTEGER)),
    height_step=_pf.CHROMA, field_based_only=True, label='IVTC')
clip = core.vivtc.VFM(_ivtc_metrics, order={{IVTC_ORDER}},
{{#IVTC_MODE}}
    mode={{IVTC_MODE}},
{{/IVTC_MODE}}
{{#IVTC_CTHRESH}}
    cthresh={{IVTC_CTHRESH}},
{{/IVTC_CTHRESH}}
{{#IVTC_MI}}
    mi={{IVTC_MI}},
{{/IVTC_MI}}
{{#IVTC_BLOCK_X}}
    blockx={{IVTC_BLOCK_X}},
{{/IVTC_BLOCK_X}}
{{#IVTC_BLOCK_Y}}
    blocky={{IVTC_BLOCK_Y}},
{{/IVTC_BLOCK_Y}}
    clip2=_ivtc_src)
{{#DEINT_IVTC_FIX_FADES}}
# Fades added after telecine (vs-jetpack's FixInterlacedFades, MIT, ported from
# release v3.0.0; upstream calls it an improved Fix-Telecined-Fades). A fade
# applied to the telecined video changes brightness between the two fields of
# a frame, so no field match is clean and the fade combs. Each field is scaled
# about black (neutral for chroma) so its mean distance from it equals the
# {{IVTC_FADE_MODE}} of the two fields': exact for fades to or from black, and
# blur-free. On frames that are not fading the two fields' means agree and the
# change is negligible (measured ~0.1 levels). Float, as upstream requires.
#
# The per-frame gains are stamped on each field as frame properties by
# ModifyFrame and applied by ONE akarin expression that reads them. Never
# create an akarin node per frame inside a FrameEval here: with two such
# FrameEvals running concurrently under vspipe, the job aborted (SIGABRT) or
# spun one core indefinitely (a 97-minute hang on 30 frames, 2026-11-08), and
# ran fine single-threaded. macOS x64 and Windows use no akarin (so no frame-property
# Expr); there std.Expr nodes are made per frame instead, which does not hang.
# The fix splits a field-flagged clip into fields, which a 4:2:0 frame whose
# height is 2 mod 4 (720x486) refuses, so it runs on a frame padded to whole
# field chroma rows and cropped back (task #57); nothing is added otherwise.
def _fix_fades(clip):
    _fade_fmt = clip.format
    _fade_f = core.resize.Point(clip, format=_fade_fmt.replace(sample_type=vs.FLOAT, bits_per_sample=32).id)
    _fade_fields = core.std.SeparateFields(core.std.SetFieldBased(_fade_f, 0), tff=True)
    _fade_dist = _expr([_fade_fields], 'x abs')
    for _fade_i in range(_fade_fmt.num_planes):
        _fade_dist = core.std.PlaneStats(_fade_dist, plane=_fade_i, prop=f'P{_fade_i}')


    def _fade_gains(own, other):
        gains = []
        for i in range(_fade_fmt.num_planes):
            a, b = own.props[f'P{i}Average'], other.props[f'P{i}Average']
            target = (a + b) / 2 if '{{IVTC_FADE_MODE}}' == 'average' else min(a, b)
            gains.append(target / a if a > 1e-6 else 1.0)
        return gains


    def _fade_stamp(n, f, own, other):
        out = f[0].copy()
        for i, g in enumerate(_fade_gains(f[own], f[other])):
            out.props[f'FadeGain{i}'] = g
        return out


    def _fade_scale(n, f, c, own, other):
        gains = _fade_gains(f[own], f[other])
        if all(abs(g - 1.0) < 1e-6 for g in gains):
            return c
        return _expr([c], [f'x {g} *' for g in gains])


    _fade_top, _fade_bot = _fade_fields[::2], _fade_fields[1::2]
    _fade_props = [_fade_dist[::2], _fade_dist[1::2]]
    if _akarin_expr is not None:
        _fade_top = core.std.ModifyFrame(_fade_top, [_fade_top] + _fade_props,
                                         functools.partial(_fade_stamp, own=1, other=2))
        _fade_bot = core.std.ModifyFrame(_fade_bot, [_fade_bot] + _fade_props,
                                         functools.partial(_fade_stamp, own=2, other=1))
        _fade_apply = [f'x x.FadeGain{i} *' for i in range(_fade_fmt.num_planes)]
        _fade_top = _expr([_fade_top], _fade_apply)
        _fade_bot = _expr([_fade_bot], _fade_apply)
    else:
        _fade_top = core.std.FrameEval(_fade_top, functools.partial(_fade_scale, c=_fade_top, own=0, other=1),
                                       prop_src=_fade_props)
        _fade_bot = core.std.FrameEval(_fade_bot, functools.partial(_fade_scale, c=_fade_bot, own=1, other=0),
                                       prop_src=_fade_props)
    clip = core.std.DoubleWeave(core.std.Interleave([_fade_top, _fade_bot]), tff=True)[::2]
    # DoubleWeave flags its output interlaced; field-matched frames are
    # progressive, and a later resize would otherwise treat them as fields.
    clip = core.std.SetFieldBased(clip, 0)
    clip = core.resize.Point(clip, format=_fade_fmt.id, dither_type="error_diffusion")
    return clip


clip = _pf.pad_around(clip, _fix_fades, height_step=_pf.CHROMA, label='IVTC fade fix')
{{/DEINT_IVTC_FIX_FADES}}
# VFM output is full-depth again; VDecimate accepts 8..16 bit natively.
{{#PREVIEW_ONLY}}
clip = _preview_decimate_in(clip)
{{/PREVIEW_ONLY}}
clip = core.vivtc.VDecimate(clip,
{{#IVTC_CYCLE}}
    cycle={{IVTC_CYCLE}},
{{/IVTC_CYCLE}}
{{#IVTC_DUPTHRESH}}
    dupthresh={{IVTC_DUPTHRESH}},
{{/IVTC_DUPTHRESH}}
{{#IVTC_SCTHRESH}}
    scthresh={{IVTC_SCTHRESH}},
{{/IVTC_SCTHRESH}}
)
{{#PREVIEW_ONLY}}
clip = _preview_decimate_out(clip)
{{/PREVIEW_ONLY}}
{{/DEINT_IVTC}}
{{#DEINT_SOFT_TELECINE}}
# Soft Telecine: Remove duplicate frames from 3:2 pulldown.
# Source frames are progressive but the container includes pulldown duplicates
# at ~29.97fps. VDecimate identifies and removes the duplicates, producing
# ~23.976fps output with only unique frames.
{{#PREVIEW_ONLY}}
clip = _preview_decimate_in(_preview_decimate_skip(clip))
{{/PREVIEW_ONLY}}
clip = core.vivtc.VDecimate(clip)
{{#PREVIEW_ONLY}}
clip = _preview_decimate_out(clip)
{{/PREVIEW_ONLY}}
{{/DEINT_SOFT_TELECINE}}
{{/DEINTERLACE}}

# ============================================================================
# PASS 2b: UNBLEND (SRestore)
# ============================================================================
{{#UNBLEND}}
# Recover the original frames of a frame-rate conversion done by blending
# (film shown on PAL through a standards converter, PAL converted to NTSC).
# Straight after deinterlacing: the detector has to see the blends exactly as
# the deinterlacer leaves them. srestore.py is VapourBox's port of srestore
# 2.7e, not havsfunc.srestore, which on this VapourSynth never sees two
# consecutive frames and only decimates (docs/reports/2026-11-srestore). Each
# decision replays a fixed window, so the preview and the encode agree.
import sys as _unb_sys
_unb_sys.path.insert(0, r"{{PIPE_SOURCE_DIR}}")
import srestore as _unb
{{#ENCODE_ONLY}}
# The encode's clip starts at its first frame, so no phase padding.
clip = _unb.unblend(clip, {{UNBLEND_NUM}}, {{UNBLEND_DEN}}, origin=0, window={{UNBLEND_WINDOW}})
{{/ENCODE_ONLY}}
{{#PREVIEW_ONLY}}
# Preview only: copies of the window's first frame in front, so the pass's
# phase (frame index mod its ratio's period) is the encode's, and the
# detector told where the real frames start (ProcessingPipeline::preview_output).
_unb_pad = {{PREVIEW_UNBLEND_PAD}}
if _unb_pad:
    clip = clip[0] * _unb_pad + clip
clip = _unb.unblend(clip, {{UNBLEND_NUM}}, {{UNBLEND_DEN}}, origin={{PREVIEW_UNBLEND_ORIGIN}}, window={{UNBLEND_WINDOW}})
{{/PREVIEW_ONLY}}
{{/UNBLEND}}

# ============================================================================
# PASS 3: DESCRATCH (scratch removal)
# ============================================================================
# PASS 1c: EDGE REPAIR / GHOST REMOVAL
# ============================================================================
{{#EDGE_REPAIR}}
# Rebuild the dirty rows and columns tape captures leave at the frame border.
# Must precede every spatial filter, or denoising and sharpening smear the bad
# rows inward, and must precede the resize, or resampling spreads them.
#
# Widths are always even. The bundle pins FillBorders v2 (the newest tag with
# published binaries), and v2 is bit-identical to v4 at even widths — they
# differ only at odd widths, where v2 leaves subsampled chroma unrepaired.
#
# interlaced=-1 reads _FieldBased, so a clip whose field order this pipeline
# knows is handled per-field without a second control.
clip = core.fb.FillBorders(
    clip,
    left={{ER_LEFT}}, right={{ER_RIGHT}}, top={{ER_TOP}}, bottom={{ER_BOTTOM}},
    mode="{{ER_MODE}}",
    interlaced=-1,
)
{{/EDGE_REPAIR}}
{{#GHOST_REMOVAL}}
# Cancel the displaced echo RF and cable distribution leave behind. Each ghost
# is a (mode, shift, intensity) triple and the three arrays must be the same
# length — the worker drops any entry the plugin would reject rather than
# letting it fail at script evaluation.
#
# No format limits were found for this plugin at any depth or subsampling, so
# there is no guard. `opt` is deliberately not passed: on arm64 every value
# produces byte-identical output, so it is inert here and a footgun on x86.
clip = core.lghost.LGhost(
    clip,
    mode={{LG_MODE}},
    shift={{LG_SHIFT}},
    intensity={{LG_INTENSITY}},
)
{{/GHOST_REMOVAL}}

# ============================================================================
# PASS 1b: DEFLICKER
# ============================================================================
{{#DEFLICKER}}
# Even out brightness pulsing. Runs after deinterlacing — field-doubled frames
# break every temporal comparison this makes — and before the dirt and denoise
# passes, which all assume a stable exposure.
import sys as _dfl_sys
_dfl_sys.path.insert(0, r"{{PIPE_SOURCE_DIR}}")
import deflicker as _deflicker
{{#DEFLICKER_GLOBAL}}
# Whole-frame exposure correction: fits a gain AND an offset per frame against a
# windowed neighbourhood average. Measured 83.5% of injected flicker removed.
# Both terms are fitted because neither alone works on every fault: gain-only
# manages 46% on additive flicker, offset-only 46% on multiplicative.
clip = _deflicker.global_deflicker(clip, strength={{DEFLICKER_STRENGTH}}, window={{DEFLICKER_WINDOW}})
{{/DEFLICKER_GLOBAL}}
{{#DEFLICKER_LOCAL}}
# Local oscillation damper, for flicker that varies across the frame — which a
# whole-frame statistic cannot represent. Transcribed from the ReduceFlicker
# algorithm rather than using the plugin: its non-SIMD path reads the wrong
# neighbour frame and aarch64 has no other path, so the ARM bundles would
# render differently from x86.
clip = _deflicker.reduce_flicker(clip, strength={{DEFLICKER_LOCAL_STRENGTH}}, aggressive={{DEFLICKER_AGGRESSIVE}})
{{/DEFLICKER_LOCAL}}
{{/DEFLICKER}}

# ============================================================================
{{#DESCRATCH}}
# DeScratch - remove vertical scratches from film
# DeScratch is 8-bit only, so a deeper clip goes through run_within(): the
# pass runs on an 8-bit copy and only its change is applied at full depth, so
# every sample it leaves alone stays bit-exact, and a repaired one keeps the
# source's low bits. Up-converting the whole 8-bit result quantised every
# sample of a 10/12/16-bit source, though the plugin changes ~1% of them
# (task #34, docs/reports/issue-34-descratch-high-bit-depth).
# DeScratch blurs each frame with an internal resize to height // (1 + blurlen)
# rows, rounded to even. zimg resizes a field-based clip per field, where 4:2:0
# chroma needs a multiple of 4, so the plugin failed on most interlaced 4:2:0
# sources (288/480/1080 lines at the default blurlen, 486 always). Planes are
# processed independently, so 4:2:0 luma runs on a 4:2:2 copy with blank
# chroma: any height works, the analysis stays field-aware, and the luma is
# bit-identical to the 4:2:0 call wherever that call works
# (docs/reports/issue-29-descratch-420). Chroma is copied unless a chroma mode
# is on. Keep this; stripping _FieldBased instead removed less scratch.
# The plugin refuses blurlen > height // 2 - 1 (any frame under 402 lines), so
# Blur Radius is clamped to the strongest blur the clip allows, from the clip
# itself since an earlier pass could change its height
# (docs/reports/issue-35-descratch-blurlen).
def _descratch(c):
    return core.descratch.DeScratch(
        c,
{{#DESCRATCH_MINDIF}}
        mindif={{DESCRATCH_MINDIF}},
{{/DESCRATCH_MINDIF}}
{{#DESCRATCH_ASYM}}
        asym={{DESCRATCH_ASYM}},
{{/DESCRATCH_ASYM}}
{{#DESCRATCH_MAXGAP}}
        maxgap={{DESCRATCH_MAXGAP}},
{{/DESCRATCH_MAXGAP}}
{{#DESCRATCH_MAXWIDTH}}
        maxwidth={{DESCRATCH_MAXWIDTH}},
{{/DESCRATCH_MAXWIDTH}}
{{#DESCRATCH_MINWIDTH}}
        minwidth={{DESCRATCH_MINWIDTH}},
{{/DESCRATCH_MINWIDTH}}
{{#DESCRATCH_MINLEN}}
        minlen={{DESCRATCH_MINLEN}},
{{/DESCRATCH_MINLEN}}
{{#DESCRATCH_MAXLEN}}
        maxlen={{DESCRATCH_MAXLEN}},
{{/DESCRATCH_MAXLEN}}
{{#DESCRATCH_MAXANGLE}}
        maxangle={{DESCRATCH_MAXANGLE}},
{{/DESCRATCH_MAXANGLE}}
{{#DESCRATCH_BLURLEN}}
        blurlen=max(0, min({{DESCRATCH_BLURLEN}}, c.height // 2 - 1)),
{{/DESCRATCH_BLURLEN}}
{{#DESCRATCH_KEEP}}
        keep={{DESCRATCH_KEEP}},
{{/DESCRATCH_KEEP}}
{{#DESCRATCH_BORDER}}
        border={{DESCRATCH_BORDER}},
{{/DESCRATCH_BORDER}}
{{#DESCRATCH_MODEY}}
        modey={{DESCRATCH_MODEY}},
{{/DESCRATCH_MODEY}}
{{#DESCRATCH_MODEU}}
        modeu={{DESCRATCH_MODEU}},
{{/DESCRATCH_MODEU}}
{{#DESCRATCH_MODEV}}
        modev={{DESCRATCH_MODEV}},
{{/DESCRATCH_MODEV}}
{{#DESCRATCH_MINDIFUV}}
        mindifuv={{DESCRATCH_MINDIFUV}},
{{/DESCRATCH_MINDIFUV}}
    )
def _descratch_pass(c):
    if c.format.subsampling_h == 0:
        return _descratch(c)
    _ds_blank = core.std.BlankClip(c, width=c.width // 2, format=vs.GRAY8, color=128, keep=True)
    _ds_luma = _descratch(core.std.ShufflePlanes([c, _ds_blank, _ds_blank], [0, 0, 0], vs.YUV))
    _ds_chroma = c
{{#DESCRATCH_CHROMA_MODES}}
    # Chroma analysed as frames (no _FieldBased), which accepts every height.
    _ds_chroma = _descratch(core.std.RemoveFrameProps(c, props="_FieldBased"))
{{/DESCRATCH_CHROMA_MODES}}
    return core.std.ShufflePlanes([_ds_luma, _ds_chroma], [0, 1, 2], vs.YUV)
clip = _pf.run_within(clip, 'descratch.DeScratch', _descratch_pass, label='DeScratch')
{{/DESCRATCH}}

# ============================================================================
# PASS 4: SPOTLESS (temporal spot/dirt removal)
# ============================================================================
{{#SPOTLESS}}
{{#PER_FIELD_SPOTLESS}}
{{#SPOTLESS_CLASSIC}}
def _spotless_classic(clip):
    import sys as _spotless_sys
    _spotless_sys.path.insert(0, r"{{PIPE_SOURCE_DIR}}")
    from spotless import SpotLess as _SpotLess
    clip = _SpotLess(
        clip,
{{#SPOTLESS_CHROMA}}
        chroma={{SPOTLESS_CHROMA}},
{{/SPOTLESS_CHROMA}}
{{#SPOTLESS_REC}}
        rec={{SPOTLESS_REC}},
{{/SPOTLESS_REC}}
{{#SPOTLESS_BLKSIZE}}
        blksize={{SPOTLESS_BLKSIZE}},
{{/SPOTLESS_BLKSIZE}}
{{#SPOTLESS_OVERLAP}}
        overlap={{SPOTLESS_OVERLAP}},
{{/SPOTLESS_OVERLAP}}
{{#SPOTLESS_PEL}}
        pel={{SPOTLESS_PEL}},
{{/SPOTLESS_PEL}}
    )
    return clip


# MVTools divides by zero on a picture two block rows tall: mvtools_blocks()
# pads a short one (task #56 F9, plugin_formats.MVTOOLS_MIN_ROWS).
clip = _pf.mvtools_blocks(clip, _spotless_classic, label='SpotLess')
{{/SPOTLESS_CLASSIC}}
{{#SPOTLESS_REMOVEDIRT}}
# RemoveDirt — the fast alternative to SpotLess. Measured 908 fps against
# SpotLess's 143 for about 60% of the spot removal, which is the entire reason
# it is here: on a long capture SpotLess takes hours. The motion-compensated
# variant is deliberately NOT offered — measured, it lands on the same quality
# point as SpotLess and runs slower, so it adds nothing.
import sys as _rd_sys
_rd_sys.path.insert(0, r"{{PIPE_SOURCE_DIR}}")
from removedirt import remove_dirt as _remove_dirt
clip = _remove_dirt(
    clip,
    gmthreshold={{RD_GMTHRESHOLD}},
    noise={{RD_NOISE}},
    noisy={{RD_NOISY}},
    dist={{RD_DIST}},
    post_denoise={{RD_POST_DENOISE}},
)
{{/SPOTLESS_REMOVEDIRT}}
{{/PER_FIELD_SPOTLESS}}
{{/SPOTLESS}}

{{#DESCALE}}
# Descale: undo the studio's upscale (luma), then upscale again with NNEDI3.
# Most modern anime is drawn below 1080p and upscaled with a plain kernel;
# with the right native size and kernel, descale inverts that resample exactly
# and NNEDI3 redraws far cleaner lines than the studio's kernel gave. Chroma is
# left alone (it was stored below the luma resolution to begin with) and the
# output keeps the source's size, so Crop & Resize can still upscale it.
_ds_src = clip
_ds_fmt = clip.format
_ds_h = {{DESCALE_HEIGHT}}
if clip.height <= _ds_h:
    raise vs.Error(f"Descale: the native height ({_ds_h}) must be below the source's ({clip.height}).")
_ds_w = {{DESCALE_WIDTH}} or int(round(_ds_h * clip.width / clip.height))
_ds_y = core.resize.Point(core.std.ShufflePlanes(clip, 0, vs.GRAY), format=vs.GRAYS)
def _ds_descale(c, w, h):
    return {{DESCALE_INVERSE}}
def _ds_resample(c, w, h):
    return {{DESCALE_FORWARD}}
_ds_native = _ds_descale(_ds_y, _ds_w, _ds_h)
# NNEDI3 doubling (height, transpose, height, transpose back) until the picture
# is at least the source size, then one resample down to it. Each doubling
# leaves half an output pixel of offset, doubled by every later doubling; it is
# folded into that one resample.
_ds_up, _ds_shift = _ds_native, 0.0
while _ds_up.width < clip.width or _ds_up.height < clip.height:
    _ds_up = _nnedi3(_ds_up, field=1, dh=True, nsize=4, nns=4, qual=2)
    _ds_up = core.std.Transpose(_ds_up)
    _ds_up = _nnedi3(_ds_up, field=1, dh=True, nsize=4, nns=4, qual=2)
    _ds_up = core.std.Transpose(_ds_up)
    _ds_shift = _ds_shift * 2 + 0.5
_ds_up = core.resize.Spline36(_ds_up, clip.width, clip.height, src_left=-_ds_shift, src_top=-_ds_shift)
{{#DESCALE_PROTECT}}
# Detail drawn at full resolution (credits, text, overlays) was never upscaled,
# so re-applying the kernel to the descaled picture does not reproduce it.
# Wherever that misses by more than the threshold (8-bit levels), keep the
# source, over a slightly grown and softened mask.
_ds_error = _expr([_ds_y, _ds_resample(_ds_native, clip.width, clip.height)], "x y - abs")
_ds_mask = core.std.Binarize(_ds_error, {{DESCALE_THRESHOLD}} / 255.0)
_ds_mask = core.std.Inflate(core.std.Maximum(core.std.Maximum(_ds_mask)))
_ds_up = core.std.MaskedMerge(_ds_up, _ds_y, _ds_mask)
{{/DESCALE_PROTECT}}
_ds_luma = core.resize.Point(
    _ds_up, format=_ds_fmt.replace(color_family=vs.GRAY, subsampling_w=0, subsampling_h=0).id,
    dither_type="error_diffusion")
if _ds_fmt.num_planes > 1:
    clip = core.std.ShufflePlanes([_ds_luma, _ds_src], [0, 1, 2], _ds_fmt.color_family)
else:
    clip = _ds_luma
clip = core.std.CopyFrameProps(clip, _ds_src)
{{/DESCALE}}

# ============================================================================
# PASS 5: NOISE REDUCTION
# ============================================================================
{{#NOISE_REDUCTION}}
{{#PER_FIELD_NOISE_REDUCTION}}
{{#NR_POST_CONTRASHARP}}
# ContraSharpening needs BOTH the pre- and post-denoise clip, so it cannot sit
# in the linear pass chain like a Sharpen method — it has to bracket the
# denoise. Capture the input here.
_nr_presharp_src = clip
{{/NR_POST_CONTRASHARP}}
import mvsfunc as mvf

{{#NR_SMDEGRAIN}}
def _nr_smdegrain(clip):
    # SMDegrain noise reduction
    clip = haf.SMDegrain(
        clip,
{{#NR_TR}}
        tr={{NR_TR}},
{{/NR_TR}}
{{#NR_TH_SAD}}
        thSAD={{NR_TH_SAD}},
{{/NR_TH_SAD}}
{{#NR_TH_SADC}}
        thSADC={{NR_TH_SADC}},
{{/NR_TH_SADC}}
{{#NR_REFINE_MOTION}}
        RefineMotion={{NR_REFINE_MOTION}},
{{/NR_REFINE_MOTION}}
{{#NR_PREFILTER}}
        prefilter={{NR_PREFILTER}},
{{/NR_PREFILTER}}
{{#NR_TH_SCD1}}
        thSCD1={{NR_TH_SCD1}},
{{/NR_TH_SCD1}}
{{#NR_CONTRASHARP}}
        contrasharp={{NR_CONTRASHARP}},
{{/NR_CONTRASHARP}}
    )
    return clip


# MVTools divides by zero on a picture two block rows tall: mvtools_blocks()
# pads a short one (task #56 F9, plugin_formats.MVTOOLS_MIN_ROWS).
clip = _pf.mvtools_blocks(clip, _nr_smdegrain, label='Noise Reduction')
{{/NR_SMDEGRAIN}}

{{#NR_MCTD}}
# MCTemporalDenoise noise reduction
def _nr_mctd(clip):
    clip = haf.MCTemporalDenoise(
        clip,
{{#NR_SETTINGS}}
        settings="{{NR_SETTINGS}}",
{{/NR_SETTINGS}}
{{#NR_POST}}
        post={{NR_POST}},
{{/NR_POST}}
{{#NR_RADIUS}}
        radius={{NR_RADIUS}},
{{/NR_RADIUS}}
    )
    return clip


def _nr_mctd_rows(clip):
    return _pf.mvtools_blocks(clip, _nr_mctd, label='Noise Reduction')


# Through run_within() for its frame-size contract: a 4:2:x frame whose width
# (task #56 F1) or 4:2:0 height (task #57) is 2 mod 4 is padded to whole
# field chroma samples and cropped back; and through mvtools_blocks(), since
# MCTD's MVTools blocks divide by zero on a picture two block rows tall
# (task #56 F9).
clip = _pf.run_within(clip, 'havsfunc.MCTemporalDenoise', _nr_mctd_rows, label='Noise Reduction')
{{/NR_MCTD}}

{{#NR_DFTTEST}}
# DFTTest — frequency-domain denoiser. Fine, even grain separates cleanly from
# detail in the DFT domain, which is what this does better than the
# motion-compensated options.
clip = core.dfttest.DFTTest(
    clip,
    sigma={{NR_DFTTEST_SIGMA}},
    tbsize={{NR_DFTTEST_TBSIZE}},
    sbsize={{NR_DFTTEST_SBSIZE}},
)
{{/NR_DFTTEST}}

{{#NR_FFT3D}}
# FFT3DFilter — the classic 3D FFT spatio-temporal denoiser. Fast and
# aggressive; the traditional first stop for VHS luma noise. measure=0
# (FFTW_ESTIMATE): a timed plan can differ from process to process, so the
# preview would not show what the encode writes (task #80). fft3d_blocks()
# pads a picture too small for its border mirror (task #192).
clip = _pf.fft3d_blocks(clip, lambda c: core.fft3dfilter.FFT3DFilter(
    c,
    sigma={{NR_FFT3D_SIGMA}},
    bt={{NR_FFT3D_BT}},
    measure=0,
{{#NR_FFT3D_SHARPEN}}
    sharpen={{NR_FFT3D_SHARPEN}},
{{/NR_FFT3D_SHARPEN}}
), label='Noise Reduction')
{{/NR_FFT3D}}

{{#NR_TTEMPSMOOTH}}
# TTempSmooth — motion-adaptive temporal smoother. Very gentle: pixels differing
# by more than `thresh` are left alone entirely, so it settles residual shimmer
# without touching real motion. `mdiff` is held below `thresh` by the worker,
# because equal or greater silently disables the motion protection.
clip = core.ttmpsm.TTempSmooth(
    clip,
    maxr={{NR_TTEMP_MAXR}},
    thresh={{NR_TTEMP_THRESH}},
    mdiff={{NR_TTEMP_MDIFF}},
    strength={{NR_TTEMP_STRENGTH}},
)
{{/NR_TTEMPSMOOTH}}

{{#NR_FLUXSMOOTH_T}}
# FluxSmoothT - averages each pixel with its temporal neighbours, but ONLY where
# they bracket it in value (one above, one below). Motion is therefore left
# alone almost for free, which is why it is a common first pass on tape.
clip = core.flux.SmoothT(
    clip,
    temporal_threshold={{NR_FLUX_TEMPORAL}},
)
{{/NR_FLUXSMOOTH_T}}

{{#NR_FLUXSMOOTH_ST}}
# FluxSmoothST - as SmoothT plus the eight spatial neighbours. Stronger, and a
# little more willing to soften detail.
clip = core.flux.SmoothST(
    clip,
    temporal_threshold={{NR_FLUX_TEMPORAL}},
    spatial_threshold={{NR_FLUX_SPATIAL}},
)
{{/NR_FLUXSMOOTH_ST}}

{{#NR_STPRESSO}}
# STPresso (havsfunc) - limits how far any pixel may move from its original
# value, so detail survives almost intact. Calls core.flux.SmoothT internally,
# which is why the fluxsmooth plugin is a hard requirement for this method.
clip = haf.STPresso(
    clip,
    limit={{NR_STPRESSO_LIMIT}},
    bias={{NR_STPRESSO_BIAS}},
    tthr={{NR_STPRESSO_TTHR}},
)
{{/NR_STPRESSO}}

{{#NR_CTMF}}
# CTMF - constant-time median filter. A large-radius median for blotches and
# impulse noise, at a cost that barely moves with radius (measured: radius 1 to
# 127 is about 20% apart).
#
# CTMF rejects 9-bit outright ("only constant format 8, 10, 12, 14, 16 bit
# integer ... supported"); no 9-bit clip reaches here, because pixel_format.rs
# decodes a 9-bit source as 10-bit (task #31).
#
# Two guards, both measured against the bundle rather than assumed:
#
#  - memsize is pinned to 16 MiB. At the plugin's 1 MiB default, 16-bit radius 3
#    runs at 0.79 fps against 42 fps with this value — a 40x cliff — for
#    BIT-IDENTICAL output.
#  - opt IS PINNED AWAY FROM AVX-512. r5's AVX-512 kernel for 8-bit input
#    (ctmfHelper_avx512<uint8_t, 16>) crashes the process — vspipe dies with an
#    access violation and prints NOTHING, so a job surfaces as ffmpeg reading an
#    empty pipe ("Header too large") and a preview as a bare "exit code 1", with
#    nothing anywhere naming CTMF. It bites every radius except 2 (radius 2 has
#    its own filterRadius2_* kernel) and only at 8 bits (10/12/14/16-bit use the
#    uint16_t helpers, which are fine). Measured 2026-08-25; CTMF r5 is the
#    newest upstream release, so there is no fixed build to take instead.
#    NEVER leave this at 0 — the plugin's own auto-detect is what picks AVX-512.
#    Never hardcode 3 either: the plugin does not check that the CPU supports
#    the level it is handed, so opt=3 on a pre-AVX2 machine crashes the same
#    way. `script_generator::ctmf_opt` queries the CPU and sends 3 or 2, which
#    are bit-identical to each other and to the C path.
clip = core.ctmf.CTMF(
    clip,
    radius={{NR_CTMF_RADIUS}},
    planes={{NR_CTMF_PLANES}},
    memsize=16777216,
    opt={{NR_CTMF_OPT}},
)
{{/NR_CTMF}}

{{#NR_MCDEGRAINSHARP}}
def _nr_mcds(clip):
    # MCDegrainSharp (Didée) — motion-compensated degrain that sharpens where the
    # motion match is good and blurs where it is poor.
    #
    # Three clips do the work: a blurred one is what gets averaged (so badly-matched
    # areas end up soft rather than smeared with wrong pixels), a sharpened one
    # supplies the pixels the averaging draws from (so well-matched areas come back
    # sharper than the source), and the motion search runs on the blurred clip when
    # asked, which finds steadier vectors on a noisy source.
    #
    # The blurs are TCanny's Gaussian (mode -1) through `gauss_blur`, never
    # `core.tcanny.TCanny` itself: TCanny r14 races on its per-thread buffers and
    # aborts vspipe now and then (see gauss_blur.py).
    from gauss_blur import gaussian_blur as _gaussian_blur
    _mcds_planes = {{NR_MCDS_PLANES}}
    _mcds_blurred = _gaussian_blur(clip, {{NR_MCDS_BLUR_SIGMA}}, _mcds_planes)
    # Unsharp mask: original plus the difference between it and its own blur.
    _mcds_sharpened = _expr(
        [clip, _gaussian_blur(clip, {{NR_MCDS_SHARP_SIGMA}}, _mcds_planes)],
        ['x x + y -'],
    )
    # Larger blocks for HD; 8 is the classic SD value.
    _mcds_blksize = 16 if clip.width > 960 else 8
    _mcds_super_search = core.mv.Super({{NR_MCDS_SEARCH_CLIP}}, pel=2, sharp=1)
    _mcds_super_render = core.mv.Super(_mcds_sharpened, pel=2, sharp=1, levels=1)


    def _mcds_vectors(delta, backward):
        return core.mv.Analyse(
            _mcds_super_search,
            isb=backward,
            delta=delta,
            blksize=_mcds_blksize,
            overlap=_mcds_blksize // 2,
        )

{{#NR_MCDS_DEGRAIN1}}
    clip = core.mv.Degrain1(
        clip=_mcds_blurred,
        super=_mcds_super_render,
        mvbw=_mcds_vectors(1, True),
        mvfw=_mcds_vectors(1, False),
        thsad={{NR_MCDS_TH_SAD}},
        plane={{NR_MCDS_PLANE}},
    )
{{/NR_MCDS_DEGRAIN1}}
{{#NR_MCDS_DEGRAIN2}}
    clip = core.mv.Degrain2(
        clip=_mcds_blurred,
        super=_mcds_super_render,
        mvbw=_mcds_vectors(1, True),
        mvfw=_mcds_vectors(1, False),
        mvbw2=_mcds_vectors(2, True),
        mvfw2=_mcds_vectors(2, False),
        thsad={{NR_MCDS_TH_SAD}},
        plane={{NR_MCDS_PLANE}},
    )
{{/NR_MCDS_DEGRAIN2}}
{{#NR_MCDS_DEGRAIN3}}
    clip = core.mv.Degrain3(
        clip=_mcds_blurred,
        super=_mcds_super_render,
        mvbw=_mcds_vectors(1, True),
        mvfw=_mcds_vectors(1, False),
        mvbw2=_mcds_vectors(2, True),
        mvfw2=_mcds_vectors(2, False),
        mvbw3=_mcds_vectors(3, True),
        mvfw3=_mcds_vectors(3, False),
        thsad={{NR_MCDS_TH_SAD}},
        plane={{NR_MCDS_PLANE}},
    )
{{/NR_MCDS_DEGRAIN3}}
    return clip


# MVTools divides by zero on a picture two block rows tall: mvtools_blocks()
# pads a short one (task #56 F9, plugin_formats.MVTOOLS_MIN_ROWS).
clip = _pf.mvtools_blocks(clip, _nr_mcds, label='Noise Reduction')
{{/NR_MCDEGRAINSHARP}}

{{#NR_BM3D}}
# BM3D: groups similar blocks across the frame (and with a radius, across
# 2r+1 frames: V-BM3D) and filters each group together, so flat areas come out
# clean without smearing line art. sigma is in 8-bit units at every depth.
# Works in 16-bit: VAggregate always returns 16-bit and VFinal needs its basic
# estimate in the same format as its input, so every step runs there and the
# source format is restored after, with dither. Each plane is filtered as its
# own GRAY clip: BM3D refuses subsampled chroma, and this denoises 4:2:0 chroma
# at its own resolution instead of resampling it to 4:4:4 and back.
_bm3d_fmt = clip.format
_bm3d_radius = {{NR_BM3D_RADIUS}}
_bm3d_final = {{NR_BM3D_FINAL}}
_bm3d_profile = "{{NR_BM3D_PROFILE}}"
def _bm3d_plane(p, sigma):
    if _bm3d_radius > 0:
        r = _bm3d_radius
        ref = core.bm3d.VAggregate(core.bm3d.VBasic(p, sigma=sigma, radius=r, profile=_bm3d_profile), radius=r)
        if _bm3d_final:
            ref = core.bm3d.VAggregate(core.bm3d.VFinal(p, ref, sigma=sigma, radius=r, profile=_bm3d_profile), radius=r)
        return ref
    ref = core.bm3d.Basic(p, sigma=sigma, profile=_bm3d_profile)
    return core.bm3d.Final(p, ref, sigma=sigma, profile=_bm3d_profile) if _bm3d_final else ref
# The 16-bit work copy and the dithered restore are zimg conversions of a
# field-flagged clip, which refuse a 4:2:0 frame whose height is 2 mod 4: the
# block runs on a padded copy and is cropped back (task #57).
def _nr_bm3d(clip):
    _bm3d_work = core.resize.Point(clip, format=_bm3d_fmt.replace(bits_per_sample=16, sample_type=vs.INTEGER).id)
    _bm3d_planes = [core.std.ShufflePlanes(_bm3d_work, i, vs.GRAY) for i in range(_bm3d_fmt.num_planes)]
    _bm3d_sigmas = [{{NR_BM3D_SIGMA}}] + [{{NR_BM3D_CHROMA_SIGMA}}] * (_bm3d_fmt.num_planes - 1)
    _bm3d_planes = [_bm3d_plane(p, s) if s > 0 else p for p, s in zip(_bm3d_planes, _bm3d_sigmas)]
    if _bm3d_fmt.num_planes > 1:
        _bm3d_work = core.std.ShufflePlanes(_bm3d_planes, [0, 0, 0], _bm3d_fmt.color_family)
    else:
        _bm3d_work = _bm3d_planes[0]
    clip = core.resize.Point(_bm3d_work, format=_bm3d_fmt.id, dither_type="error_diffusion")
    return clip


clip = _pf.pad_around(clip, _nr_bm3d, height_step=_pf.CHROMA, field_based_only=True,
                      label='Noise Reduction')
{{/NR_BM3D}}
{{#NR_KNLM}}
# KNLMeansCL: non-local means on the GPU (OpenCL). d = frames each side,
# a = search radius, s = similarity radius, h = strength. Runs on the device the
# worker's probe found working ({{NR_KNLM_DEVICE}}): the plugin's own default,
# "auto", failed on Apple Silicon before v1.3. 4:2:0 cannot take channels="YUV", so luma and
# chroma are separate calls.
clip = core.knlm.KNLMeansCL(clip, d={{NR_KNLM_D}}, a={{NR_KNLM_A}}, s={{NR_KNLM_S}}, h={{NR_KNLM_H}}, channels="Y", device_type="{{NR_KNLM_DEVICE}}")
if {{NR_KNLM_CHROMA}} and clip.format.color_family == vs.YUV:
    clip = core.knlm.KNLMeansCL(clip, d={{NR_KNLM_D}}, a={{NR_KNLM_A}}, s={{NR_KNLM_S}}, h={{NR_KNLM_H}}, channels="UV", device_type="{{NR_KNLM_DEVICE}}")
{{/NR_KNLM}}
{{#NR_NLM}}
# NLMeans on the CPU (vszip >= 24.0.0): a port of KNLMeansCL with its
# arguments and defaults, so it needs no OpenCL device. Same output as
# KNLMeansCL for the same arguments (measured: identical to the level on the
# same input). Every depth natively; h is depth-independent (an 8-bit and a
# 10-bit run agree to ~0.2 levels). Chroma in its own pass, as for KNLMeansCL:
# channels="YUV" needs 4:4:4.
if clip.format.color_family == vs.YUV:
    clip = core.vszip.NLMeans(clip, d={{NR_NLM_D}}, a={{NR_NLM_A}}, s={{NR_NLM_S}}, h={{NR_NLM_H}}, channels="Y")
    if {{NR_NLM_CHROMA}}:
        clip = core.vszip.NLMeans(clip, d={{NR_NLM_D}}, a={{NR_NLM_A}}, s={{NR_NLM_S}}, h={{NR_NLM_H}}, channels="UV")
else:
    clip = core.vszip.NLMeans(clip, d={{NR_NLM_D}}, a={{NR_NLM_A}}, s={{NR_NLM_S}}, h={{NR_NLM_H}})
{{/NR_NLM}}
{{#NR_MCLEAN}}
def _nr_mclean(clip):
    # mClean — denoise, then put detail and grain back, so the result does not look
    # plastic. The only method here that is a goal rather than a mechanism.
    import sys as _mclean_sys
    _mclean_sys.path.insert(0, r"{{PIPE_SOURCE_DIR}}")
    from mclean import mClean as _mClean
    clip = _mClean(
        clip,
        thSAD={{NR_MCLEAN_THSAD}},
        chroma={{NR_MCLEAN_CHROMA}},
        sharp={{NR_MCLEAN_SHARP}},
        rn={{NR_MCLEAN_RN}},
        strength={{NR_MCLEAN_STRENGTH}},
    )
    return clip


# MVTools divides by zero on a picture two block rows tall: mvtools_blocks()
# pads a short one (task #56 F9, plugin_formats.MVTOOLS_MIN_ROWS).
clip = _pf.mvtools_blocks(clip, _nr_mclean, label='Noise Reduction')
{{/NR_MCLEAN}}
{{#NR_TD2}}
def _nr_td2(clip):
    # TemporalDegrain2 — the heavyweight. Multi-pass motion-compensated degraining
    # with an optional frequency-domain cleanup on top. About 21 fps, and the most
    # capable denoiser in the app.
    #
    # The vendored module clamps postFFT to 0-3 and grainLevel to -2..3, and scales
    # its depth-dependent limits from clip.format. Those are not cosmetic: postFFT
    # 4 and 5 abort the process rather than raising, and without the depth scaling
    # the filter is a near no-op at 12-bit and above.
    import sys as _td2_sys
    _td2_sys.path.insert(0, r"{{PIPE_SOURCE_DIR}}")
    from temporaldegrain2 import TemporalDegrain2 as _TemporalDegrain2
    clip = _TemporalDegrain2(
        clip,
        degrainTR={{NR_TD2_TR}},
        grainLevel={{NR_TD2_GRAIN_LEVEL}},
        postFFT={{NR_TD2_POST_FFT}},
        postSigma={{NR_TD2_POST_SIGMA}},
        postMix={{NR_TD2_POST_MIX}},
        ChromaMotion={{NR_TD2_CHROMA_MOTION}},
    )
    return clip


def _nr_td2_rows(clip):
    return _pf.mvtools_blocks(clip, _nr_td2, label='Noise Reduction')


# Through run_within() for its frame-size contract: a 4:2:0 frame whose
# height is 2 mod 4 is padded to whole field chroma rows and cropped back
# (task #57); and through mvtools_blocks(), since MVTools divides by zero on
# a picture two block rows tall (task #56 F9, plugin_formats.MVTOOLS_MIN_ROWS).
clip = _pf.run_within(clip, 'temporaldegrain2.TemporalDegrain2', _nr_td2_rows, label='Noise Reduction')
{{/NR_TD2}}
{{#NR_POST_CONTRASHARP}}
# Give back the fine detail the denoiser removed, by adding back only the
# high-frequency difference that survives a Repair against the original. This
# is the standard companion to a strong denoise, and unlike a plain sharpener it
# cannot introduce detail that was not there before.
#
# No depth scaling needed: its only constant is derived from clip.format.
clip = haf.ContraSharpening(clip, _nr_presharp_src, rep={{NR_POST_CONTRASHARP_REP}})
{{/NR_POST_CONTRASHARP}}
{{/PER_FIELD_NOISE_REDUCTION}}
{{/NOISE_REDUCTION}}

# ============================================================================
# PASS 5b: CHROMA DENOISE (CCD - Camcorder Colour Denoise)
# ============================================================================
{{#CHROMA_DENOISE}}
{{#PER_FIELD_CHROMA_DENOISE}}
{{#CHROMA_DENOISE_CCD}}
# CCD averages chroma over neighbours whose RGB distance is within `threshold`,
# leaving luma untouched — the standard fix for the blotchy colour noise on VHS
# captures and old camcorder footage.
#
# `scale` is a sampling-radius multiplier that CCD derives from the frame height,
# because the original filter was written for 240p. The plugin REJECTS a scale
# below 1.0, so on anything shorter than its reference height the automatic value
# fails the job with "CCD: scale must be greater than or equal to 1.0" (measured:
# 352x288 and 320x240 both fail, 640x480 and up are fine). Deriving it here with
# a floor keeps small and cropped sources working, and matches what the plugin
# would have picked otherwise.
{{#CCD_SCALE_AUTO}}
_ccd_scale = max(1.0, clip.height / {{CCD_REFERENCE_HEIGHT}}.0)
{{/CCD_SCALE_AUTO}}
{{#CCD_SCALE_EXPLICIT}}
_ccd_scale = {{CCD_SCALE}}
{{/CCD_SCALE_EXPLICIT}}
# Through run_within (task #158): CCD, like Cnr4 below, scales its luma to the
# chroma size itself, and on a field-flagged 4:2:0 frame 2 mod 4 high that
# leaves the last luma row unwritten, which it then reads (its output changed
# run to run). The contract pads such frames to whole field chroma rows; every
# other frame runs as before. The scale is the unpadded picture's, from above.
def _ccd(c):
    return core.zsmooth.CCD(
        c,
        threshold={{CCD_THRESHOLD}},
        temporal_radius={{CCD_TEMPORAL_RADIUS}},
        points={{CCD_POINTS}},
        scale=_ccd_scale,
    )
clip = _pf.run_within(clip, 'zsmooth.CCD', _ccd, label='Chroma Denoise')
{{/CHROMA_DENOISE_CCD}}
{{#CHROMA_DENOISE_CNR4}}
# Cnr4 — temporal chroma denoise, gated on luma motion. A different failure mode
# from CCD: it targets chroma that swims or shimmers frame to frame rather than
# blotches that sit still, so the two are complementary rather than alternatives.
#
# TWO TRAPS, both measured against the bundled plugin:
#
# 1. `scenechange` defaults to True and REQUIRES the _SceneChangePrev/Next frame
#    properties, which this pipeline never sets. A bare Cnr4(clip) therefore
#    fails 100% of jobs on every platform with "Scene change handling enabled,
#    but input frame is missing scene change properties". misc.SCDetect supplies
#    them, and is the better answer than scenechange=False because it is what
#    stops the filter smearing chroma across a cut.
#
# 2. It rejects 4:1:1 ("must be integer YUV420, YUV422, YUV440, or YUV444"),
#    which the top of the script converts to 4:2:2 before any pass (task #48).
#
# Through run_within (task #158): Cnr4 scales its luma to the chroma size
# itself, and on a field-flagged 4:2:0 frame 2 mod 4 high (96x66, 720x486)
# that leaves the last luma row unwritten, which it then uses as a table
# index (0xC0000005 on Windows). The contract pads such frames to whole field
# chroma rows; every other frame runs as before. SCDetect stays outside, so
# the scene-change decisions are the unpadded picture's.
clip = core.misc.SCDetect(clip)
def _cnr4(c):
    return core.zsmooth.Cnr4(
        c,
        sense={{CNR4_SENSE}},
        str={{CNR4_STRENGTH}},
        radius={{CNR4_RADIUS}},
        tmode={{CNR4_TMODE}},
        wmode={{CNR4_WMODE}},
    )
clip = _pf.run_within(clip, 'zsmooth.Cnr4', _cnr4, label='Chroma Denoise')
{{/CHROMA_DENOISE_CNR4}}
{{/PER_FIELD_CHROMA_DENOISE}}
{{/CHROMA_DENOISE}}

# ============================================================================
# PASS 4: DEHALO
# ============================================================================
{{#DEHALO}}
{{#PER_FIELD_DEHALO}}

{{#DEHALO_DEHALO_ALPHA}}
# DeHalo_alpha - general purpose halo removal
clip = haf.DeHalo_alpha(
    clip,
{{#DEHALO_RX}}
    rx={{DEHALO_RX}},
{{/DEHALO_RX}}
{{#DEHALO_RY}}
    ry={{DEHALO_RY}},
{{/DEHALO_RY}}
{{#DEHALO_DARKSTR}}
    darkstr={{DEHALO_DARKSTR}},
{{/DEHALO_DARKSTR}}
{{#DEHALO_BRIGHTSTR}}
    brightstr={{DEHALO_BRIGHTSTR}},
{{/DEHALO_BRIGHTSTR}}
{{#DEHALO_LOWSENS}}
    lowsens={{DEHALO_LOWSENS}},
{{/DEHALO_LOWSENS}}
{{#DEHALO_HIGHSENS}}
    highsens={{DEHALO_HIGHSENS}},
{{/DEHALO_HIGHSENS}}
{{#DEHALO_SS}}
    ss={{DEHALO_SS}},
{{/DEHALO_SS}}
)
{{/DEHALO_DEHALO_ALPHA}}

{{#DEHALO_FINE_DEHALO}}
# FineDehalo - more precise halo removal with edge preservation
clip = haf.FineDehalo(
    clip,
{{#DEHALO_RX}}
    rx={{DEHALO_RX}},
{{/DEHALO_RX}}
{{#DEHALO_RY}}
    ry={{DEHALO_RY}},
{{/DEHALO_RY}}
{{#DEHALO_DARKSTR}}
    darkstr={{DEHALO_DARKSTR}},
{{/DEHALO_DARKSTR}}
{{#DEHALO_BRIGHTSTR}}
    brightstr={{DEHALO_BRIGHTSTR}},
{{/DEHALO_BRIGHTSTR}}
{{#DEHALO_LOW_THRESHOLD}}
    thmi={{DEHALO_LOW_THRESHOLD}},
{{/DEHALO_LOW_THRESHOLD}}
{{#DEHALO_HIGH_THRESHOLD}}
    thma={{DEHALO_HIGH_THRESHOLD}},
{{/DEHALO_HIGH_THRESHOLD}}
{{#DEHALO_THLIMI}}
    thlimi={{DEHALO_THLIMI}},
{{/DEHALO_THLIMI}}
{{#DEHALO_THLIMA}}
    thlima={{DEHALO_THLIMA}},
{{/DEHALO_THLIMA}}
{{#DEHALO_CONTRA}}
    contra={{DEHALO_CONTRA}},
{{/DEHALO_CONTRA}}
{{#DEHALO_EXCL}}
    excl={{DEHALO_EXCL}},
{{/DEHALO_EXCL}}
{{#DEHALO_EDGEPROC}}
    edgeproc={{DEHALO_EDGEPROC}},
{{/DEHALO_EDGEPROC}}
)
{{/DEHALO_FINE_DEHALO}}

{{#DEHALO_FINE_DEHALO2}}
# FineDehalo2 - removes the ringing FineDehalo leaves on sharp edges.
# Takes only convolution kernels beyond the defaults, so it has no parameters.
clip = haf.FineDehalo2(clip)
{{/DEHALO_FINE_DEHALO2}}

{{#DEHALO_YAHR}}
# YAHR - Yet Another Halo Remover
clip = haf.YAHR(
    clip,
{{#DEHALO_YAHR_BLUR}}
    blur={{DEHALO_YAHR_BLUR}},
{{/DEHALO_YAHR_BLUR}}
{{#DEHALO_YAHR_DEPTH}}
    depth={{DEHALO_YAHR_DEPTH}},
{{/DEHALO_YAHR_DEPTH}}
)
{{/DEHALO_YAHR}}

{{#DEHALO_EDGE_CLEANER}}
# EdgeCleaner - edge denoising and weak dehaloing (aWarpSharp2)
clip = haf.EdgeCleaner(
    clip,
{{#DEHALO_EDGE_STRENGTH}}
    strength={{DEHALO_EDGE_STRENGTH}},
{{/DEHALO_EDGE_STRENGTH}}
{{#DEHALO_EDGE_REPAIR}}
    rep={{DEHALO_EDGE_REPAIR}},
{{/DEHALO_EDGE_REPAIR}}
{{#DEHALO_EDGE_RMODE}}
    rmode={{DEHALO_EDGE_RMODE}},
{{/DEHALO_EDGE_RMODE}}
{{#DEHALO_EDGE_SMODE}}
    smode={{DEHALO_EDGE_SMODE}},
{{/DEHALO_EDGE_SMODE}}
{{#DEHALO_EDGE_HOT}}
    hot={{DEHALO_EDGE_HOT}},
{{/DEHALO_EDGE_HOT}}
)
{{/DEHALO_EDGE_CLEANER}}

{{#DEHALO_VINVERSE}}
# Vinverse - removes vertical comb/ghost residue left by deinterlacing.
# It blurs vertically, so run it on progressive (already deinterlaced) frames.
clip = haf.{{DEHALO_VINVERSE_FN}}(
    clip,
{{#DEHALO_VINVERSE_SSTR}}
    sstr={{DEHALO_VINVERSE_SSTR}},
{{/DEHALO_VINVERSE_SSTR}}
{{#DEHALO_VINVERSE_AMNT}}
    amnt={{DEHALO_VINVERSE_AMNT}},
{{/DEHALO_VINVERSE_AMNT}}
{{#DEHALO_VINVERSE_CHROMA}}
    chroma={{DEHALO_VINVERSE_CHROMA}},
{{/DEHALO_VINVERSE_CHROMA}}
)
{{/DEHALO_VINVERSE}}
{{#DEHALO_HQDERING}}
# HQDeringmod - masked ring removal. Targets the overshoot immediately beside an
# edge while a mask protects the edge itself, which is a narrower target than
# dehalo's wider bright band. Every argument is optional so havsfunc's own
# defaults apply where the user hasn't chosen.
clip = haf.HQDeringmod(
    clip,
{{#DEHALO_DERING_MRAD}}
    mrad={{DEHALO_DERING_MRAD}},
{{/DEHALO_DERING_MRAD}}
{{#DEHALO_DERING_MSMOOTH}}
    msmooth={{DEHALO_DERING_MSMOOTH}},
{{/DEHALO_DERING_MSMOOTH}}
{{#DEHALO_DERING_MTHR}}
    mthr={{DEHALO_DERING_MTHR}},
{{/DEHALO_DERING_MTHR}}
{{#DEHALO_DERING_THR}}
    thr={{DEHALO_DERING_THR}},
{{/DEHALO_DERING_THR}}
{{#DEHALO_DERING_DARKTHR}}
    darkthr={{DEHALO_DERING_DARKTHR}},
{{/DEHALO_DERING_DARKTHR}}
)
{{/DEHALO_HQDERING}}
{{#DEHALO_VINE}}
# vine: dehalo by non-local-means filtering of the error (vs-jetpack's
# vine_dehalo, MIT, ported from release v3.0.0). Luma only, as upstream.
#  1. NLMeans (single-pixel similarity, s=0) on a 2x NNEDI3 supersample and on
#     the picture itself, blended by a weight derived from `sharp`;
#  2. keep the source's low frequencies and the smoothed picture's high ones
#     (a Gaussian split at `sigma`);
#  3. NLMeans the difference between the source and that, guided by it, and
#     add it back: the halo goes, the edge detail it was riding on returns.
# The constants are upstream's. NLMeans' h is depth-independent, so nothing is
# rescaled for >8-bit sources (8-bit and 10-bit runs agree to within rounding).
import math as _vine_math


def _vine_gauss(c, sigma):
    r = max(1, min(12, int(_vine_math.ceil(sigma * 3))))
    k = [_vine_math.exp(-(x * x) / (2.0 * sigma * sigma)) for x in range(-r, r + 1)]
    return core.std.Convolution(core.std.Convolution(c, matrix=k, mode='h'), matrix=k, mode='v')


_vine_strength = {{DEHALO_VINE_STRENGTH}}
_vine_sharp = {{DEHALO_VINE_SHARP}}
_vine_sigma = {{DEHALO_VINE_SIGMA}}
_vine_c0 = 0.3926327792690057290863679493724 * min(_vine_sharp, 1.0)
_vine_weight = _vine_c0 * _vine_math.log(1 + 1 / _vine_c0)
_vine_h_refine = 18.880334973195822973214959957208 * (
    _vine_strength / 18.880334973195822973214959957208) ** 0.5862453661304626725671053478676
_vine_y = core.std.ShufflePlanes(clip, 0, vs.GRAY) if clip.format.num_planes > 1 else clip
# 2x supersample: NNEDI3 keeping the source lines on the even rows (field=1),
# then the half-pixel shift that leaves is folded into the Catrom downscale.
_vine_ss = _nnedi3(_vine_y, field=1, dh=True)
_vine_ss = core.std.Transpose(_nnedi3(core.std.Transpose(_vine_ss), field=1, dh=True))
_vine_ss = core.vszip.NLMeans(_vine_ss, d=0, a=2, s=0, h=_vine_strength)
_vine_ss = core.resize.Bicubic(_vine_ss, _vine_y.width, _vine_y.height, filter_param_a=0,
                               filter_param_b=0.5, src_left=-0.5, src_top=-0.5)
_vine_sm = core.vszip.NLMeans(_vine_y, d=0, a=2, s=0, h=_vine_strength)
_vine_sm = core.std.Merge(_vine_ss, _vine_sm, _vine_weight)
_vine_high = core.std.MergeDiff(_vine_gauss(_vine_y, _vine_sigma),
                                core.std.MakeDiff(_vine_sm, _vine_gauss(_vine_sm, _vine_sigma)))
_vine_ref = core.vszip.NLMeans(core.std.MakeDiff(_vine_y, _vine_high), d=0, a=2, s=4,
                               h=_vine_h_refine, rclip=_vine_high)
_vine_y = core.std.MergeDiff(_vine_high, _vine_ref)
if clip.format.num_planes > 1:
    clip = core.std.ShufflePlanes([_vine_y, clip], [0, 1, 2], clip.format.color_family)
else:
    clip = _vine_y
{{/DEHALO_VINE}}
{{/PER_FIELD_DEHALO}}
{{/DEHALO}}

# ============================================================================
# PASS 5: DEBLOCK
# ============================================================================
{{#DEBLOCK}}
{{#PER_FIELD_DEBLOCK}}
{{#DEBLOCK_MPEG2STINX}}
# mpeg2stinx: removes the comb-like noise a film DVD picks up when its
# progressive frames were encoded as interlaced MPEG-2 (vs-jetpack's
# mpeg2stinx, MIT, ported from release v3.0.0, with its defaults: NNEDI3 bob
# motion-masked by BWDIF, radius 2, limit 1.0). Each field is clamped to the
# local range of a bob of the other field; that is done twice, each time
# limited to how much the frame differs from its neighbours, and the two
# results averaged. It works on the whole frame by design (it is a cross-field
# filter), so it never takes the per-field path. Every operation is a min/max
# or a ratio, so nothing needs rescaling for >8-bit sources.
_stx_tff = {{DEBLOCK_STINX_TFF}}
_stx_field = 3 if _stx_tff else 2


def _stx_morpho(c, rx, ry, grow):
    # vsmasktools' Morpho.expand/inpand: a (2rx+1)x(2ry+1) rectangle.
    f = core.std.Maximum if grow else core.std.Minimum
    for i in range(max(rx, ry)):
        h, v = i < rx, i < ry
        coords = [1] * 8 if (h and v) else ([0, 0, 0, 1, 1, 0, 0, 0] if h else [0, 1, 0, 0, 0, 0, 1, 0])
        c = f(c, coordinates=coords)
    return c


def _stx_weave(c):
    return core.std.DoubleWeave(c, tff=_stx_tff)[::2]


def _stx_fields(c):
    # _FieldBased=0 so SeparateFields honours tff (a set 1/2 overrides it).
    return core.std.SeparateFields(core.std.SetFieldBased(c, 0), tff=_stx_tff)


def _stx_bob(c):
    c = core.std.SetFieldBased(c, 2 if _stx_tff else 1)
    return core.bwdif.Bwdif(c, field=_stx_field, edeint=_nnedi3(c, field=_stx_field))


def _stx_crossfield(c, bobbed):
    lo, hi = _stx_morpho(bobbed, 2, 2, False), _stx_morpho(bobbed, 2, 2, True)
    rep = _expr([core.std.Interleave([c, c]), lo, hi], 'x y max z min')
    return _stx_weave(core.std.SelectEvery(_stx_fields(rep), 4, (2, 1)))


def _stx_limit(src, flt, adj):
    d = _expr([core.std.Interleave([src, src]), adj], 'x y - abs')
    d = _stx_fields(d)
    d = _expr([core.std.SelectEvery(d, 4, (0, 1)), core.std.SelectEvery(d, 4, (2, 3))], 'x y min')
    d = _stx_weave(_stx_morpho(d, 2, 1, True))
    return _expr([flt, src, d], 'x y z - max y z + min')


def _stx_run(clip):
    clip = core.std.SetFieldBased(clip, 0)
    _stx_adj = core.std.Interleave([clip[0] + clip[:-1], clip[1:] + clip[-1]])
    _stx_1 = _stx_limit(clip, _stx_crossfield(clip, _stx_bob(clip)), _stx_adj)
    _stx_2 = _stx_limit(_stx_1, _stx_crossfield(_stx_1, _stx_bob(_stx_1)), _stx_adj)
    clip = core.std.SetFieldBased(core.std.Merge(_stx_1, _stx_2), 0)
    return clip
{{/DEBLOCK_MPEG2STINX}}


def _deblock_pass(clip):
{{#DEBLOCK_QED}}
    # Deblock_QED - Quality Enhanced Deblocking
    def _deblock_qed(clip):
        clip = haf.Deblock_QED(
            clip,
{{#DEBLOCK_QUANT1}}
            quant1={{DEBLOCK_QUANT1}},
{{/DEBLOCK_QUANT1}}
{{#DEBLOCK_QUANT2}}
            quant2={{DEBLOCK_QUANT2}},
{{/DEBLOCK_QUANT2}}
{{#DEBLOCK_AOFFSET1}}
            aOff1={{DEBLOCK_AOFFSET1}},
{{/DEBLOCK_AOFFSET1}}
{{#DEBLOCK_AOFFSET2}}
            aOff2={{DEBLOCK_AOFFSET2}},
{{/DEBLOCK_AOFFSET2}}
        )
        return clip
    clip = _pf.run_within(clip, 'havsfunc.Deblock_QED', _deblock_qed, label='Deblock')
{{/DEBLOCK_QED}}
{{#DEBLOCK_SIMPLE}}
    # Simple deblocking using Deblock plugin
    def _deblock_simple(clip):
        clip = core.deblock.Deblock(
            clip,
{{#DEBLOCK_QUANT1}}
            quant={{DEBLOCK_QUANT1}},
{{/DEBLOCK_QUANT1}}
        )
        return clip
    clip = _pf.run_within(clip, 'deblock.Deblock', _deblock_simple, label='Deblock')
{{/DEBLOCK_SIMPLE}}
{{#DEBLOCK_DCTFILTER}}
    # DCTFilter - attenuates chosen DCT frequency bands directly. A scalpel for
    # ringing and mosquito noise, which the two block-edge deblockers do not touch.
    #
    # The eight factors are applied SEPARABLY: coefficient (u, v) is scaled by
    # factors[u] * factors[v] — measured against the bundle, not the max(u, v) the
    # Avisynth filter of the same name uses. So a band affects a whole row and
    # column. The worker builds the curve from a cutoff and a strength rather than
    # exposing eight raw sliders, and guarantees every value is finite: DCTFilter's
    # own range check lets NaN through and a NaN factor silently blackens the frame.
    def _deblock_dctfilter(clip):
        clip = core.dctf.DCTFilter(
            clip,
            factors={{DEBLOCK_DCT_FACTORS}},
            planes={{DEBLOCK_DCT_PLANES}},
        )
        return clip
    clip = _pf.run_within(clip, 'dctf.DCTFilter', _deblock_dctfilter, label='Deblock')
{{/DEBLOCK_DCTFILTER}}
{{#DEBLOCK_MPEG2STINX}}
    clip = _stx_run(clip)
{{/DEBLOCK_MPEG2STINX}}
    return clip


# The whole pass runs on a frame padded to whole field chroma rows: a 4:2:0
# frame whose height is 2 mod 4 (720x486) cannot be split into fields, and the
# plugins and mpeg2stinx's own field split refuse it field-flagged too (task
# #57). It adds nothing to a frame that already fits.
clip = _pf.pad_around(clip, _deblock_pass, height_step=_pf.CHROMA, field_based_only=True, label='Deblock')
{{/PER_FIELD_DEBLOCK}}
{{/DEBLOCK}}

# ============================================================================
# PASS 6: DEBAND (f3kdb)
# ============================================================================
{{#DEBAND}}
{{#PER_FIELD_DEBAND}}
# neo_f3kdb - remove banding artifacts
clip = core.neo_f3kdb.Deband(
    clip,
{{#DEBAND_RANGE}}
    range={{DEBAND_RANGE}},
{{/DEBAND_RANGE}}
{{#DEBAND_Y}}
    y={{DEBAND_Y}},
{{/DEBAND_Y}}
{{#DEBAND_CB}}
    cb={{DEBAND_CB}},
{{/DEBAND_CB}}
{{#DEBAND_CR}}
    cr={{DEBAND_CR}},
{{/DEBAND_CR}}
{{#DEBAND_GRAINY}}
    grainy={{DEBAND_GRAINY}},
{{/DEBAND_GRAINY}}
{{#DEBAND_GRAINC}}
    grainc={{DEBAND_GRAINC}},
{{/DEBAND_GRAINC}}
{{#DEBAND_DYNAMIC_GRAIN}}
    dynamic_grain={{DEBAND_DYNAMIC_GRAIN}},
{{/DEBAND_DYNAMIC_GRAIN}}
{{#DEBAND_OUTPUT_DEPTH}}
    output_depth={{DEBAND_OUTPUT_DEPTH}},
{{/DEBAND_OUTPUT_DEPTH}}
)
{{/PER_FIELD_DEBAND}}
{{/DEBAND}}

# ============================================================================
# PASS: ANTI-ALIASING
# ============================================================================
{{#ANTI_ALIAS}}
{{#PER_FIELD_ANTI_ALIAS}}
# znedi3's DOUBLE-RATE mode requires the _FieldBased frame property and fails
# the whole job with "znedi3: _FieldBased" when it is absent. Measured against
# the bundled plugin: field=3 errors with no property and is fine with either 0
# or 2; field=1 does not care. havsfunc's daa calls nnedi3 with field=3, and
# this pipeline only sets the property when a field order is KNOWN — so an
# ordinary source with none, which is most of them, killed daa outright.
#
# It survived on macOS arm64 (nnedi3 via patch 6) and on Windows (whose
# prebuilt znedi3 tolerates the absence), and died on macOS x64 and Linux x64:
# the same job worked or failed depending on the user's machine.
#
# So mark the clip explicitly for the pass rather than relying on an upstream
# pass having done it. 0 when deinterlacing already ran (its output IS
# progressive) or when nothing was detected; the detected order otherwise,
# which is what daa needs to pair fields correctly.
clip = core.std.SetFieldBased(clip, {{AA_FIELD_BASED_VALUE}})
{{#AA_DAA}}
# daa - double-rate anti-aliasing. Interpolates both fields with nnedi3 and
# averages them, so a stair-stepped diagonal is rebuilt rather than blurred.
# The gentler of the two methods and the usual choice.
# znedi3 (x86) refuses a plane with an odd number of rows, progressive or not:
# a 4:2:0 frame whose height is 2 mod 4 has one in chroma. havsfunc calls its
# own nnedi3, not _nnedi3(), so daa runs through its contract, which pads to
# whole field chroma rows and crops back (tasks #57, #81). nnedi3 (arm64)
# takes it, but the padded frame runs on both alike.
def _aa_daa(clip):
    return haf.daa(clip)


clip = _pf.run_within(clip, 'havsfunc.daa', _aa_daa, label='Anti-aliasing')
{{/AA_DAA}}

{{#AA_SANTIAG}}
# santiag - stronger anti-aliasing with independent horizontal and vertical
# strength, so it can be aimed at one axis. `type` is pinned to nnedi3: eedi2 is
# not in the deps bundle, and havsfunc's `sangnom` type calls SangNom with
# order=0, which SangNom r45 treats as double-rate (it refuses the clip without
# _FieldBased, and would double the frame count with it). SangNom has its own
# method below.
clip = haf.santiag(
    clip,
    strh={{AA_STRH}},
    strv={{AA_STRV}},
    type="{{AA_TYPE}}",
)
{{/AA_SANTIAG}}
{{#AA_SANGNOM}}
# SangNom AA: supersample 2x, run SangNom along each axis keeping the even
# lines (order=1: same rate, no shift) and come back down. The sharpest of
# the three; at 1080p the slowest (8.6 fps against daa's 15.9, M1 Pro), since it
# works at twice the size. `aa`
# is in 8-bit units at every depth: the plugin scales it itself (an 8-bit and
# a 10-bit run agree to 0.05 levels). SangNom flags its output progressive, so
# the field order set above is put back.
# The 2x resize of a field-flagged 4:2:0 frame refuses a height 2 mod 4, so the
# block runs through run_within()'s frame-size contract (task #57).
def _aa_sangnom(clip):
    _aa_w, _aa_h = clip.width, clip.height
    _aa = core.resize.Spline36(clip, _aa_w * 2, _aa_h * 2)
    _aa = core.sangnom.SangNom(_aa, order=1, aa={{AA_SANGNOM_AA}})
    _aa = core.sangnom.SangNom(core.std.Transpose(_aa), order=1, aa={{AA_SANGNOM_AA}})
    return core.resize.Spline36(core.std.Transpose(_aa), _aa_w, _aa_h)


clip = _pf.run_within(clip, 'sangnom.SangNom', _aa_sangnom, label='Anti-aliasing')
clip = core.std.SetFieldBased(clip, {{AA_FIELD_BASED_VALUE}})
{{/AA_SANGNOM}}
{{/PER_FIELD_ANTI_ALIAS}}
{{/ANTI_ALIAS}}

# ============================================================================
# PASS 8: CHROMA FIXES
# ============================================================================
{{#CHROMA_FIXES}}

{{#CF_AUTO_CHROMA}}
# Measure the chroma misalignment and correct it, instead of asking the user to
# guess it on the manual sliders below. Measured on real PAL footage it recovers
# an injected whole-pixel shift exactly, at 4:2:0 and 4:2:2 and 8-16 bit, in
# about 0.07s using a single reference frame.
#
# It refuses to invent a shift when chroma carries no measurable edge structure
# — a score curve spanning under 5% of its peak reports zero rather than
# guessing. A very soft VHS chroma channel is exactly that case.
import sys as _acf_sys
_acf_sys.path.insert(0, r"{{PIPE_SOURCE_DIR}}")
from autochromafix import auto_chroma_fix as _auto_chroma_fix
clip = _auto_chroma_fix(
    clip,
    max_shift={{ACF_MAX_SHIFT}},
    accuracy={{ACF_ACCURACY}},
    reference_frame={{ACF_REFERENCE_FRAME}},
)
{{/CF_AUTO_CHROMA}}
{{#CF_DEDOT}}
# DeDot — temporal dot crawl and rainbow removal, working on BOTH planes and
# skipping moving objects. Complementary to LUTDeCrawl rather than a
# replacement: measured on a line-alternating crawl pattern, LUTDeCrawl reached
# 0.00 residual where DeDot left 11.69, while on a phase-inverting checkerboard
# DeDot reached 0.24/0.00 (luma/chroma) where LUTDeCrawl left chroma untouched.
# Different geometries, so both are worth having.
#
# 8-bit only: "the input clip must be 8 bit YUV or Gray with constant format and
# dimensions", measured failing at 10/12/16-bit on both 4:2:0 and 4:2:2. On a
# deeper source it runs on an 8-bit copy and only its change is applied at full
# depth (run_within), so every sample it leaves alone stays bit-exact;
# up-converting its whole 8-bit result (dithered) quantised them all (task #37).
def _dedot(clip):
    return core.dedot.Dedot(
        clip,
        luma_2d={{DEDOT_LUMA_2D}},
        luma_t={{DEDOT_LUMA_T}},
        chroma_t1={{DEDOT_CHROMA_T1}},
        chroma_t2={{DEDOT_CHROMA_T2}},
    )
clip = _pf.run_within(clip, 'dedot.Dedot', _dedot, label='Dedot')
{{/CF_DEDOT}}

{{#CHROMA_SHIFT}}
# Chroma Shift (Y/C Delay) - shift chroma planes to correct timing misalignment
_shift_h = {{CHROMA_SHIFT_H}}
_shift_v = {{CHROMA_SHIFT_V}}
_sub_w = clip.format.subsampling_w
_sub_h = clip.format.subsampling_h
_chroma_h = _shift_h / (1 << _sub_w) if _sub_w > 0 else _shift_h
_chroma_v = _shift_v / (1 << _sub_h) if _sub_h > 0 else _shift_v
_y = core.std.ShufflePlanes(clip, 0, vs.GRAY)
_u = core.std.ShufflePlanes(clip, 1, vs.GRAY)
_v = core.std.ShufflePlanes(clip, 2, vs.GRAY)
# A field-flagged plane is resized per field, and zimg leaves the last row of
# a plane with an odd number of rows unwritten, raising nothing (the chroma of
# a 4:2:0 frame 2 mod 4 high, 720x486: task #87). So each plane is padded to
# whole rows per field (2 GRAY rows: each field's own last row) and cropped
# back; a progressive frame or one that fits is resized as before.
_u = _pf.pad_around(_u, lambda c: core.resize.Spline36(c, src_left=_chroma_h, src_top=_chroma_v),
                    height_step=2, field_based_only=True, label='Chroma Shift')
_v = _pf.pad_around(_v, lambda c: core.resize.Spline36(c, src_left=_chroma_h, src_top=_chroma_v),
                    height_step=2, field_based_only=True, label='Chroma Shift')
clip = core.std.ShufflePlanes([_y, _u, _v], [0, 0, 0], vs.YUV)
{{/CHROMA_SHIFT}}

{{#CHROMA_FIX_BLEEDING}}
# FixChromaBleedingMod - fix color bleeding from analog sources
def _fix_chroma_bleeding(clip):
    clip = haf.FixChromaBleedingMod(
        clip,
{{#CHROMA_CX}}
        cx={{CHROMA_CX}},
{{/CHROMA_CX}}
{{#CHROMA_CY}}
        cy={{CHROMA_CY}},
{{/CHROMA_CY}}
{{#CHROMA_THR}}
        thr={{CHROMA_THR}},
{{/CHROMA_THR}}
{{#CHROMA_STRENGTH}}
        strength={{CHROMA_STRENGTH}},
{{/CHROMA_STRENGTH}}
    )
    return clip


# Through run_within() for its frame-size contract: a 4:2:0 frame whose
# height is 2 mod 4 is padded to whole field chroma rows and cropped back
# (task #57).
clip = _pf.run_within(clip, 'havsfunc.FixChromaBleedingMod', _fix_chroma_bleeding, label='Chroma Fixes')
{{/CHROMA_FIX_BLEEDING}}

{{#CHROMA_DECRAWL}}
# LUTDeCrawl - remove dot crawl artifacts.
# havsfunc REJECTS anything above 10-bit outright ("LUTDeCrawl: This is not an
# 8-10 bit YUV clip"), which failed the whole job on a 12-bit source such as
# ProRes 4444 XQ. Above 10-bit it runs on a 10-bit copy and only its change is
# applied at full depth (run_within): dot crawl is an analog artifact, so
# 10-bit is ample for the decision, every sample it leaves alone stays
# bit-exact, and the 8/10-bit path stays byte-for-byte what it was.
# Up-converting its whole 10-bit result quantised every sample (task #37).
def _decrawl(clip):
    return haf.LUTDeCrawl(
        clip,
{{#DECRAWL_YTHRESH}}
        ythresh={{DECRAWL_YTHRESH}},
{{/DECRAWL_YTHRESH}}
{{#DECRAWL_CTHRESH}}
        cthresh={{DECRAWL_CTHRESH}},
{{/DECRAWL_CTHRESH}}
{{#DECRAWL_MAXDIFF}}
        maxdiff={{DECRAWL_MAXDIFF}},
{{/DECRAWL_MAXDIFF}}
    )
clip = _pf.run_within(clip, 'havsfunc.LUTDeCrawl', _decrawl, label='LUTDeCrawl')
{{/CHROMA_DECRAWL}}

{{#CHROMA_DERAINBOW}}
# LUTDeRainbow - remove rainbowing (cross-luminance): the shimmering colour
# bands composite video puts over fine detail. The companion to LUTDeCrawl,
# which targets the dots along colour edges instead.
#
# Same 8-10 bit limit as LUTDeCrawl and the same treatment: havsfunc rejects
# anything above 10-bit outright ("LUTDeRainbow: This is not an 8-10 bit YUV or
# YCoCg clip"), verified against the bundle, so above 10-bit it runs on a
# 10-bit copy and only its change is applied at full depth (run_within,
# task #37). Rainbowing is an analog artifact; 10-bit is ample for the decision,
# and the 8/10-bit path is byte-for-byte unchanged.
def _derainbow(clip):
    return haf.LUTDeRainbow(
        clip,
{{#DERAINBOW_CTHRESH}}
        cthresh={{DERAINBOW_CTHRESH}},
{{/DERAINBOW_CTHRESH}}
{{#DERAINBOW_YTHRESH}}
        ythresh={{DERAINBOW_YTHRESH}},
{{/DERAINBOW_YTHRESH}}
{{#DERAINBOW_Y}}
        y={{DERAINBOW_Y}},
{{/DERAINBOW_Y}}
{{#DERAINBOW_LINKUV}}
        linkUV={{DERAINBOW_LINKUV}},
{{/DERAINBOW_LINKUV}}
    )
clip = _pf.run_within(clip, 'havsfunc.LUTDeRainbow', _derainbow, label='LUTDeRainbow')
{{/CHROMA_DERAINBOW}}

{{#CHROMA_BIFROST}}
# Bifrost - temporal rainbow / dot-crawl removal. Where LUTDeRainbow decides
# within a frame, this compares across frames (or fields), so it catches
# rainbowing that shimmers rather than sits still. Measured on an alternating-
# chroma clip: frame-to-frame chroma swing halved.
#
# Bifrost v4.0 runs at the clip's own depth, 8 to 16 bits, with luma_thresh
# and variation in 8-bit units scaled by the plugin itself. It copies luma and
# every chroma block it leaves alone from its input, so those stay bit-exact.
# (v3.0 was 8-bit only, ran on an 8-bit copy here, and left the chroma past
# the last whole 4x4 block uninitialised: task #60,
# docs/reports/task-60-bifrost-v4.) Its contract now accepts every depth, so
# run_within() converts nothing; the call stays behind it so a contract change
# (task #57's height padding for 4:2:0 at 720x486) reaches it (test_252).
def _bifrost(clip):
    return core.bifrost.Bifrost(
        clip,
        luma_thresh={{BIFROST_LUMA_THRESH}},
        variation={{BIFROST_VARIATION}},
        interlaced={{BIFROST_INTERLACED}},
    )
clip = _pf.run_within(clip, 'bifrost.Bifrost', _bifrost, label='Bifrost')
{{/CHROMA_BIFROST}}

{{#CHROMA_VINVERSE}}
# Vinverse - remove residual combing
clip = haf.Vinverse(
    clip,
{{#VINVERSE_SSTR}}
    sstr={{VINVERSE_SSTR}},
{{/VINVERSE_SSTR}}
{{#VINVERSE_AMNT}}
    amnt={{VINVERSE_AMNT}},
{{/VINVERSE_AMNT}}
)
{{/CHROMA_VINVERSE}}
{{/CHROMA_FIXES}}

# ============================================================================
# PASS: COLOURISATION
# ============================================================================
# DDColor or DeOldify Video predicts colour from the luma, at a fixed square
# size; the colour is scaled up to the frame, converted to this clip's YUV with
# the source's matrix, and only its chroma is kept: the Y plane is the input's,
# bit-exact (any colour the source had is replaced). After the cleanup and
# Chroma Fixes, before Colour Correction, so the result can be graded. ONNX
# Runtime comes from the ai-runtime add-on (the AI runtime block above) and the
# models are add-ons; colorize.py sits beside pipe_source.py. Each frame's
# colour is averaged with its neighbours' where the picture did not move.
{{#COLORIZE}}
import colorize as _colorize
{{#PREVIEW_ONLY}}
# preview=True: see colorize.PREVIEW_ON_CPU (Core ML compiles DDColor for over
# a minute in every process, so a preview uses Core ML only from a ready Core
# ML model cache entry, else the CPU; task #173).
{{/PREVIEW_ONLY}}
clip = _colorize.colorize(
    clip,
    model_path={{CZ_MODEL_PATH}},
    model="{{CZ_MODEL}}",
    render_size={{CZ_RENDER_SIZE}},
    strength={{CZ_STRENGTH}},
    temporal_radius={{CZ_RADIUS}},
    matrix={{CZ_MATRIX}},
    color_range="{{CZ_RANGE}}",
{{#PREVIEW_ONLY}}
    preview=True,
{{/PREVIEW_ONLY}}
)
{{/COLORIZE}}

# ============================================================================
# PASS 9: COLOR CORRECTION
# ============================================================================
{{#COLOR_CORRECTION}}
{{#CC_AUTO_LEVELS}}
# Auto levels — stretch luma so the darkest and brightest parts of the picture
# land on the target black and white points. The common fix for a washed-out
# capture, and the one thing a non-expert can ask for by name.
#
# Stats are measured on a heavily downscaled copy, not the full frame. Min and
# max of a full frame are set by single outlier pixels — one hot specular or one
# dead pixel re-grades the whole shot, and because those outliers come and go the
# result flickers frame to frame. Averaging them away first is what makes this
# usable on real footage.
#
# PlaneStatsMin/Max come back in the CLIP's own depth, so they are used raw;
# only the user's targets, which are in 8-bit UI units, get scaled to the format.
#
# This builds a std.Levels per frame, which is cheap (a lookup table; ~5,000
# fps for the filter alone at 706x480) and needs no change for speed. Don't
# turn it into one akarin expression reading the points from frame properties
# as the white balance below does: akarin compiles with fast-math, and its
# division puts a .5 tie on the other side of std.Levels' in ~2% of (min, max)
# pairs, one level off (issue #253, docs/reports/issue-253-auto-colour-per-frame-expr).
def _auto_levels(c, black_8bit, white_8bit, strength):
    peak = (1 << c.format.bits_per_sample) - 1
    to_fmt = lambda v: int(round(v * peak / 255.0))
    lo_t, hi_t = to_fmt(black_8bit), to_fmt(white_8bit)
    small = core.resize.Bilinear(c, 64, 48) if c.width > 128 else c
    stats = core.std.PlaneStats(small, plane=0)

    def _apply(n, f, clip_in):
        lo = int(f.props['PlaneStatsMin'])
        hi = int(f.props['PlaneStatsMax'])
        if hi <= lo:
            return clip_in  # flat frame: nothing to stretch, and avoids /0
        out = core.std.Levels(
            clip_in, min_in=lo, max_in=hi, min_out=lo_t, max_out=hi_t, planes=[0]
        )
        if strength >= 1.0:
            return out
        return core.std.Merge(clip_in, out, weight=strength)

    return core.std.FrameEval(c, functools.partial(_apply, clip_in=c), prop_src=stats)

clip = _auto_levels(clip, {{CC_AUTO_LEVELS_BLACK}}, {{CC_AUTO_LEVELS_WHITE}}, {{CC_AUTO_LEVELS_STRENGTH}})
{{/CC_AUTO_LEVELS}}
{{#CC_AUTO_WHITE}}
# Auto white balance, grey-world: assume the scene averages to neutral, and
# shift each chroma plane's mean onto the neutral point. In YUV that is the
# whole of the grey-world assumption — there is no second thing to compute, and
# unlike Retinex it needs no 4:4:4 round trip because it never leaves the native
# plane geometry.
#
# Chroma means are averages already, so they are far steadier frame to frame
# than the luma min/max above and need no outlier handling.
#
# With akarin the means are stamped on each frame by PlaneStats and ONE
# expression, compiled once, reads them (issue #253). This used to return a
# new expression per frame from a FrameEval, which on akarin is an LLVM compile
# per frame (~20 ms, serialised under the GIL): ~60 fps for this filter alone
# at 706x480, ~8,000 now. The output is identical at 8-12 bits; at 16 bits
# akarin reads the mean as a 32-bit float, and about 2 chroma planes in 1,000
# come out one 16-bit step apart from the old per-frame literal. The fallback
# below is for Windows and macOS x64 (expr_backend.py); there each frame's std.Expr is
# cheap (docs/reports/issue-253-auto-colour-per-frame-expr).
def _auto_white(c, strength):
    if c.format.num_planes < 3:
        return c  # GRAY: PlaneStats(plane=1) would error
    bits = c.format.bits_per_sample
    peak = (1 << bits) - 1
    neutral = 1 << (bits - 1)

    if _akarin_expr is not None:
        st = core.std.PlaneStats(c, plane=1, prop='_AwbU')
        st = core.std.PlaneStats(st, plane=2, prop='_AwbV')
        out = _expr(st, [
            '',
            f'x {neutral} x._AwbUAverage {peak} * - {strength} * +',
            f'x {neutral} x._AwbVAverage {peak} * - {strength} * +',
        ])
        return core.std.RemoveFrameProps(
            out, props=[f'_Awb{p}{s}' for p in 'UV' for s in ('Min', 'Max', 'Average')])

    su = core.std.PlaneStats(c, plane=1)
    sv = core.std.PlaneStats(c, plane=2)

    def _apply(n, f, clip_in):
        du = (neutral - f[0].props['PlaneStatsAverage'] * peak) * strength
        dv = (neutral - f[1].props['PlaneStatsAverage'] * peak) * strength
        return _expr(clip_in, ['', 'x {:.6f} +'.format(du), 'x {:.6f} +'.format(dv)])

    return core.std.FrameEval(c, functools.partial(_apply, clip_in=c), prop_src=[su, sv])

clip = _auto_white(clip, {{CC_AUTO_WHITE_STRENGTH}})
{{/CC_AUTO_WHITE}}
import adjust

{{#COLOR_TWEAK}}
# Tweak brightness, contrast, saturation, hue.
#
# adjust.Tweak scales its own hue/saturation/coring constants to the clip's depth,
# but `bright` is added in RAW SAMPLE UNITS — so the identical setting is 4x
# weaker on a 10-bit clip and 256x weaker at 16-bit. Measured on 10-bit 4:2:2:
# brightness 10 moved luma by ~2.5/255 instead of 10/255. The UI works in 8-bit
# levels, so scale it here, exactly as the white-balance block below does.
# Contrast, saturation and hue are ratios and need no scaling.
_tweak_bright_scale = (
    (1 << (clip.format.bits_per_sample - 8))
    if clip.format.sample_type == vs.INTEGER
    else 1.0 / 255.0
)
clip = adjust.Tweak(
    clip,
{{#COLOR_BRIGHTNESS}}
    bright={{COLOR_BRIGHTNESS}} * _tweak_bright_scale,
{{/COLOR_BRIGHTNESS}}
{{#COLOR_CONTRAST}}
    cont={{COLOR_CONTRAST}},
{{/COLOR_CONTRAST}}
{{#COLOR_SATURATION}}
    sat={{COLOR_SATURATION}},
{{/COLOR_SATURATION}}
{{#COLOR_HUE}}
    hue={{COLOR_HUE}},
{{/COLOR_HUE}}
)
{{/COLOR_TWEAK}}

{{#COLOR_LEVELS}}
# Levels adjustment.
#
# std.Levels works in the clip's OWN sample range, but these values arrive from
# the UI at 8-bit scale (0-255). Passed through unscaled they are nonsense on a
# >8-bit clip: on 10-bit 4:2:2, max_in=235 maps everything above 235/1023 to
# white (measured mean error 93/255 against the same edit at 8-bit — the reported
# "levels blows out 10-bit ProRes"). Scale against peak, the way havsfunc's
# scale() does, so 255 lands exactly on the format's maximum.
_levels_peak = (1 << clip.format.bits_per_sample) - 1


def _levels_8bit(value):
    if clip.format.sample_type != vs.INTEGER:
        return value / 255.0
    return int(round(value * _levels_peak / 255))


clip = core.std.Levels(
    clip,
{{#LEVELS_INPUT_LOW}}
    min_in=_levels_8bit({{LEVELS_INPUT_LOW}}),
{{/LEVELS_INPUT_LOW}}
{{#LEVELS_INPUT_HIGH}}
    max_in=_levels_8bit({{LEVELS_INPUT_HIGH}}),
{{/LEVELS_INPUT_HIGH}}
{{#LEVELS_OUTPUT_LOW}}
    min_out=_levels_8bit({{LEVELS_OUTPUT_LOW}}),
{{/LEVELS_OUTPUT_LOW}}
{{#LEVELS_OUTPUT_HIGH}}
    max_out=_levels_8bit({{LEVELS_OUTPUT_HIGH}}),
{{/LEVELS_OUTPUT_HIGH}}
{{#LEVELS_GAMMA}}
    gamma={{LEVELS_GAMMA}},
{{/LEVELS_GAMMA}}
)
{{/COLOR_LEVELS}}

{{#COLOR_SMOOTH_LEVELS}}
# SmoothLevels - the same curve as std.Levels, but dithered and limited as it
# goes, so stretching a narrow range does not band. Measured on a shallow
# gradient stretched to full range: distinct output levels 47 -> 135.
#
# Three things are load-bearing here, all measured against the bundle:
#
#  1. SmoothLevels reads its levels in the CLIP'S OWN range, not 8-bit — the
#     same trap as std.Levels. Six arguments need scaling (input_low/high,
#     output_low/high, Ecenter, protect) and the rest must NOT be touched:
#     gamma and chroma are ratios. Unscaled, a gamma-only edit at 16-bit is off
#     by a worst pixel of 249/255.
#  2. useDB is pinned False. havsfunc calls `core.f3kdb.Deband` and this bundle
#     ships `neo_f3kdb` under a different namespace, so the default useDB=True
#     raises "no attribute named f3kdb" on EVERY format. Fixing that needs a
#     havsfunc patch, i.e. a deps release; useDB=False already gets most of the
#     benefit.
#  3. The black point is dropped when gamma is not 1.0 — havsfunc raises a
#     negative base to a fractional power below input_low, which yields a
#     complex number and fails the LUT. The worker does that, and tells the user.
clip = haf.SmoothLevels(
    clip,
    input_low=_levels_8bit({{SMOOTH_INPUT_LOW}}),
    input_high=_levels_8bit({{SMOOTH_INPUT_HIGH}}),
    output_low=_levels_8bit({{SMOOTH_OUTPUT_LOW}}),
    output_high=_levels_8bit({{SMOOTH_OUTPUT_HIGH}}),
    gamma={{SMOOTH_GAMMA}},
    Smode={{SMOOTH_MODE}},
    useDB=False,
)
{{/COLOR_SMOOTH_LEVELS}}

{{#COLOR_SHADOW_DETAIL}}
# Retinex (MSRCP) - lifts detail out of shadows by comparing each pixel to a
# wide local average, so underexposed footage opens up without simply raising
# the black level.
#
# LUMA ONLY, deliberately. retinex.MSRCP rejects subsampled formats outright
# ("sub-sampled format is not supported") and every source this app handles is
# 4:2:0 or 4:2:2. Rather than round-trip the whole clip through 4:4:4 and
# resample chroma twice for a brightness operation, the luma plane is lifted out
# as greyscale, processed, and put back — colour comes through bit-identical.
# Verified working this way at 8/10/12/16-bit and 4:2:2.
_retinex_y = core.std.ShufflePlanes(clip, planes=0, colorfamily=vs.GRAY)
_retinex_y = core.retinex.MSRCP(
    _retinex_y,
    sigma=[{{SHADOW_SIGMA}}],
    lower_thr={{SHADOW_LOWER}},
    upper_thr={{SHADOW_UPPER}},
)
if clip.format.color_family == vs.GRAY:
    clip = _retinex_y
else:
    clip = core.std.ShufflePlanes([_retinex_y, clip, clip], planes=[0, 1, 2],
                                  colorfamily=clip.format.color_family)
{{/COLOR_SHADOW_DETAIL}}

{{#COLOR_LOCAL_CONTRAST}}
# Local contrast (CLAHE, issue #90) - equalizes the histogram in tiles, with the
# gain each tile can take capped by the clip limit, so detail opens up in every
# region at once instead of the whole frame being lifted by one curve.
#
# STRENGTH IS A BLEND, NOT THE CLIP LIMIT. vszip's limit is a multiple of the
# average histogram bin (as OpenCV's clipLimit), an integer, and every whole
# step is large: on a dark frame 1 moved luma by 12 levels, 2 by 22, 10 by 53,
# with nothing gentler reachable at 8-bit. So CLAHE always runs at the
# conventional limit of 2 and the strength (0-1) mixes its result back into
# the original luma, which is linear and the same at every size and depth.
#
# LUMA ONLY. vszip.CLAHE has no planes argument and equalizes every plane it is
# handed, so a YUV clip would have its chroma equalized as well. The luma plane
# is lifted out, processed and put back, as shadow detail above does.
#
# THE HISTOGRAM IS ALWAYS AN 8-BIT ONE (task #56). vszip's limit is a whole
# count per histogram bin (limit x tile pixels / bins, at least 1). A deep
# clip has 65536 bins, and the per-bin limit that would match the 8-bit
# picture's per-level one is a fraction a count cannot hold: genuinely 10- to
# 16-bit content was barely clipped and came out 3-22 levels from the 8-bit
# result at 720x480 (the old scaling by the content depth assumed each 8-bit
# level's samples fill its sub-bins evenly). So CLAHE decides on an 8-bit copy
# and only its change is added at the clip's depth (plugin_formats.change_at):
# about 1 level from the 8-bit result at every depth, and 8-bit content in a
# deeper clip exactly the 8-bit picture's. The cost: samples of one 8-bit level
# get the same change, so a smooth ramp steps like the 8-bit result does
# (docs/reports/task-56-format-sweep-findings, F7).
def _local_contrast(c, amount, tiles):
    limit_8bit = 2
    y = core.std.ShufflePlanes(c, planes=0, colorfamily=vs.GRAY)

    def _clahe(y8):
        return core.vszip.CLAHE(y8, limit=limit_8bit, tiles=[tiles])

    work = _pf.change_at(y, vs.core.get_video_format(vs.GRAY8), _clahe, label='Local Contrast')
    if amount < 1:
        work = core.std.Merge(y, work, weight=amount)
    if c.format.color_family == vs.GRAY:
        return work
    return core.std.ShufflePlanes([work, c, c], planes=[0, 1, 2],
                                  colorfamily=c.format.color_family)

clip = _local_contrast(clip, {{LOCAL_CONTRAST_STRENGTH}}, {{LOCAL_CONTRAST_TILES}})
{{/COLOR_LOCAL_CONTRAST}}

{{#COLOR_WHITE_BALANCE}}
# White balance: shift the chroma planes. U carries blue-yellow and V carries
# red-cyan, so warming the image is -U/+V and a magenta tint raises both.
# Offsets arrive at 8-bit scale and are scaled to the working depth here, so the
# same setting means the same colour shift on an 8-bit and a 16-bit clip.
if clip.format.color_family == vs.YUV:
    _wb_scale = (
        (1 << (clip.format.bits_per_sample - 8))
        if clip.format.sample_type == vs.INTEGER
        else 1.0 / 255.0
    )
    _wb_u = {{COLOR_WB_U}} * _wb_scale
    _wb_v = {{COLOR_WB_V}} * _wb_scale
    # An empty expression leaves that plane untouched, so luma is never
    # rewritten. Expr clamps to the format's range, so extreme settings
    # saturate rather than wrap around.
    clip = _expr(
        clip,
        ['', 'x ' + repr(_wb_u) + ' +', 'x ' + repr(_wb_v) + ' +'],
    )
{{/COLOR_WHITE_BALANCE}}
{{/COLOR_CORRECTION}}

# ============================================================================
# PASS: STABILIZE
# ============================================================================
{{#STABILIZE}}
{{#STAB_WEAVE}}
# Stab - global motion stabilisation via MVTools' Depan family. Measures the
# frame-to-frame shift and subtracts it, so shake is cancelled while a
# deliberate pan survives. Frame count is unchanged, which is why this is an
# ordinary pass.
#
# The signature is Stab(clp, dxmax, dymax, mirror) — there is no `range`
# argument, whatever other Stab implementations take. `mirror` fills the edges
# the shift exposes rather than leaving them black. stabilize.weave is Stab
# with the motion measured at 16-bit: Depan misreads 8-bit samples and
# under-measures horizontal shake by about half (task #32).
import sys as _stab_sys
_stab_sys.path.insert(0, r"{{PIPE_SOURCE_DIR}}")
from stabilize import weave as _stab_weave
clip = _stab_weave(
    clip,
    dxmax={{STAB_DXMAX}},
    dymax={{STAB_DYMAX}},
    mirror={{STAB_MIRROR}},
)
{{/STAB_WEAVE}}
{{#STAB_PITCH}}
# Vertical pitch / frame-height breathing (issue #150): pull-through film
# scanners let the film slip in the gate, stretching or squashing the picture
# vertically by a fraction of a percent from frame to frame, which the weave
# correction above cannot remove. Each frame is resampled about its centre at a
# constant frame size. The logic lives in stabilize.py so the encode and the
# preview can't drift apart.
import sys as _stab_sys
_stab_sys.path.insert(0, r"{{PIPE_SOURCE_DIR}}")
from stabilize import correct_pitch as _stab_correct_pitch
{{#STAB_CLEAR_FIELD_BASED}}
# Not deinterlaced, but the source is flagged interlaced: a vertical resample
# would mix the fields, so treat it as progressive (film scans are).
clip = core.std.SetFieldBased(clip, 0)
{{/STAB_CLEAR_FIELD_BASED}}
clip = _stab_correct_pitch(
    clip,
    mode="{{STAB_PITCH_MODE}}",
{{#STAB_FACTORS_PATH}}
    factors_path=r"{{STAB_FACTORS_PATH}}",
{{/STAB_FACTORS_PATH}}
    # Frame n of this clip is source frame offset + n * rate_den // rate_num
    # (preview window / trim start, and any deinterlace rate change).
    frame_offset={{STAB_FRAME_OFFSET}},
    rate_num={{STAB_RATE_NUM}},
    rate_den={{STAB_RATE_DEN}},
    invert={{STAB_INVERT}},
    max_deviation_pct={{STAB_MAX_DEVIATION}},
    radius={{STAB_RADIUS}},
    black={{STAB_BLACK}},
)
{{/STAB_PITCH}}
{{/STABILIZE}}

# ============================================================================
# PASS: ROTATE / FLIP
# ============================================================================
{{#GEOMETRY}}
# Quarter-turn rotation and mirroring, in that order. core.std only, so the ops
# themselves move samples without changing their values.
#
# A quarter turn swaps width and height, which is why this runs before any
# framing decision; the worker also inverts the declared sample aspect for it,
# since SAR is pixel width : height and the turn exchanges those.
#
# A turn ALSO swaps the chroma subsampling axes, and that is not cosmetic:
# 4:2:2 becomes 4:4:0, which vspipe emits as "C440" and ffmpeg rejects outright
# ("YUV4MPEG stream contains an unknown pixel format"), and 4:1:1 has no y4m
# identifier at all so vspipe itself fails. Both are hard job failures, and
# 4:2:2 is the common 10-bit ProRes case. So the source format is captured here
# and restored after the turn, exactly as the LUTDeCrawl and DeScratch guards
# do. It is a no-op for 4:2:0, 4:4:4 and greyscale, whose subsampling is
# symmetric.
_geom_src_format = clip.format
{{#GEOM_ROTATE}}
clip = core.std.{{GEOM_ROTATE_FN}}(clip)
{{/GEOM_ROTATE}}
{{#GEOM_FLIP_H}}
clip = core.std.FlipHorizontal(clip)
{{/GEOM_FLIP_H}}
{{#GEOM_FLIP_V}}
clip = core.std.FlipVertical(clip)
{{/GEOM_FLIP_V}}
# On a still-interlaced picture (task #56): after a quarter turn the "fields"
# are columns, so it is progressive from here on (a field-aware resample of it,
# the restore below included, is wrong and on 4:2:2 at a width of 2 mod 4
# fails); a vertical mirror of an even-height frame puts the field captured
# first on the bottom lines. ScriptGenerator::field_order_at_framing decides.
{{#GEOM_SET_FIELD_BASED}}
clip = core.std.SetFieldBased(clip, {{GEOM_FIELD_BASED}})
{{/GEOM_SET_FIELD_BASED}}
if clip.format.id != _geom_src_format.id:
    clip = core.resize.Spline36(clip, format=_geom_src_format.id)
{{/GEOMETRY}}

# ============================================================================
# PASS: CROP
# ============================================================================
# Cropping runs here, with the resize, and not at the top of the script where it
# used to (issue #109). Stabilize shifts the picture and exposes thin edges, and
# a quarter turn swaps width and height, so the crop has to follow both: it then
# removes what Stabilize exposed, and its four sides mean the sides of the
# picture as it will be delivered. The cost is that every earlier pass works on
# the uncropped frame.
{{#CROP}}
clip = core.std.Crop(clip, left={{CROP_LEFT}}, right={{CROP_RIGHT}}, top={{CROP_TOP}}, bottom={{CROP_BOTTOM}})
{{/CROP}}

# ============================================================================
# PASS 10: RESIZE / UPSCALE
# ============================================================================
{{#RESIZE}}
{{#GRID_PAD_RESIZE}}
# The frame carries pipe_source's repeated column / row (a source stored off
# its chroma grid, task #97); the resize below reads only the real picture.
_grid_pad_in = (clip.width, clip.height)
{{/GRID_PAD_RESIZE}}

{{#RESIZE_INTEGER_UPSCALE}}
# Integer upscaling: repeated edge-directed 2x doubling (double the height,
# transpose, double again, transpose back).
{{#UPSCALE_EDGE_DIRECTED}}
def _upscale_double_height(c):
{{#UPSCALE_NNEDI3}}
    return _nnedi3(
        c,
        field=1,
        dh=True,
{{#UPSCALE_NSIZE}}
        nsize={{UPSCALE_NSIZE}},
{{/UPSCALE_NSIZE}}
{{#UPSCALE_NNS}}
        nns={{UPSCALE_NNS}},
{{/UPSCALE_NNS}}
{{#UPSCALE_QUAL}}
        qual={{UPSCALE_QUAL}},
{{/UPSCALE_QUAL}}
{{#UPSCALE_ETYPE}}
        etype={{UPSCALE_ETYPE}},
{{/UPSCALE_ETYPE}}
{{#UPSCALE_PSCRN}}
        pscrn={{UPSCALE_PSCRN}},
{{/UPSCALE_PSCRN}}
    )
{{/UPSCALE_NNEDI3}}
{{#UPSCALE_EEDI3}}
    # EEDI3 needs a second opinion to bound its cost search. nnedi3 is the
    # conventional choice and is bundled anyway, so the nnedi3 controls below
    # shape the sclip that guides EEDI3.
    sclip = _nnedi3(
        c,
        field=1,
        dh=True,
{{#UPSCALE_NSIZE}}
        nsize={{UPSCALE_NSIZE}},
{{/UPSCALE_NSIZE}}
{{#UPSCALE_NNS}}
        nns={{UPSCALE_NNS}},
{{/UPSCALE_NNS}}
{{#UPSCALE_QUAL}}
        qual={{UPSCALE_QUAL}},
{{/UPSCALE_QUAL}}
{{#UPSCALE_ETYPE}}
        etype={{UPSCALE_ETYPE}},
{{/UPSCALE_ETYPE}}
{{#UPSCALE_PSCRN}}
        pscrn={{UPSCALE_PSCRN}},
{{/UPSCALE_PSCRN}}
    )
    return core.eedi3m.EEDI3(
        c,
        field=1,
        dh=True,
        sclip=sclip,
{{#UPSCALE_ALPHA}}
        alpha={{UPSCALE_ALPHA}},
{{/UPSCALE_ALPHA}}
{{#UPSCALE_BETA}}
        beta={{UPSCALE_BETA}},
{{/UPSCALE_BETA}}
{{#UPSCALE_GAMMA}}
        gamma={{UPSCALE_GAMMA}},
{{/UPSCALE_GAMMA}}
{{#UPSCALE_NRAD}}
        nrad={{UPSCALE_NRAD}},
{{/UPSCALE_NRAD}}
{{#UPSCALE_MDIS}}
        mdis={{UPSCALE_MDIS}},
{{/UPSCALE_MDIS}}
    )
{{/UPSCALE_EEDI3}}


def _upscale_fix_shift(c, shift):
    # Interpolating the missing field with dh=True leaves the result half an
    # output pixel above (and, after the transposes, left of) where it belongs.
    # Measured on an 8x8 clip with one bright row: the centroid that should land
    # at output y=7.0 lands at 6.51.
    #
    # The correction has to be applied PER PLANE. src_top is expressed in luma
    # pixels, so a single whole-clip -0.5 under-corrects subsampled chroma by a
    # quarter of a chroma row (measured: 6.74 instead of 7.0 on 4:2:0), leaving
    # colour misaligned against luma.
    if shift == 0:
        return c
    if c.format.num_planes == 1:
        return core.resize.Spline36(c, src_left=-shift, src_top=-shift)
    planes = [
        core.resize.Spline36(
            core.std.ShufflePlanes(c, i, vs.GRAY), src_left=-shift, src_top=-shift)
        for i in range(c.format.num_planes)
    ]
    return core.std.ShufflePlanes(planes, [0] * c.format.num_planes, c.format.color_family)


# Each doubling adds half an output pixel of offset, and doubles whatever
# offset it inherited — so correct once at the end rather than per step, which
# keeps it to a single resample.
_upscale_shift = 0.0
for _ in range(max({{UPSCALE_FACTOR}} // 2, 1)):
    clip = _upscale_double_height(clip)
    clip = core.std.Transpose(clip)
    clip = _upscale_double_height(clip)
    clip = core.std.Transpose(clip)
    _upscale_shift = _upscale_shift * 2 + 0.5
clip = _upscale_fix_shift(clip, _upscale_shift)
{{/UPSCALE_EDGE_DIRECTED}}
{{#UPSCALE_SPLINE36}}
# Plain resampling at an integer factor — no edge direction, just fast.
# A still-interlaced 4:2:0 frame whose height is 2 mod 4 is read through a
# padded copy with the source window set to the real frame (task #57); any
# other frame is read as it is.
clip = _pf.read_padded(clip, lambda c, **window: core.resize.Spline36(
    c, width=clip.width * {{UPSCALE_FACTOR}}, height=clip.height * {{UPSCALE_FACTOR}}, **window),
    height_step=_pf.CHROMA, label='Upscale')
{{/UPSCALE_SPLINE36}}
{{#UPSCALE_AI}}
# AI upscaling: Real-ESRGAN / Real-CUGAN (and the add-on models) through
# vs-mlrt's VSNCNN (ncnn on Vulkan), loaded explicitly from vapoursynth/ncnn/
# (never autoloaded) after MoltenVK on macOS, exactly as RIFE is. The networks
# take float RGB, so the source's matrix and range convert there and back, and
# the result is dithered to the source format. Above a size the frame runs in
# overlapping tiles: whole-frame Real-CUGAN at 1080p ran out of GPU memory on a
# 16 GB Mac (512-pixel tiles above SD), and the large Real-ESRGAN x4plus lost
# the device at SD (384-pixel tiles at 4x, any size). An odd size is padded to even by
# repeating the edge (CUGAN works in 2-pixel steps) and cropped after. fp16
# differs from fp32 by at most 0.3/255 and is ~3x faster.
import ctypes as _ai_ctypes
_ai_preload = {{AI_PRELOAD}}
if _ai_preload:
    _ai_ctypes.CDLL(_ai_preload, mode=_ai_ctypes.RTLD_GLOBAL)
if not hasattr(core, "ncnn"):
    core.std.LoadPlugin({{AI_PLUGIN}})
_ai_src = clip
_ai_fmt = clip.format
if _ai_fmt.color_family == vs.YUV:
    _ai_rgb = core.resize.Spline36(clip, format=vs.RGBS, {{AI_MATRIX_IN_ARGS}}, range_in_s="{{AI_RANGE}}")
elif _ai_fmt.color_family == vs.GRAY:
    _ai_rgb = core.std.ShufflePlanes(
        core.resize.Point(clip, format=vs.GRAYS, range_in_s="{{AI_RANGE}}"), [0, 0, 0], vs.RGB)
else:
    _ai_rgb = core.resize.Point(clip, format=vs.RGBS)
_ai_pad_w, _ai_pad_h = _ai_rgb.width % 2, _ai_rgb.height % 2
if _ai_pad_w or _ai_pad_h:
    # Point resampling past the source edge repeats the last row/column.
    _ai_rgb = core.resize.Point(
        _ai_rgb, width=_ai_rgb.width + _ai_pad_w, height=_ai_rgb.height + _ai_pad_h,
        src_width=_ai_rgb.width + _ai_pad_w, src_height=_ai_rgb.height + _ai_pad_h)
_ai_in_w = _ai_rgb.width
for _ai_model in [{{AI_MODELS}}]:
    if isinstance(_ai_model, tuple):
        # AnimeJaNai: its SD model for a picture at most {{AI_SD_MAX_HEIGHT}} tall, else
        # the HD one (trained on 1080p anime), chosen per doubling.
        _ai_model = _ai_model[0] if _ai_rgb.height <= {{AI_SD_MAX_HEIGHT}} else _ai_model[1]
    # A tile larger than the frame in either direction segfaults VSNCNN (a
    # wide, short frame can pass the area test), so it never exceeds the frame.
    _ai_tiles = {} if _ai_rgb.width * _ai_rgb.height <= {{AI_TILE_ABOVE}} else dict(
        tilesize=[min({{AI_TILE}}, _ai_rgb.width), min({{AI_TILE}}, _ai_rgb.height)], overlap=[16, 16])
    _ai_rgb = core.ncnn.Model(_ai_rgb, network_path=_ai_model, fp16=True, num_streams=2, **_ai_tiles)
_ai_scale = _ai_rgb.width // _ai_in_w
if _ai_pad_w or _ai_pad_h:
    _ai_rgb = core.std.Crop(_ai_rgb, right=_ai_pad_w * _ai_scale, bottom=_ai_pad_h * _ai_scale)
{{#AI_RESAMPLE}}
# The network enlarges further than asked (Real-ESRGAN General is 4x only), so
# resample to {{AI_FACTOR}}x here, in float RGB, before the conversion back.
_ai_rgb = core.resize.Spline36(_ai_rgb, width=_ai_rgb.width * {{AI_FACTOR}} // _ai_scale, height=_ai_rgb.height * {{AI_FACTOR}} // _ai_scale)
{{/AI_RESAMPLE}}
if _ai_fmt.color_family == vs.YUV:
    clip = core.resize.Spline36(_ai_rgb, format=_ai_fmt.id, {{AI_MATRIX_ARGS}}, range_s="{{AI_RANGE}}", dither_type="error_diffusion")
elif _ai_fmt.color_family == vs.GRAY:
    clip = core.resize.Point(core.std.ShufflePlanes(_ai_rgb, 1, vs.GRAY), format=_ai_fmt.id, range_s="{{AI_RANGE}}", dither_type="error_diffusion")
else:
    clip = core.resize.Point(_ai_rgb, format=_ai_fmt.id, dither_type="error_diffusion")
{{#AI_STRENGTH}}
# AI strength: keep {{AI_STRENGTH}} of the network's picture and blend in a Spline36
# upscale of the same frame for the rest, at the clip's own format.
clip = core.std.Merge(core.resize.Spline36(_ai_src, width=clip.width, height=clip.height), clip, weight={{AI_STRENGTH}})
{{/AI_STRENGTH}}
# The network drops frame properties; field order, matrix and the rest are the source's.
clip = core.std.CopyFrameProps(clip, _ai_src)
{{/UPSCALE_AI}}
{{/RESIZE_INTEGER_UPSCALE}}

{{#RESIZE_STANDARD}}
{{#GRID_PAD_RESIZE}}
# The real picture inside the padded frame, scaled by any integer upscale.
_grid_real_w = clip.width - {{GRID_PAD_W}} * (clip.width // _grid_pad_in[0])
_grid_real_h = clip.height - {{GRID_PAD_H}} * (clip.height // _grid_pad_in[1])
{{/GRID_PAD_RESIZE}}
# The shape the frame is meant to be *seen* at. On an anamorphic source the
# stored frame is the wrong shape on purpose (720x576 shown as 16:9), so fitting
# a target box by stored dimensions alone gets the geometry wrong — which is what
# used to happen here.
{{#ASPECT_DAR_OVERRIDE}}
_display_aspect = {{ASPECT_DAR}}
{{/ASPECT_DAR_OVERRIDE}}
{{#ASPECT_DAR_FROM_SOURCE}}
_display_aspect = ({{RESIZE_SRC_W}} * {{SOURCE_SAR}}) / {{RESIZE_SRC_H}}
{{/ASPECT_DAR_FROM_SOURCE}}


def _even(value):
    # Chroma subsampling needs even dimensions; never round down to zero.
    return max(2, int(round(value)) & ~1)


# A height a still-interlaced 4:2:0 picture can take: each field needs a whole
# chroma height, so a multiple of 4 (task #56; zimg refuses 106 lines with
# "image dimensions must be divisible by subsampling factor"). Everything else
# keeps _even. ScriptGenerator::framing_steps decides, and
# CropResizeParameters::output_size rounds the same way.
_height_step = {{RESIZE_HEIGHT_STEP}}


def _height(value):
    return max(_height_step, (int(round(value)) // _height_step) * _height_step)


# Storage aspect when the pixel grid is left alone, display aspect when we are
# resampling to square pixels: that is exactly what "square up" means.
{{#ASPECT_SQUARE_PIXELS}}
_fit_aspect = _display_aspect
{{/ASPECT_SQUARE_PIXELS}}
{{#ASPECT_KEEP_PIXELS}}
_fit_aspect = {{RESIZE_SRC_W}} / {{RESIZE_SRC_H}}
{{/ASPECT_KEEP_PIXELS}}

# Calculate target dimensions
target_w = {{TARGET_WIDTH}}
target_h = {{TARGET_HEIGHT}}
if target_h > 0 and _height_step > 2:
    target_h = _height(target_h)
{{#ASPECT_SQUARE_PIXELS}}
if target_w <= 0 and target_h <= 0:
    # Squaring the pixels with no target size: keep the height and widen (or
    # narrow) the frame until the picture is the right shape.
    target_h = clip.height
{{/ASPECT_SQUARE_PIXELS}}
_box_w, _box_h = target_w, target_h
{{#MAINTAIN_ASPECT}}
# Maintain aspect ratio - calculate the missing dimension, or fit inside the box
if target_w > 0 and target_h <= 0:
    target_h = _height(target_w / _fit_aspect)
elif target_h > 0 and target_w <= 0:
    target_w = _even(target_h * _fit_aspect)
elif target_w > 0 and target_h > 0:
    # Both specified - fit within bounds while maintaining aspect
    scale = min(target_w / ({{RESIZE_SRC_H}} * _fit_aspect), target_h / {{RESIZE_SRC_H}})
    target_w = _even({{RESIZE_SRC_H}} * _fit_aspect * scale)
    target_h = _height({{RESIZE_SRC_H}} * scale)
{{/MAINTAIN_ASPECT}}

# filter_param_a/b carry the kernel's own tuning: b and c for Bicubic, taps
# for Lanczos. They are ignored by kernels that take neither.
#
# zimg resamples a still-interlaced frame per field, and a 4:2:0 frame whose
# height is 2 mod 4 (720x486) has no whole chroma rows per field: it reads a
# padded copy instead, with the source window set to the real frame (task
# #57). Any other frame is read as it is.
def _resize(src, **window):
{{#GRID_PAD_RESIZE}}
    window.update(src_width=_grid_real_w, src_height=_grid_real_h)
{{/GRID_PAD_RESIZE}}
    return core.resize.{{RESIZE_KERNEL}}(
        src,
        width=target_w,
        height=target_h,
{{#RESIZE_FILTER_A}}
        filter_param_a={{RESIZE_FILTER_A}},
{{/RESIZE_FILTER_A}}
{{#RESIZE_FILTER_B}}
        filter_param_b={{RESIZE_FILTER_B}},
{{/RESIZE_FILTER_B}}
        **window,
    )


clip = _pf.read_padded(clip, _resize, height_step=_pf.CHROMA, label='Resize')

{{#ASPECT_PAD}}
# Pad to Fill: remember the box, so the BORDERS step at the very end can
# letterbox/pillarbox out to it. The bars go on last so that nothing after this
# (grain in particular) touches them. An axis with no target stays as it is.
_aspect_box_w = _even(_box_w) if _box_w > 0 else 0
_aspect_box_h = _height(_box_h) if _box_h > 0 else 0
{{/ASPECT_PAD}}
{{/RESIZE_STANDARD}}
{{/RESIZE}}

# ============================================================================
# BT.601 -> BT.709 (Crop & Resize, app 1.7.0)
# ============================================================================
{{#COLOR_709}}
# An SD source keeps its BT.601 matrix through an upscale unless something
# converts it, and many players and TVs ignore the tag on an HD-sized picture
# and decode it as BT.709 - a 75% green then shows as 161 instead of 191. So
# the samples are converted here, and the worker declares BT.709 on both sides
# of the encoder to match (VideoJob::output_color_metadata, the one decision).
#
# The matrix only: the primaries keep the source's, and so does its tag (see
# ColorMetadata::bt709_converted for the measurement behind that). zimg works
# through 4:4:4 float and the result is dithered back to the clip's own
# format; _FieldBased keeps the chroma resampling per field on a picture that
# is still interlaced.
#
# VapourSynth R78's resizers let a frame's own _Matrix / _Range properties
# override matrix_in_s / range_in_s, so they are removed first: the worker's
# reading of the source's tags is what decides the conversion.
#
# On a still-interlaced 4:2:0 frame whose height is 2 mod 4 that per-field
# conversion has no whole chroma rows, so it runs on a padded copy (task #57).
if clip.format.color_family == vs.YUV:
    clip = core.std.RemoveFrameProps(clip, props=["_Matrix", "_Range", "_ColorRange"])
    clip = _pf.pad_around(clip, lambda c: core.resize.Spline36(
        c,
        format=c.format.id,
        matrix_in_s="{{C709_MATRIX_IN}}",
        matrix_s="709",
        range_in_s="{{C709_RANGE}}",
        range_s="{{C709_RANGE}}",
        dither_type="error_diffusion",
    ), height_step=_pf.CHROMA, field_based_only=True, label='BT.709 conversion')
{{/COLOR_709}}

# ============================================================================
# PASS: FACE RESTORATION
# ============================================================================
# Each face is found (RetinaFace), aligned to the FFHQ template, restored
# (RestoreFormer++, GFPGAN or CodeFormer), masked to the face itself (BiSeNet)
# and blended back at this resolution: after the resize, so an upscale gives the
# restorer more pixels and no later resample softens what it recovered; before
# sharpening and grain. ONNX Runtime comes from the ai-runtime add-on (the AI
# runtime block above) and the models are add-ons; face_restore.py sits beside
# pipe_source.py. Landmarks are smoothed over the detections either side, and
# the faces are merged in the source format, so every pixel outside them is the
# input, bit-exact.
{{#FACE_RESTORE}}
import face_restore as _face_restore
clip = _face_restore.restore_faces(
    clip,
    detector={{FR_DETECTOR}},
    parser={{FR_PARSER}},
    restorer={{FR_RESTORER}},
    model="{{FR_MODEL}}",
    strength={{FR_STRENGTH}},
    fidelity={{FR_FIDELITY}},
    threshold={{FR_THRESHOLD}},
    min_face={{FR_MIN_FACE}},
    max_faces={{FR_MAX_FACES}},
    temporal_radius={{FR_RADIUS}},
    matrix={{FR_MATRIX}},
    color_range="{{FR_RANGE}}",
)
{{/FACE_RESTORE}}

# ============================================================================
# PASS: SHARPEN
# ============================================================================
# Sharpening runs after the resize (issue #109), on the pixels that are actually
# delivered. Sharpened before it, the resampling softens the edges again on a
# downscale and enlarges the sharpening halos on an upscale. It stays ahead of
# the grain, which it would otherwise exaggerate.
{{#SHARPEN}}
{{#PER_FIELD_SHARPEN}}

{{#SHARPEN_LSFMOD}}
# LSFmod - Limited Sharpening with overshoot control
def _sharpen_lsfmod(clip):
    clip = haf.LSFmod(
        clip,
{{#SHARPEN_STRENGTH}}
        strength={{SHARPEN_STRENGTH}},
{{/SHARPEN_STRENGTH}}
{{#SHARPEN_OVERSHOOT}}
        overshoot={{SHARPEN_OVERSHOOT}},
{{/SHARPEN_OVERSHOOT}}
{{#SHARPEN_UNDERSHOOT}}
        undershoot={{SHARPEN_UNDERSHOOT}},
{{/SHARPEN_UNDERSHOOT}}
{{#SHARPEN_SOFT_EDGE}}
        soft={{SHARPEN_SOFT_EDGE}},
{{/SHARPEN_SOFT_EDGE}}
    )
    return clip


# Through run_within() for its frame-size contract: a 4:2:0 frame whose
# height is 2 mod 4 is padded to whole field chroma rows and cropped back
# (task #57).
clip = _pf.run_within(clip, 'havsfunc.LSFmod', _sharpen_lsfmod, label='Sharpen')
{{/SHARPEN_LSFMOD}}

{{#SHARPEN_CAS}}
# CAS - Contrast Adaptive Sharpening
clip = core.cas.CAS(
    clip,
{{#SHARPEN_CAS_SHARPNESS}}
    sharpness={{SHARPEN_CAS_SHARPNESS}},
{{/SHARPEN_CAS_SHARPNESS}}
)
{{/SHARPEN_CAS}}
{{#SHARPEN_AWARPSHARP2}}
# aWarpSharp2 - sharpens by warping pixels toward edges rather than raising
# local contrast, so it produces no halos.
#
# `chroma` and `planes` are deliberately not passed. This VapourSynth port takes
# chroma as 0 or 1 (NOT Avisynth's 0-6, where 4 means "warp chroma with the luma
# mask") and rejects anything else outright, and by default it processes luma
# only — the conventional use as a sharpener. Passing a guessed value here is how
# this block first shipped broken; expose it deliberately, with a test, or leave
# the plugin's own default alone.
clip = core.warp.AWarpSharp2(
    clip,
    thresh={{SHARPEN_WARP_THRESH}},
    blur={{SHARPEN_WARP_BLUR}},
    type={{SHARPEN_WARP_TYPE}},
    depth={{SHARPEN_WARP_DEPTH}},
)
{{/SHARPEN_AWARPSHARP2}}
{{/PER_FIELD_SHARPEN}}
{{/SHARPEN}}

# ============================================================================
# PASS: FILM GRAIN
# ============================================================================
{{#GRAIN}}
{{#GRAIN_ADD}}
# AddGrain - one strength control, and the only one of the two that can grain
# chroma or hold a static pattern.
#
# `var` is a VARIANCE: the noise standard deviation is its square root, so
# var=4 gives sigma=2. It is already expressed in 8-bit units and the plugin
# rescales internally, so it must NOT get the _levels_8bit() treatment used for
# std.Levels and Tweak — doing that would quadruple the grain at 10-bit.
# Verified against the bundle: identical 8-bit-equivalent output at 8/10/12/16
# bit and 4:2:2.
clip = core.grain.Add(
    clip,
    var={{GRAIN_VAR}},
    uvar={{GRAIN_UVAR}},
    hcorr={{GRAIN_CORR}},
    vcorr={{GRAIN_CORR}},
    constant={{GRAIN_CONSTANT}},
)
{{/GRAIN_ADD}}

{{#GRAIN_FACTORY3}}
# GrainFactory3 - three grain layers chosen by luma level, so shadows get more
# grain than highlights. Closer to real film stock than a flat noise field.
#
# Two measured limitations worth knowing: it is LUMA-ONLY (chroma comes back
# bit-identical), and it is ALWAYS animated — havsfunc leaves grain.Add's
# `constant` at its default and exposes no way to reach it. `temp_avg` damps the
# animation but cannot stop it.
clip = haf.GrainFactory3(
    clip,
    g1str={{GRAIN_G1}},
    g2str={{GRAIN_G2}},
    g3str={{GRAIN_G3}},
{{#GRAIN_TEMP_AVG}}
    temp_avg={{GRAIN_TEMP_AVG}},
{{/GRAIN_TEMP_AVG}}
)
{{/GRAIN_FACTORY3}}
{{/GRAIN}}

# ============================================================================
# PASS 11: FRAME RATE CONVERSION
# ============================================================================
{{#FRAME_RATE}}
# Standards conversion, not smoothing. Runs genuinely last of the video passes:
# it resamples the timeline, so anything after it would be working on invented
# frames rather than photographed ones.
#
# FlowFPS rather than BlockFPS deliberately: BlockFPS emits
# floor((n_in-1) * ratio) + 1, off by one in 14 of 35 measured combinations
# from floor(n_in * ratio), which is what FrameMap::Retime computes and the
# progress total and preview index rely on. FlowFPS's own count depends on the
# MVTools version: master emits floor(n_in * ratio), but the v24 release
# (Windows, macOS x64) emits floor((n_in-1) * ratio) + 1 like BlockFPS, so the
# block below sets the length itself rather than trusting either.
#
# mvtools rejects 4:1:1 at Super ("input clip must be GRAY, 420, 422, 440, or
# 444"); the top of the script converts 4:1:1 to 4:2:2 before any pass.
{{#PREVIEW_ONLY}}
# Preview only. A retime's phase depends on where its clip starts, and this
# clip starts at the preview window, not the encode's first frame. Copies of
# the first frame in front move the start back to a point in the encode's
# phase, so the frame shown is generated at the same moment the encode's is
# (ProcessingPipeline::preview_output). The requested frame never reads them.
_fps_pad = {{PREVIEW_RATE_PAD}}
if _fps_pad:
    clip = clip[0] * _fps_pad + clip
{{/PREVIEW_ONLY}}
{{#FRAME_RATE_FLOWFPS}}
_fps_super = core.mv.Super(clip, pel=2)
_fps_bw = core.mv.Analyse(_fps_super, isb=True, blksize={{FPS_BLOCK_SIZE}}, overlap={{FPS_OVERLAP}})
_fps_fw = core.mv.Analyse(_fps_super, isb=False, blksize={{FPS_BLOCK_SIZE}}, overlap={{FPS_OVERLAP}})
from fractions import Fraction as _FpsFraction
_fps_ratio = _FpsFraction({{FPS_TARGET_NUM}}, {{FPS_TARGET_DEN}}) / _FpsFraction(clip.fps_num, clip.fps_den)
_fps_len = len(clip) * _fps_ratio.numerator // _fps_ratio.denominator
clip = core.mv.FlowFPS(
    clip, _fps_super, _fps_bw, _fps_fw,
    num={{FPS_TARGET_NUM}}, den={{FPS_TARGET_DEN}},
    # MVTools' AVX2 upsizer corrupts the heap below 8 block columns (task #69).
    opt=_pf.mvtools_flow_opt(clip.width, {{FPS_BLOCK_SIZE}}, {{FPS_OVERLAP}}),
)
# Exactly floor(n_in * ratio) frames on every MVTools version. v24 is at most
# one short (ratio > 1) or one long (ratio < 1). The missing frame lies past
# the last source frame, where master returns that source frame, so repeat it.
if len(clip) > _fps_len:
    clip = clip[:_fps_len]
elif len(clip) < _fps_len:
    clip = clip + clip[-1] * (_fps_len - len(clip))
{{/FRAME_RATE_FLOWFPS}}
{{#FRAME_RATE_DUPLICATE}}
# No invented pixels — whole frames are repeated or dropped. Visible judder, but
# every frame in the output was photographed. The honest choice for a master.
clip = haf.ChangeFPS(clip, {{FPS_TARGET_NUM}}, {{FPS_TARGET_DEN}})
{{/FRAME_RATE_DUPLICATE}}
{{#FRAME_RATE_RIFE}}
# RIFE 4.26 (ncnn/Vulkan). The plugin is deliberately NOT autoloaded: it lives
# outside the plugin directory and is loaded here, only for a job that asked for
# it, so a machine whose GPU stack cannot run it fails this method alone rather
# than every job. The worker refuses to emit this block unless its probe has
# shown RIFE runs here — called without a usable Vulkan device it segfaults
# instead of raising.
#
# On macOS the plugin finds Vulkan through whatever is already in the process,
# so MoltenVK must be loaded (RTLD_GLOBAL) before the first RIFE call.
_rife_preload = {{RIFE_PRELOAD}}
if _rife_preload:
    import ctypes as _rife_ctypes
    _rife_ctypes.CDLL(_rife_preload, mode=_rife_ctypes.RTLD_GLOBAL)
if not hasattr(core, "rife"):
    core.std.LoadPlugin({{RIFE_PLUGIN}})
from fractions import Fraction as _RifeFraction
# The plugin reduces target/source exactly like this, and an output frame n is a
# copy of source frame n*den/num whenever that division is exact.
_rife_ratio = _RifeFraction({{FPS_TARGET_NUM}}, {{FPS_TARGET_DEN}}) / _RifeFraction(clip.fps_num, clip.fps_den)
_rife_num, _rife_den = _rife_ratio.numerator, _rife_ratio.denominator
# sc=True holds the last frame across a cut instead of blending two shots into
# a ghost frame; it reads _SceneChangeNext, which survives the RGB conversion.
_rife_in = core.misc.SCDetect(clip, threshold=0.1)
if clip.format.color_family == vs.YUV:
    _rife_rgb = core.resize.Bicubic(_rife_in, format=vs.RGBS, {{RIFE_MATRIX_IN_ARGS}}, range_in_s="{{RIFE_RANGE}}")
elif clip.format.color_family == vs.GRAY:
    _rife_rgb = core.std.ShufflePlanes(core.resize.Point(_rife_in, format=vs.GRAYS), [0, 0, 0], vs.RGB)
else:
    _rife_rgb = core.resize.Point(_rife_in, format=vs.RGBS)
_rife_out = core.rife.RIFE(_rife_rgb, model_path={{RIFE_MODEL_DIR}}, fps_num={{FPS_TARGET_NUM}}, fps_den={{FPS_TARGET_DEN}}, sc=True)
# Back to the source format. Rounding, not dither: these frames sit between
# photographed ones, and dither noise that the real frames lack would flicker.
if clip.format.color_family == vs.YUV:
    _rife_out = core.resize.Bicubic(_rife_out, format=clip.format.id, {{RIFE_MATRIX_ARGS}}, range_s="{{RIFE_RANGE}}", dither_type="none")
elif clip.format.color_family == vs.GRAY:
    _rife_out = core.resize.Point(core.std.ShufflePlanes(_rife_out, 0, vs.GRAY), format=clip.format.id, dither_type="none")
else:
    _rife_out = core.resize.Point(_rife_out, format=clip.format.id, dither_type="none")
# Every output frame RIFE merely copies (an exact source position, or the held
# tail) is taken from the untouched source instead, so photographed frames come
# through bit-exact rather than via a 4:2:0 -> RGB -> 4:2:0 chroma round trip.
_rife_src = clip
_rife_tail = len(_rife_out) - _rife_num // _rife_den
def _rife_pick(n):
    if (n * _rife_den) % _rife_num == 0 or n >= _rife_tail:
        k = min(n * _rife_den // _rife_num, len(_rife_src) - 1)
        return _rife_src[k] * (n + 1)
    return _rife_out
clip = core.std.FrameEval(_rife_out, _rife_pick)
{{/FRAME_RATE_RIFE}}
{{/FRAME_RATE}}

# ============================================================================
# CUSTOM VAPOURSYNTH
# ============================================================================
{{#CUSTOM_VS}}
# User-supplied code, on the same footing as Custom FFmpeg Arguments. Placed
# after every built-in pass, so `clip` is the only contract it has to honour.
#
# The hazard here is NOT arbitrary code — this process already loads arbitrary
# plugins. It is the frame count. A snippet calling Trim, SelectEvery or
# Interleave changes the true output length while the declared total stays put,
# which makes the progress bar lie and, worse, makes frame-accurate preview show
# a different frame than its label. Both fail silently. So the length is
# asserted rather than trusted.
_custom_vs_frames_before = len(clip)
# --- user code begins ---
{{CUSTOM_VS_CODE}}
# --- user code ends ---
if not isinstance(clip, vs.VideoNode):
    raise ValueError(
        "Custom VapourSynth: `clip` must still be a VideoNode when your code "
        "finishes. Assign your result back to `clip`."
    )
if len(clip) != _custom_vs_frames_before:
    raise ValueError(
        "Custom VapourSynth: your code changed the frame count from "
        f"{_custom_vs_frames_before} to {len(clip)}. That would desynchronise "
        "the progress total and make the preview show a different frame than "
        "its label, so it is refused rather than allowed to fail silently. "
        "Use the Trim controls instead."
    )
{{/CUSTOM_VS}}

# ============================================================================
# OUTPUT FORMAT CONVERSION
# ============================================================================
{{#GRID_PAD_TO}}
# A picture off a chroma grid on its way out (task #97, VideoJob::grid_output):
# the source's, padded by pipe_source, or the output format's or the encoder's
# (a 63x33 picture as 4:2:0, or into an encoder that takes only even sizes).
# The clip is padded here to every grid it must sit on, repeating its last
# column / row, so the conversion below runs on a size it accepts; the
# encoder's crop takes it back to {{GRID_ENCODED_W}}x{{GRID_ENCODED_H}}. The sizes are the worker's,
# so a clip of any other size raises rather than being cropped wrong.
if (clip.width, clip.height) != ({{GRID_IN_W}}, {{GRID_IN_H}}):
    raise vs.Error('VapourBox: the picture is %dx%d where the worker expected {{GRID_IN_W}}x{{GRID_IN_H}} '
                   '(VideoJob::grid_output, task #97)' % (clip.width, clip.height))
clip = _pf.pad_to(clip, {{GRID_SCRIPT_W}}, {{GRID_SCRIPT_H}}, fields={{GRID_PAD_FIELDS}}, label='Chroma grid')
{{/GRID_PAD_TO}}
{{#CHROMA_CONVERT}}
# Convert to the requested output colour format.
#
# dither_type matters here and nowhere else in this block: resize defaults to
# "none", i.e. plain rounding, and this is where a 10- or 12-bit source is
# reduced to 8 bits (choosing 4:2:0 to get a widely-playable file is the usual
# reason to be here). Rounding a shallow gradient to 8 bits without dithering
# bands it — visible on skies and fades that the source held smoothly. Every
# other depth conversion in this template already asks for error diffusion. It
# is a no-op when the target is not shallower than the source, so the 8-bit and
# the 10-bit paths are unaffected.
#
# A still-interlaced frame is converted per field (zimg honours _FieldBased),
# and a 4:2:0 side whose height is 2 mod 4 has no whole chroma rows per field:
# a 486-line 4:2:2 D1 capture going out as 4:2:0 (or AV1) refused here. So the
# conversion runs on a frame padded to whole field chroma rows of the more
# subsampled of the two formats, and is cropped back (task #57); a frame that
# already fits gets no padding.
target_format = {{CHROMA_FORMAT}}
if clip.format.id != target_format:
    _cc_step = 2 << max(clip.format.subsampling_h, core.get_video_format(target_format).subsampling_h)
    clip = _pf.pad_around(
        clip, lambda c: core.resize.Bicubic(c, format=target_format, dither_type="error_diffusion"),
        height_step=_cc_step, field_based_only=True, label='Color Format')
{{/CHROMA_CONVERT}}
{{#DEPTH_RESTORE}}
# Color Format "original" is the source's format, depth included (task #56). A
# pass can change the depth on the way -- Deband's output_depth is the depth the
# passes after it work at, 16 by default -- so it is brought back here, dithered
# like the conversion above. Depth only: a pass that adds colour to a grey source
# (Colourisation) keeps it. A no-op when nothing changed the depth.
#
# Padded like the conversion above (task #87): error diffusion runs per field,
# so the flag stays, and zimg refuses a field-flagged 4:2:0 frame 2 mod 4 high
# (720x486) with "Resize error 1027", even for a depth change.
if (clip.format.bits_per_sample, clip.format.sample_type) != (_source_format.bits_per_sample, _source_format.sample_type):
    _restore_format = clip.format.replace(
        bits_per_sample=_source_format.bits_per_sample,
        sample_type=_source_format.sample_type).id
    clip = _pf.pad_around(
        clip, lambda c: core.resize.Bicubic(c, format=_restore_format, dither_type="error_diffusion"),
        height_step=2 << clip.format.subsampling_h, field_based_only=True, label='Color Format')
{{/DEPTH_RESTORE}}

# ============================================================================
# BORDERS (issue #86)
#
# Letterbox/pillarbox bars: Pad to Fill's box from the resize step, then Add
# Borders' fixed canvas. Deliberately the very last step — after grain (which
# would put noise on the bars), after custom code, and after the output format
# conversion, so the bars are exact values in the format actually encoded
# rather than resampled along with the picture. Identical in both templates.
# ============================================================================
{{#BORDERS}}
def _border_color(c):
    # The fill is chosen as RGB and converted into the clip's own format by the
    # same resizer as everything else, so bit depth, range and matrix all come
    # out right from one path. AddBorders' own default is luma 0: below video
    # black on a limited-range clip, which legalisers and authoring tools flag.
    fmt = c.format
    swatch = core.std.BlankClip(
        width=4 << fmt.subsampling_w,
        height=4 << fmt.subsampling_h,
        format=vs.RGB24,
        color=list({{BORDER_RGB}}),
        length=1,
    )
    if fmt.color_family == vs.RGB:
        swatch = core.resize.Point(swatch, format=fmt.id)
    else:
        swatch = core.resize.Point(swatch, format=fmt.id, {{BORDER_MATRIX_ARGS}}, range_s="{{BORDER_RANGE}}")
    frame = swatch.get_frame(0)
    return [frame[p][0, 0] for p in range(fmt.num_planes)]


def _pad_to(c, canvas_w, canvas_h):
    pad_w = canvas_w - c.width
    pad_h = canvas_h - c.height
    if pad_w < 0 or pad_h < 0:
        raise vs.Error(
            f"Add Borders: the picture is {c.width}x{c.height} after cropping "
            f"and resizing, larger than the {canvas_w}x{canvas_h} canvas. Crop "
            "more, resize smaller, or make the canvas bigger."
        )
    if pad_w == 0 and pad_h == 0:
        return c
    fmt = c.format
    step_w = 1 << fmt.subsampling_w
    step_h = 1 << fmt.subsampling_h
    if pad_w % step_w or pad_h % step_h:
        raise vs.Error(
            f"Add Borders: a {canvas_w}x{canvas_h} canvas cannot hold this "
            f"{fmt.name} picture - the canvas must be a multiple of "
            f"{step_w}x{step_h} for its chroma."
        )
    # Centred, each offset on the chroma grid. A still-interlaced picture also
    # moves down by a whole number of field pairs (of luma and of chroma rows),
    # or its fields swap over.
    align_h = step_h * {{BORDER_FIELD_ALIGN}}
    left = (pad_w // 2) // step_w * step_w
    top = (pad_h // 2) // align_h * align_h
    return core.std.AddBorders(
        c,
        left=left,
        right=pad_w - left,
        top=top,
        bottom=pad_h - top,
        color=_border_color(c),
    )


{{#BORDER_ASPECT_BOX}}
# Pad to Fill: out to the resize target, never smaller than the picture.
clip = _pad_to(clip, max(_aspect_box_w, clip.width), max(_aspect_box_h, clip.height))
{{/BORDER_ASPECT_BOX}}
{{#BORDER_CANVAS}}
# Add Borders: a fixed canvas, the picture centred and never rescaled. An axis
# given as -1 stays at the picture's own size.
_canvas_w = {{PAD_WIDTH}}
_canvas_h = {{PAD_HEIGHT}}
clip = _pad_to(clip, _canvas_w if _canvas_w > 0 else clip.width, _canvas_h if _canvas_h > 0 else clip.height)
{{/BORDER_CANVAS}}
{{/BORDERS}}

{{#PREVIEW_CLIP}}
# ============================================================================
# TIMED PREVIEW (task #169)
#
# The app's Preview button encodes a few seconds through this script for its
# player window, which shows Original, Split and Processed. Two separate
# streams would drift apart in Split, so one frame carries both: the original
# on the left, the processed picture on the right, each the processed frame's
# size. The processed pixels are untouched (this is the one block after
# BORDERS, and only stacks); the original is fitted into its half at its own
# display aspect, black bars around it, converted to the delivered format and
# colour space. The player reads the whole frame's aspect and halves it.
# ============================================================================
def _pc_composite(proc, src):
    # Output frame k shows source frame k * den // num, where num / den is
    # the pipeline's output frames per source frame (rate_ratio).
    num, den = {{PREVIEW_CLIP_RATE_NUM}}, {{PREVIEW_CLIP_RATE_DEN}}
    last = src.num_frames - 1
    if num == den:
        orig = src
    elif num % den == 0:
        orig = core.std.Interleave([src] * (num // den))
    else:
        def _pick(n):
            return src[min(last, n * den // num)] * (n + 1)
        orig = core.std.FrameEval(core.std.BlankClip(src, length=proc.num_frames), _pick)
    if orig.num_frames < proc.num_frames:
        orig = orig + orig[-1] * (proc.num_frames - orig.num_frames)
    orig = orig[:proc.num_frames]

    # The box the original fits in is the processed frame. Its pixel aspect
    # is the one the encoder stamps; the source's is the source's own.
    out_sar = {{PREVIEW_CLIP_OUT_SAR}}
    src_dar = src.width * {{PREVIEW_CLIP_SOURCE_SAR}} / src.height
    fmt = proc.format
    step_w = 1 << fmt.subsampling_w
    step_h = 2 << fmt.subsampling_h
    if src_dar * proc.height >= proc.width * out_sar:
        w = proc.width
        h = proc.width * out_sar / src_dar
    else:
        h = proc.height
        w = proc.height * src_dar / out_sar
    w = min(proc.width, max(step_w, int(round(w / step_w)) * step_w))
    h = min(proc.height, max(step_h, int(round(h / step_h)) * step_h))

    # R78's resizers let _Matrix / _Range override the arguments.
    orig = core.std.RemoveFrameProps(orig, props=["_Matrix", "_Range", "_ColorRange"])
    # A field-flagged 4:2:0 source 2 mod 4 rows tall (720x486) is read from a
    # padded copy: zimg refuses to resize it as it is (task #57).
    orig = _pf.read_padded(orig, lambda c, **window: core.resize.Spline36(
        c, w, h, format=fmt.id, {{PREVIEW_CLIP_MATRIX_ARGS}}dither_type="error_diffusion",
        **window), height_step=_pf.CHROMA, label='Timed preview')

    pad_w, pad_h = proc.width - w, proc.height - h
    if pad_w or pad_h:
        if fmt.color_family == vs.YUV:
            mid = 1 << (fmt.bits_per_sample - 1)
            black = [0 if {{PREVIEW_CLIP_FULL_RANGE}} else 16 << (fmt.bits_per_sample - 8), mid, mid]
        else:
            black = [0] * fmt.num_planes
        left = (pad_w // 2) // step_w * step_w
        top = (pad_h // 2) // step_h * step_h
        orig = core.std.AddBorders(orig, left=left, right=pad_w - left, top=top,
                                   bottom=pad_h - top, color=black)
    orig = core.std.AssumeFPS(orig, src=proc)
    # The composite carries the processed frame's properties.
    orig = core.std.CopyFrameProps(orig, proc)
    return core.std.StackHorizontal([orig, proc])


clip = _pc_composite(clip, _pc_source)
{{/PREVIEW_CLIP}}

# ============================================================================
# OUTPUT
# ============================================================================
{{#PREVIEW_ONLY}}
# Preview: select the exact target frame. The worker decodes a window of
# source frames around the requested frame and passes the deterministic output
# index it maps to (after any frame-rate change such as QTGMC double-rate).
# Clamp defensively in case the decode came up short.
# A decimation's two candidates, without and with a frame dropped at or
# before the target, are picked between in the graph (_preview_decimate_pick).
_keep, _after_drop = [max(0, min(_i, clip.num_frames - 1))
                      for _i in ({{PREVIEW_OUTPUT_INDEX}}, {{PREVIEW_OUTPUT_INDEX_AFTER_DROP}})]
clip = _preview_decimate_pick(clip, _keep, _after_drop)
{{/PREVIEW_ONLY}}
# The pipe reader keeps every frame an output frame still in flight can ask
# for again (task #120): vspipe runs ahead of a late output frame without
# bound, and VapourSynth's cache drops a served frame before that output's own
# requests reach it. Always the last node: the reader counts from the moment
# vspipe requests a frame of it.
import pipe_source as _pipe_source
clip = _pipe_source.track_output(clip)
clip.set_output()
