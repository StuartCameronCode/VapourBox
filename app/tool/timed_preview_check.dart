// A development check of the timed preview (task #169) on a desktop:
//
//   cd app && flutter run -d macos -t tool/timed_preview_check.dart
//
// It is the real app; a few seconds after start it previews 5 s of
// Tests/TestResources/small_clip.mp4 through the real worker and player
// window, and both windows write what happens to
// `<system temp>/vapourbox_timed_preview_check.log`. Not part of any suite.
import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vapourbox/main.dart' as app;
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/qtgmc_parameters.dart';
import 'package:vapourbox/models/video_job.dart';
import 'package:vapourbox/services/timed_preview/timed_preview_controller.dart';
import 'package:vapourbox/services/timed_preview/timed_preview_protocol.dart';

final _log = File(p.join(Directory.systemTemp.path, 'vapourbox_timed_preview_check.log'));
final _t0 = DateTime.now();

void log(String who, String line) {
  final ms = DateTime.now().difference(_t0).inMilliseconds;
  _log.writeAsStringSync('+${ms}ms $who: $line\n', mode: FileMode.append);
}

Future<void> main() async {
  await app.runVapourBox(onPlayerWindow: (model) {
    log('window', 'started');
    var last = '';
    model.addListener(() {
      final line = 'clip=${model.clip?.clipId.substring(0, 8)} started=${model.started} '
          'playing=${model.playing} waiting=${model.waiting} '
          'pos=${model.position.toStringAsFixed(2)} encoded=${model.encoded.toStringAsFixed(2)} '
          'complete=${model.complete} aspect=${model.frameAspect?.toStringAsFixed(3)} '
          'status=${model.statusText}';
      if (line != last) log('window', last = line);
    });
  });
  if ((await app.windowArguments())['kind'] == timedPreviewWindowKind) return;

  _log.writeAsStringSync('');
  await Future<void>.delayed(const Duration(seconds: 4));
  final repo = p.normalize(p.join(Directory.current.path, '..'));
  final source = p.join(repo, 'Tests', 'TestResources', 'small_clip.mp4');
  final controller = TimedPreviewController();
  controller.addListener(() => log('main',
      'encoding=${controller.isEncoding} open=${controller.windowOpen} '
      'ready=${controller.windowReady} error=${controller.lastError}'));
  log('main', 'source $source');
  await controller.start(TimedPreviewRequest(
    job: (out) => VideoJob(
      inputPath: source,
      outputPath: out,
      startFrame: 100,
      endFrame: 224,
      totalFrames: 125,
      qtgmcParameters: QTGMCParameters(enabled: false),
      processingPipeline: ProcessingPipeline(deinterlace: QTGMCParameters(enabled: false)),
      previewClip: true,
    ),
    seconds: 6, // deliberately wrong: the window must take the length from the file
    title: 'small_clip.mp4 at 0:04.0 (5.0 s)',
    viewMode: 'split',
    theme: 'auto',
  ));
  log('main', 'started; window open=${controller.windowOpen}');
}
