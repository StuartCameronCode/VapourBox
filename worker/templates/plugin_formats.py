"""The format limits of the plugins the script template calls, and the one
way the template runs a plugin outside them (task #48).

A plugin that refuses part of what a pass can be handed -- {4:2:0, 4:2:2,
4:4:4} x {8, 10, 12, 16} bits x {progressive, field-flagged}, at any mod-2
size -- has a Contract here, and the template calls it through run_within():

    clip = _pf.run_within(clip, 'dedot.Dedot', _dedot, label='Dedot')

Each limit is measured, not remembered: Scripts/probe-plugin-formats.py runs
every plugin call in the template against the deps bundle at every format
and writes Tests/TestResources/plugin_format_table.json. Change a Contract
only together with that table; app/test/plugin_format_contracts_test.dart
fails when they disagree, when the bundle stops agreeing with the table, and
worker/tests/filter_integration_test.rs (test_252) when a limited plugin is
called anywhere but inside a run_within() function.

The recurring mistake this replaces (tasks #34 and #37): running a plugin on
a low-depth copy and up-converting its whole result quantised every sample of
a deeper source, though the plugin changed a fraction of them. run_within()
adds only the plugin's change (delta_only, the default), so every sample it
leaves alone stays bit-exact.
"""
import math
from collections import namedtuple

import vapoursynth as vs

import expr_backend

core = vs.core

# A frame-size step meaning "that axis of the chroma plane even": 2 <<
# subsampling of the clip (4 luma samples on a subsampled axis, else 2). A
# 4:2:0 frame whose height is 2 mod 4 has an odd number of chroma rows, so it
# cannot be split into fields (SeparateFields) or resampled per field (zimg,
# "Resize error 1027"), which a field-flagged clip asks of every resize, even a
# depth change (task #57). Width 2 mod 4 is the same on the other axis (#56).
CHROMA = 'chroma'

# depths / subsampling: what the plugin accepts, within the reachable set.
# min_width / min_height: the smallest frame it accepts (0: no limit found).
# width_step / height_step: the frame must be a whole number of these (luma
# samples, or CHROMA); run_within() pads to them with pad_around().
# field_based_only: the plugin refuses that size only on a field-flagged
# frame, so only those frames are padded (pad_around's field_based_only).
Contract = namedtuple('Contract',
                      'depths subsampling min_width min_height width_step height_step field_based_only')
Contract.__new__.__defaults__ = (('420', '422', '444'), 0, 0, 1, 1, False)
ALL_DEPTHS = (8, 10, 12, 16)

