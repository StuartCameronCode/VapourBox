// Every Windows job that runs the Flutter tests keeps a native crash's
// minidump, analyses it on failure and uploads it (task #158).
//
// Windows keeps nothing of a crash by default: a vspipe that died with
// 0xC0000005 in the nightly format sweep was only "exit -1073741819" in the
// test output, on three nights, with nothing that named the plugin. So
// `.github/scripts/enable-crash-dumps.ps1` turns on Windows Error
// Reporting's LocalDumps before the tests, `print-crash-reports.py` runs cdb
// over the dumps when a step fails, and the dumps are uploaded. This checks
// every workflow, including ones added later.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/worker_harness.dart';
import 'workflow_caches_test.dart' show workflowSteps;
import 'workflow_windows_unzip_test.dart' show runsOnWindows, workflowJobs;

const enableDumps = '.github/scripts/enable-crash-dumps.ps1';

/// Starts the tests with Windows' default error mode (task #192): an inherited
/// SEM_NOGPFAULTERRORBOX turns the dumps off for every process below it.
const defaultErrorMode = 'default-error-mode.py';
const printReports = '.github/scripts/print-crash-reports.py';

/// Measurement records that run vspipe their own way and keep their own
/// dumps (task #122's `localdumps` arm), left as they were measured.
/// Task #192's replays under its own debugger, which prints the stacks itself.
const exempt = {
  'repro-vspipe-exit.yml',
  'repro-windows-stabilize.yml',
  'repro-windows-access-violation.yml',
};

bool _isCode(String l) => !l.trimLeft().startsWith('#');

/// Problems with a workflow's Windows test jobs, one line each, and how many
/// such jobs it has.
(List<String>, int) crashDumpProblems(String name, String text) {
  final problems = <String>[];
  var jobs = 0;
  for (final MapEntry(key: job, value: body) in workflowJobs(text).entries) {
    if (!runsOnWindows(body)) continue;
    final steps = workflowSteps(body).map((s) => s.where(_isCode).toList()).toList();
    final tests = steps.indexWhere((s) => s.any((l) => l.contains('flutter test')));
    if (tests < 0) continue;
    jobs++;
    final enable = steps.indexWhere((s) => s.any((l) => l.contains(enableDumps)));
    if (enable < 0 || enable > tests) {
      problems.add('$name: job "$job" runs flutter test on Windows without first running $enableDumps');
    }
    for (final step in steps) {
      // `>-` folds its lines, so the launcher may be on the line or before it.
      if (step.any((l) => l.contains('flutter test')) && !step.any((l) => l.contains(defaultErrorMode))) {
        problems.add('$name: job "$job" runs flutter test on Windows without $defaultErrorMode');
      }
    }
    bool onFailure(List<String> s) => s.any((l) => RegExp(r'^\s*if:.*failure\(\)').hasMatch(l));
    final report = steps.indexWhere((s) => s.any((l) => l.contains(printReports)));
    if (report < tests || !onFailure(steps[report]) ||
        steps[report].any((l) => l.contains("runner.os != 'Windows'"))) {
      problems.add('$name: job "$job" does not run $printReports on Windows after a failure');
    }
    final upload = steps.indexWhere(
        (s) => s.any((l) => l.contains('actions/upload-artifact')) && s.any((l) => l.contains('dumps/*.dmp')));
    if (upload < tests || !onFailure(steps[upload])) {
      problems.add('$name: job "$job" does not upload dumps/*.dmp after a failure');
    }
  }
  return (problems, jobs);
}

void main() {
  final root = WorkerHarness.repoRoot;
  final files = Directory(p.join(root, '.github', 'workflows'))
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.yml') || f.path.endsWith('.yaml'))
      .where((f) => !exempt.contains(p.basename(f.path)))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));

  test('every Windows test job keeps, analyses and uploads crash dumps', () {
    var jobs = 0;
    final problems = <String>[];
    for (final f in files) {
      final (found, count) = crashDumpProblems(p.basename(f.path), f.readAsStringSync());
      problems.addAll(found);
      jobs += count;
    }
    // ci-test's flutter job and nightly's windows job.
    expect(jobs, greaterThanOrEqualTo(2));
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('the dump script writes LocalDumps for vspipe and never fails the job', () {
    final text = File(p.join(root, enableDumps)).readAsStringSync().replaceAll('\r\n', '\n');
    expect(text, contains(r'Windows Error Reporting\LocalDumps'));
    expect(text, contains("'vspipe.exe'"));
    expect(text, contains('DumpFolder'));
    expect(text, contains('VAPOURBOX_DUMP_DIR'), reason: 'print-crash-reports.py reads it');
    expect(text.trimRight(), endsWith('exit 0'));
    // The keys alone never proved a dump is written (task #192).
    expect(text, contains('check-crash-dumps.py'));
    final check = File(p.join(root, '.github', 'scripts', 'check-crash-dumps.py'))
        .readAsStringSync()
        .replaceAll('\r\n', '\n');
    expect(check, contains('::warning::a crashed process left no minidump'));
    // A minidump, never a full one: MiniDumpWithFullMemory (0x2) would write
    // a vspipe's whole frame cache, hundreds of MB per crash.
    final flags = RegExp(r'CustomDumpFlags\s+-PropertyType\s+DWord\s+-Value\s+0x([0-9a-fA-F]+)')
        .firstMatch(text);
    expect(flags, isNotNull, reason: 'CustomDumpFlags not found');
    expect(int.parse(flags!.group(1)!, radix: 16) & 0x2, 0,
        reason: 'CustomDumpFlags includes MiniDumpWithFullMemory');
  });

  test('the check finds a Windows test job without dumps', () {
    const bad = '''
name: x
on: push
jobs:
  win:
    runs-on: windows-latest
    steps:
      - name: Tests
        run: cd app && flutter test
      - name: Keep crash dumps
        run: .github/scripts/enable-crash-dumps.ps1 dumps
      - name: Crash reports (on failure)
        if: failure() && runner.os != 'Windows'
        run: python .github/scripts/print-crash-reports.py
  good:
    runs-on: windows-2025
    steps:
      - name: Keep crash dumps
        run: .github/scripts/enable-crash-dumps.ps1 dumps
      - name: Tests
        run: cd app && python ../.github/scripts/default-error-mode.py flutter test
      - name: Crash dumps (on failure)
        if: failure()
        run: python .github/scripts/print-crash-reports.py
      - name: Upload
        if: failure()
        uses: actions/upload-artifact@v6
        with:
          path: dumps/*.dmp
  mac:
    runs-on: macos-15
    steps:
      - run: flutter test
''';
    final (problems, jobs) = crashDumpProblems('bad.yml', bad);
    expect(jobs, 2);
    expect(problems, hasLength(4), reason: problems.join('\n'));
    expect(problems.every((l) => l.contains('job "win"')), isTrue, reason: problems.join('\n'));
  });
}
