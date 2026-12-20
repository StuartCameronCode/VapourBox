// Task #192: the two guards that keep native crashes out of vspipe on Windows
// (docs/reports/task-192-windows-access-violations), on the bundle itself.
// test_280 checks that every call in the templates goes through them.
//
//   * expr_backend: on Windows neither the templates nor havsfunc may use
//     akarin, whose compiled code can lose its execute permission there;
//     everywhere else the bundle's akarin is used, or ARM is several times
//     slower with nothing failing. The three filters that need akarin to read
//     frame properties must still render without it.
//   * fft3d_blocks: a picture too small for FFT3DFilter's border mirror is
//     padded, so it neither crashes nor differs from run to run; one big
//     enough gets no node.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'package:vapourbox/models/color_correction_parameters.dart';
import 'package:vapourbox/models/deflicker_parameters.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/qtgmc_parameters.dart';
import 'package:vapourbox/models/video_job.dart';

import 'support/bounded_process.dart';
import 'support/worker_harness.dart';

String get _templatesDir => p.join(WorkerHarness.repoRoot, 'worker', 'templates');

Future<Map<String, dynamic>> _python(String name, String source) async {
  final script = File(p.join(Directory.systemTemp.path, 'vb_${name}_$pid.py'));
  await script.writeAsString(source);
  try {
    final r = await runBounded(WorkerHarness.pythonPath, [script.path, _templatesDir],
        label: name, timeout: const Duration(minutes: 2), environment: WorkerHarness.workerEnv);
    expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
    return jsonDecode((r.stdout as String).trim().split('\n').last) as Map<String, dynamic>;
  } finally {
    if (script.existsSync()) script.deleteSync();
  }
}

const _routing = r"""
import importlib, json, sys
import vapoursynth as vs
core = vs.core
sys.path.insert(0, sys.argv[1])
import expr_backend
import havsfunc as haf
out = {'bundled': hasattr(core, 'akarin'), 'proxy_before': type(haf.core).__name__ == '_ExprCore'}
expr_backend.route_havsfunc(haf)
out['havsfunc'] = type(haf.core).__name__ == '_ExprCore'
for name in ('autochromafix', 'deflicker', 'hybrid_mv', 'plugin_formats', 'srestore'):
    out[name] = importlib.import_module(name)._akarin_expr is not None
out['propexpr'] = sys.modules['deflicker']._akarin_propexpr is not None
# havsfunc still works on the core it was given.
c = core.std.BlankClip(width=64, height=64, format=vs.YUV420P8, length=3)
haf.MinBlur(c, 1).get_frame(0)
print(json.dumps(out))
""";

const _fft3d = r"""
import hashlib, json, sys
import vapoursynth as vs
core = vs.core
core.num_threads = 8
sys.path.insert(0, sys.argv[1])
import plugin_formats as pf

def source(w, h, fmt, length=5):
    c = core.std.BlankClip(width=w, height=h, format=fmt, length=length)
    def fill(n, f):
        f = f.copy()
        for i in range(f.format.num_planes):
            a = f[i]
            for y in range(a.shape[0]):
                for x in range(a.shape[1]):
                    a[y, x] = 60 + (x * 7 + y * 13 + y * x * 3 + n * 31 + i * 5) % 120
        return f
    return core.std.ModifyFrame(c, c, fill)

def digest(c):
    m = hashlib.sha256()
    for f in c.frames():
        for i in range(f.format.num_planes):
            m.update(bytes(f[i]))
    return m.hexdigest()

calls = []
def denoise(c):
    calls.append((c.width, c.height))
    return core.fft3dfilter.FFT3DFilter(c, sigma=2.0, bt=3, measure=0)

out = {'min_planes': {'%d/%d' % k: pf._fft3d_min_plane(*k) for k in ((32, 10), (48, 16), (12, 4))}}
small = source(96, 64, vs.YUV420P8)
tiny = source(16, 16, vs.YUV420P8)
interlaced = core.std.SetFieldBased(small, 2)
def per_field():
    return pf.per_field(interlaced, lambda f: pf.fft3d_blocks(f, denoise), tff=True)
got = per_field()
out['size'] = [got.width, got.height]
out['per_field'] = sorted({digest(per_field()) for _ in range(20)})
out['changed'] = out['per_field'] != [digest(interlaced)]
out['tiny'] = sorted({digest(pf.fft3d_blocks(tiny, denoise)) for _ in range(20)})
calls.clear()
big = core.std.BlankClip(width=720, height=576, format=vs.YUV420P8, length=1)
pf.fft3d_blocks(big, denoise)
pf.per_field(core.std.SetFieldBased(big, 2), lambda f: pf.fft3d_blocks(f, denoise), tff=True)
out['big_calls'] = calls
print(json.dumps(out))
""";

