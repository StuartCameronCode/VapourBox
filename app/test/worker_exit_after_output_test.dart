// A job's result is read after the worker's stdout has closed (task #165).
//
// `Process.exitCode` does not wait for the stdout listener. On the Windows
// nightly runners it completed while the worker's last line,
// `{"type":"complete","success":true}`, was still in the pipe, so a
// successful encode read as "Worker exited with code 0" in the test harness,
// and the app's WorkerManager would report it as "Worker exited without
// reporting a result" and mark the item failed.

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:vapourbox/services/worker_manager.dart';

void main() {
  group('exitAfterOutput', () {
    test('the exit waits for stdout: the complete line handled after the exit still counts',
        () async {
      final exit = Completer<int>();
      final stdoutClosed = Completer<void>();
      CompletionResult? pending;

      // As startJob wires it: the exit handler reads the pending completion.
      final reported = WorkerManager.exitAfterOutput(exit.future, stdoutClosed.future)
          .then((code) => WorkerManager.completionFor(
              cancelRequested: false, pending: pending, lastError: null, exitCode: code));

      // The exit arrives first, the complete line after it, then the pipe closes.
      exit.complete(0);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      pending = const CompletionResult(success: true, outputPath: '/out.mp4');
      stdoutClosed.complete();

      final result = await reported;
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(result.outputPath, '/out.mp4');
    });

    test('a pipe that never closes delays the result by the limit only', () async {
      final sw = Stopwatch()..start();
      final code = await WorkerManager.exitAfterOutput(
          Future.value(3), Completer<void>().future,
          limit: const Duration(milliseconds: 100));
      expect(code, 3);
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('startJob reads the result through it, with stdout\'s close wired up', () {
      final source = File('lib/services/worker_manager.dart')
          .readAsStringSync()
          .replaceAll('\r\n', '\n');
      expect(source, contains('exitAfterOutput(_process!.exitCode, stdoutClosed.future)'));
      expect(source, contains('.listen(_handleStdoutLine, onDone: closed, onError: closed)'));
      expect(source, isNot(contains('_process!.exitCode.then(')),
          reason: 'reading the result on the exit alone is the task #165 race');
    });
  });
}