CONTRACTS = {
    # Bifrost v4.0 (task #60) runs at every depth, with its thresholds in 8-bit
    # units, so this contract converts nothing. v4.0 starts chroma from
    # altclip, so the strip past the last whole 4x4 block is defined and needs
    # no padding (v3.0 left it uninitialised, task #56 F6, which padded to
    # whole blocks). One refusal stays: with interlaced=True it splits fields
    # itself, whatever _FieldBased says, so a 4:2:0 frame 2 mod 4 high
    # (720x486) is padded to whole field chroma rows (task #57).
    'bifrost.Bifrost': Contract(depths=ALL_DEPTHS, height_step=CHROMA),
    'dedot.Dedot': Contract(depths=(8,)),
    'descratch.DeScratch': Contract(depths=(8,)),
    'havsfunc.LUTDeCrawl': Contract(depths=(8, 10)),
    # LUTDeRainbow resizes its luma to the chroma plane's size (66 -> 33 rows
    # at 96x66 4:2:0), per field on a field-flagged clip, and zimg leaves the
    # last row of such an odd-height output unwritten, raising nothing: the
    # mask's bottom row was garbage, different from run to run (task #87).
    # So a field-flagged 4:2:0 frame 2 mod 4 high (720x486) is padded to
    # whole field chroma rows; nothing refuses it, so the probe has no row.
    'havsfunc.LUTDeRainbow': Contract(depths=(8, 10), height_step=CHROMA, field_based_only=True),
    # zsmooth's Cnr4 does the same inside the plugin (task #158): it scales
    # its luma to the chroma size with resize.Bilinear, per field on a
    # field-flagged clip, so at 96x66 4:2:0 the 33rd luma row is never
    # written. Cnr4 then looks each luma difference up in a 256-entry table
    # (the difference >> (depth - 8), unchecked in its release build), so
    # at 10 or 12 bits a garbage row indexes up to 16 KB past the table:
    # the output changed with the allocator's fill, and on Windows vspipe
    # died with 0xC0000005 whenever the read crossed into an unmapped page
    # (the nightly format sweep, AMD Zen 3 runners with the v2 bundle).
    # Same treatment as LUTDeRainbow (the probe finds no cell it refuses:
    # the fault raises nothing). zsmooth's CCD scales its luma the same way
    # and reads the same row (its output changed in 1 run in 12 at 96x66
    # 10-bit; it looks nothing up by it, so no crash): the same contract.
    'zsmooth.Cnr4': Contract(depths=ALL_DEPTHS, height_step=CHROMA, field_based_only=True),
    'zsmooth.CCD': Contract(depths=ALL_DEPTHS, height_step=CHROMA, field_based_only=True),
    # Whole field chroma rows (task #57): a 4:2:0 frame whose height is 2 mod
    # 4 (720x486) has an odd number of chroma rows. QTGMC and MCTD split it
    # into fields (SeparateFields) whatever the flag; the rest resample a
    # field-flagged copy (zimg's "Resize error 1027") and refuse only that
    # (field_based_only), so it is padded to whole field chroma rows and
    # cropped back. Whole chroma columns (task #56): at a 4:2:x
    # width 2 mod 4, MCTD's pad-and-crop crops an odd chroma offset ("cropped
    # area needs to have mod 2 width offset", F1), and QTGMC with SrchClipPP 1
    # (Super / Ultra Fast) halves the frame to an odd chroma width for its
    # motion search ("image dimensions must be divisible by subsampling
    # factor", F2). QTGMC's other SrchClipPP values resample the whole frame
    # at a size that follows the width, so padding would move every column
    # (up to 5 levels inside the frame at 854x480): they keep the width.
    'dctf.DCTFilter': Contract(depths=ALL_DEPTHS, height_step=CHROMA, field_based_only=True),
    'deblock.Deblock': Contract(depths=ALL_DEPTHS, height_step=CHROMA, field_based_only=True),
    'havsfunc.Deblock_QED': Contract(depths=ALL_DEPTHS, height_step=CHROMA, field_based_only=True),
    'havsfunc.FixChromaBleedingMod': Contract(depths=ALL_DEPTHS, height_step=CHROMA, field_based_only=True),
    'havsfunc.LSFmod': Contract(depths=ALL_DEPTHS, height_step=CHROMA, field_based_only=True),
    # znedi3 (x86) refuses a plane with an odd number of rows unless it doubles
    # the height (dh=True), when the graph is built, whatever _FieldBased says:
    # a 4:2:0 frame 2 mod 4 high (720x486) has 243 chroma rows (task #81).
    # dubhater's nnedi3 (arm64) takes it, but the frame is padded on every
    # platform so both run one graph. The template's _nnedi3() runs every call
    # without dh through this contract; havsfunc's daa calls its own nnedi3,
    # so it has a contract of its own. Not field_based_only: an unflagged frame
    # is refused the same.
    'nnedi3.nnedi3': Contract(depths=ALL_DEPTHS, height_step=CHROMA),
    'havsfunc.daa': Contract(depths=ALL_DEPTHS, height_step=CHROMA),
    'havsfunc.MCTemporalDenoise': Contract(depths=ALL_DEPTHS, width_step=CHROMA, height_step=CHROMA),
    'havsfunc.QTGMC': Contract(depths=ALL_DEPTHS, height_step=CHROMA),
    'havsfunc.QTGMC[SrchClipPP=1]': Contract(depths=ALL_DEPTHS, width_step=CHROMA, height_step=CHROMA),
    'sangnom.SangNom': Contract(depths=ALL_DEPTHS, height_step=CHROMA, field_based_only=True),
    'temporaldegrain2.TemporalDegrain2': Contract(depths=ALL_DEPTHS, height_step=CHROMA, field_based_only=True),
}

# Calls whose measured limits are met another way, so they need no
# run_within(): the reason is the evidence a reviewer checks.
HANDLED = {
    'vivtc.VFM': '8-bit only. The match decisions are made on an 8-bit copy and '
                 'the pixels come from clip2, the source (IVTC block)',
    'descratch.DeScratch': 'beyond its 8-bit contract, the plugin alone refuses '
                           'field-flagged 4:2:0 at most heights (its internal blur '
                           'resizes per field); the pass never hands it one: 4:2:0 '
                           'luma runs on a 4:2:2 carrier (#29), measured as pass.DeScratch',
    'pass.DeScratch': 'the DeScratch pass as the template runs it at 8-bit: '
                      'field-flagged 4:2:0 luma runs on a 4:2:2 carrier (#29)',
    'havsfunc.QTGMC[InputType=2]': "8-bit only: MVTools' Mask (QTGMC's ProgSADMask, "
                                   'InputType 2/3 at Placebo..Medium) refuses a deeper clip; '
                                   'the pass runs that Mask on an 8-bit stand-in with ml '
                                   'scaled (havsfunc_mask_any_depth, task #89), measured as '
                                   'pass.QTGMC[InputType=2]',
    'pass.QTGMC[InputType=2]': 'QTGMC InputType 2 as the Deinterlace pass runs it: '
                               "havsfunc's Mask through havsfunc_mask_any_depth (#89)",
}

# Refusals the probe measured that no pass handles yet, each with the task
# that will. A user can hit these; the job fails with the plugin's own error.
# Remove an entry with its fix and re-run the probe on that call.
KNOWN = {}

