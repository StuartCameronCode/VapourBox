import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/progress_info.dart';
import 'package:vapourbox/models/video_job.dart';
import 'package:vapourbox/services/timed_preview/timed_preview_controller.dart';
import 'package:vapourbox/services/worker_manager.dart';

import 'fakes/fake_job_runner.dart';
import 'fakes/fake_preview_window_host.dart';

Future<void> pumpEvents() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late Directory scratch;
  late FakeJobRunner runner;
  late FakePreviewWindowHost host;
  late TimedPreviewController controller;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    scratch = await Directory.systemTemp.createTemp('timed_preview_test');
    runner = FakeJobRunner();
    host = FakePreviewWindowHost();
    controller = TimedPreviewController(
      runnerFactory: () => runner,
      host: host,
      scratchRoot: () async => scratch,
    );
  });

  tearDown(() async {
    controller.dispose();
    await scratch.delete(recursive: true);
  });

  TimedPreviewRequest request({Future<void>? seeksAllowed, double seconds = 5}) =>
      TimedPreviewRequest(
        job: (out) => VideoJob(inputPath: 'in.mp4', outputPath: out, previewClip: true),
        seconds: seconds,
        title: 'in.mp4 at 0:04.0 (5.0 s)',
        viewMode: 'split',
        theme: 'auto',
        seeksAllowed: seeksAllowed,
      );

  test('the length is saved and restored, and only the offered ones', () async {
    expect(controller.seconds, 5);
    await controller.setSeconds(10);
    await controller.setSeconds(7);
    expect(controller.seconds, 10);
    final again = TimedPreviewController(
      runnerFactory: () => runner,
      host: FakePreviewWindowHost(),
      scratchRoot: () async => scratch,
    );
    await again.initialize();
    expect(again.seconds, 10);
    again.dispose();
  });

  test('initialize sweeps clips an earlier session left', () async {
    final old = File('${scratch.path}/timed_preview/old.mkv')..createSync(recursive: true);
    await controller.initialize();
    expect(old.existsSync(), isFalse);
  });

  test('a preview opens the window, loads the clip and runs a previewClip job', () async {
    await controller.start(request());
    expect(host.opens, 1);
    expect(runner.started, hasLength(1));
    final job = runner.started.single;
    expect(job.previewClip, isTrue);
    expect(job.outputPath, endsWith('.mkv'));
    expect(job.outputPath, startsWith('${scratch.path}/timed_preview/'));
    expect(host.loads.single.path, job.outputPath);
    expect(host.loads.single.totalSeconds, 5);
    expect(controller.isEncoding, isTrue);
  });

  test('progress becomes encoded seconds and speed against real time', () async {
    await controller.start(request());
    // 125 output frames over 5 s is 25 fps; 50 fps encoding is 2x.
    runner.emitProgress(const ProgressInfo(frame: 50, totalFrames: 125, fps: 50, eta: 1.5));
    await pumpEvents();
    final s = host.statuses.last;
    expect(s.encodedSeconds, closeTo(2, 1e-9));
    expect(s.speed, closeTo(2, 1e-9));
    expect(s.complete, isFalse);
    await runner.succeed();
    expect(host.statuses.last.complete, isTrue);
    expect(host.statuses.last.encodedSeconds, 5);
    expect(controller.isEncoding, isFalse);
  });

  test('a failed encode tells the window why', () async {
    await controller.start(request());
    await runner.fail(error: 'The VapourSynth script failed: boom');
    expect(host.statuses.last.error, contains('boom'));
    expect(controller.lastError, contains('boom'));
  });

  test('waits for the timestamp check before starting the job', () async {
    final ready = Completer<void>();
    final started = controller.start(request(seeksAllowed: ready.future));
    await pumpEvents();
    expect(host.loads, hasLength(1), reason: 'the window opens at once');
    expect(runner.started, isEmpty);
    ready.complete();
    await started;
    expect(runner.started, hasLength(1));
  });

  test('a new preview cancels the running one and deletes its file', () async {
    await controller.start(request());
    final first = File(runner.started.single.outputPath)..writeAsStringSync('x');
    await controller.start(request());
    expect(runner.cancelCount, 1);
    expect(first.existsSync(), isFalse);
    expect(runner.started, hasLength(2));
    expect(host.opens, 2, reason: 'brought forward, not a second window');
    expect(host.loads.map((l) => l.clipId).toSet(), hasLength(2));
  });

  test('closing the window cancels the encode and deletes the clip', () async {
    await controller.start(request());
    final clip = File(runner.started.single.outputPath)..writeAsStringSync('x');
    await host.userCloses();
    await controller.windowCloseHandled;
    expect(runner.cancelCount, 1);
    expect(clip.existsSync(), isFalse);
    expect(controller.isEncoding, isFalse);
  });

  test('the queue starting stops the encode but keeps the window and clip', () async {
    await controller.start(request());
    final clip = File(runner.started.single.outputPath)..writeAsStringSync('x');
    await controller.cancelEncode();
    expect(runner.cancelCount, 1);
    expect(clip.existsSync(), isTrue);
    expect(host.closes, 0);
    expect(host.statuses.last.error, contains('queue'));
  });

  test('shutdown stops, closes the window and deletes every clip', () async {
    await controller.start(request());
    File(runner.started.single.outputPath).writeAsStringSync('x');
    await controller.shutdown();
    expect(runner.cancelCount, 1);
    expect(host.closes, 1);
    expect(Directory('${scratch.path}/timed_preview').existsSync(), isFalse);
  });

  test('a late completion of a cancelled clip is not reported as the new one', () async {
    await controller.start(request());
    await controller.start(request());
    final current = host.loads.last.clipId;
    await runner.complete(const CompletionResult(success: true));
    expect(host.statuses.where((s) => s.complete).every((s) => s.clipId == current), isTrue);
  });
}
