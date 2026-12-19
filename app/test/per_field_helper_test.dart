// plugin_formats.per_field() on its own (issue #330), on synthetic frames
// whose every row, field and frame differ, under the bundle's VapourSynth.
//
// The script tests (test_279, integration_filter_parameters_test) check
// which passes are wrapped; the heavy integration_per_field_test checks two
// real passes on one TFF 720x576 fixture. This checks the helper's own
// promises, fast enough for the push gate, at every subsampling, both field
// orders and a 4:2:0 height 2 mod 4 (task #57's padding):
//
//   * a pass that changes nothing gives the input back bit for bit, flagged
//     with its field order and without SeparateFields' `_Field`;
//   * a temporal pass sees one parity at the frame rate: shifting each field
//     clip by one frame gives the previous frame, never the other field;
//   * a vertical filter runs on the fields as SeparateFields → filter →
//     DoubleWeave does by hand, not as on the woven frame;
//   * a pass that changes the depth keeps it (Deband's Working Depth);
//   * a pass that changes the field size is refused, naming the pass.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/worker_harness.dart';

String get _templatesDir => p.join(WorkerHarness.repoRoot, 'worker', 'templates');

const _script = r"""
import json, sys
import vapoursynth as vs
core = vs.core
sys.path.insert(0, sys.argv[1])
import plugin_formats as pf

W, L = 32, 6

def source(fmt, h, tff):
    c = core.std.BlankClip(width=W, height=h, format=fmt, length=L)
    peak = (1 << c.format.bits_per_sample) - 1

    def fill(n, f):
        f = f.copy()
        for p in range(f.format.num_planes):
            a = f[p]
            for y in range(a.shape[0]):
                for x in range(a.shape[1]):
                    a[y, x] = (x * 7 + y * 13 + y * y * 3 + n * 31 + p * 5) % peak
        return f

    c = core.std.ModifyFrame(c, c, fill)
    return core.std.SetFieldBased(c, 2 if tff else 1)

def same(a, b):
    if (a.width, a.height, a.format.id, a.num_frames) != (b.width, b.height, b.format.id, b.num_frames):
        return False
    for n in range(a.num_frames):
        fa, fb = a.get_frame(n), b.get_frame(n)
        for p in range(fa.format.num_planes):
            if bytes(fa[p]) != bytes(fb[p]):
                return False
    return True

def props(c):
    f = c.get_frame(0)
    return f.props.get('_FieldBased'), '_Field' in f.props

FORMATS = [('420p8', vs.YUV420P8), ('420p10', vs.YUV420P10), ('422p8', vs.YUV422P8),
           ('444p16', vs.YUV444P16), ('gray8', vs.GRAY8)]
out = {}
for name, fmt in FORMATS:
    heights = [64, 66] if name.startswith('420') else [64]
    for h in heights:
        for tff in (True, False):
            key = '%s_%d_%s' % (name, h, 'tff' if tff else 'bff')
            c = source(fmt, h, tff)

            ident = pf.per_field(c, lambda f: f, tff=tff, label='Test')
            fb, field_prop = props(ident)
            out[key + '_identity'] = same(ident, c)
            out[key + '_flag'] = fb
            out[key + '_field_prop'] = field_prop

            # Each parity clip shifted one frame: frame n's fields are frame
            # n-1's, so the result is the input one frame late.
            shifted = pf.per_field(c, lambda f: f[0] + f[:-1], tff=tff, label='Test')
            out[key + '_temporal'] = same(shifted, c[0] + c[:-1])

            if h % 4 == 0:
                conv = lambda f: core.std.Convolution(f, matrix=[1, 2, 1], mode='v')
                got = pf.per_field(c, conv, tff=tff, label='Test')
                fields = core.std.SeparateFields(core.std.SetFieldBased(c, 0), tff=tff)
                ref = core.std.DoubleWeave(conv(fields), tff=tff)[::2]
                out[key + '_vertical'] = same(got, core.std.SetFieldBased(ref, 2 if tff else 1))
                out[key + '_vertical_differs_from_woven'] = not same(got, conv(c))

            vf = c.format
            if vf.bits_per_sample == 8 and vf.color_family == vs.YUV:
                deep = core.query_video_format(vs.YUV, vs.INTEGER, 16, vf.subsampling_w, vf.subsampling_h)
                # Point at a depth change alone is per sample, so the
                # reference converts the woven frame unflagged (zimg refuses a
                # field-flagged 4:2:0 frame 2 mod 4 high, task #57).
                up = lambda f: core.resize.Point(f, format=deep)
                got = pf.per_field(c, up, tff=tff, label='Test')
                out[key + '_depth'] = got.format.id == deep.id and same(got, core.std.SetFieldBased(up(core.std.SetFieldBased(c, 0)), 2 if tff else 1))

            try:
                pf.per_field(c, lambda f: core.std.Crop(f, bottom=2), tff=tff, label='Test pass')
                out[key + '_resize_refused'] = ''
            except vs.Error as e:
                out[key + '_resize_refused'] = str(e)
print(json.dumps(out))
""";

void main() {
  setUpAll(() async {
    await WorkerHarness.ensureReady();
  });

  test('per_field keeps fields apart and gives back what it was given (issue #330)', () async {
    final script = File(p.join(Directory.systemTemp.path, 'vb_per_field_$pid.py'));
    await script.writeAsString(_script);
    late ProcessResult r;
    try {
      r = await Process.run(WorkerHarness.pythonPath, [script.path, _templatesDir],
          environment: WorkerHarness.workerEnv);
    } finally {
      if (script.existsSync()) script.deleteSync();
    }
    expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
    final out = jsonDecode((r.stdout as String).trim().split('\n').last) as Map<String, dynamic>;

    final cases = out.keys
        .where((k) => k.endsWith('_identity'))
        .map((k) => k.substring(0, k.length - '_identity'.length))
        .toList();
    // 4:2:0 at 8 and 10 bits × {64, 66} + 4:2:2, 4:4:4, GRAY at 64; × TFF/BFF.
    expect(cases, hasLength(14));
    for (final c in cases) {
      final tff = c.endsWith('_tff');
      expect(out['${c}_identity'], isTrue, reason: '$c: a pass that does nothing changed the picture');
      expect(out['${c}_flag'], tff ? 2 : 1, reason: '$c: field order not restored');
      expect(out['${c}_field_prop'], isFalse, reason: '$c: SeparateFields\' _Field left on the frame');
      expect(out['${c}_temporal'], isTrue,
          reason: '$c: a temporal pass saw the other field, or a field from the wrong frame');
      expect(out['${c}_resize_refused'], contains('Test pass'),
          reason: '$c: a pass that changed the field size was not refused');
      if (!c.contains('_66_')) {
        expect(out['${c}_vertical'], isTrue, reason: '$c: not the hand-built per-field result');
        expect(out['${c}_vertical_differs_from_woven'], isTrue,
            reason: '$c: the fixture cannot tell per field from woven');
      }
      if (out.containsKey('${c}_depth')) {
        expect(out['${c}_depth'], isTrue, reason: '$c: a depth change was not kept');
      }
    }
    expect(out.keys.where((k) => k.endsWith('_depth')), hasLength(6));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
