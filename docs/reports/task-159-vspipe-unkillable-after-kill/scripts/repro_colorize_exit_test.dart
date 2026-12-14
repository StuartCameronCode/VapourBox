// Task #159: the 2026-11-30 macOS x64 v2 nightly's colorize 10-bit encode,
// whose vspipe printed `Output 16 frames` and was still there 10 s after the
// worker's SIGKILL. `.github/workflows/repro-vspipe-unkillable-macos.yml`
// runs that encode in a loop through the worker directly
// (`.github/scripts/repro-vspipe-unkillable-macos.py`), timing every vspipe's
// exit and sampling one that does not go.
//
// Skipped unless `VAPOURBOX_REPRO_DUMP=<dir>` is set; then it writes the job
// (`job.json`), the worker's environment (`env.json`) and the 10-bit source
// there, with the DDColor add-on installed.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import 'package:vapourbox/models/colorize_parameters.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/qtgmc_parameters.dart';
import 'package:vapourbox/models/video_job.dart';

import 'support/worker_harness.dart';

final _dumpDir = Platform.environment['VAPOURBOX_REPRO_DUMP'];

void main() {
  test('dump the colorize 10-bit encode (task #159)', () async {
    final dir = Directory(_dumpDir!)..createSync(recursive: true);
    await WorkerHarness.ensureReady();
    await WorkerHarness.ensureAddon('colorize-ddcolor');
    final fixture = p.join(WorkerHarness.repoRoot, 'Tests', 'TestResources', 'colorize_test.mp4');
    final src10 = p.join(dir.path, 'colorize_10bit.mkv');
    final r = await Process.run(
      WorkerHarness.ffmpegPath,
      ['-y', '-v', 'error', '-i', fixture, '-vf', 'format=yuv420p10le', '-c:v', 'ffv1', src10],
      environment: WorkerHarness.ffmpegEnv,
    );
    expect(r.exitCode, 0, reason: '${r.stderr}');
    // integration_colorize_test.dart's `ddcolor_10bit` job, as it ran.
    final job = VideoJob(
      id: const Uuid().v4(),
      inputPath: src10,
      outputPath: p.join(dir.path, 'out.mkv'),
      processingPipeline: const ProcessingPipeline(
        deinterlace: QTGMCParameters(enabled: false),
        colorize: ColorizeParameters(enabled: true, temporalRadius: 0),
      ),
      encodingSettings: const EncodingSettings(
          codec: VideoCodec.ffv1, container: ContainerFormat.mkv, audioMode: AudioMode.none),
      inputWidth: 640,
      inputHeight: 480,
      inputPixelFormat: 'yuv420p10le',
      inputFrameRate: 24,
      totalFrames: 16,
      startFrame: 40,
      endFrame: 55,
    );
    File(p.join(dir.path, 'job.json')).writeAsStringSync(jsonEncode(job.toJson()));
    File(p.join(dir.path, 'env.json')).writeAsStringSync(jsonEncode({
      ...WorkerHarness.workerEnv,
      'VAPOURBOX_STALL_TIMEOUT_SECS': '1200',
      // The loop watches vspipe itself: the guard would stop it first.
      'VAPOURBOX_VSPIPE_EXIT_GRACE_SECS': '0',
    }));
    File(p.join(dir.path, 'worker.txt')).writeAsStringSync(WorkerHarness.workerPath);
  }, skip: _dumpDir == null || _dumpDir!.isEmpty ? 'set VAPOURBOX_REPRO_DUMP' : false,
      timeout: const Timeout(Duration(minutes: 40)));
}
