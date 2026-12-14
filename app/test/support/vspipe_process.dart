/// vspipe for tests that run it directly, without the worker (task #124).
///
/// On Windows, Defender's real-time protection sometimes suspends vspipe's
/// last thread in `ExitProcess`. vspipe has finished its work and printed
/// its final line, but the process never ends and its pipes stay open
/// (task #122, docs/reports/task-122-vspipe-exit-hang). The worker guards
/// against this in `worker/src/vspipe_exit.rs`. A test that ran vspipe with
/// `Process.run` waited until package:test's timeout instead: the
/// DCTFilter stress test, 13 vspipes in a row, timed out on about one
/// Windows nightly leg in three.
///
/// [runVspipe] applies the worker's rule. After a final line (R78's `main`
/// prints one just before it returns), vspipe gets the same grace
/// (`VAPOURBOX_VSPIPE_EXIT_GRACE_SECS`, default 30 s, 0 = forever) to exit.
/// After that, [describeHang] records its stacks (cdb on Windows shows the
/// suspended thread), on Windows the process is resumed (which ends
/// Defender's hold, task #159), and if it is still there it is killed. If it
/// finished cleanly, the run counts as it would have. That is not a retry: the graph ran once,
/// and only the wait for a finished process is bounded.
///
/// Without a final line nothing is assumed. Past [timeout] (counted only
/// while no final line has been printed) the process is
/// described and killed, and a [BoundedTimeout] names it, as `runBounded`
/// does. `-i` (info) runs print no final line, so only that limit applies
/// to them.
///
/// The final-line rule is a twin of `vspipe_exit::final_kind`, pinned by
/// `vspipe_process_test.dart` (docs/TWINS.md).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:vapourbox/services/process_tree.dart';

import 'bounded_process.dart';

/// The worker's `vspipe_exit::DEFAULT_GRACE`.
const vspipeDefaultExitGrace = Duration(seconds: 30);

/// The worker's `vspipe_exit::GRACE_ENV`.
const vspipeExitGraceEnv = 'VAPOURBOX_VSPIPE_EXIT_GRACE_SECS';

/// How long a killed vspipe may take to be gone (the worker's `KILL_WAIT`).
const _killWait = Duration(seconds: 60);

/// How long a resumed vspipe may take to exit by itself (the worker's
/// `RESUME_WAIT`, task #159).
const _resumeWait = Duration(seconds: 2);

