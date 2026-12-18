// Keeping the computer awake while VapourBox works unattended (issue #322).
//
// When the view model holds the guard, against a fake; and what the platform
// guard sends: the channel (macOS, Windows) and systemd-inhibit (Linux).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vapourbox/models/progress_info.dart';
import 'package:vapourbox/models/queue_item.dart';
import 'package:vapourbox/services/sleep_guard.dart';
import 'package:vapourbox/viewmodels/main_viewmodel.dart';

import 'fakes/fake_job_runner.dart';
import 'fakes/fake_sleep_guard.dart';
import 'fakes/fake_system_shutdown.dart';
import 'fakes/no_source_model_continuity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MainViewModel holds the sleep guard', () {
    late FakeJobRunner runner;
    late FakeSleepGuard guard;
    late MainViewModel vm;
    late Directory dir;

    Future<void> settle() => Future<void>.delayed(Duration.zero);

    Future<void> startQueue(int n) async {
      await vm.addMultipleToQueue([
        for (var i = 0; i < n; i++) '${dir.path}/video_$i.mkv',
      ]);
      for (final item in vm.queue) {
        item.status = QueueItemStatus.ready;
      }
      await vm.startQueueProcessing();
      await settle();
    }

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('vapourbox_sleep_test');
      runner = FakeJobRunner();
      guard = FakeSleepGuard();
      vm = MainViewModel(
          runner: runner,
          systemShutdown: FakeSystemShutdown(),
          sleepGuard: guard,
          continuityService: const NoSourceModelContinuity());
    });

    tearDown(() async {
      vm.dispose();
      await dir.delete(recursive: true);
    });

    test('not held while idle', () async {
      await vm.addMultipleToQueue(['${dir.path}/idle.mkv']);
      await settle();
      expect(guard.calls, isEmpty);
      expect(vm.wantsAwake, isFalse);
    });

    test('held for the whole run, once, then released', () async {
      await startQueue(3);
      expect(guard.held, isTrue);
      await runner.succeed();
      await runner.fail();
      await settle();
      expect(guard.held, isTrue, reason: 'the run is not over');
      await runner.succeed();
      await settle();
      expect(guard.held, isFalse);
      expect(guard.calls,
          ['hold: VapourBox is processing a video queue', 'release'],
          reason: 'one hold a run, however often the view model changes');
    });

    test('held through a cancel, released when it is done', () async {
      await startQueue(1);
      await vm.cancelProcessing();
      await settle();
      expect(vm.state, ProcessingState.cancelled);
      expect(guard.held, isFalse);
      expect(guard.calls.last, 'release');
    });

    test('held while the encoder finishes a cancelled file', () async {
      runner.emitNothingOnCancel = true;
      await startQueue(1);
      final cancel = vm.cancelProcessing();
      // cancelling, before the fallback stands down
      expect(vm.state, ProcessingState.cancelling);
      expect(vm.wantsAwake, isTrue);
      await cancel;
      await settle();
      expect(guard.held, isFalse);
    });

    test('held through the shutdown countdown, released when cancelled',
        () async {
      await startQueue(1);
      await vm.setShutdownWhenDone(true);
      await runner.succeed();
      await settle();
      expect(vm.shutdownSecondsLeft, isNotNull);
      expect(guard.held, isTrue,
          reason: 'a sleeping Mac would never reach the shutdown');
      expect(guard.calls, hasLength(1), reason: 'never released in between');
      vm.cancelShutdown();
      await settle();
      expect(guard.held, isFalse);
    });

    test('held while a DVD title is extracting', () async {
      await vm.addMultipleToQueue(['${dir.path}/dvd.mpg']);
      vm.queue.single.status = QueueItemStatus.extracting;
      vm.notifyOutputPathsChanged();
      await settle();
      expect(guard.calls, ['hold: VapourBox is importing a DVD title']);
      vm.queue.single.status = QueueItemStatus.ready;
      vm.notifyOutputPathsChanged();
      await settle();
      expect(guard.held, isFalse);
    });

    test('a job that fails to start does not end the hold before the run',
        () async {
      runner.failToStart = true;
      await startQueue(2);
      await settle();
      expect(vm.queue.every((i) => i.status == QueueItemStatus.failed),
          isTrue);
      expect(guard.held, isFalse, reason: 'the run is over');
      expect(guard.calls,
          ['hold: VapourBox is processing a video queue', 'release']);
    });

    test('a guard that fails logs one warning and the run goes on', () async {
      guard.holdFails = 'no sleep guard here';
      await startQueue(2);
      await settle();
      await runner.succeed();
      await settle();
      final warnings = vm.logMessages
          .where((m) => m.message.contains("Couldn't keep the computer awake"))
          .toList();
      expect(warnings, hasLength(1));
      expect(warnings.single.level, LogLevel.warning);
      expect(warnings.single.message, contains('no sleep guard here'));
      expect(runner.isRunning, isTrue, reason: 'the second video started');
    });

    test('released when the view model goes away', () async {
      await startQueue(1);
      vm.dispose();
      await settle();
      expect(guard.held, isFalse);
      // tearDown disposes again: make that harmless.
      vm = MainViewModel(
          runner: FakeJobRunner(),
          systemShutdown: FakeSystemShutdown(),
          sleepGuard: FakeSleepGuard(),
          continuityService: const NoSourceModelContinuity());
    });
  });

  group('PlatformSleepGuard over the channel (macOS, Windows)', () {
    const channel = MethodChannel(sleepGuardChannelName);
    late List<MethodCall> calls;

    setUp(() {
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    for (final os in ['macos', 'windows']) {
      test('$os: hold carries the reason, release follows, once each',
          () async {
        final guard = PlatformSleepGuard(operatingSystem: os);
        expect(await guard.setHeld(false, reason: 'x'), isNull);
        expect(await guard.setHeld(true, reason: 'encoding'), isNull);
        expect(await guard.setHeld(true, reason: 'encoding'), isNull);
        expect(await guard.setHeld(false, reason: 'encoding'), isNull);
        expect(calls.map((c) => c.method), ['hold', 'release']);
        expect(calls.first.arguments, {'reason': 'encoding'});
      });
    }

    test('a runner without the channel is a reason, never a throw', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      final guard = PlatformSleepGuard(operatingSystem: 'macos');
      expect(await guard.setHeld(true, reason: 'x'), contains('sleep guard'));
    });
  });

  group('PlatformSleepGuard on Linux', () {
    test('systemd-inhibit blocks idle sleep while cat reads its stdin',
        () async {
      final started = <List<String>>[];
      late _FakeProcess process;
      final guard = PlatformSleepGuard(
        operatingSystem: 'linux',
        startInhibitor: (exe, args) async {
          started.add([exe, ...args]);
          return process = _FakeProcess();
        },
      );
      expect(await guard.setHeld(true, reason: 'VapourBox is encoding'),
          isNull);
      expect(started.single, [
        'systemd-inhibit',
        '--what=idle:sleep',
        '--who=VapourBox',
        '--why=VapourBox is encoding',
        '--mode=block',
        'cat',
      ]);
      expect(await guard.setHeld(false, reason: ''), isNull);
      expect(process.stdinClosed, isTrue, reason: 'closing stdin releases it');
      expect(process.killed, isFalse);
    });

    test('a systemd-inhibit that exits at once is a reason, not a hold',
        () async {
      final guard = PlatformSleepGuard(
        operatingSystem: 'linux',
        startInhibitor: (exe, args) async => _FakeProcess(
            exitAt: 1, stderrText: 'Failed to inhibit: no logind'),
      );
      final problem = await guard.setHeld(true, reason: 'x');
      expect(problem, contains('exited with 1'));
      expect(problem, contains('no logind'));
      // Nothing is left to release.
      expect(await guard.setHeld(false, reason: ''), isNull);
    });

    test('no systemd-inhibit is a reason', () async {
      final guard = PlatformSleepGuard(
        operatingSystem: 'linux',
        startInhibitor: (exe, args) async =>
            throw ProcessException(exe, args, 'No such file or directory'),
      );
      expect(await guard.setHeld(true, reason: 'x'),
          contains('systemd-inhibit'));
    });
  });
}

/// A `cat` that exits when its stdin closes.
class _FakeProcess implements Process {
  _FakeProcess({int? exitAt, this.stderrText = ''}) {
    if (exitAt != null) _exit.complete(exitAt);
  }

  final String stderrText;
  final _exit = Completer<int>();
  bool stdinClosed = false;
  bool killed = false;

  @override
  late final IOSink stdin = _ClosingSink(() {
    stdinClosed = true;
    if (!_exit.isCompleted) _exit.complete(0);
  });

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => stderrText.isEmpty
      ? const Stream.empty()
      : Stream.value(utf8.encode(stderrText));

  @override
  Future<int> get exitCode => _exit.future;

  @override
  int get pid => 1;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    if (!_exit.isCompleted) _exit.complete(-15);
    return true;
  }
}

class _ClosingSink implements IOSink {
  _ClosingSink(this._onClose);
  final void Function() _onClose;

  @override
  Future<void> close() async => _onClose();

  @override
  Encoding encoding = utf8;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
