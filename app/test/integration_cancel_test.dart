// The worker must shut its pipeline down on SIGTERM, and do it quickly.
//
// `WorkerManager.cancel()` sends SIGTERM and then waits for the worker to exit
// rather than forcing it after a fixed delay. That is only correct if the worker
// really does tear down vspipe and ffmpeg and exit well inside the grace period,
// so this test pins that contract: SIGTERM a running job, then assert it exits
// in under `WorkerManager._shutdownGrace` with none of its children left behind.
//
// What this test does NOT do — and it is worth being exact, because the comment
// it replaced claimed otherwise — is reproduce the orphaning bug itself. Killing
// the worker with SIGKILL here still leaves no survivors: the children's stderr
// pipes close with it and they die on EPIPE the next time they write. The
// reported incident escaped that because the job was reading a large file off a
// NAS, so the children sat blocked on I/O for minutes without writing anything,
// long enough to be noticed at ~670% CPU.
//
// So the regression guard for the fix itself is `cancel_shutdown_grace_test`,
// which fails against the old code. This test guards the assumption that fix
// rests on. Do not weaken it into a "cancel returns without error" check.
//
// Two of these tests are POSIX only and say so where they are skipped: SIGTERM
// semantics and process-group leadership have no Windows equivalent. The orphan
// checks DO run on Windows, where the tree is killed with `taskkill /T` — they
// have to, because that is the platform whose teardown had no coverage at all,
// and the one where preview cancellation was leaking vspipe and ffmpeg.
@Tags(['heavy'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/services/process_tree.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/qtgmc_parameters.dart';
import 'package:vapourbox/models/video_job.dart';

import 'support/worker_harness.dart';

/// PIDs of everything [pid] spawned — its process group on Unix, its descendant
/// tree on Windows — excluding the leader itself.
///
/// Identity is by ancestry, deliberately, not by "some process whose executable
/// lives under deps/". That older approach was wrong twice over:
///
///  * `flutter test` runs test *files* concurrently, and several of them drive
///    the worker. A path match therefore counts another file's live pipeline as
///    this test's leftovers, which is a false failure that depends on how the
///    runner happened to interleave.
///  * It had to guess which name the deps directory was reached by. On Linux the
///    worker resolves deps through `~/.local/share/VapourBox/deps`
///    (`dependency_locator.rs` disables the upward search there) — a path CI
///    *symlinks* to the checkout, sharing no prefix with the workspace path the
///    test held. Every child count came back zero and the tests failed claiming
///    the pipeline never started when it had started fine.
///
/// Ancestry has neither problem, and needs no bookkeeping of what was running
/// beforehand. It stays valid after the leader exits: a process group outlives
/// its leader on Unix, and a dead parent's pid is still recorded on Windows.
Future<List<int>> _childrenOf(int pid) async {
  if (Platform.isWindows) {
    // Walk ParentProcessId down from the worker; the pipeline is only two
    // levels deep, but recursing costs nothing and survives a shell in between.
    final ps = await Process.run('powershell', [
      '-NoProfile',
      '-Command',
      r'Get-CimInstance Win32_Process | ForEach-Object '
          r'{ "$($_.ProcessId) $($_.ParentProcessId)" }',
    ]);
    final parents = <int, int>{};
    for (final line in const LineSplitter().convert(ps.stdout.toString())) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length < 2) continue;
      final child = int.tryParse(parts[0]);
      final parent = int.tryParse(parts[1]);
      if (child == null || parent == null) continue;
      parents[child] = parent;
    }
    final out = <int>[];
    for (final entry in parents.entries) {
      var cur = entry.value;
      // Bounded walk: a cycle in this map would otherwise hang the test.
      for (var depth = 0; depth < 16 && cur != 0; depth++) {
        if (cur == pid) {
          out.add(entry.key);
          break;
        }
        final next = parents[cur];
        if (next == null || next == cur) break;
        cur = next;
      }
    }
    return out;
  }

  // The worker makes itself a process-group leader (setpgid in
  // worker/src/main.rs) precisely so its whole pipeline can be addressed at
  // once, so the group *is* the tree.
  final r = await Process.run('pgrep', ['-g', '$pid']);
  final members = const LineSplitter()
      .convert(r.stdout.toString())
      .map((s) => int.tryParse(s.trim()))
      .whereType<int>()
      .where((child) => child != pid)
      .toList();
  if (members.isEmpty) return members;

  // Drop zombies. On cancel the worker SIGKILLs its children and bails without
  // waiting on them (pipeline_executor.rs:457), so for the moment between that
  // kill and the worker's own exit they are zombies with a live parent — and
  // pgrep lists zombies. They are already dead: they hold no CPU and no pipe,
  // and init reaps them as soon as the worker goes. Counting them made this
  // test fail intermittently on the fastest runner (macos-arm64), which samples
  // inside that window; a slower one never sees it. What the test means by an
  // orphan is a process still *running*, so say that.
  final st = await Process.run('ps', ['-o', 'pid=,stat=', '-p', members.join(',')]);
  final alive = <int>[];
  for (final line in const LineSplitter().convert(st.stdout.toString())) {
    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length < 2) continue;
    final child = int.tryParse(parts[0]);
    if (child == null) continue;
    if (parts[1].startsWith('Z')) continue; // zombie: dead, awaiting reaping
    alive.add(child);
  }
  return alive;
}

