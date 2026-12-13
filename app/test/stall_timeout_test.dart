// Settings -> General -> Stalled Jobs (issue #314): the service that keeps the
// limit, the panel that sets it, and the encode job that carries it to the
// worker (whose precedence, env var > job > 600 s, is tested in Rust:
// `pipeline_executor::tests::test_stall_timeout_*`).

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/queue_item.dart';
import 'package:vapourbox/models/video_job.dart';
import 'package:vapourbox/services/stall_timeout_service.dart';
import 'package:vapourbox/viewmodels/main_viewmodel.dart';
import 'package:vapourbox/views/settings/stall_timeout_section.dart';

import 'fakes/fake_job_runner.dart';
import 'fakes/no_source_model_continuity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<StallTimeoutService> loaded([Map<String, Object> saved = const {}]) async {
    SharedPreferences.setMockInitialValues(saved);
    final service = StallTimeoutService.forTesting();
    await service.initialize();
    return service;
  }

  group('StallTimeoutService', () {
    test('nothing saved: the job carries nothing and the panel shows 10 min on',
        () async {
      final service = await loaded();
      expect(service.jobValue, isNull,
          reason: 'null means the worker default, so an untouched install '
              'behaves as before');
      expect(service.enabled, isTrue);
      expect(service.minutes, StallTimeoutService.defaultMinutes);
      expect(StallTimeoutService.defaultMinutes * 60, 600,
          reason: "the panel's default must be the worker's");
    });

    test('minutes are stored as seconds, clamped', () async {
      final service = await loaded();
      await service.setMinutes(30);
      expect(service.jobValue, 1800);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('stallTimeoutSecs'), 1800);

      await service.setMinutes(0);
      expect(service.minutes, StallTimeoutService.minMinutes);
      expect(service.jobValue, 60);
      await service.setMinutes(100000);
      expect(service.minutes, StallTimeoutService.maxMinutes);
      expect(service.jobValue, StallTimeoutService.maxMinutes * 60);
    });

    test('switching off sends 0, and switching on restores the minutes',
        () async {
      final service = await loaded();
      await service.setMinutes(45);
      await service.setEnabled(false);
      expect(service.jobValue, 0);
      expect(service.enabled, isFalse);
      expect(service.minutes, 45);

      await service.setEnabled(true);
      expect(service.jobValue, 45 * 60);
    });

    test('the saved value and the minutes survive a restart', () async {
      var service = await loaded({'stallTimeoutSecs': 1800});
      expect(service.jobValue, 1800);
      expect(service.minutes, 30);

      service = await loaded({'stallTimeoutSecs': 0, 'stallTimeoutSecsLastMinutes': 20});
      expect(service.enabled, isFalse);
      expect(service.jobValue, 0);
      expect(service.minutes, 20);
    });

    test('a negative saved value reads as never set', () async {
      final service = await loaded({'stallTimeoutSecs': -5});
      expect(service.jobValue, isNull);
      expect(service.enabled, isTrue);
    });
  });

  group('StallTimeoutSection', () {
    Future<StallTimeoutService> pump(WidgetTester tester) async {
      final service = await loaded();
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(body: StallTimeoutSection(service: service))));
      return service;
    }

    TextField field(WidgetTester tester) => tester.widget<TextField>(
        find.byKey(const ValueKey('stallTimeoutMinutes')));

    testWidgets('the switch turns the limit off and disables the minutes',
        (tester) async {
      final service = await pump(tester);
      expect(field(tester).enabled, isTrue);
      expect(field(tester).controller!.text, '10');

      await tester.tap(find.byKey(const ValueKey('stallTimeoutSwitch')));
      await tester.pumpAndSettle();
      expect(service.jobValue, 0);
      expect(field(tester).enabled, isFalse);

      await tester.tap(find.byKey(const ValueKey('stallTimeoutSwitch')));
      await tester.pumpAndSettle();
      expect(service.jobValue, 600);
      expect(field(tester).enabled, isTrue);
    });

    testWidgets('typed minutes are saved on submit, clamped', (tester) async {
      final service = await pump(tester);
      final minutes = find.byKey(const ValueKey('stallTimeoutMinutes'));

      await tester.enterText(minutes, '25');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(service.jobValue, 1500);

      await tester.enterText(minutes, '99999');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(service.minutes, StallTimeoutService.maxMinutes);
      expect(field(tester).controller!.text, '${StallTimeoutService.maxMinutes}');
    });

    testWidgets('submitting the default unchanged saves nothing',
        (tester) async {
      final service = await pump(tester);
      await tester.tap(find.byKey(const ValueKey('stallTimeoutMinutes')));
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(service.jobValue, isNull,
          reason: 'an untouched setting must keep the worker default');
    });

    testWidgets('a typed value is kept when Settings closes with focus in it',
        (tester) async {
      final service = await pump(tester);
      await tester.enterText(
          find.byKey(const ValueKey('stallTimeoutMinutes')), '40');
      // Close without pressing Enter or moving focus.
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpAndSettle();
      expect(service.jobValue, 40 * 60);
    });
  });

  group('the encode job', () {
    Future<VideoJob> startedJob(int? Function() stallTimeoutSecs) async {
      final runner = FakeJobRunner();
      final vm = MainViewModel(
        runner: runner,
        continuityService: const NoSourceModelContinuity(),
        stallTimeoutSecs: stallTimeoutSecs,
      );
      addTearDown(vm.dispose);
      await vm.addMultipleToQueue(['/tmp/vapourbox_stall_test.mkv']);
      vm.queue.single.status = QueueItemStatus.ready;
      await vm.startQueueProcessing();
      expect(runner.started, hasLength(1));
      return runner.started.single;
    }

    test('carries the setting, read when the job starts', () async {
      int? value = 1800;
      final job = await startedJob(() => value);
      expect(job.stallTimeoutSecs, 1800);
      expect(job.toJson()['stallTimeoutSecs'], 1800);
    });

    test('carries 0 when the limit is off', () async {
      expect((await startedJob(() => 0)).stallTimeoutSecs, 0);
    });

    test('carries nothing when the setting was never touched', () async {
      final job = await startedJob(() => null);
      expect(job.stallTimeoutSecs, isNull);
      expect(job.toJson()['stallTimeoutSecs'], isNull);
    });
  });
}