# MVTools' Compensate, Degrain and BlockFPS pick each block row's overlap
# window with ((by + nBlkY - 3) / (nBlkY - 2)) * 3: an integer division by zero
# when the analysed picture is exactly two block rows tall,
# (H - overlap) // (blksize - overlap) == 2. On x86 that is SIGFPE (vspipe dies
# with no Python error); on arm64 the division returns 0 and the bottom block
# row is blended with the top row's window, up to 106 levels off with no error.
# One block row (or one block column) is wrong on every CPU: the only block
# gets the bottom (right) edge's window, up to 127 levels off (task #56 F9,
# docs/reports/task-56-format-sweep-findings). Two rows means
# 2b - o <= H < 3b - 2o and one column W < 2b - o; with blocks up to 32 (the
# most any pass offers) and overlap at least 2, a picture of at least 94 rows
# and 62 columns is safe. Every MVTools caller with an overlap runs through
# mvtools_blocks() (test_256), which pads a smaller picture to these sizes and
# crops back. A real source is never that small, so no real job gets a node
# from it.
MVTOOLS_MIN_ROWS = 96
MVTOOLS_MIN_COLS = 64

# MVTools' AVX2 vector and mask upsizer (SimpleResize_AVX2.cpp, in master and
# v24 alike) resizes each row 8 int16 samples (4 uint8) at a time and does the
# row's tail as one more step ending at src_width, the number of block
# columns. With fewer block columns than that step, the tail starts before its
# malloc'd row buffer and overwrites malloc's chunk header: heap corruption,
# SIGSEGV or SIGABRT in free() on every x86 CPU with AVX2 (Flow, FlowInter,
# FlowFPS at 64x48 with 16/8 blocks; QCIF at 32/8; task #69,
# docs/reports/task-69-mvtools-flow-avx2). opt=False selects the C upsizer --
# what arm64 and a CPU without AVX2 run -- which stays inside its buffers at
# any size. Every Flow* call passes opt=mvtools_flow_opt(...) (test_260).
MVTOOLS_RESIZE_MIN_BLOCKS = 8

# havsfunc's QTGMC makes one call through MVTools' Mask itself, which no opt=
# can reach: mv.Mask(srchClip, bVec1, kind=1, ml=ProgSADMask) when InputType
# is 2 or 3 and ProgSADMask > 0 (its default at Placebo..Medium; neither it nor
# ShutterBlur, whose FlowBlur and kind=0 Mask go the same way, is exposed).
# Mask has two faults of its own (task #79, docs/reports/task-79-qtgmc-mask-avx2):
# - It builds its mask at Analyse's nBlkX = (W - o) // (b - o), not grown to
#   the edge, and upsizes it with the 8-bit AVX2 tail (4 samples), so below 4
#   block columns it writes before its row buffer on every x86 CPU with AVX2
#   (64x96 at 32/16: nBlkX 3, 1 byte before a 5-byte block).
# - It fills the rows under the block grid (from nHeightB = nBlkY (b - o) + o)
#   with one vsh::bitblt from the row above, in the same frame. When the row
#   is as wide as its stride, bitblt makes that one memcpy over overlapping
#   memory, and every row after the first gets what the rows below held
#   (uninitialised memory on Linux; 12 of 16 rows wrong at 128x96 and 32/8 on
#   macOS arm64, 7 of 8 at 1920x1080 and 32/16). Every CPU.
# mvtools_mask_cols() is the width the Deinterlace pass pads QTGMC's input to
# through mvtools_blocks(min_cols=...) when the Mask runs: at least 4 block
# columns, and, when the grid stops short of the bottom, a width that is not a
# multiple of 32 bytes (no VapourSynth stride alignment divides it, so the
# copy goes row by row).
# Mask is also 8-bit only (task #89): havsfunc_mask_any_depth() runs it on an
# 8-bit stand-in at every depth, so its rows are always 1 byte a sample and
# the 32-byte stride rule above is exact for a 10-16-bit job too.
MVTOOLS_MASK_MIN_BLOCKS = 4
MVTOOLS_MASK_STRIDE_STEP = 32

_SS = {'420': (1, 1), '422': (1, 0), '444': (0, 0)}

_akarin_expr = getattr(expr_backend.akarin(core), 'Expr', None)


def _expr(clips, expr, **kwargs):
    """The template's _expr(): akarin's JIT where bundled (test_93)."""
    if _akarin_expr is not None:
        return _akarin_expr(clips, expr, **kwargs)
    return core.std.Expr(clips, expr, **kwargs)


def _subsampling_name(fmt):
    for name, wh in _SS.items():
        if (fmt.subsampling_w, fmt.subsampling_h) == wh:
            return name
    return '%d%d' % (fmt.subsampling_w, fmt.subsampling_h)


def work_format(fmt, contract):
    """The format run_within() runs the plugin at, for a clip in [fmt]:
    [fmt] itself when the contract accepts it; otherwise the smallest accepted
    depth at or above the clip's (else the largest below), and the accepted
    subsampling closest to the clip's that loses no chroma."""
    bits = fmt.bits_per_sample
    if bits not in contract.depths:
        above = [d for d in contract.depths if d >= bits]
        bits = min(above) if above else max(contract.depths)
    sw, sh = fmt.subsampling_w, fmt.subsampling_h
    if fmt.color_family == vs.YUV and _subsampling_name(fmt) not in contract.subsampling:
        fits = [_SS[s] for s in contract.subsampling if _SS[s][0] <= sw and _SS[s][1] <= sh]
        if not fits:
            raise vs.Error('no accepted subsampling holds %s' % fmt.name)
        sw, sh = max(fits, key=lambda wh: wh[0] + wh[1])
    return fmt.replace(bits_per_sample=bits, sample_type=vs.INTEGER,
                       subsampling_w=sw, subsampling_h=sh)


