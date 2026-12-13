// Every Windows job puts an `unzip` on PATH before Setup Flutter (task #172).
//
// subosito/flutter-action's setup.sh unpacks the Flutter SDK zip with
// `unzip`, and from runner image 20261207 Windows has none (Git for Windows
// stopped shipping it). `.github/scripts/provide-unzip.sh` adds an unzip
// that runs Windows' own tar.exe when the image has none, so a Windows job
// that reaches flutter-action without running it first fails in Setup
// Flutter. This checks every workflow, including ones added later.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/worker_harness.dart';
import 'workflow_caches_test.dart' show workflowSteps;

const provideUnzip = '.github/scripts/provide-unzip.sh';

/// The jobs of a workflow file, by name, each as its text: a job is a key
/// one level under `jobs:` and runs to the next such key.
Map<String, String> workflowJobs(String text) {
  final lines = text.replaceAll('\r\n', '\n').split('\n');
  int indentOf(String l) => l.length - l.trimLeft().length;
  final jobs = <String, String>{};
  final start = lines.indexWhere((l) => l.trimRight() == 'jobs:');
  if (start < 0) return jobs;
  int? jobIndent;
  String? name;
  final body = <String>[];
  void flush() {
    if (name != null) jobs[name] = body.join('\n');
    body.clear();
  }

  for (final l in lines.skip(start + 1)) {
    final blank = l.trim().isEmpty || l.trimLeft().startsWith('#');
    if (!blank && indentOf(l) == 0) break;
    if (!blank && l.trimRight().endsWith(':') && (jobIndent == null || indentOf(l) == jobIndent)) {
      jobIndent = indentOf(l);
      flush();
      name = l.trim().substring(0, l.trim().length - 1);
      continue;
    }
    body.add(l);
  }
  flush();
  return jobs;
}

bool _isCode(String l) => !l.trimLeft().startsWith('#');

/// Whether a job runs on Windows: `runs-on` names a windows label, or its
/// matrix lists a windows runner (ci-test.yml).
bool runsOnWindows(String job) => job
    .split('\n')
    .where(_isCode)
    .any((l) => RegExp(r'(runs-on|runner):.*windows', caseSensitive: false).hasMatch(l));

/// Problems with a workflow's Windows Setup Flutter steps, one line each,
/// and how many such steps it has.
(List<String>, int) unzipProblems(String name, String text) {
  final problems = <String>[];
  var windowsFlutterSteps = 0;
  for (final MapEntry(key: job, value: body) in workflowJobs(text).entries) {
    if (!runsOnWindows(body)) continue;
    var provided = false;
    for (final step in workflowSteps(body)) {
      final code = step.where(_isCode).toList();
      if (code.any((l) => l.contains(provideUnzip))) provided = true;
      if (code.any((l) => l.contains('subosito/flutter-action'))) {
        windowsFlutterSteps++;
        if (!provided) {
          problems.add('$name: job "$job" runs "${step.first.trim()}" on Windows without first '
              'running $provideUnzip (runner image 20261207 has no unzip, task #172)');
        }
      }
    }
  }
  return (problems, windowsFlutterSteps);
}

void main() {
  final root = WorkerHarness.repoRoot;
  final dir = Directory(p.join(root, '.github', 'workflows'));
  final files = dir
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.yml') || f.path.endsWith('.yaml'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));

  test('every Windows Setup Flutter runs provide-unzip.sh first', () {
    expect(files, isNotEmpty);
    var steps = 0;
    final problems = <String>[];
    for (final f in files) {
      final (found, count) = unzipProblems(p.basename(f.path), f.readAsStringSync());
      problems.addAll(found);
      steps += count;
    }
    // ci-test, nightly, build-windows and the two Windows repro workflows.
    expect(steps, greaterThanOrEqualTo(5));
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('the unzip shim and its installer are bash scripts tracked as executable', () {
    for (final rel in [provideUnzip, '.github/scripts/windows-unzip/unzip']) {
      final file = File(p.join(root, rel));
      expect(file.existsSync(), isTrue, reason: rel);
      final first = file.readAsStringSync().replaceAll('\r\n', '\n').split('\n').first;
      expect(first, '#!/usr/bin/env bash', reason: rel);
      final ls = Process.runSync('git', ['ls-files', '-s', rel], workingDirectory: root);
      if (ls.exitCode == 0 && (ls.stdout as String).trim().isNotEmpty) {
        expect((ls.stdout as String).trim(), startsWith('100755'), reason: '$rel must be tracked executable');
      }
    }
  });

  test('the check finds Windows jobs and a missing provide-unzip step', () {
    const bad = '''
name: x
on: push
jobs:
  mac:
    runs-on: macos-15
    steps:
      - uses: subosito/flutter-action@v2
  win:
    runs-on: windows-latest
    steps:
      - uses: actions/checkout@v5
      - name: Setup Flutter
        uses: subosito/flutter-action@v2
      - name: Put an unzip on PATH (Windows)
        run: bash .github/scripts/provide-unzip.sh
  matrix:
    strategy:
      matrix:
        include:
          - {platform: windows-x64, runner: windows-latest}
    runs-on: \${{ matrix.runner }}
    steps:
      - name: Put an unzip on PATH (Windows)
        # run: bash .github/scripts/provide-unzip.sh
        run: echo nothing
      - name: Setup Flutter
        uses: subosito/flutter-action@v2
  good:
    runs-on: windows-2025
    steps:
      - name: Put an unzip on PATH (Windows)
        run: bash .github/scripts/provide-unzip.sh
      - uses: subosito/flutter-action@v2
''';
    expect(workflowJobs(bad).keys, ['mac', 'win', 'matrix', 'good']);
    final (problems, steps) = unzipProblems('bad.yml', bad);
    expect(steps, 3);
    expect(problems, hasLength(2), reason: problems.join('\n'));
    expect(problems[0], contains('job "win"'));
    expect(problems[1], contains('job "matrix"'));
  });
}