/// Windows: `NtResumeProcess` on [pid], as the worker's
/// `vspipe_exit::resume_process` does before it kills a stuck vspipe
/// (task #159: a resume ends Defender's hold, a TerminateProcess did not).
/// Through PowerShell, since this is test code. False if it could not be
/// asked; never throws.
Future<bool> resumeWindowsProcess(int pid) async {
  if (!Platform.isWindows) return false;
  const script = r'''
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class VbNt {
    [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr h);
    [DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
}
"@
$h = [VbNt]::OpenProcess(0x0800, $false, [int]$env:VB_RESUME_PID)
if ($h -eq [IntPtr]::Zero) { exit 2 }
$st = [VbNt]::NtResumeProcess($h)
[VbNt]::CloseHandle($h) | Out-Null
if ($st -lt 0) { exit 3 }
''';
  try {
    final r = await Process.run('powershell', ['-NoProfile', '-NonInteractive', '-Command', script],
            environment: {'VB_RESUME_PID': '$pid'})
        .timeout(const Duration(seconds: 30));
    return r.exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// What a final line says.
enum VspipeFinalKind { output, error }

/// The error lines R78's `main` returns 1 after: the worker's
/// `ERROR_PREFIXES`, in the same order.
const vspipeFinalErrorPrefixes = [
  'Script evaluation failed:',
  'Failed to retrieve output node',
  'Cannot output clips with varying dimensions',
  "Error: can't apply selected header type to video",
  "Error: can't apply apply selected header type to audio",
  'Error: can only apply y4m headers to',
  'Error: no y4m identifier exists for current format',
  'Error: fwrite() call failed when writing initial header',
  'Error: failed to write timecodes file header',
  'Error: failed to write JSON file header',
  'Error: failed to finalize JSON file',
  'Error: cannot create valid w64 header',
  'Error: cannot create valid wav header',
  'Failed to initialize VSScript',
  'Failed to get VapourSynth API pointer',
  'Failed to create core',
];

final _outputSummary = RegExp(r'^Output \d+ (frames|samples) in [\d.]+ seconds');

/// [line] of vspipe's stderr is one its `main` prints just before
/// returning: `Output N frames in …`, or one of [vspipeFinalErrorPrefixes].
VspipeFinalKind? vspipeFinalKind(String line) {
  final l = line.replaceAll(RegExp(r'[\r\n]+$'), '');
  if (_outputSummary.hasMatch(l)) return VspipeFinalKind.output;
  return vspipeFinalErrorPrefixes.any(l.startsWith) ? VspipeFinalKind.error : null;
}

/// The grace a vspipe gets after its final line, from [vspipeExitGraceEnv];
/// null waits forever (the variable set to 0).
Duration? vspipeExitGrace([Map<String, String>? environment]) {
  final raw = (environment ?? Platform.environment)[vspipeExitGraceEnv];
  final secs = raw == null ? null : int.tryParse(raw.trim());
  if (secs == null) return vspipeDefaultExitGrace;
  return secs == 0 ? null : Duration(seconds: secs);
}

/// A finished [runVspipe].
class VspipeRun {
  VspipeRun({
    required this.result,
    required this.elapsed,
    this.finalLine,
    this.sawError = false,
    this.exitStuck = false,
    this.hang = '',
  });

  /// As `Process.run` returns it. [ProcessResult.exitCode] is vspipe's own,
  /// or, when [exitStuck], 0 if it [finishedCleanly] and 1 if not.
  final ProcessResult result;

  /// From start until the process was gone (or stopped).
  final Duration elapsed;

  /// The final line vspipe printed, if any.
  final String? finalLine;

  /// An `Error:` line came before the final line: a frame failed, so the
  /// output was not all written, whatever `Output N frames` says.
  final bool sawError;

  /// vspipe printed its final line but had not exited after the grace, and
  /// was stopped (task #122).
  final bool exitStuck;

  /// [describeHang]'s report, taken before a stuck vspipe was killed.
  final String hang;

  /// vspipe's own verdict: an `Output` line and no error before it.
  bool get finishedCleanly =>
      finalLine != null && vspipeFinalKind(finalLine!) == VspipeFinalKind.output && !sawError;

  /// Whether vspipe made every frame of its graph: its exit code, except for
  /// a run [exitStuck] in its exit, which is judged by its own final line.
  ///
  /// A stuck run whose kill had not landed after `_killWait` reports exit 1
  /// (as the worker fails such a job, task #159), although its `Output N
  /// frames` line says the graph ran to the end. A test that asks whether a
  /// graph crashed (the stress tests of tasks #96 and #98) asks this; on the
  /// Windows nightly a Defender-held vspipe read as DCTFilter's race twice on
  /// 2026-12-02 (task #165).
  bool get ranToEnd => exitStuck ? finishedCleanly : result.exitCode == 0;

  /// vspipe's `Output N frames in X seconds` line, if it printed one.
  String? get outputSummary =>
      finalLine != null && vspipeFinalKind(finalLine!) == VspipeFinalKind.output
          ? finalLine!.trim()
          : null;
}

/// cdb's `Suspend: N` for the stuck thread, when the stacks show one
/// (non-invasive attach adds 1, so 2 means suspended once).
String _suspendNote(String hang) {
  final m = RegExp(r'Suspend: (\d+)').firstMatch(hang);
  return m == null ? '' : '; cdb: Suspend: ${m.group(1)}';
}

/// Runs vspipe, applying the worker's exit rule (see the library comment).
///
/// [stdin], when given, is written to vspipe's stdin after both output
/// pipes are being read, and never awaited (CLAUDE.md, "Feeding a test
/// clip to vspipe's stdin"). stdout is a [String] (UTF-8) unless
/// [binaryStdout], then a [Uint8List]. [onStderrLine] sees each stderr line
/// as it arrives. [grace] overrides [vspipeExitGrace].
Future<VspipeRun> runVspipe(
  String vspipe,
  List<String> arguments, {
  required String label,
  Map<String, String>? environment,
  Duration timeout = const Duration(minutes: 10),
  List<int>? stdin,
  bool binaryStdout = false,
  Duration? grace,
  void Function(String line)? onStderrLine,
}) async {
  final exitGrace = grace ?? vspipeExitGrace(environment);
  final watch = Stopwatch()..start();
  final process = await Process.start(vspipe, arguments, environment: environment);
  final out = BytesBuilder(copy: false);
  final err = StringBuffer();
  String? finalLine;
  var sawError = false;
  final stuck = Completer<void>();
  Timer? graceTimer;

  final outDone = process.stdout.listen(out.add).asFuture<void>();
  final errDone = process.stderr
      .transform(const Utf8Decoder(allowMalformed: true))
      .transform(const LineSplitter())
      .listen((line) {
    err.writeln(line);
    onStderrLine?.call(line);
    final kind = vspipeFinalKind(line);
    if (kind == null) {
      if (line.startsWith('Error:')) sawError = true;
      return;
    }
    finalLine = line.trim();
    if (exitGrace != null && graceTimer == null) {
      graceTimer = Timer(exitGrace, () {
        if (!stuck.isCompleted) stuck.complete();
      });
    }
  }).asFuture<void>();

  if (stdin != null) {
    unawaited(() async {
      try {
        process.stdin.add(stdin);
        await process.stdin.close();
      } catch (_) {
        // Broken pipe: vspipe read what it needed and exited.
      }
    }());
  }

  // The limit applies only until a final line: after one, the grace
  // decides (a graph that finished near its limit and then stuck in its
  // exit is the #122 case, not a hang).
  final limit = Completer<void>();
  final limitTimer = Timer(timeout, () {
    if (finalLine == null && !limit.isCompleted) limit.complete();
  });

  const exited = 0, stopped = 1, timedOut = 2;
  final which = await Future.any<int>([
    process.exitCode.then((_) => exited),
    stuck.future.then((_) => stopped),
    limit.future.then((_) => timedOut),
  ]);
  graceTimer?.cancel();
  limitTimer.cancel();

  Future<void> drain() => Future.wait([outDone, errDone])
      .timeout(const Duration(seconds: 5), onTimeout: () => []);

  Object stdoutOf() {
    final bytes = out.takeBytes();
    return binaryStdout ? bytes : utf8.decode(bytes, allowMalformed: true);
  }

  if (which == exited) {
    final code = await process.exitCode;
    await drain();
    watch.stop();
    return VspipeRun(
      result: ProcessResult(process.pid, code, stdoutOf(), err.toString()),
      elapsed: watch.elapsed,
      finalLine: finalLine,
      sawError: sawError,
    );
  }

  final hang = await describeHang(process.pid);
  // After a final line, a vspipe Defender holds in its exit is resumed
  // first, as the worker does (task #159); without one, it is a hang.
  var resumed = '';
  var gone = false;
  if (which == stopped && await resumeWindowsProcess(process.pid)) {
    final resumeWatch = Stopwatch()..start();
    gone = await process.exitCode
        .then((_) => true)
        .timeout(_resumeWait, onTimeout: () => false);
    resumed = gone
        ? '; resumed, it exited after ${(resumeWatch.elapsedMilliseconds / 1000).toStringAsFixed(2)} s'
        : '; resumed, it had not exited after ${_resumeWait.inSeconds} s';
  }
  if (!gone) {
    await ProcessTree.killTree(process, ProcessSignal.sigkill);
    // Also vspipe itself, directly (TerminateProcess on Windows): taskkill
    // can answer "not found" (128, which killTree takes as done) for a
    // process already in its exit, and then nothing terminated it. The
    // nightly's six "still there" kills were all through taskkill, while a
    // TerminateProcess ended a held vspipe at once (task #159).
    process.kill(ProcessSignal.sigkill);
    gone = await process.exitCode
        .then((_) => true)
        .timeout(_killWait, onTimeout: () => false);
  }
  await drain();
  watch.stop();

  if (which == timedOut) {
    final lines = err.toString().trimRight().split('\n');
    throw BoundedTimeout(
        label,
        timeout,
        [vspipe, ...arguments].join(' '),
        '${gone ? '' : '(the killed process was still there after '
            '${_killWait.inSeconds} s)\n'}$hang',
        lines.sublist(lines.length > 20 ? lines.length - 20 : 0).join('\n'));
  }

  final clean = finalLine != null &&
      vspipeFinalKind(finalLine!) == VspipeFinalKind.output &&
      !sawError;
  final note = '$label: vspipe printed its final line ("$finalLine") but had '
      'not exited after ${exitGrace!.inSeconds} s, so it was stopped (on '
      'Windows, Defender suspends it in ExitProcess: task #122)${_suspendNote(hang)}$resumed'
      '${gone ? '' : '; the killed process was still there after ${_killWait.inSeconds} s'}';
  // ignore: avoid_print
  print(note);
  return VspipeRun(
    result: ProcessResult(process.pid, clean && gone ? 0 : 1, stdoutOf(),
        '$err$note\n${clean ? '' : hang}'),
    elapsed: watch.elapsed,
    finalLine: finalLine,
    sawError: sawError,
    exitStuck: true,
    hang: hang,
  );
}
