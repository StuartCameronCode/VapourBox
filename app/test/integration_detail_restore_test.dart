// Issue #312: Noise Reduction's "Restore detail after denoising"
// (havsfunc's ContraSharpening) through the worker on a real clip:
//
//   * an encode with it on runs and writes a valid file,
//   * the preview with it on differs from the same job with it off, by a
//     small amount (it adds back at most what the denoiser removed;
//     docs/reports/issue-312-detail-restore measures how small),
//   * its mode reaches the picture.
@Tags(['heavy'])
@Timeout(Duration(minutes: 20))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/noise_reduction_parameters.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/qtgmc_parameters.dart';
import 'package:vapourbox/models/video_job.dart';

import 'support/worker_harness.dart';

// Camera footage: 320x240, 29.97 fps, 8-bit 4:2:0, progressive.
String get _fixture =>
    p.join(WorkerHarness.repoRoot, 'Tests', 'TestResources', 'small_clip.mp4');
String get _dir => p.join(WorkerHarness.outputDir, 'detail_restore');
const _start = 300, _end = 323;

Map<String, dynamic> _job(String name, NoiseReductionParameters nr, {bool trimmed = true}) =>
    VideoJob(
      id: const Uuid().v4(),
      inputPath: _fixture,
      outputPath: p.join(_dir, '$name.mkv'),
      processingPipeline: ProcessingPipeline(
        deinterlace: const QTGMCParameters(enabled: false),
        noiseReduction: nr,
      ),
      encodingSettings: const EncodingSettings(
          codec: VideoCodec.ffv1, container: ContainerFormat.mkv, audioMode: AudioMode.none),
      inputWidth: 320,
      inputHeight: 240,
      inputPixelFormat: 'yuv420p',
      inputFrameRate: 29.97,
      startFrame: trimmed ? _start : null,
      endFrame: trimmed ? _end : null,
    ).toJson();

Future<Uint8List> _preview(String name, NoiseReductionParameters nr) async {
  final pv = await WorkerHarness.runPreview(_job(name, nr, trimmed: false),
      frame: _start + 10, label: name);
  expect(pv.success, isTrue, reason: '${pv.error}\n${pv.logs}');
  return WorkerHarness.imageToRgb24(pv.png!, label: name);
}

void main() {
  setUpAll(() async {
    await WorkerHarness.ensureReady();
    await Directory(_dir).create(recursive: true);
  });

  for (final method in [NoiseReductionMethod.smDegrain, NoiseReductionMethod.dfttest]) {
    test('${method.name}: Restore detail changes the picture a little', () async {
      final base = NoiseReductionParameters.fromPreset(NoiseReductionPreset.moderate)
          .copyWith(enabled: true, method: method);
      final off = await _preview('${method.name}_off', base.copyWith(contraSharpen: false));
      final on = await _preview('${method.name}_on', base.copyWith(contraSharpen: true));
      final rep1 = await _preview('${method.name}_rep1',
          base.copyWith(contraSharpen: true, contraSharpenRep: 1));
      final dOn = WorkerHarness.meanAbsDiff(on, off);
      final dMode = WorkerHarness.meanAbsDiff(on, rep1);
      // ignore: avoid_print
      print('  ${method.name}: on vs off ${dOn.toStringAsFixed(3)}, '
          'mode 13 vs 1 ${dMode.toStringAsFixed(3)} (8-bit RGB levels)');
      expect(dOn, greaterThan(0.0), reason: 'Restore detail changed nothing');
      expect(dOn, lessThan(5.0), reason: 'it adds back at most what was removed');
      expect(dMode, greaterThan(0.0), reason: 'the mode changed nothing');
    }, timeout: const Timeout(Duration(minutes: 6)));
  }

  test('an encode with Restore detail on writes a valid file', () async {
    final nr = NoiseReductionParameters.fromPreset(NoiseReductionPreset.moderate)
        .copyWith(enabled: true, contraSharpen: true, contraSharpenRep: 13);
    final r = await WorkerHarness.runJob(_job('encode_on', nr), label: 'encode_on',
        timeout: const Duration(minutes: 5));
    expect(r.success, isTrue,
        reason: '${r.error}\n${r.logs.reversed.take(30).toList().reversed.join('\n')}');
    final stream = await WorkerHarness.firstStream(
        r.outputPath ?? p.join(_dir, 'encode_on.mkv'),
        selector: 'v:0', entries: ['width', 'height']);
    expect(stream, isNotNull);
    expect(stream!['width'], 320);
    expect(stream['height'], 240);
  }, timeout: const Timeout(Duration(minutes: 6)));
}