VideoJob _job(String input, ProcessingPipeline pipeline,
        {required int width, required int height, required double fps}) =>
    VideoJob(
      id: const Uuid().v4(),
      inputPath: p.join(WorkerHarness.repoRoot, 'Tests', 'TestResources', input),
      outputPath: p.join(Directory.systemTemp.path, 'vb_unused.mkv'),
      processingPipeline: pipeline,
      encodingSettings: const EncodingSettings(),
      inputWidth: width,
      inputHeight: height,
      inputPixelFormat: 'yuv420p',
      inputFrameRate: fps,
    );

void main() {
  setUpAll(() async {
    await WorkerHarness.ensureReady();
  });

  test('akarin is off on Windows and used wherever else it is bundled', () async {
    final out = await _python('expr_routing', _routing);
    // ignore: avoid_print
    print('  $out');
    final expected = !Platform.isWindows && out['bundled'] == true;
    expect(out['proxy_before'], out['bundled'],
        reason: "havsfunc's patch 7 proxy is not what route_havsfunc() looks for");
    for (final user in [
      'havsfunc', 'autochromafix', 'deflicker', 'hybrid_mv', 'plugin_formats', 'srestore', 'propexpr',
    ]) {
      expect(out[user], expected, reason: user);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('fft3d_blocks pads only a picture FFT3DFilter cannot mirror', () async {
    final out = await _python('fft3d_blocks', _fft3d);
    expect(out['min_planes'], {
      '32/10': [23, 39],
      '48/16': [33, 57],
      '12/4': [9, 15],
    });
    expect(out['size'], [96, 64]);
    expect(out['changed'], isTrue, reason: 'the filter did nothing');
    expect(out['per_field'], hasLength(1), reason: '96x64 per field differs from graph to graph');
    expect(out['tiny'], hasLength(1), reason: '16x16 differs from graph to graph');
    expect(out['big_calls'], [
      [720, 576],
      [720, 288],
      [720, 288],
    ], reason: 'a real picture size was padded');
  }, timeout: const Timeout(Duration(minutes: 3)));

  // On Windows and macOS x64 these take their std.Expr fallback, elsewhere
  // akarin's frame-property expression.
  final propertyReaders = {
    'global deflicker': _job(
        'small_clip.mp4',
        const ProcessingPipeline(
          deinterlace: QTGMCParameters(enabled: false),
          deflicker: DeflickerParameters(enabled: true, method: DeflickerMethod.global),
        ),
        width: 320, height: 240, fps: 29.97),
    'auto white balance': _job(
        'small_clip.mp4',
        const ProcessingPipeline(
          deinterlace: QTGMCParameters(enabled: false),
          colorCorrection: ColorCorrectionParameters(
              enabled: true, applyAutoWhiteBalance: true, autoWhiteBalanceStrength: 0.8),
        ),
        width: 320, height: 240, fps: 29.97),
    'IVTC fade fix': _job(
        'hard_telecine_test.avi',
        const ProcessingPipeline(
          deinterlace: QTGMCParameters(
              enabled: true, method: DeinterlaceMethod.ivtc, tff: true, ivtcFixFades: true),
        ),
        width: 720, height: 480, fps: 29.97),
  };
  for (final MapEntry(key: name, value: job) in propertyReaders.entries) {
    test('$name renders a frame on this platform\'s expression engine', () async {
      final r = await WorkerHarness.runPreview(job.toJson(), frame: 20, label: name);
      expect(r.success, isTrue, reason: '${r.error}\n${r.logs}');
      expect(r.png, isA<Uint8List>().having((b) => b.length, 'length', greaterThan(1000)));
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
