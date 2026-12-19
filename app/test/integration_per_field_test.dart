/// Full-encode tests for the passes that run per field on a still-interlaced
/// picture (issue #330, docs/reports/issue-330-per-field-passes).
///
/// With Deinterlace off and a detected field order, the output stays
/// interlaced and every pass that filters vertically or across time runs on
/// each field through `plugin_formats.per_field()`. On the woven frame those
/// passes mixed the two fields, which are 1/50 s apart: anti-aliasing (daa)
/// blended them into one picture, and SMDegrain made moving areas worse than
/// the noisy input.
///
/// The fixture is the report's: frames of small_clip.mp4 taken as 50 Hz field
/// times and woven into 25i TFF frames, so each field is its own moment and
/// moving edges comb. What a per-field pass must keep is that comb: the mean
/// difference between each line and the next (the two fields side by side).
/// A pass that blends the fields removes it; one that sharpens across them
/// grows it.
///
/// Heavy (full-encode) — runs in the nightly workflow, not the push gate.
@Tags(['heavy'])
@Timeout(Duration(minutes: 15))
library;

// ignore_for_file: avoid_print — these tests print diagnostics to the test log.

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'package:vapourbox/models/anti_alias_parameters.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/noise_reduction_parameters.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/qtgmc_parameters.dart';
import 'package:vapourbox/models/video_job.dart';

import 'support/worker_harness.dart';

String get _dir => p.join(WorkerHarness.outputDir, 'per_field');
String get _clean => p.join(_dir, 'woven_clean.mkv');
String get _noisy => p.join(_dir, 'woven_noisy.mkv');
const _width = 720;
const _height = 576;
const _frames = 24;

/// ffmpeg's `noise` strength for the SMDegrain test.
const _noise = 8;

Future<void> _ffmpeg(List<String> args) async {
  final r = await Process.run(
      WorkerHarness.ffmpegPath, ['-v', 'error', '-y', ...args],
      environment: WorkerHarness.ffmpegEnv);
  if (r.exitCode != 0) throw Exception('ffmpeg ${args.join(' ')}: ${r.stderr}');
}

/// Each frame's luma, decoded from [path].
Future<List<Uint8List>> _luma(String path) async {
  final r = await Process.run(
      WorkerHarness.ffmpegPath,
      [
        '-v',
        'error',
        '-i',
        path,
        '-map',
        '0:v:0',
        '-f',
        'rawvideo',
        '-pix_fmt',
        'gray',
        '-'
      ],
      environment: WorkerHarness.ffmpegEnv,
      stdoutEncoding: null);
  if (r.exitCode != 0) throw Exception('decode $path: ${r.stderr}');
  final all = r.stdout as List<int>;
  const size = _width * _height;
  return [
    for (var i = 0; i + size <= all.length; i += size)
      Uint8List.fromList(all.sublist(i, i + size)),
  ];
}

/// Mean |row y − row y+1| over every frame: how far the two fields differ.
double _comb(List<Uint8List> frames) {
  var sum = 0, n = 0;
  for (final f in frames) {
    for (var y = 0; y + 1 < _height; y++) {
      final a = y * _width, b = a + _width;
      for (var x = 0; x < _width; x++) {
        sum += (f[a + x] - f[b + x]).abs();
      }
      n += _width;
    }
  }
  return sum / n;
}

/// Luma PSNR of [out] against [truth] on the pixels where the truth's two
/// fields differ (|line − the line above or below| > 24): moving edges,
/// where a pass run on the woven frame mixes them.
double _psnrWhereCombed(List<Uint8List> out, List<Uint8List> truth) {
  var err = 0.0;
  var n = 0;
  for (var i = 0; i < truth.length; i++) {
    final t = truth[i], o = out[i];
    for (var y = 1; y + 1 < _height; y++) {
      final row = y * _width;
      for (var x = 0; x < _width; x++) {
        final v = t[row + x];
        if ((v - t[row - _width + x]).abs() > 24 ||
            (v - t[row + _width + x]).abs() > 24) {
          final d = o[row + x] - v;
          err += d * d;
          n++;
        }
      }
    }
  }
  expect(n, greaterThan(0), reason: 'the fixture has no combed pixels');
  return 10 * log(255 * 255 / (err / n)) / ln10;
}

Future<double> _psnrY(String a, String b) async {
  final r = await Process.run(
      WorkerHarness.ffmpegPath,
      [
        '-v',
        'info',
        '-nostats',
        '-i',
        a,
        '-i',
        b,
        '-filter_complex',
        '[0:v][1:v]psnr',
        '-f',
        'null',
        '-'
      ],
      environment: WorkerHarness.ffmpegEnv);
  final m = RegExp(r'PSNR y:([\d.]+|inf)').firstMatch(r.stderr as String);
  if (m == null) throw Exception('psnr $a: ${r.stderr}');
  return m.group(1) == 'inf' ? 99 : double.parse(m.group(1)!);
}

Map<String, dynamic> _job(
        String input, String name, ProcessingPipeline pipeline) =>
    VideoJob(
      id: const Uuid().v4(),
      inputPath: input,
      outputPath: p.join(_dir, '$name.mkv'),
      processingPipeline: pipeline,
      encodingSettings: const EncodingSettings(
          codec: VideoCodec.ffv1,
          container: ContainerFormat.mkv,
          audioMode: AudioMode.none),
      inputWidth: _width,
      inputHeight: _height,
      inputPixelFormat: 'yuv420p',
      inputFrameRate: 25,
      totalFrames: _frames,
      detectedFieldOrder: FieldOrder.topFieldFirst,
    ).toJson();

