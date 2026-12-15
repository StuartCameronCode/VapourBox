import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/progress_info.dart';
import 'package:vapourbox/models/video_job.dart';
import 'package:vapourbox/services/timed_preview/timed_preview_controller.dart';
import 'package:vapourbox/services/timed_preview/timed_preview_protocol.dart';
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

  TimedPreviewRequest request(
          {Future<void>? seeksAllowed, double seconds = 5, String? sourceId}) =>
      TimedPreviewRequest(
        sourceId: sourceId,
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
    // The platform's separator: Windows writes '\\' (task #172's CI run).
    expect(p.equals(p.dirname(job.outputPath), p.join(scratch.path, 'timed_preview')), isTrue,
        reason: job.outputPath);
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
    expect(s.processedSeconds, closeTo(2, 1e-9));
    expect(s.running, isTrue);
    expect(s.speed, closeTo(2, 1e-9));
    expect(s.complete, isFalse);
    await runner.succeed();
    expect(host.statuses.last.complete, isTrue);
    expect(host.statuses.last.encodedSeconds, 5);
    expect(controller.isEncoding, isFalse);
  });

  test('what VapourSynth processed and what the encoder wrote are kept apart '
      '(task #179)', () async {
    await controller.start(request());
    runner.emitProgress(const ProgressInfo(
        frame: 50, totalFrames: 125, fps: 2, eta: 37.5, encodedFrame: 25));
    await pumpEvents();
    final s = host.statuses.last;
    expect(s.processedSeconds, closeTo(2, 1e-9));
    expect(s.encodedSeconds, closeTo(1, 1e-9));
    // The worker's first report, frame 0: running, nothing processed.
    runner.emitProgress(const ProgressInfo(frame: 0, totalFrames: 125, fps: 0, eta: 0));
    await pumpEvents();
    expect(host.statuses.last.running, isTrue);
    expect(host.statuses.last.processedSeconds, 0);
    // Audio Restoration's percentage is not frames in the file.
    runner.emitProgress(
        const ProgressInfo(frame: 60, totalFrames: 100, fps: 0, eta: 0, phase: 'audio'));
    await pumpEvents();
    expect(host.statuses.last.encodedSeconds, 0);
    expect(host.statuses.last.running, isFalse);
    expect(host.statuses.last.phase, 'audio');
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
    for (var i = 0; i < 100 && host.loads.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(host.loads, hasLength(1), reason: 'the window opens at once');
    expect(runner.started, isEmpty);
    for (var i = 0; i < 100 && host.statuses.lastOrNull?.phase == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(host.statuses.last.phase, TimedPreviewStatus.waitingForSeekCheck,
        reason: 'the window says what it waits for (task #179)');
    ready.complete();
    await started;
    expect(runner.started, hasLength(1));
    expect(host.statuses.last.phase, isNull);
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

  group('recent clips', () {
    late DateTime now;
    setUp(() {
      now = DateTime(2026, 12, 12, 14, 5, 9);
      controller.dispose();
      controller = TimedPreviewController(
        runnerFactory: () => runner,
        host: host,
        scratchRoot: () async => scratch,
        clock: () => now,
      );
    });

    /// Starts a clip and finishes its encode, writing its file.
    Future<String> finished({String? sourceId}) async {
      await controller.start(request(sourceId: sourceId));
      final path = runner.started.last.outputPath;
      File(path).writeAsStringSync('x');
      await runner.succeed();
      now = now.add(const Duration(minutes: 1));
      return path;
    }

    test('named by the time recorded, newest first, listed in the window', () async {
      await finished();
      await finished();
      expect(controller.clips.map((c) => c.name), ['14:06:09', '14:05:09']);
      expect(host.clips.map((c) => c.name), ['14:06:09', '14:05:09']);
      expect(host.clips.first.title, 'in.mp4 at 0:04.0 (5.0 s)');
      expect(host.clips.first.seconds, 5);
    });

    test('keeps the last five; the oldest file is deleted', () async {
      final paths = [for (var i = 0; i < 6; i++) await finished()];
      expect(controller.clips, hasLength(TimedPreviewController.maxClips));
      expect(File(paths.first).existsSync(), isFalse);
      for (final p in paths.skip(1)) {
        expect(File(p).existsSync(), isTrue);
      }
      expect(host.clips.map((c) => c.clipId),
          controller.clips.map((c) => c.clipId));
    });

    test('rename, and a blank name goes back to the time', () async {
      await finished();
      final id = controller.clips.single.clipId;
      await host.windowAsks(TimedPreviewMessages.rename, {'clipId': id, 'name': '  QTGMC slow '});
      expect(controller.clips.single.name, 'QTGMC slow');
      expect(host.clips.single.name, 'QTGMC slow');
      await host.windowAsks(TimedPreviewMessages.rename, {'clipId': id, 'name': ' '});
      expect(controller.clips.single.name, '14:05:09');
    });

    test('selecting a clip plays it in the current mode with its last status', () async {
      final first = await finished();
      await finished();
      final firstId = controller.clips.last.clipId;
      host.sent.clear();
      await host.windowAsks(TimedPreviewMessages.select, {'clipId': firstId});
      expect(host.loads.single.clipId, firstId);
      expect(host.loads.single.path, first);
      expect(host.loads.single.viewMode, isNull, reason: 'the window keeps its mode');
      expect(host.statuses.single.complete, isTrue);
      expect(controller.clipPath, first);
      expect(runner.started, hasLength(2), reason: 'nothing is encoded again');
    });

    test('selecting a finished clip while another encodes keeps the encode', () async {
      await finished();
      await controller.start(request());
      final encoding = controller.clips.first.clipId;
      await host.windowAsks(
          TimedPreviewMessages.select, {'clipId': controller.clips.last.clipId});
      expect(controller.isEncoding, isTrue);
      expect(runner.cancelCount, 0);
      runner.emitProgress(const ProgressInfo(frame: 50, totalFrames: 125, fps: 50, eta: 1));
      await pumpEvents();
      expect(host.statuses.last.clipId, encoding, reason: 'listed with its progress');
      await host.windowAsks(TimedPreviewMessages.select, {'clipId': encoding});
      expect(host.statuses.last.encodedSeconds, closeTo(2, 1e-9));
    });

    test('closing the window drops the clip being encoded, keeps the rest', () async {
      final kept = await finished();
      await controller.start(request());
      final stopped = runner.started.last.outputPath;
      File(stopped).writeAsStringSync('x');
      await host.userCloses();
      await controller.windowCloseHandled;
      expect(controller.clips, hasLength(1));
      expect(File(kept).existsSync(), isTrue);
      expect(File(stopped).existsSync(), isFalse);
      expect(host.clips, hasLength(1));
    });

    test('a failed clip stays listed with its error', () async {
      await controller.start(request());
      await runner.fail(error: 'boom');
      expect(controller.clips, hasLength(1));
    });

    test('a clip of another video clears the list first', () async {
      final a = await finished(sourceId: 'A');
      await finished(sourceId: 'B');
      expect(controller.clips, hasLength(1));
      expect(File(a).existsSync(), isFalse);
      expect(controller.sourceId, 'B');
    });

    test('clearClips stops, hides the window and deletes every clip', () async {
      final a = await finished(sourceId: 'A');
      await controller.start(request(sourceId: 'A'));
      await controller.clearClips();
      expect(runner.cancelCount, 1);
      expect(host.closes, 1);
      expect(controller.clips, isEmpty);
      expect(host.clips, isEmpty);
      expect(File(a).existsSync(), isFalse);
      expect(controller.sourceId, isNull);
    });
  });
}