def _step(step, sub):
    """A step in luma samples: CHROMA is 2 << the axis's subsampling."""
    if step == CHROMA:
        return 2 << sub
    return int(step)


def _pad_rows(plane, rows):
    """[plane] with [rows] more rows, repeating with period 2: new row h is
    row h-2, h+1 is h-1, and so on. On a field-flagged clip that is each
    field's own last row; on a progressive one, a near-edge repeat. So the
    padding needs no _FieldBased, which is not known while the script is
    built (reading frame 0 would pull it through pipe_source)."""
    if rows <= 0:
        return plane
    if plane.height < 2:
        tail = [plane] * rows
    else:
        last2 = core.std.Crop(plane, top=plane.height - 2)
        tail = [last2] * (rows // 2)
        if rows % 2:
            tail.append(core.std.Crop(plane, top=plane.height - 2, bottom=1))
    return core.std.StackVertical([plane] + tail)


def _pad_cols(plane, cols):
    """[plane] with [cols] more columns, each a copy of the last."""
    if cols <= 0:
        return plane
    last = core.std.Crop(plane, left=plane.width - 1)
    return core.std.StackHorizontal([plane] + [last] * cols)


def _padding(clip, width_step, height_step, label, min_rows=0, min_cols=0):
    """(padded clip, columns added, rows added) for pad_around() / read_padded()."""
    fmt = clip.format
    sw = fmt.subsampling_w if fmt.color_family == vs.YUV else 0
    sh = fmt.subsampling_h if fmt.color_family == vs.YUV else 0
    ws, hs = _step(width_step, sw), _step(height_step, sh)
    pw = -clip.width % ws
    ph = -clip.height % hs
    if clip.height + ph < min_rows:
        short = min_rows - (clip.height + ph)
        ph += -(-short // hs) * hs
    if clip.width + pw < min_cols:
        short = min_cols - (clip.width + pw)
        pw += -(-short // ws) * ws
    if pw == 0 and ph == 0:
        return clip, 0, 0
    if pw % (1 << sw) or ph % (1 << sh):
        raise vs.Error('%s: pad_around can only pad whole chroma samples (%dx%d %s by %dx%d)'
                       % (label or 'pad_around', clip.width, clip.height, fmt.name, pw, ph))
    planes = []
    for i in range(fmt.num_planes):
        plane = core.std.ShufflePlanes(clip, i, vs.GRAY)
        xs, ys = (sw, sh) if i else (0, 0)
        planes.append(_pad_rows(_pad_cols(plane, pw >> xs), ph >> ys))
    if fmt.num_planes == 1:
        out = planes[0]
    else:
        out = core.std.ShufflePlanes(planes, [0, 0, 0], fmt.color_family)
    return core.std.CopyFrameProps(out, clip), pw, ph


def pad_to(clip, width, height, *, fields=False, label=None):
    """[clip] padded right and bottom to [width] x [height], repeating its
    last column and its last row (each field's own last row with [fields],
    as _pad_rows does), built per plane like pad_around() (task #97: a
    picture off a chroma grid on its way out, which the encoder crops back).
    The pad must be whole chroma samples of the clip's format. A clip
    already that size is returned as it is."""
    pw, ph = width - clip.width, height - clip.height
    if pw < 0 or ph < 0:
        raise vs.Error('%s: pad_to can only grow a %dx%d frame, not to %dx%d'
                       % (label or 'pad_to', clip.width, clip.height, width, height))
    if pw == 0 and ph == 0:
        return clip
    fmt = clip.format
    sw = fmt.subsampling_w if fmt.color_family == vs.YUV else 0
    sh = fmt.subsampling_h if fmt.color_family == vs.YUV else 0
    if pw % (1 << sw) or ph % (1 << sh) or clip.width % (1 << sw) or clip.height % (1 << sh):
        raise vs.Error('%s: pad_to can only pad whole chroma samples (%dx%d %s to %dx%d)'
                       % (label or 'pad_to', clip.width, clip.height, fmt.name, width, height))

    def rows(plane, n):
        if fields or n <= 0:
            return _pad_rows(plane, n)
        last = core.std.Crop(plane, top=plane.height - 1)
        return core.std.StackVertical([plane] + [last] * n)

    planes = []
    for i in range(fmt.num_planes):
        plane = core.std.ShufflePlanes(clip, i, vs.GRAY)
        xs, ys = (sw, sh) if i else (0, 0)
        planes.append(rows(_pad_cols(plane, pw >> xs), ph >> ys))
    if fmt.num_planes == 1:
        out = planes[0]
    else:
        out = core.std.ShufflePlanes(planes, [0, 0, 0], fmt.color_family)
    return core.std.CopyFrameProps(out, clip)


def by_field_flag(flag_src, flagged, plain):
    """Per frame, [flagged] where [flag_src]'s frame has _FieldBased 1 or 2,
    else [plain]. Only the chosen clip's frame is requested, so [plain] may
    be a graph that would refuse a field-flagged frame. Both must have the
    same length, size and format."""
    return core.std.FrameEval(plain, lambda n, f: flagged if f.props.get('_FieldBased', 0) else plain,
                              prop_src=flag_src)


def pad_around(clip, fn, *, width_step=1, height_step=1, field_based_only=False,
               min_rows=0, min_cols=0, label=None):
    """fn(clip) on a copy padded right and bottom to whole [width_step] x
    [height_step] (luma samples, or CHROMA), cropped back by the same amount.

    - When the clip already fits, this is fn(clip): no node is added, so every
      size that works today keeps its script output byte for byte.
    - The pad is built per plane as GRAY clips (std.Crop / Stack*), never a
      resize: a resize of the odd chroma geometry is what refuses (task #57).
    - Columns repeat the last column; rows repeat with period 2 (_pad_rows),
      right for a field-flagged clip and a progressive one alike.
    - field_based_only: for an fn that refuses the size only on a
      field-flagged frame (a zimg resize; most plugins that refuse 720x486),
      only such frames take the padded path, chosen per frame by _FieldBased
      (by_field_flag); a progressive frame gets fn(clip) as before, so its
      output does not move. (LSFmod, for one, supersamples at a size that
      follows the height: padding a frame changes all of it.)
    - min_rows / min_cols: also pad until the frame has at least this many
      rows / columns (mvtools_blocks()), keeping whole steps.
    - fn may retime (QTGMC doubles the frame count) but must keep the frame
      size; anything else raises, naming [label]. With field_based_only it
      must keep the frame count too."""
    work, pw, ph = _padding(clip, width_step, height_step, label, min_rows, min_cols)
    if work is clip:
        return fn(clip)
    out = fn(work)
    if (out.width, out.height) != (work.width, work.height):
        raise vs.Error('%s: pad_around needs fn to keep the frame size (%dx%d in, %dx%d out)'
                       % (label or 'pad_around', work.width, work.height, out.width, out.height))
    out = core.std.Crop(out, right=pw, bottom=ph)
    if not field_based_only:
        return out
    try:
        plain = fn(clip)
    except vs.Error:
        return out  # refused unflagged too, while the graph was built
    return by_field_flag(clip, out, plain)


def read_padded(clip, fn, *, width_step=1, height_step=1, label=None):
    """fn(src, **window) for a call that changes the frame size (a resize),
    which pad_around() cannot crop back. A field-flagged frame that does not
    fit the steps is read from a padded copy with src_width / src_height set
    to the real frame; every other frame is fn(clip) as before."""
    work, pw, ph = _padding(clip, width_step, height_step, label)
    if work is clip:
        return fn(clip)
    window = {}
    if pw:
        window['src_width'] = clip.width
    if ph:
        window['src_height'] = clip.height
    return by_field_flag(clip, fn(work, **window), fn(clip))


def run_within(clip, plugin, fn, *, delta_only=True, label=None):
    """fn(work), where work is [clip] in a format and size [plugin] accepts
    (CONTRACTS[plugin]), brought back to [clip]'s format and size.

    - The frame is first padded to the contract's width_step / height_step
      (pad_around; only field-flagged frames when field_based_only), and,
      when the subsampling must change, to whole field chroma rows: that
      conversion resamples chroma per field, which zimg refuses for a
      field-flagged 4:2:0 clip whose height is 2 mod 4 (and only a
      field-flagged one). Padding is outside the conversion, and a clip that
      already fits gets no padding node. A depth change alone pads nothing
      (see _change), so the plugin sees the real frame, as it does at its
      native depth (task #87: DeScratch's blur clamp follows the height).
    - A clip the plugin already accepts is handed to fn unchanged and fn's
      result returned as it is: no node is added.
    - Otherwise the work copy is converted with zimg: Bilinear down and Point
      back for a depth change alone, Bicubic both ways, per field on a
      field-flagged clip, when the subsampling changes too.
    - delta_only (the default): the result is clip + back(fn(work)) -
      back(work), so every sample fn left alone is the source's, bit for
      bit, and a changed one keeps the source's low bits. fn must keep the
      frame count, size and format.
    - delta_only=False: back(fn(work)), for an fn that retimes.
    - A frame smaller than the contract's minimum raises, naming the pass
      ([label]), the plugin and both sizes, rather than failing inside the
      plugin."""
    contract = CONTRACTS.get(plugin)
    if contract is None:
        raise vs.Error('run_within: %s has no contract in plugin_formats.CONTRACTS' % plugin)
    name = label or plugin
    if clip.width < contract.min_width or clip.height < contract.min_height:
        raise vs.Error('%s: %s needs a frame at least %dx%d; this one is %dx%d'
                       % (name, plugin, contract.min_width, contract.min_height,
                          clip.width, clip.height))
    width_step, height_step = contract.width_step, contract.height_step
    field_based_only = contract.field_based_only
    fmt = clip.format
    work = work_format(fmt, contract) if fmt.color_family == vs.YUV else fmt
    if (work.subsampling_w, work.subsampling_h) != (fmt.subsampling_w, fmt.subsampling_h):
        # A subsampling change is a chroma resample, per field on a
        # field-flagged clip, so it needs whole field chroma rows as well. A
        # depth change alone needs none (_change converts it unflagged).
        hs = _step(height_step, fmt.subsampling_h)
        cs = _step(CHROMA, fmt.subsampling_h)
        if (contract.width_step, contract.height_step) == (1, 1):
            field_based_only = True  # only the conversion needs it
        height_step = hs * cs // math.gcd(hs, cs)
    return pad_around(clip, lambda c: _run_converted(c, contract, plugin, fn, delta_only, name),
                      width_step=width_step, height_step=height_step,
                      field_based_only=field_based_only, label=name)


def _run_converted(clip, contract, plugin, fn, delta_only, name):
    """run_within()'s format half, on a clip already of a size it accepts."""
    return _change(clip, work_format(clip.format, contract), fn, delta_only,
                   name, 'run_within(delta_only=True) needs %s' % plugin)


def change_at(clip, fmt, fn, *, label=None):
    """fn(work), where work is [clip] converted to [fmt], with only fn's change
    added back at [clip]'s format: clip + back(fn(work)) - back(work), the
    conversions and delta of run_within(). Every sample fn leaves alone stays
    the source's, bit for bit, and a changed one keeps the source's low bits.

    For a filter that accepts the clip's format but should *decide* at
    another one (task #56 F7: Local Contrast's CLAHE equalises an 8-bit
    histogram, so a deep source gets the 8-bit picture's change, not one from
    a sparse 16-bit histogram). fn must keep the frame count, size and format."""
    return _change(clip, fmt, fn, True, label or 'change_at', 'change_at needs fn')


def _depth_only(resize, c, fmt_id):
    """[c] at [fmt_id] (same subsampling, another depth), converted without
    _FieldBased and given [c]'s props back. An undithered depth change is per
    sample, so the flag cannot change a sample (measured byte-identical at
    96x64 and 720x480, 16->8, 10->8, 16->10: task #87), but with it zimg
    refuses a 4:2:0 frame 2 mod 4 high ("Resize error 1027")."""
    plain = core.std.RemoveFrameProps(c, '_FieldBased')
    return core.std.CopyFrameProps(resize(plain, format=fmt_id), c)


def _change(clip, target, fn, delta_only, name, needs):
    """fn on [clip] converted to [target] with zimg, brought back: whole
    (delta_only=False) or as clip + back(out) - back(work).

    A depth change alone is Bilinear down / Point back without _FieldBased,
    which it cannot use (_depth_only; fn still sees the clip's props); with a
    subsampling change too, Bicubic both ways, keeping _FieldBased so chroma
    is resampled per field."""
    fmt = clip.format
    if target.id == fmt.id:
        return fn(clip)
    if (target.subsampling_w, target.subsampling_h) == (fmt.subsampling_w, fmt.subsampling_h):
        work = _depth_only(core.resize.Bilinear, clip, target.id)

        def back(c):
            return _depth_only(core.resize.Point, c, fmt.id)
    else:
        work = core.resize.Bicubic(clip, format=target.id)

        def back(c):
            return core.resize.Bicubic(c, format=fmt.id)
    out = fn(work)
    if not delta_only:
        return back(out)
    if (out.num_frames, out.width, out.height, out.format.id) != \
            (work.num_frames, work.width, work.height, work.format.id):
        raise vs.Error('%s: %s to keep the frame count, size and format '
                       '(%d frames %dx%d %s in, %d frames %dx%d %s out)'
                       % (name, needs, work.num_frames, work.width, work.height, work.format.name,
                          out.num_frames, out.width, out.height, out.format.name))
    return _expr([clip, back(out), back(work)], 'x y + z -')


def mvtools_flow_opt(width, blksize, overlap):
    """opt= for mv.Flow / FlowInter / FlowFPS / FlowBlur / Mask / BlockFPS on
    vectors analysed at [blksize] / [overlap] over a picture [width] luma
    columns wide: True (MVTools' own default) unless fewer than
    MVTOOLS_RESIZE_MIN_BLOCKS block columns cover it, when MVTools' AVX2
    upsizer writes before its buffer (task #69). Mirrors MVTools: Analyse's
    nBlkX = (W - o) // (b - o), grown by Flow* to nBlkXP until the blocks
    reach the right edge. FlowBlur's and Mask's unpadded nBlkX is at most
    nBlkXP, and the 8-bit (4-sample) tail needs fewer columns, so one test
    covers them all."""
    step = blksize - overlap
    cols = (width - overlap) // step
    while cols * step + overlap < width:
        cols += 1
    return cols >= MVTOOLS_RESIZE_MIN_BLOCKS


def mvtools_mask_cols(width, height, blksize, overlap):
    """min_cols for mvtools_blocks() around havsfunc's QTGMC when it runs
    MVTools' Mask on vectors analysed at [blksize] / [overlap] (task #79): at
    least MVTOOLS_MASK_MIN_BLOCKS block columns, and 8 more columns when the
    padded width is a multiple of MVTOOLS_MASK_STRIDE_STEP and the block grid
    stops short of the padded height, so Mask's bottom-row fill never copies a
    row over the next one. Returns [width] itself when neither applies, so a
    picture that needs nothing gets no node."""
    step = blksize - overlap
    w = max(width, MVTOOLS_MIN_COLS, MVTOOLS_MASK_MIN_BLOCKS * step + overlap)
    h = max(height, MVTOOLS_MIN_ROWS)
    if (h - overlap) % step and w % MVTOOLS_MASK_STRIDE_STEP == 0:
        w += 8
    return w if w > max(width, MVTOOLS_MIN_COLS) else width


def mvtools_mask_any_depth(clip, vectors, ml=100.0, kind=0, **kwargs):
    """MVTools' mv.Mask(clip, vectors, ml=, kind=, ...) at any integer depth
    (task #89, docs/reports/task-89-qtgmc-mask-high-bit-depth). Mask refuses a
    clip above 8 bits (master and v24 alike), so a deeper one gets an 8-bit
    stand-in of its size and subsampling. That is exact because:
    - kinds 0-4 never read the clip's pixels, only its format and size
      (kind 5, which copies the source luma, is passed through as it is);
    - kind 1 (SAD) shifts each block's SAD, measured by Analyse at the
      vectors' depth, by (bits - 8) read from the *clip*, so on an 8-bit
      stand-in ml x 2**(bits - 8) gives the same mask (without MVTools'
      truncation of the shift: at most one mask level apart). Valid because
      the vectors come from a clip of the same depth, as in havsfunc; the
      depth can't be read from the vectors without requesting a frame while
      the script is evaluated, which no template may do (task #65);
    - thSCD1/thSCD2 are scaled by the vectors' depth, not the clip's, so the
      scene-change decision doesn't move; ysc is in 8-bit units either way.
    The mask (0-255) is then put on the clip's full scale (x * peak / 255) in
    Mask's own output family (GRAY in gives YUV444 out, as MVTools does), so
    a MaskedMerge weighs by m / peak as before. An 8-bit or float clip calls
    Mask unchanged. Calls vs.core's Mask, never havsfunc's core, which may be
    the proxy below."""
    fmt = clip.format
    bits = fmt.bits_per_sample
    if fmt.sample_type != vs.INTEGER or bits <= 8 or kind == 5:
        return vs.core.mv.Mask(clip, vectors, ml=ml, kind=kind, **kwargs)
    stand = vs.core.std.BlankClip(clip, format=fmt.replace(bits_per_sample=8).id, keep=True)
    if kind == 1:
        ml = ml * (1 << (bits - 8))
    mask = vs.core.mv.Mask(stand, vectors, ml=ml, kind=kind, **kwargs)
    peak = (1 << bits) - 1
    return _expr(mask, f'x {peak} * 255 /', format=mask.format.replace(bits_per_sample=bits).id)


class _MaskAnyDepthMv:
    """havsfunc's core.mv with Mask replaced by mvtools_mask_any_depth."""

    def __init__(self, mv):
        self._mv = mv

    def __getattr__(self, name):
        if name == 'Mask':
            return mvtools_mask_any_depth
        return getattr(self._mv, name)


class _MaskAnyDepthCore:
    """havsfunc's core (VapourSynth's, or patch 7's akarin proxy) with
    mv.Mask replaced; everything else passes through."""

    def __init__(self, inner):
        self._inner = inner

    def __getattr__(self, name):
        if name == 'mv':
            return _MaskAnyDepthMv(self._inner.mv)
        return getattr(self._inner, name)


def havsfunc_mask_any_depth(haf, fn):
    """fn wrapped so that every mv.Mask havsfunc makes while fn(clip) builds
    its graph runs through mvtools_mask_any_depth (task #89): QTGMC's
    ProgSADMask Mask (InputType 2/3 at Placebo..Medium) refuses a clip above
    8 bits. havsfunc reads its module global `core` at call time, so it is
    rebound for the call and restored after, even on an error. Safe for
    QTGMC, which builds no FrameEval or ModifyFrame that would call back into
    havsfunc after it returns."""
    def wrapped(clip):
        saved = haf.core
        haf.core = _MaskAnyDepthCore(saved)
        try:
            return fn(clip)
        finally:
            haf.core = saved
    return wrapped


def mvtools_blocks(clip, fn, *, min_cols=0, label=None):
    """fn(clip), where fn runs MVTools Compensate / Degrain / BlockFPS with an
    overlap (directly or inside havsfunc), on a copy padded right and bottom to
    at least MVTOOLS_MIN_COLS x MVTOOLS_MIN_ROWS when it is smaller, cropped
    back after (task #56 F9: a picture one or two block rows tall, or one
    block column wide, is blended with the wrong overlap windows, and two rows
    divide by zero). The rows repeat with period 2, so a field-flagged clip
    keeps its fields; a clip at least that big gets no node. fn may retime
    but must keep the frame size. min_cols raises the width minimum
    (mvtools_mask_cols() for QTGMC's internal Mask, task #79)."""
    return pad_around(clip, fn, min_rows=MVTOOLS_MIN_ROWS, min_cols=max(MVTOOLS_MIN_COLS, min_cols),
                      label=label or 'mvtools_blocks')


def _fft3d_min_plane(block, overlap):
    """(columns, rows): the smallest plane FFT3DFilter mirrors correctly with
    [block] / [overlap], every larger one included.

    FramePlaneToCoverbuf puts the plane in a cover buffer of whole blocks, one
    step (block - overlap) in from the top left, and mirrors it outwards. The
    far mirror runs to the end of the last block, so on a short plane it
    reaches back past the plane's first sample, then before the buffer itself.
    Rows are mirrored bottom first, so a bottom mirror that reaches the top
    margin copies rows nothing has written yet; columns are mirrored left
    first, so the right mirror may read the left margin, but the left one needs
    step + 1 columns of picture. 32/10: (23, 39)."""
    step = block - overlap
    cols = rows = 1
    for n in range(1, 4 * block + 1):
        blocks = int((n - overlap + step - 1) / step) + 2  # C's truncation
        mirrored = blocks * step + overlap - n - step
        last = n + step - 2 - (mirrored - 1)  # where the far mirror ends
        if last < 0 or n < step + 1:
            cols = n + 1
        if last < step:
            rows = n + 1
    return cols, rows


def fft3d_blocks(clip, fn, *, block=32, overlap=10, label=None):
    """fn(clip), where fn runs FFT3DFilter with [block] / [overlap] (its
    defaults are 32 and 32 // 3), on a copy padded right and bottom until every
    plane is large enough for the plugin's border mirror, cropped back after.

    On a plane of 16 rows or fewer (32/10) FFT3DFilter copies from before its
    buffer: an access violation now and then, garbage otherwise; on some
    heights up to 38 it copies rows nothing has written, so the bottom edge
    differs from run to run (task #192,
    docs/reports/task-192-windows-access-violations). per_field() halves the
    height, so a 96x64 4:2:0 source reached it with 48x16 chroma. No real
    source is that small: a picture big enough gets no node. Every FFT3DFilter
    call in the templates goes through here (test_280); havsfunc's own run on
    mvtools_blocks()' 96 rows, which is enough for theirs."""
    fmt = clip.format
    chroma = fmt.color_family == vs.YUV
    cols, rows = _fft3d_min_plane(block, overlap)
    return pad_around(clip, fn,
                      min_cols=cols << (fmt.subsampling_w if chroma else 0),
                      min_rows=rows << (fmt.subsampling_h if chroma else 0),
                      label=label or 'fft3d_blocks')


def per_field(clip, fn, *, tff, label=None):
    """fn run on each field of a still-interlaced [clip], never on the woven
    frame (issue #330). Filtering a woven frame vertically, or across time,
    mixes the two fields, which are 1/50 s (or 1/60) apart, so a moving edge
    picks up the other field's picture.

    The fields are split by parity: one clip of every top field, one of
    every bottom field (SeparateFields, then SelectEvery). fn runs on each
    and the two are woven back. Field k of either clip comes from frame k,
    so a temporal filter sees only its own parity, at the clip's own rate:
    its reach in source frames is what it was on the woven frame, and the
    FrameMap radii need no change. A spatial filter gets exactly the result
    of running it on every field in turn. fn must keep the frame count and
    size (it may change the depth, as Deband's Working Depth does); it is
    built twice (once a parity).

    A 4:2:0 frame whose height is 2 mod 4 has fields with an odd number of
    chroma rows, which SeparateFields refuses (task #57), so the frame is
    padded to whole field chroma rows first (pad_around) and cropped back.
    The fields reach fn unflagged (_FieldBased 0, as SeparateFields leaves
    them); the woven result gets [clip]'s field order back ([tff])."""
    name = label or 'per_field'

    def split_run_weave(c):
        fields = core.std.SeparateFields(core.std.SetFieldBased(c, 0), tff=tff)
        first = fn(core.std.SelectEvery(fields, 2, 0))
        second = fn(core.std.SelectEvery(fields, 2, 1))
        for out in (first, second):
            if (out.width, out.height) != (fields.width, fields.height):
                raise vs.Error('%s: per_field needs fn to keep the field size (%dx%d in, %dx%d out)'
                               % (name, fields.width, fields.height, out.width, out.height))
        woven = core.std.DoubleWeave(core.std.Interleave([first, second]), tff=tff)[::2]
        woven = core.std.RemoveFrameProps(woven, props='_Field')
        return core.std.SetFieldBased(woven, 2 if tff else 1)

    return pad_around(clip, split_run_weave, height_step=CHROMA, label=name)
