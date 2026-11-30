// The progress panel's Show in Finder/Explorer button and Cancelled step
// (task #148).

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:vapourbox/models/progress_info.dart';
import 'package:vapourbox/models/queue_item.dart';
import 'package:vapourbox/services/file_reveal.dart';
import 'package:vapourbox/viewmodels/main_viewmodel.dart';
import 'package:vapourbox/views/progress_panel.dart';

import 'fakes/fake_job_runner.dart';
import 'fakes/no_source_model_continuity.dart';

void main() {
  late FakeJobRunner runner;
  late MainViewModel vm;
  late Directory dir;
  late List<List<String>> revealed;
  final original = FileReveal.instance;
  // The host's own path style: a fake macOS can't take the folder of a
  // Windows temp path (posix dirname of `C:\\...` is `.`).
  final windows = Platform.isWindows;
  final label = windows ? 'Show in Explorer' : 'Show in Finder';

  setUp(() {
    dir = Directory.systemTemp.createTempSync('vapourbox_progress_panel_');
    runner = FakeJobRunner();
    vm = MainViewModel(
        runner: runner, continuityService: const NoSourceModelContinuity());
    revealed = [];
    FileReveal.instance = FileReveal(
      operatingSystem: windows ? 'windows' : 'macos',
      run: (exe, args) async {
        revealed.add([exe, ...args]);
        return ProcessResult(0, 0, '', '');
      },
    );
  });

  tearDown(() {
    FileReveal.instance = original;
    vm.dispose();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<void> pumpPanel(WidgetTester tester) async {
    await tester.pumpWidget(
      ChangeNotifierProvider<MainViewModel>.value(
        value: vm,
        child: const MaterialApp(home: Scaffold(body: ProgressPanel())),
      ),
    );
  }

  Future<void> startOne(WidgetTester tester) async {
    await tester.runAsync(() async {
      await vm.addMultipleToQueue(['${dir.path}/source.mkv']);
      vm.queue.single.status = QueueItemStatus.ready;
      await vm.startQueueProcessing();
    });
  }

  testWidgets('a running encode can be shown in the file manager',
      (tester) async {
    await startOne(tester);
    await pumpPanel(tester);

    expect(find.text('Cancel'), findsOneWidget);
    await tester.tap(find.text(label));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));

    // Not written yet: its folder opens.
    expect(revealed, [
      [windows ? 'explorer' : 'open', dir.path]
    ]);
  });

  testWidgets('a cancel stays on the panel with the partial output',
      (tester) async {
    await startOne(tester);
    final out = File(runner.started.single.outputPath)
      ..writeAsStringSync('partial');
    await tester.runAsync(vm.cancelProcessing);
    await pumpPanel(tester);

    expect(vm.state, ProcessingState.cancelled);
    expect(find.text('Cancelled'), findsOneWidget);
    expect(find.text(out.path), findsOneWidget);
    expect(find.text(label), findsOneWidget);
    expect(find.text('Delete Partial File'), findsOneWidget);

    await tester.tap(find.text(label));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    expect(revealed, [
      windows
          ? ['explorer', '/select,', out.path.replaceAll('/', r'\')]
          : ['open', '-R', out.path]
    ]);

    await tester.tap(find.text('Done'));
    await tester.pump();
    expect(vm.state, ProcessingState.idle);
    expect(out.existsSync(), isTrue, reason: 'Done keeps the file');
  });

  testWidgets('Delete Partial File asks, then deletes', (tester) async {
    await startOne(tester);
    final out = File(runner.started.single.outputPath)
      ..writeAsStringSync('partial');
    await tester.runAsync(vm.cancelProcessing);
    await pumpPanel(tester);

    await tester.tap(find.text('Delete Partial File'));
    await tester.pumpAndSettle();
    expect(find.text('Delete Partial File?'), findsOneWidget);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    // The delete is real file I/O.
    for (var i = 0; i < 20 && vm.runOutputExists; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(out.existsSync(), isFalse);
    expect(find.text('Delete Partial File'), findsNothing);
    expect(find.text('No output was written.'), findsOneWidget);
    expect(find.text('Done'), findsOneWidget);
  });

  testWidgets('a cancel with nothing written offers only Done',
      (tester) async {
    await startOne(tester);
    await tester.runAsync(vm.cancelProcessing);
    await pumpPanel(tester);

    expect(find.text('No output was written.'), findsOneWidget);
    expect(find.text(label), findsNothing);
    expect(find.text('Delete Partial File'), findsNothing);
    expect(find.text('Done'), findsOneWidget);
  });
}
