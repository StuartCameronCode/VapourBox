// The timed preview's clip (task #169): the worker's previewClip job is
// playable while it is still being written, and its frame is the source
// (left) beside the processed picture (right).
@Tags(['heavy'])
@Timeout(Duration(minutes: 10))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/noise_reduction_parameters.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/qtgmc_parameters.dart';
import 'package:vapourbox/models/video_job.dart';

import 'support/worker_harness.dart';

String get _outDir => '${WorkerHarness.outputDir}/timed_preview';

/// Columns [from, from + width) of an RGB24 picture [w] wide.
Uint8List _columns(Uint8List rgb, int w, int h, int from, int width) {
  final out = Uint8List(width * h * 3);
  for (var y = 0; y < h; y++) {
    out.setRange(y * width * 3, (y + 1) * width * 3, rgb, (y * w + from) * 3);
  }
  return out;
}

/// The frames ffmpeg can decode from [path] now.
Future<int> _decodableFrames(String path) async {
  final r = await Process.run(
    WorkerHarness.ffprobePath,
    ['-v', 'error', '-count_frames', '-select_streams', 'v:0',
     '-show_entries', 'stream=nb_read_frames', '-of', 'csv=p=0', path],
    environment: WorkerHarness.ffmpegEnv,
  );
  return int.tryParse((r.stdout as String).trim().split('\n').first) ?? 0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final source = p.join(WorkerHarness.repoRoot, 'Tests', 'TestResources', 'small_clip.mp4');
  const start = 1000, frames = 900;

  setUpAll(() async {
    await WorkerHarness.ensureReady();
    await Directory(_outDir).create(recursive: true);
  });

  VideoJob job(String out, {required bool previewClip, EncodingSettings? encoding}) => VideoJob(
        inputPath: source,
        outputPath: out,
        startFrame: start,
        endFrame: start + frames - 1,
        totalFrames: frames,
        qtgmcParameters: QTGMCParameters(enabled: false),
        processingPipeline: ProcessingPipeline(
          deinterlace: QTGMCParameters(enabled: false),
          noiseReduction: NoiseReductionParameters(enabled: true),
        ),
        encodingSettings: encoding,
        previewClip: previewClip,
      );

  test('the clip plays while written, and is source | processed', () async {
    final clip = p.join(_outDir, 'clip.mkv');
    final ref = p.join(_outDir, 'ref.mkv');
    for (final f in [clip, ref]) {
      if (File(f).existsSync()) File(f).deleteSync();
    }

    // While the encode runs, the file is read as the player reads it.
    var running = true;
    final reads = <int>[];
    final poll = () async {
      while (running) {
        if (File(clip).existsSync() && File(clip).lengthSync() > 0) {
          final n = await _decodableFrames(clip);
          if (running) reads.add(n);
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }();
    final result = await WorkerHarness.runJob(
        job(clip, previewClip: true).toJson(), label: 'timed preview clip');
    running = false;
    await poll;
    expect(result.success, isTrue, reason: result.error);
    // ignore: avoid_print
    print('frames decodable while the encode ran: $reads');
    expect(reads.where((n) => n > 0 && n < frames), isNotEmpty,
        reason: 'part of the clip was decodable before the encode finished');

    final video = await WorkerHarness.firstStream(clip,
        selector: 'v:0', entries: ['codec_name', 'width', 'height']);
    final audio =
        await WorkerHarness.firstStream(clip, selector: 'a:0', entries: ['codec_name']);
    final src = await WorkerHarness.firstStream(source,
        selector: 'v:0', entries: ['width', 'height']);
    final w = src!['width'] as int, h = src['height'] as int;
    expect(video!['codec_name'], 'h264');
    expect(video['width'], 2 * w, reason: 'source and processed side by side');
    expect(video['height'], h);
    expect(audio!['codec_name'], 'aac');
    expect(await _decodableFrames(clip), frames);

    // The right half is the processed picture: the same job encoded
    // losslessly, as the queue would.
    final refResult = await WorkerHarness.runJob(
        job(ref, previewClip: false,
                encoding: EncodingSettings(codec: VideoCodec.ffv1, audioMode: AudioMode.none))
            .toJson(),
        label: 'reference encode');
    expect(refResult.success, isTrue, reason: refResult.error);

    for (final k in [0, 450, frames - 1]) {
      final composite = await WorkerHarness.frameRgb24(clip, k, label: 'clip');
      final processed = await WorkerHarness.frameRgb24(ref, k, label: 'ref');
      final original =
          await WorkerHarness.frameRgb24(source, start + k, label: 'src');
      final right = WorkerHarness.meanAbsDiff(_columns(composite, 2 * w, h, w, w), processed);
      final left = WorkerHarness.meanAbsDiff(_columns(composite, 2 * w, h, 0, w), original);
      final crossed = WorkerHarness.meanAbsDiff(_columns(composite, 2 * w, h, 0, w), processed);
      // ignore: avoid_print
      print('frame $k: right vs processed ${right.toStringAsFixed(3)}, '
          'left vs source ${left.toStringAsFixed(3)}, left vs processed ${crossed.toStringAsFixed(3)}');
      expect(right, lessThan(1.5), reason: 'frame $k: right half is the processed picture');
      expect(left, lessThan(1.5), reason: 'frame $k: left half is the source');
      expect(left, lessThan(crossed), reason: 'frame $k: the halves are not swapped');
    }
  });
}