Future<String> _encode(Map<String, dynamic> job, String label) async {
  final r = await WorkerHarness.runJob(job,
      label: label, timeout: const Duration(minutes: 5));
  if (!r.success) print(r.logs.reversed.take(30).toList().reversed.join('\n'));
  expect(r.success, isTrue, reason: '$label: ${r.error}');
  return job['outputPath'] as String;
}

Future<void> _expectStillInterlaced(String out) async {
  final s = await WorkerHarness.firstStream(out,
      selector: 'v:0',
      entries: ['field_order', 'nb_read_frames'],
      countFrames: true);
  expect(s?['field_order'], 'tb',
      reason: 'output must stay flagged TFF (MKV: tb)');
  expect(int.parse('${s?['nb_read_frames']}'), _frames);
}

void main() {
  setUpAll(() async {
    await WorkerHarness.ensureReady();
    await Directory(_dir).create(recursive: true);
    final src = p.join(
        WorkerHarness.repoRoot, 'Tests', 'TestResources', 'small_clip.mp4');
    // 48 frames as 50 Hz field times, woven into 24 TFF frames, then stored
    // losslessly at 25 fps from raw (the weave's own timestamps are not a
    // constant rate).
    final raw = p.join(_dir, 'woven.yuv');
    await _ffmpeg([
      '-i',
      src,
      '-vf',
      'select=between(n\\,1400\\,${1399 + 2 * _frames}),setpts=N/50/TB,'
          'scale=$_width:$_height:flags=spline,format=yuv420p,'
          'interlace=scan=tff:lowpass=0',
      '-fps_mode',
      'passthrough',
      '-an',
      '-f',
      'rawvideo',
      raw,
    ]);
    await _ffmpeg([
      '-f',
      'rawvideo',
      '-pix_fmt',
      'yuv420p',
      '-s',
      '${_width}x$_height',
      '-framerate',
      '25',
      '-i',
      raw,
      '-vf',
      'setfield=tff',
      '-c:v',
      'ffv1',
      _clean,
    ]);
    await File(raw).delete();
    // About 35.5 dB of noise, near the report's σ 4 (36.1 dB).
    await _ffmpeg([
      '-i',
      _clean,
      '-vf',
      'noise=c0s=$_noise:c0f=t:c0_seed=330,setfield=tff',
      '-c:v',
      'ffv1',
      _noisy,
    ]);
  });

  test('anti-aliasing keeps both fields: no blend', () async {
    final out = await _encode(
        _job(
            _clean,
            'daa',
            const ProcessingPipeline(
              deinterlace: QTGMCParameters(enabled: false),
              antiAlias: AntiAliasParameters(enabled: true),
            )),
        'per-field daa');
    await _expectStillInterlaced(out);
    final before = _comb(await _luma(_clean));
    final after = _comb(await _luma(out));
    print(
        'daa: field difference ${before.toStringAsFixed(2)} -> ${after.toStringAsFixed(2)}');
    // On the woven frame daa averages a rebuild of each field, so the comb
    // falls (7.2 -> 1.2 on M1); per field each keeps its own moment (7.3).
    expect(after, greaterThan(before * 0.85),
        reason: 'the fields were blended');
  });

  test('SMDegrain denoises each field: moving edges not mixed', () async {
    final out = await _encode(
        _job(
            _noisy,
            'smdegrain',
            const ProcessingPipeline(
              deinterlace: QTGMCParameters(enabled: false),
              noiseReduction: NoiseReductionParameters(enabled: true),
            )),
        'per-field SMDegrain');
    await _expectStillInterlaced(out);
    final input = await _psnrY(_noisy, _clean);
    final output = await _psnrY(out, _clean);
    final truth = await _luma(_clean);
    final combedIn = _psnrWhereCombed(await _luma(_noisy), truth);
    final combedOut = _psnrWhereCombed(await _luma(out), truth);
    print(
        'SMDegrain: PSNR ${input.toStringAsFixed(2)} -> ${output.toStringAsFixed(2)}; '
        'on combed pixels ${combedIn.toStringAsFixed(2)} -> ${combedOut.toStringAsFixed(2)}');
    expect(output, greaterThan(input + 2.0),
        reason: 'per field it denoises clearly');
    // On the woven frame SMDegrain mixed the fields at moving edges: here
    // +0.3 dB over the input on those pixels, against +1.3 per field (M1),
    // and below the input in the report's longer clip
    // (docs/reports/issue-330-per-field-passes). The bar is midway.
    expect(combedOut, greaterThan(combedIn + 0.8),
        reason:
            'moving edges must be denoised, not mixed with the other field');
  });

  test('preview = encode, per field', () async {
    final job = _job(
        _clean,
        'preview_eq',
        const ProcessingPipeline(
          deinterlace: QTGMCParameters(enabled: false),
          noiseReduction: NoiseReductionParameters(enabled: true),
          antiAlias: AntiAliasParameters(enabled: true),
        ));
    final out = await _encode(job, 'per-field encode');
    const frame = 12;
    final preview = await WorkerHarness.runPreview(job,
        frame: frame, label: 'per-field preview');
    expect(preview.success, isTrue, reason: preview.errorTail);
    final shown =
        await WorkerHarness.imageToRgb24(preview.png!, label: 'pf_preview');
    final encoded =
        await WorkerHarness.previewFrameRgb24(out, frame, label: 'pf_encode');
    final diff = WorkerHarness.meanAbsDiff(shown, encoded);
    print('preview vs encode, frame $frame: $diff');
    expect(diff, lessThan(0.5));
  });
}
