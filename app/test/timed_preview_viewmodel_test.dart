import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:vapourbox/models/app_shortcut.dart';
import 'package:vapourbox/services/advanced_mode_service.dart';
import 'package:vapourbox/views/preview_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/services/frame_math.dart';
import 'package:vapourbox/services/timed_preview/timed_preview_controller.dart';
import 'package:vapourbox/viewmodels/main_viewmodel.dart';

import 'fakes/fake_job_runner.dart';
import 'fakes/fake_preview_window_host.dart';

/// Task #169: the Preview button's job is the queue's job for the same
/// video, trimmed to the clip and flagged previewClip.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory scratch;
  late FakeJobRunner queueRunner;
  late FakeJobRunner previewRunner;
  late FakePreviewWindowHost host;
  late MainViewModel vm;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    scratch = await Directory.systemTemp.createTemp('timed_preview_vm');
    queueRunner = FakeJobRunner();
    previewRunner = FakeJobRunner();
    host = FakePreviewWindowHost();
    vm = MainViewModel(
      runner: queueRunner,
      timedPreview: TimedPreviewController(
        runnerFactory: () => previewRunner,
        host: host,
        scratchRoot: () async => scratch,
      ),
      saveEncodingSettings: (_) {},
    );
  });

  tearDown(() async {
    vm.dispose();
    await scratch.delete(recursive: true);
  });

  test('nothing to preview without an analysed video', () {
    expect(vm.canStartTimedPreview, isFalse);
  });

  test('5 s from the playhead, the queue job otherwise', () async {
    final item = vm.debugAddQueueItemForTest('/videos/clip.mp4',
        width: 720, height: 576, frameCount: 1000, frameRate: 25);
    item.scrubberPosition = (FrameMath.positionForFrame(400, 1000));
    expect(vm.timedPreviewRangeNow!.startFrame, 400);
    expect(vm.canStartTimedPreview, isTrue);
    await vm.startTimedPreview();

    final job = previewRunner.started.single;
    expect(job.previewClip, isTrue);
    expect(job.startFrame, 400);
    expect(job.endFrame, 524);
    expect(job.totalFrames, 125);
    expect(job.outputPath, isNot(item.outputPath));

    final queueJob = vm.encodeJobFor(item, id: job.id, outputPath: job.outputPath,
        startFrame: 400, endFrame: 524, totalFrames: 125, previewClip: true);
    expect(job.toJson(), queueJob.toJson());
    expect(host.loads.single.title, 'clip.mp4 at 0:16.0 (5.0 s)');
    expect(host.loads.single.viewMode, vm.previewViewMode.name);
    expect(queueRunner.started, isEmpty);
  });

  test('stops at the out point', () async {
    final item = vm.debugAddQueueItemForTest('/videos/clip.mp4',
        width: 720, height: 576, frameCount: 1000, frameRate: 25);
    item.inPoint = FrameMath.positionForFrame(100, 1000);
    item.outPoint = FrameMath.positionForFrame(450, 1000);
    item.scrubberPosition = (FrameMath.positionForFrame(400, 1000));
    await vm.startTimedPreview();
    expect(previewRunner.started.single.endFrame, 450);
    expect(previewRunner.started.single.totalFrames, 51);
  });

  test('formatTimecode', () {
    expect(MainViewModel.formatTimecode(0), '0:00.0');
    expect(MainViewModel.formatTimecode(16), '0:16.0');
    expect(MainViewModel.formatTimecode(75.25), '1:15.3');
    expect(MainViewModel.formatTimecode(3725), '1:02:05.0');
  });

  group('the Preview button', () {
    Future<void> pump(WidgetTester tester, double width) async {
      await tester.binding.setSurfaceSize(Size(width, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ChangeNotifierProvider<AdvancedModeService>.value(
          value: AdvancedModeService.instance,
          child: ChangeNotifierProvider<MainViewModel>.value(
            value: vm,
            child: const MaterialApp(home: Scaffold(body: PreviewPanel())),
          ),
        ),
      );
      await tester.pump();
    }

    for (final width in [1400.0, 900.0, 640.0]) {
      testWidgets('is there and fits at $width px', (tester) async {
        vm.debugAddQueueItemForTest('/videos/clip.mp4',
            width: 720, height: 576, frameCount: 1000, frameRate: 25);
        await pump(tester, width);
        expect(tester.takeException(), isNull, reason: 'no overflow');
        expect(find.byKey(const Key('timed-preview-button')), findsOneWidget);
        expect(find.text('5 s'), findsOneWidget);

        await tester.runAsync(() async {
          await tester.tap(find.byKey(const Key('timed-preview-button')));
          await _until(() => previewRunner.started.isNotEmpty);
        });
        expect(previewRunner.started, hasLength(1));
      });
    }

    testWidgets('the length menu offers 1, 2, 5, 10 and 30 s', (tester) async {
      vm.debugAddQueueItemForTest('/videos/clip.mp4',
          width: 720, height: 576, frameCount: 1000, frameRate: 25);
      await pump(tester, 1400);
      await tester.tap(find.byKey(const Key('timed-preview-length')));
      await tester.pumpAndSettle();
      for (final s in [1, 2, 5, 10, 30]) {
        expect(find.text('$s seconds'), findsOneWidget);
      }
      await tester.runAsync(() async {
        await tester.tap(find.text('10 seconds'));
        await _until(() => vm.timedPreview.seconds == 10);
      });
      await tester.pumpAndSettle();
      expect(vm.timedPreview.seconds, 10);
      expect(find.text('10 s'), findsOneWidget);
    });

    testWidgets('disabled with no video', (tester) async {
      await pump(tester, 1400);
      await tester.tap(find.byKey(const Key('timed-preview-button')),
          warnIfMissed: false);
      expect(previewRunner.started, isEmpty);
    });
  });

  test('Space is the Preview shortcut', () {
    expect(AppShortcut.timedPreview.key, LogicalKeyboardKey.space);
    expect(AppShortcut.timedPreview.tooltipFor('x'), contains('Space'));
  });

  test('the clips are cleared when another video is selected', () async {
    final a = vm.debugAddQueueItemForTest('/videos/a.mp4',
        width: 720, height: 576, frameCount: 1000, frameRate: 25);
    final b = vm.debugAddQueueItemForTest('/videos/b.mp4',
        width: 720, height: 576, frameCount: 1000, frameRate: 25);
    await vm.selectQueueItem(a.id);
    await vm.startTimedPreview();
    await previewRunner.succeed();
    expect(vm.timedPreview.clips, hasLength(1));
    expect(vm.timedPreview.sourceId, a.id);
    await vm.selectQueueItem(b.id);
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(vm.timedPreview.clips, isEmpty);
    expect(host.clips, isEmpty);
  });
}

/// Waits for [done] in real time, up to 10 s: the tap starts work (the
/// preferences write, the scratch directory) that a slow CI runner can take
/// well over a fixed 50 ms to finish. The test's own expectation then says
/// what was missing.
Future<void> _until(bool Function() done) async {
  final stop = DateTime.now().add(const Duration(seconds: 10));
  while (!done() && DateTime.now().isBefore(stop)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