/// A human-readable line per pid: state and command, for failure messages.
///
/// A bare pid list cannot distinguish "still encoding at full CPU" — the bug
/// under test — from a zombie awaiting reaping, which is harmless and transient.
/// On Unix, STAT starting with Z is the zombie case.
Future<String> _describe(List<int> pids) async {
  if (pids.isEmpty) return '(none)';
  if (Platform.isWindows) {
    final r = await Process.run('powershell', [
      '-NoProfile',
      '-Command',
      'Get-CimInstance Win32_Process | Where-Object { @(${pids.join(',')}) '
          r'-contains $_.ProcessId } | ForEach-Object '
          r'{ "$($_.ProcessId) $($_.Name)" }',
    ]);
    final out = r.stdout.toString().trim();
    return out.isEmpty ? '(gone by the time we looked)' : out;
  }
  final r = await Process.run(
      'ps', ['-o', 'pid=,stat=,command=', '-p', pids.join(',')]);
  final out = r.stdout.toString().trim();
  return out.isEmpty ? '(gone by the time we looked)' : out;
}

void main() {
  group('cancelling a job', () {
    late String longInput;

    setUpAll(() async {
      await WorkerHarness.ensureReady();
      await Directory(WorkerHarness.outputDir).create(recursive: true);

      // The committed fixtures are only a few seconds long — short enough that
      // QTGMC can finish before the cancel lands, which would satisfy every
      // assertion below for the wrong reason. Build a source with minutes of
      // work left in it, so the `exitCode != 0` guard genuinely means "still
      // encoding when we cancelled it".
      longInput = p.join(WorkerHarness.outputDir, 'cancel_long_source.avi');
      if (!File(longInput).existsSync()) {
        final gen = await Process.run(WorkerHarness.ffmpegPath, [
          '-f', 'lavfi',
          '-i', 'testsrc2=duration=60:size=720x576:rate=25',
          '-vf', 'interlace',
          '-c:v', 'ffv1', '-flags', '+ilme+ildct',
          '-y', longInput,
        ]);
        expect(gen.exitCode, 0, reason: 'could not build the test source: ${gen.stderr}');
      }
    });

    test('SIGTERM stops the worker and leaves no orphaned children', skip: Platform.isWindows
        ? 'POSIX only: Windows has no SIGTERM, and Process.kill maps to '
            'TerminateProcess. The app kills the tree with taskkill /T there, '
            'which the preview-orphan test below covers.'
        : null, () async {
      final outPath =
          p.join(WorkerHarness.outputDir, 'test_cancel_orphans.mkv');

      // A deliberately slow preset on a long source, so there is plenty of work
      // outstanding at the moment we cancel.
      final job = VideoJob(
        id: const Uuid().v4(),
        inputPath: longInput,
        outputPath: outPath,
        processingPipeline: const ProcessingPipeline(
          deinterlace: QTGMCParameters(
            enabled: true,
            preset: QTGMCPreset.slower,
            tff: true,
          ),
        ),
        encodingSettings: const EncodingSettings(
          codec: VideoCodec.h264,
          container: ContainerFormat.mkv,
          audioMode: AudioMode.passthrough,
        ),
      );

      final configFile =
          File(p.join(Directory.systemTemp.path, 'vb_cancel_orphans.json'));
      await configFile.writeAsString(jsonEncode(job.toJson()));
      addTearDown(() async {
        if (await configFile.exists()) await configFile.delete();
        final o = File(outPath);
        if (await o.exists()) await o.delete();
      });

      final proc = await Process.start(
        WorkerHarness.workerPath,
        ['--config', configFile.path],
        environment: WorkerHarness.workerEnv,
        workingDirectory: File(WorkerHarness.workerPath).parent.path,
      );
      proc.stdout.drain<void>();
      proc.stderr.drain<void>();

      // Wait until the pipeline is genuinely up, so we are not cancelling before
      // any children exist — that would pass trivially.
      var spawned = <int>[];
      final deadline = DateTime.now().add(const Duration(seconds: 40));
      while (DateTime.now().isBefore(deadline)) {
        // Poll briskly: on a fast machine the whole pipeline can come and go
        // between two half-second samples, and missing it reads as "never
        // started" rather than as the race it is.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        spawned = await _childrenOf(proc.pid);
        if (spawned.length >= 2) break; // vspipe + at least one ffmpeg
      }
      expect(spawned.length, greaterThanOrEqualTo(2),
          reason: 'the pipeline never started, so this would prove nothing');

      // The app's cancel: SIGTERM, then wait for a real exit.
      final sw = Stopwatch()..start();
      proc.kill(ProcessSignal.sigterm);
      final code = await proc.exitCode.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          proc.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
      sw.stop();

      expect(code, isNot(-1),
          reason: 'the worker ignored SIGTERM entirely');
      // If the encode had simply finished, there would be nothing left to
      // orphan and the check below would pass for the wrong reason. A cancelled
      // worker exits 130 (or dies by signal); a completed one exits 0.
      expect(code, isNot(0),
          reason: 'the job completed before the cancel landed, so this run '
              'proves nothing about orphaned children — lengthen the source');

      // Children are reaped by the worker as it goes down; allow a moment for
      // the process table to settle.
      List<int> leftovers = [];
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final now = await _childrenOf(proc.pid);
        leftovers = spawned.where(now.contains).toList();
        if (leftovers.isEmpty) break;
      }

      // Describe them BEFORE killing them, or the failure message reports
      // processes that no longer exist.
      final survivors = await _describe(leftovers);

      // If this fails, kill them — a failing test must not leave the machine
      // pinned at full CPU, which is the very problem under test.
      if (leftovers.isNotEmpty) {
        for (final pid in leftovers) {
          Process.killPid(pid, ProcessSignal.sigkill);
        }
      }

      expect(leftovers, isEmpty,
          reason: 'vspipe/ffmpeg outlived a SIGTERMed worker; cancel() relies '
              'on the worker reaping them, so this breaks the fix.\n'
              'Survivors:\n$survivors');

      // The worker should go down well inside the app's 5s grace.
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)),
          reason: 'worker took ${sw.elapsed.inMilliseconds}ms to shut down, '
              'which does not fit inside WorkerManager._shutdownGrace');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a cancelled encode keeps a partial output that plays (task #148)',
        () async {
      // A source with sound, so the encoder has a second input that would
      // otherwise run on to the end of the file after the picture stops.
      final source = p.join(WorkerHarness.outputDir, 'cancel_long_source_av.mkv');
      if (!File(source).existsSync()) {
        final gen = await Process.run(WorkerHarness.ffmpegPath, [
          '-f', 'lavfi', '-i', 'testsrc2=duration=60:size=720x576:rate=25',
          '-f', 'lavfi', '-i', 'sine=frequency=440:duration=60',
          '-vf', 'interlace',
          '-c:v', 'ffv1', '-flags', '+ilme+ildct',
          '-c:a', 'aac', '-shortest',
          '-y', source,
        ]);
        expect(gen.exitCode, 0, reason: 'could not build the source: ${gen.stderr}');
      }
      final outPath = p.join(WorkerHarness.outputDir, 'test_cancel_partial.mp4');
      final out = File(outPath);
      if (out.existsSync()) out.deleteSync();

      final job = VideoJob(
        id: const Uuid().v4(),
        inputPath: source,
        outputPath: outPath,
        processingPipeline: const ProcessingPipeline(
          deinterlace: QTGMCParameters(
            enabled: true,
            preset: QTGMCPreset.slower,
            tff: true,
          ),
        ),
        encodingSettings: const EncodingSettings(
          codec: VideoCodec.h264,
          container: ContainerFormat.mp4,
          audioMode: AudioMode.passthrough,
        ),
      );
      final configFile =
          File(p.join(Directory.systemTemp.path, 'vb_cancel_partial.json'));
      await configFile.writeAsString(jsonEncode(job.toJson()));
      final cancelFile = File('${configFile.path}.cancel');
      if (cancelFile.existsSync()) cancelFile.deleteSync();
      addTearDown(() async {
        for (final f in [configFile, cancelFile, out]) {
          if (await f.exists()) await f.delete();
        }
      });

      final proc = await Process.start(
        WorkerHarness.workerPath,
        ['--config', configFile.path, '--cancel-file', cancelFile.path],
        environment: WorkerHarness.workerEnv,
        workingDirectory: File(WorkerHarness.workerPath).parent.path,
      );
      final logs = <String>[];
      final encoding = Completer<void>();
      proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        logs.add(line);
        try {
          final msg = jsonDecode(line);
          if (msg is Map &&
              msg['type'] == 'progress' &&
              (msg['frame'] as num? ?? 0) >= 50 &&
              !encoding.isCompleted) {
            encoding.complete();
          }
        } on FormatException {
          // Not a message.
        }
      });
      proc.stderr.drain<void>();

      await encoding.future.timeout(const Duration(minutes: 2),
          onTimeout: () => fail('the encode never got going:\n'
              '${logs.join('\n')}'));

      // The app's cancel on every platform: the cancel file, no signal.
      cancelFile.writeAsStringSync('cancel');
      final code = await proc.exitCode.timeout(
        const Duration(seconds: 20),
        onTimeout: () {
          ProcessTree.killTree(proc, ProcessSignal.sigkill);
          return -1;
        },
      );
      expect(code, isNot(-1), reason: 'the worker ignored its cancel file');
      expect(code, isNot(0),
          reason: 'the job finished before the cancel; lengthen the source');

      expect(out.existsSync(), isTrue,
          reason: 'the partial output must be kept:\n${logs.join('\n')}');
      expect(logs.any((l) => l.contains('Partial output kept')), isTrue);

      // An MP4 plays only if the encoder wrote its moov: ffprobe can read
      // it and every frame decodes.
      final probe = await Process.run(WorkerHarness.ffprobePath, [
        '-v', 'error',
        '-count_frames',
        '-select_streams', 'v:0',
        '-show_entries', 'stream=nb_read_frames:format=duration',
        '-of', 'json',
        outPath,
      ]);
      expect(probe.exitCode, 0,
          reason: 'the partial MP4 does not open: ${probe.stderr}');
      final info = jsonDecode(probe.stdout as String) as Map<String, dynamic>;
      final frames = int.parse(
          ((info['streams'] as List).single as Map)['nb_read_frames'] as String);
      final duration =
          double.parse((info['format'] as Map)['duration'] as String);
      expect(frames, greaterThan(0));
      expect(duration, lessThan(30),
          reason: 'the sound ran on past the picture to the end of the '
              'source instead of stopping with the cancel');
      // The sound stops with the picture: the signal races the picture input
      // ending (and never reaches a Windows encoder), so the worker cuts a
      // partial's sound at its picture's end (task #157).
      final picture = await Process.run(WorkerHarness.ffprobePath, [
        '-v', 'error', '-select_streams', 'v:0',
        '-show_entries', 'stream=start_time,duration', '-of', 'json', outPath,
      ]);
      final v = ((jsonDecode(picture.stdout as String) as Map)['streams'] as List)
          .single as Map;
      final pictureEnd = double.parse(v['start_time'] as String) +
          double.parse(v['duration'] as String);
      // ignore: avoid_print
      print('partial: picture ends at ${pictureEnd.toStringAsFixed(2)} s, file at '
          '${duration.toStringAsFixed(2)} s'
          '${logs.any((l) => l.contains('Trimmed the partial')) ? ' (sound trimmed by the worker)' : ''}');
      expect(duration - pictureEnd, lessThan(1.0),
          reason: 'the sound runs on past the picture:\n${logs.join('\n')}');
    }, timeout: const Timeout(Duration(minutes: 4)));

    test('the worker leads its own process group, so the tree can be signalled',
        skip: Platform.isWindows
            ? 'POSIX only: Windows has no process groups. The equivalent there '
                'is taskkill /T walking the child tree, asserted by the '
                'orphan tests rather than by a pgid.'
            : null, () async {
      // ProcessTree.killTree() signals -pid, which only reaches the pipeline if
      // the worker made itself a group leader (setpgid in worker/src/main.rs).
      // If that call is ever removed the kill silently degrades to pid-only and
      // strays come back — with no visible symptom until a source is slow
      // enough that the children do not happen to die on EPIPE.
      final job = VideoJob(
        id: const Uuid().v4(),
        inputPath: longInput,
        outputPath: p.join(WorkerHarness.outputDir, 'unused_group.mkv'),
        processingPipeline: const ProcessingPipeline(
          deinterlace: QTGMCParameters(
              enabled: true, preset: QTGMCPreset.slower, tff: true),
        ),
        encodingSettings: const EncodingSettings(
            codec: VideoCodec.h264,
            container: ContainerFormat.mkv,
            audioMode: AudioMode.passthrough),
      );
      final cfg = File(p.join(Directory.systemTemp.path, 'vb_group.json'));
      await cfg.writeAsString(jsonEncode(job.toJson()));
      addTearDown(() async {
        if (await cfg.exists()) await cfg.delete();
      });

      final proc = await Process.start(
        WorkerHarness.workerPath,
        ['--config', cfg.path],
        environment: WorkerHarness.workerEnv,
        workingDirectory: File(WorkerHarness.workerPath).parent.path,
      );
      proc.stdout.drain<void>();
      proc.stderr.drain<void>();

      var pgid = '';
      var kids = <String>[];
      for (var i = 0; i < 80; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final pg =
            await Process.run('ps', ['-o', 'pgid=', '-p', '${proc.pid}']);
        pgid = pg.stdout.toString().trim();
        if (pgid != '${proc.pid}') continue;
        final r = await Process.run('pgrep', ['-g', '${proc.pid}']);
        kids = r.stdout
            .toString()
            .trim()
            .split('\n')
            .where((s) => s.isNotEmpty && s != '${proc.pid}')
            .toList();
        if (kids.isNotEmpty) break;
      }

      expect(pgid, '${proc.pid}',
          reason: 'the worker is not its own process-group leader, so '
              'ProcessTree.killTree() cannot reach vspipe/ffmpeg');
      expect(kids, isNotEmpty,
          reason: 'no children joined the group — nothing to prove');

      // Stop them first: a child that dies on EPIPE would pass regardless, and
      // that incidental cascade is precisely what must not be relied on.
      for (final k in kids) {
        Process.killPid(int.parse(k), ProcessSignal.sigstop);
      }
      expect(Process.killPid(-proc.pid, ProcessSignal.sigterm), isTrue,
          reason: 'a negative pid must reach the group');
      await Future<void>.delayed(const Duration(seconds: 1));
      for (final k in kids) {
        Process.killPid(int.parse(k), ProcessSignal.sigcont);
      }

      var alive = <String>[];
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        alive = [];
        for (final k in kids) {
          final r = await Process.run('ps', ['-o', 'pid=', '-p', k]);
          if (r.stdout.toString().trim().isNotEmpty) alive.add(k);
        }
        if (alive.isEmpty) break;
      }
      for (final k in alive) {
        Process.killPid(int.parse(k), ProcessSignal.sigkill);
      }
      expect(alive, isEmpty,
          reason: 'the group signal did not reach the children even though they '
              'were stopped and so could not have died on EPIPE');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('rapid seeks leave nothing behind', () async {
      // Scrubbing spawns a preview per movement and cancels the previous one.
      // The old code tracked a single _previewProcess assigned *after* await
      // Process.start returned, so a seek arriving in that window cancelled the
      // wrong reference and the in-flight worker was lost — untracked and never
      // killed. Ten seeks in quick succession is the shape that produced "a
      // bunch of vspipe and ffmpeg processes".
      final job = VideoJob(
        id: const Uuid().v4(),
        inputPath: longInput,
        outputPath: p.join(WorkerHarness.outputDir, 'unused_seek.mkv'),
        processingPipeline: const ProcessingPipeline(
          deinterlace: QTGMCParameters(
              enabled: true, preset: QTGMCPreset.slower, tff: true),
        ),
        encodingSettings: const EncodingSettings(
            codec: VideoCodec.h264,
            container: ContainerFormat.mkv,
            audioMode: AudioMode.passthrough),
      );
      final cfg = File(p.join(Directory.systemTemp.path, 'vb_seek.json'));
      await cfg.writeAsString(jsonEncode(job.toJson()));
      addTearDown(() async {
        if (await cfg.exists()) await cfg.delete();
      });

      // Mimic the scrubber: start a preview, and before it can finish, start
      // the next one and tear the previous down the way the app now does.
      final started = <Process>[];
      Process? current;
      for (var i = 0; i < 10; i++) {
        if (current != null) {
          await ProcessTree.killTree(current);
          unawaited(ProcessTree.waitForExit(current));
        }
        current = await Process.start(
          WorkerHarness.workerPath,
          ['--config', cfg.path, '--preview', '--frame', '${300 + i * 40}'],
          environment: WorkerHarness.workerEnv,
          workingDirectory: File(WorkerHarness.workerPath).parent.path,
        );
        current.stdout.drain<void>();
        current.stderr.drain<void>();
        started.add(current);
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      await ProcessTree.killTree(current!);
      await ProcessTree.waitForExit(current);

      // Everything the burst spawned must be gone — asked of each worker's own
      // group, so a concurrently-running test file's pipeline cannot be
      // mistaken for a stray of ours.
      var strays = <int>[];
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        strays = [
          for (final w in started) ...await _childrenOf(w.pid),
        ];
        if (strays.isEmpty) break;
      }
      for (final pid in strays) {
        Process.killPid(pid, ProcessSignal.sigkill);
      }
      expect(strays, isEmpty,
          reason: '${strays.length} worker/vspipe/ffmpeg processes survived a '
              'burst of ${started.length} seeks');
    }, timeout: const Timeout(Duration(minutes: 4)));

    test('killing a preview leaves no orphaned children', () async {
      // Seeking the preview scrubber cancels the in-flight preview and starts
      // another, so this path runs far more often than a job cancel does.
      final job = VideoJob(
        id: const Uuid().v4(),
        inputPath: longInput,
        outputPath: p.join(WorkerHarness.outputDir, 'unused_preview.mkv'),
        processingPipeline: const ProcessingPipeline(
          deinterlace: QTGMCParameters(
            enabled: true,
            preset: QTGMCPreset.slower,
            tff: true,
          ),
        ),
        encodingSettings: const EncodingSettings(
          codec: VideoCodec.h264,
          container: ContainerFormat.mkv,
          audioMode: AudioMode.passthrough,
        ),
      );
      final configFile =
          File(p.join(Directory.systemTemp.path, 'vb_preview_orphans.json'));
      await configFile.writeAsString(jsonEncode(job.toJson()));
      addTearDown(() async {
        if (await configFile.exists()) await configFile.delete();
      });

      final proc = await Process.start(
        WorkerHarness.workerPath,
        ['--config', configFile.path, '--preview', '--frame', '900'],
        environment: WorkerHarness.workerEnv,
        workingDirectory: File(WorkerHarness.workerPath).parent.path,
      );
      proc.stdout.drain<void>();
      proc.stderr.drain<void>();

      var spawned = <int>[];
      final deadline = DateTime.now().add(const Duration(seconds: 40));
      while (DateTime.now().isBefore(deadline)) {
        // A single-frame preview is short-lived; sample often enough to see it.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        spawned = await _childrenOf(proc.pid);
        if (spawned.length >= 2) break;
      }
      expect(spawned.length, greaterThanOrEqualTo(2),
          reason: 'the preview pipeline never started, so this proves nothing');

      // Exactly what PreviewGenerator.cancelPreviewGeneration() does — which is
      // killTree, not proc.kill(). This line used to claim the former while
      // doing the latter, and that gap is the whole reason the Windows preview
      // leak survived: leader-only kills happen to work on Unix (the children
      // take EPIPE) so the test passed, while on Windows nothing reached the
      // children and no assertion here could tell.
      await ProcessTree.killTree(proc);
      await proc.exitCode.timeout(const Duration(seconds: 15),
          onTimeout: () { proc.kill(ProcessSignal.sigkill); return -1; });

      List<int> leftovers = [];
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final now = await _childrenOf(proc.pid);
        leftovers = spawned.where(now.contains).toList();
        if (leftovers.isEmpty) break;
      }
      if (leftovers.isNotEmpty) {
        for (final pid in leftovers) {
          Process.killPid(pid, ProcessSignal.sigkill);
        }
      }
      expect(leftovers, isEmpty,
          reason: 'Survivors:\n${await _describe(leftovers)}\n'
              'vspipe/ffmpeg outlived the preview worker. Seeking the '
              'scrubber cancels a preview on every move, so these accumulate');
    }, timeout: const Timeout(Duration(minutes: 3)));
  });
}
