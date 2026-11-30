// The Cancelled step (task #148): a cancel leaves the progress panel up on
// `ProcessingState.cancelled`, naming the cancelled video's output, until
// the user presses Done.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vapourbox/models/progress_info.dart';
import 'package:vapourbox/models/queue_item.dart';
import 'package:vapourbox/viewmodels/main_viewmodel.dart';

import 'fakes/fake_job_runner.dart';
import 'fakes/no_source_model_continuity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeJobRunner runner;
  late MainViewModel vm;
  late Directory dir;

  Future<void> seedQueue(int n) async {
    await vm.addMultipleToQueue([
      for (var i = 0; i < n; i++) '${dir.path}/source_$i.mkv',
    ]);
    for (final item in vm.queue) {
      item.status = QueueItemStatus.ready;
    }
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('vapourbox_cancelled_step_');
    runner = FakeJobRunner();
    vm = MainViewModel(
        runner: runner, continuityService: const NoSourceModelContinuity());
  });

  tearDown(() {
    vm.dispose();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('the run\'s output is the encoded video\'s, whichever is selected',
      () async {
    await seedQueue(2);
    final second = vm.queue[1];
    await vm.selectQueueItem(second.id);
    await vm.startQueueProcessing();

    final encoding = runner.started.single.outputPath;
    expect(vm.runOutputPath, encoding);
    expect(vm.outputPath, isNot(encoding),
        reason: 'the selected video is not the one being encoded');

    await vm.cancelProcessing();
    expect(vm.state, ProcessingState.cancelled);
    expect(vm.runOutputPath, encoding);
  });

  test('a partial output the job wrote is offered, and can be deleted',
      () async {
    await seedQueue(1);
    await vm.startQueueProcessing();
    final out = File(runner.started.single.outputPath);
    out.parent.createSync(recursive: true);
    out.writeAsStringSync('partial');

    await vm.cancelProcessing();

    expect(vm.state, ProcessingState.cancelled);
    expect(vm.runOutputExists, isTrue);

    expect(await vm.deletePartialOutput(), isNull);
    expect(out.existsSync(), isFalse);
    expect(vm.runOutputExists, isFalse);
    expect(vm.state, ProcessingState.cancelled,
        reason: 'deleting is not Done; the user still dismisses the step');
  });

  test('an older file the job never touched is not its partial output',
      () async {
    await seedQueue(1);
    // A file at the output path before the run, from an earlier one.
    final out = File(vm.queue.single.outputPath);
    out.parent.createSync(recursive: true);
    out.writeAsStringSync('an earlier, complete encode');
    out.setLastModifiedSync(DateTime(2020));

    await vm.startQueueProcessing();
    await vm.cancelProcessing();

    expect(vm.state, ProcessingState.cancelled);
    expect(vm.runOutputExists, isFalse,
        reason: 'offering to delete it would delete the user\'s earlier '
            'output');
    expect(await vm.deletePartialOutput(), isNull);
    expect(out.existsSync(), isTrue);
  });

  test('nothing written reads as nothing written', () async {
    await seedQueue(1);
    await vm.startQueueProcessing();
    await vm.cancelProcessing();

    expect(vm.state, ProcessingState.cancelled);
    expect(vm.runOutputExists, isFalse);
  });

  test('Done returns to idle and readies the cancelled video', () async {
    await seedQueue(1);
    await vm.startQueueProcessing();
    await vm.cancelProcessing();
    expect(vm.queue.single.status, QueueItemStatus.cancelled);
    expect(vm.canProcess, isFalse,
        reason: 'Start waits for the Cancelled step to be dismissed');

    vm.reset();

    expect(vm.state, ProcessingState.idle);
    expect(vm.queue.single.status, QueueItemStatus.ready);
    expect(vm.canProcess, isTrue);
  });
}
