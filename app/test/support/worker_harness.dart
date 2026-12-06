// Shared cross-platform harness for the integration tests in `app/test/`.
//
// These tests spawn the real `vapourbox-worker` binary (which runs
// `vspipe | ffmpeg`) and inspect the output with `ffprobe`. They run headless
// under `flutter test` on every CI platform — they render no Flutter UI, so
// they live in `test/` (not `integration_test/`, which routes through the
// device launcher).
//
// This harness consolidates everything the tests used to duplicate in a
// per-file `TestConfig`: locating the deps bundle, the worker, and ffmpeg/
// ffprobe; building the per-OS environment; and (new) DOWNLOADING the pinned
// deps release when the bundle is absent, so the tests are self-sufficient.
//
// Deps resolution order (see [ensureReady]):
//   1. $VAPOURBOX_DEPS_DIR  — set by CI, points straight at deps/<platform>.
//   2. <repoRoot>/deps/<platform>  — populated by Scripts/download-deps-*.
//   3. Download the version pinned in app/assets/deps-version.json into
//      <repoRoot>/deps/<platform> (skip with $VAPOURBOX_SKIP_DEPS_DOWNLOAD=1).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

// DepsVersionInfo (URL/filename derivation) and platformId are pure helpers —
// importing this file does NOT initialize the app's rhttp HTTP client, which is
// why the harness does its own dart:io download below (rhttp's native bindings
// don't load under the headless `flutter test` VM).
import 'package:vapourbox/models/color_tags.dart';
import 'package:vapourbox/models/source_model.dart';
import 'package:vapourbox/services/addon_service.dart';
import 'package:vapourbox/services/manifest_addon.dart';
import 'package:vapourbox/services/process_tree.dart';
import 'package:vapourbox/services/whisper_addon_manager.dart';
import 'package:vapourbox/services/dependency_manager.dart'
    show DepsVersionInfo, DependencyManager;

import 'bounded_process.dart';
import 'harness_downloader.dart';

/// Static entry point used by every integration test's `setUpAll`/helpers.
class WorkerHarness {
  WorkerHarness._();

  static bool _ready = false;
  static String? _repoRoot;
  static String? _depsDir;
  static String? _workerPath;

  /// True once [ensureReady] has resolved deps + worker + input successfully.
  static bool get ready => _ready;

  // ---------------------------------------------------------------------------
  // Paths (mirror the old per-file TestConfig surface)
  // ---------------------------------------------------------------------------

  static const _exe = '';

  /// The repo root (directory containing CLAUDE.md), found by walking up from
  /// the current working directory (`app/` under `flutter test`).
  static String get repoRoot => _repoRoot ??= _findRepoRoot();

  /// Resolved platform-specific deps directory, e.g. `deps/macos-arm64`.
  /// Only valid after [ensureReady]; throws otherwise.
  static String get depsDir {
    final d = _depsDir;
    if (d == null) {
      throw StateError('Deps not resolved — call WorkerHarness.ensureReady() in setUpAll');
    }
    return d;
  }

  /// Platform identifier, e.g. `windows-x64`, `macos-arm64`, `linux-x64`.
  static String get platform => DependencyManager.instance.platformId;

  /// Path to the vapourbox-worker binary (debug preferred, then release —
  /// see [_findWorker] for why).
  static String get workerPath {
    final w = _workerPath;
    if (w == null) {
      throw StateError('Worker not resolved — call WorkerHarness.ensureReady() in setUpAll');
    }
    return w;
  }

  static String get _ext => Platform.isWindows ? '.exe' : _exe;

  /// Path to the bundled ffmpeg executable.
  static String get ffmpegPath => p.join(depsDir, 'ffmpeg', 'ffmpeg$_ext');

  /// Path to the bundled ffprobe executable.
  static String get ffprobePath => p.join(depsDir, 'ffmpeg', 'ffprobe$_ext');

  /// The bundle's own Python, which imports vapoursynth under [workerEnv]:
  /// the embeddable one beside the wheel on Windows, python-build-standalone
  /// elsewhere.
  static String get pythonPath => Platform.isWindows
      ? p.join(depsDir, 'vapoursynth', 'python.exe')
      : p.join(depsDir, 'python', 'bin', 'python3');

  /// The interlaced test fixture used by most filter tests.
  static String get inputFile =>
      p.join(repoRoot, 'Tests', 'TestResources', 'interlaced_test.avi');

  /// Directory test outputs are written to.
  static String get outputDir => p.join(repoRoot, 'Tests', 'TestOutput');

  // ---------------------------------------------------------------------------
  // Whisper add-on (subtitle tests) — optional, provisioned separately
  // ---------------------------------------------------------------------------

  /// Directory the whisper add-on lives in, if resolvable.
  static String? get _addonsDir {
    final override = Platform.environment['VAPOURBOX_ADDONS_DIR'];
    if (override != null && override.isNotEmpty && Directory(override).existsSync()) {
      return override;
    }
    final repoAddons = p.join(repoRoot, 'addons');
    if (Directory(repoAddons).existsSync()) return repoAddons;
    return null;
  }

  /// Install the AnimeJaNai add-on (its models) where the worker finds it,
  /// from the upstream download `assets/animejanai-addon.json` pins, with the
  /// app's own extraction and hash checks — so a test of AnimeJaNai also
  /// tests that the manifest's URL and hashes still hold. A debug worker finds
  /// add-ons in the nearest `addons/` above it, i.e. the repo's (gitignored).
  /// No-op once installed.
  static Future<Directory> ensureAnimeJanai() async {
    final addons = Directory(_addonsDir ?? p.join(repoRoot, 'addons'));
    final target = Directory(p.join(addons.path, AnimeJanaiInstaller.dirName));
    final manifest = jsonDecode(
            File(p.join(repoRoot, 'app', 'assets', 'animejanai-addon.json')).readAsStringSync())
        as Map<String, dynamic>;
    final installer = AnimeJanaiInstaller(manifest, platform);
    if (installer.isInstalled(addons)) return target;
    await _installExclusively(addons, AnimeJanaiInstaller.dirName, () async {
      if (installer.isInstalled(addons)) return;
      final archive = manifest['archive'] as Map<String, dynamic>;
      stderr.writeln('[harness] downloading AnimeJaNai models from ${archive['url']}');
      final bytes = await _httpGetBytes(archive['url'] as String);
      final sha = sha256.convert(bytes).toString();
      if (sha != archive['sha256']) {
        throw StateError('AnimeJaNai download does not match the pinned hash: $sha');
      }
      final staging = Directory('${target.path}.new');
      if (staging.existsSync()) staging.deleteSync(recursive: true);
      await AnimeJanaiInstaller.extractModels(
          bytes, (manifest['models'] as Map<String, dynamic>).cast<String, String>(), staging);
      if (target.existsSync()) target.deleteSync(recursive: true);
      staging.renameSync(target.path);
    });
    return target;
  }

  /// The add-ons directory the debug worker reads: `$VAPOURBOX_ADDONS_DIR`,
  /// else the nearest `addons/` above the repo root (as the worker searches
  /// upward from its binary — a git worktree inside the main checkout shares
  /// the checkout's), else `<repoRoot>/addons`, created.
  static Directory get addonsDirectory {
    final found = _addonsDir;
    if (found != null) return Directory(found);
    var dir = Directory(repoRoot).parent;
    for (var i = 0; i < 8; i++) {
      final candidate = Directory(p.join(dir.path, 'addons'));
      if (candidate.existsSync()) return candidate;
      if (dir.parent.path == dir.path) break;
      dir = dir.parent;
    }
    return Directory(p.join(repoRoot, 'addons'))..createSync(recursive: true);
  }

  /// Install the manifest add-on [id] (`app/assets/addons/<id>.json`) and what
  /// it requires where the worker finds it, with the app's own
  /// [ManifestAddonInstaller] — so a test of an add-on also tests that its
  /// pinned URLs and hashes still hold. Honours `VAPOURBOX_ADDON_MIRROR`
  /// (files taken from a local directory instead of downloaded, still
  /// verified), which is how an add-on is tested before its files are
  /// uploaded. No-op for what is already installed at this version.
  static Future<Directory> ensureAddon(String id) async {
    final manifests = {
      for (final m in AddonManifest.loadDirectory(
          Directory(p.join(repoRoot, 'app', 'assets', 'addons'))))
        m.id: m,
    };
    final addons = addonsDirectory;
    final order = <String>[];
    void visit(String x) {
      final m = manifests[x];
      if (m == null) throw ArgumentError('No add-on manifest for "$x"');
      m.requires.forEach(visit);
      if (!order.contains(x)) order.add(x);
    }

    visit(id);
    for (final x in order) {
      final installer = ManifestAddonInstaller(manifests[x]!, platform);
      if (installer.isInstalled(addons)) continue;
      await _installExclusively(addons, x, () async {
        if (installer.isInstalled(addons)) return; // another test file just did
        final mirror = installer.mirror;
        stderr.writeln('[harness] installing add-on $x into ${addons.path}'
            '${mirror != null ? ' from mirror $mirror' : ''}');
        await installer.install(addons, HarnessDownloader());
        if (!installer.isInstalled(addons)) {
          throw StateError('Add-on $x did not install completely');
        }
      });
    }
    return Directory(p.join(addons.path, id));
  }

  /// Run [install] holding an exclusive lock on `addons/.harness-install-<id>.lock`
  /// (task #117). `flutter test` runs test files side by side, one process
  /// each, and several install the same add-on (the AI runtime, DDColor, the
  /// face models) into the one shared `addons/`: two installers at once
  /// would write the same `.downloads/<id>-<version>/` file and staging
  /// directory. [install] must check again whether the add-on is installed:
  /// the process that held the lock may have just installed it. The lock
  /// file is left in place (deleting it races with the next process).
  static Future<void> _installExclusively(
      Directory addons, String id, Future<void> Function() install) async {
    addons.createSync(recursive: true);
    final lock = await File(p.join(addons.path, '.harness-install-$id.lock')).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
      await install();
    } finally {
      await lock.close(); // releases the lock
    }
  }

  /// Install the Whisper engine and one language model where the worker finds
  /// them, with the app's own installers (from `assets/whisper-addon.json`).
  /// For a local run of the subtitle tests (CI provisions the add-on itself);
  /// the small model is 466 MB. No-op for what is already installed.
  static Future<Directory> ensureWhisper({String model = 'small'}) async {
    final addons = addonsDirectory;
    final manager = WhisperAddonManager(
        jsonDecode(File(p.join(repoRoot, 'app', 'assets', 'whisper-addon.json')).readAsStringSync())
            as Map<String, dynamic>,
        platform);
    for (final installer in manager.installers()) {
      final id = installer.info.id;
      if (id != WhisperAddonManager.engineAddonId && id != WhisperAddonManager.modelAddonId(model)) {
        continue;
      }
      if (installer.isInstalled(addons)) continue;
      await _installExclusively(addons, id, () async {
        if (installer.isInstalled(addons)) return;
        stderr.writeln('[harness] installing $id into ${addons.path}');
        await installer.install(addons, HarnessDownloader());
      });
    }
    return Directory(p.join(addons.path, WhisperAddonManager.dirName));
  }

  /// Whether the whisper add-on (whisper-cli) is available. Subtitle tests that
  /// run the full pipeline must skip when this is false (local dev w/o add-on).
  static bool get whisperAvailable {
    final dir = _addonsDir;
    if (dir == null) return false;
    // Where the app's installer puts it (and DependencyLocator::whisper_path
    // looks): whisper/whisper-cli.exe on Windows, whisper/bin/whisper-cli
    // elsewhere. Checking whisper/whisper-cli on macOS/Linux skipped the
    // subtitle smoke test there with the add-on installed (task #165 review).
    final cli = Platform.isWindows
        ? p.join(dir, 'whisper', 'whisper-cli.exe')
        : p.join(dir, 'whisper', 'bin', 'whisper-cli');
    return File(cli).existsSync();
  }

  // ---------------------------------------------------------------------------
  // Environments
  // ---------------------------------------------------------------------------

  /// Fresh environment map for spawning the worker (PYTHON*, VAPOURSYNTH_*,
  /// PATH, and DYLD/LD_LIBRARY_PATH). Mirrors `ToolLocator._buildWorkerEnvironment`.
  static Map<String, String> get workerEnv {
    final env = Map<String, String>.from(Platform.environment);
    final d = depsDir;

    if (Platform.isWindows) {
      env['PYTHONHOME'] = p.join(d, 'vapoursynth');
      env['PYTHONPATH'] = p.join(d, 'vapoursynth', 'Lib', 'site-packages');
      env['VAPOURSYNTH_EXTRA_PLUGIN_PATH'] =
          p.join(d, 'vapoursynth', 'vs-plugins');
      final paths = [p.join(d, 'vapoursynth'), p.join(d, 'ffmpeg')];
      env['PATH'] = '${paths.join(';')};${env['PATH'] ?? ''}';
    } else {
      final bundledPython = Directory(p.join(d, 'python'));
      if (bundledPython.existsSync()) {
        env['PYTHONHOME'] = p.join(d, 'python');
      }
      // The platform dir carries the R78 `vapoursynth` package, so it must be
      // importable — vsscript's config is keyed by the libvsscript path the
      // module reports, which has to match the one vspipe-bin loads.
      env['PYTHONPATH'] = [d, p.join(d, 'python-packages')].join(':');
      env['PYTHONNOUSERSITE'] = '1';
      // No plugin path variable: the plugins are at <libdir>/plugins, which R78
      // autoloads. Setting it as well loads every plugin twice.
      env['XDG_CONFIG_HOME'] = p.join(d, 'config');

      final paths = <String>[];
      if (bundledPython.existsSync()) paths.add(p.join(d, 'python', 'bin'));
      paths.add(p.join(d, 'vapoursynth'));
      paths.add(p.join(d, 'ffmpeg'));
      env['PATH'] = '${paths.join(':')}:${env['PATH'] ?? ''}';

      final libVar = Platform.isMacOS ? 'DYLD_LIBRARY_PATH' : 'LD_LIBRARY_PATH';
      final libPaths = [
        p.join(d, 'vapoursynth'),
        p.join(d, 'python', 'lib'),
        if (Platform.isLinux) p.join(d, 'lib'),
      ];
      final existing = env[libVar] ?? '';
      env[libVar] =
          existing.isEmpty ? libPaths.join(':') : '${libPaths.join(':')}:$existing';
    }
    return env;
  }

  /// Fresh environment map for invoking ffmpeg/ffprobe directly (just needs the
  /// ffmpeg dir on PATH for any sibling libs).
  static Map<String, String> get ffmpegEnv {
    final env = Map<String, String>.from(Platform.environment);
    final sep = Platform.isWindows ? ';' : ':';
    env['PATH'] = '${p.join(depsDir, 'ffmpeg')}$sep${env['PATH'] ?? ''}';
    return env;
  }

  // ---------------------------------------------------------------------------
  // Readiness — call from setUpAll
  // ---------------------------------------------------------------------------

  /// Resolve (and if necessary download) the deps bundle, locate the worker and
  /// the input fixture, and create the output dir. Throws with an actionable
  /// message if anything required cannot be obtained.
  static Future<void> ensureReady() async {
    if (_ready) return;

    _depsDir = await _resolveDepsDir();
    if (_depsDir == null) {
      throw StateError(
        'VapourSynth deps unavailable for platform "$platform".\n'
        'Provision them with one of:\n'
        '  - Scripts/download-deps-${_scriptSuffix()}\n'
        '  - set VAPOURBOX_DEPS_DIR to an existing deps/<platform> directory\n'
        '  - allow the harness to download (unset VAPOURBOX_SKIP_DEPS_DOWNLOAD; needs network).',
      );
    }

    _workerPath = _resolveWorker();
    if (_workerPath == null) {
      throw StateError(
        'vapourbox-worker not found under worker/target/{release,debug}.\n'
        'Build it first: (cd worker && cargo build)',
      );
    }

    _warnIfWorkerIsStale();

    if (!File(inputFile).existsSync()) {
      throw StateError('Test input not found at $inputFile');
    }

    final out = Directory(outputDir);
    if (!out.existsSync()) out.createSync(recursive: true);

    // ignore: avoid_print
    print('WorkerHarness: platform=$platform\n'
        '  deps=$_depsDir\n  worker=$_workerPath\n  input=$inputFile\n'
        '  cpu=${await describeCpu()}\n  cpuModel=${await cpuModel()}');
    _ready = true;
  }

  /// The CPU architecture and dispatch-relevant instruction set extensions,
  /// asked of the worker binary itself (`--probe-cpu`) rather than derived
  /// here, so the answer is the one the actual pipeline process sees.
  ///
  /// Printed in the banner so a run **states which hardware it tested**. That
  /// is not cosmetic: bundled plugins pick a kernel from these bits, and
  /// GitHub's hosted Windows fleet is mixed for AVX-512 — so two green Windows
  /// runs can have exercised different code. `ctmf.CTMF`'s AVX-512 kernel for
  /// 8-bit input crashes the process, and the nightly passed for three days on
  /// non-AVX-512 runners before drawing one that had it, at which point it
  /// looked like a spontaneous failure against a four-day-old tree.
  ///
  /// Never fails the run: this is diagnostic, and a harness that refuses to
  /// start because a probe misbehaved would be worse than one that says
  /// "unknown".
  static Future<String> describeCpu() async {
    final probe = await _probeCpu();
    if (probe == null) return 'unknown';
    final features = (probe['features'] as List<dynamic>).cast<String>();
    return '${probe['arch']} [${features.isEmpty ? 'none detected' : features.join(' ')}]';
  }

  /// The `opt` (SIMD level) to give a CTMF call a test makes itself: the
  /// worker's `--probe-cpu` `ctmfOpt`, which is `script_generator::ctmf_opt`,
  /// what every template passes (3 on a v3 CPU, else 2). Never 0 (auto-detect)
  /// or 4: both reach CTMF's 8-bit AVX-512 kernel, which steps 64-byte vectors
  /// over 32-byte histograms and segfaults on AVX-512 machines (task #112).
  /// Falls back to 2 (SSE2, the x86-64 baseline) when no worker answers or an
  /// older one has no `ctmfOpt`; off x86 CTMF ignores it.
  static Future<int> ctmfOpt() async {
    final opt = (await _probeCpu())?['ctmfOpt'];
    return opt is int && (opt == 2 || opt == 3) ? opt : 2;
  }

  /// The CPU's model name, so an intermittent crash can be matched to the
  /// runner it drew (task #66: two runs of one row on `avx512f` runners, one
  /// crashing, said nothing about whether they were the same part). Read from
  /// `/proc/cpuinfo` on Linux, `sysctl` on macOS, `PROCESSOR_IDENTIFIER` on
  /// Windows. Never throws; `unknown` when none answers.
  static Future<String> cpuModel() async {
    try {
      if (Platform.isLinux) {
        for (final line in File('/proc/cpuinfo').readAsLinesSync()) {
          if (line.startsWith('model name')) {
            return line.substring(line.indexOf(':') + 1).trim();
          }
        }
      } else if (Platform.isMacOS) {
        final r = await Process.run(
            'sysctl', ['-n', 'machdep.cpu.brand_string']);
        final s = (r.stdout as String).trim();
        if (r.exitCode == 0 && s.isNotEmpty) return s;
      } else if (Platform.isWindows) {
        final s = Platform.environment['PROCESSOR_IDENTIFIER'];
        if (s != null && s.isNotEmpty) return s;
      }
    } catch (_) {}
    return 'unknown';
  }

  /// The deps tier to fetch when downloading, decided exactly as the app does
  /// (`DependencyManager.resolveTier`): `VAPOURBOX_DEPS_TIER` if set, else the
  /// worker's `--probe-cpu` answer. The override is how CI tests the v2 bundle
  /// on runners that all probe as v3.
  static Future<String?> depsTier() async {
    final probe = await _probeCpu();
    return DependencyManager.resolveTier(
      platformId: platform,
      override: Platform.environment['VAPOURBOX_DEPS_TIER'],
      probed: probe?['tier'] as String?,
    );
  }

  /// Never throws: this is diagnostic, and it is asked for before
  /// `ensureReady()` in at least one test, so it resolves the worker itself.
  static Future<Map<String, dynamic>?> _probeCpu() async {
    try {
      final worker = _workerPath ?? _resolveWorker();
      if (worker == null) return null;
      final result = await Process.run(worker, ['--probe-cpu']);
      if (result.exitCode != 0) return null;
      return jsonDecode(result.stdout as String) as Map<String, dynamic>;
    } catch (_) {
      // An older worker predates --probe-cpu and exits non-zero on the unknown
      // flag, which lands here as "unknown" rather than as a failure.
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // Worker invocation
  // ---------------------------------------------------------------------------

  /// How long [runJob] waits, after the worker exits, for its stdout and
  /// stderr to close before reading the result (task #165).
  static const pipeDrainLimit = Duration(seconds: 10);

  /// Run a full encode job through the worker. Pass the job as JSON
  /// (`job.toJson()`) so the harness stays independent of the app's models.
  static Future<JobResult> runJob(
    Map<String, dynamic> jobJson, {
    String label = 'job',
    Duration timeout = const Duration(minutes: 5),
    Map<String, String> extraEnv = const {},
  }) async {
    final id = jobJson['id']?.toString() ?? 'job';
    final stopwatch = Stopwatch()..start();
    final logs = <String>[];
    final configFile = File(p.join(Directory.systemTemp.path, 'vb_$id.json'));
    await configFile.writeAsString(jsonEncode(jobJson));

    try {
      final process = await Process.start(
        workerPath,
        ['--config', configFile.path],
        environment: {...workerEnv, ...extraEnv},
        workingDirectory: File(workerPath).parent.path,
      );

      String? outputPath;
      bool? jobSuccess;
      String? errorMessage;

      // The result is read from stdout, so it is decided only once stdout
      // has closed: `exitCode` can complete before the listener has handled
      // the last lines, and on Windows it sometimes did, so a job that
      // printed `complete` with success read as "Worker exited with code 0"
      // (task #165).
      final stdoutDone = process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        if (line.trim().isEmpty) return;
        logs.add(line);
        try {
          final json = jsonDecode(line) as Map<String, dynamic>;
          switch (json['type'] as String?) {
            case 'complete':
              jobSuccess = json['success'] as bool?;
              outputPath = json['outputPath'] as String?;
            case 'error':
              errorMessage = json['message'] as String?;
          }
        } catch (_) {/* non-JSON log line */}
      }).asFuture<void>().catchError((_) {});
      final stderrDone = process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) => logs.add('[stderr] $line'))
          .asFuture<void>()
          .catchError((_) {});

      final exitCode = await process.exitCode.timeout(
        timeout,
        onTimeout: () async {
          // Where each process of the tree is stuck, before it is killed
          // (task #99: a hung job used to say nothing at all).
          final hang = await describeHang(process.pid);
          // The whole tree: on Windows killing the worker alone leaves its
          // vspipe running a network on every core, starving later tests.
          await ProcessTree.killTree(process, ProcessSignal.sigkill);
          final tail = stderrTail(logs
              .where((l) => l.startsWith('[stderr] '))
              .map((l) => l.substring(9))
              .join('\n'));
          throw TimeoutException('$label timed out after ${timeout.inSeconds}s'
              '${tail.isEmpty ? '' : '\nits stderr ended:\n$tail'}'
              '${hang.isEmpty ? '' : '\n$hang'}');
        },
      );
      // Bounded: a grandchild that inherited the pipes could hold them open.
      await Future.wait([stdoutDone, stderrDone])
          .timeout(pipeDrainLimit, onTimeout: () => const []);
      stopwatch.stop();

      if (exitCode == 0 && jobSuccess == true) {
        return JobResult(
          success: true,
          outputPath: outputPath,
          duration: stopwatch.elapsed,
          logs: logs,
          exitCode: exitCode,
        );
      }
      return JobResult(
        success: false,
        error: errorMessage ?? 'Worker exited with code $exitCode',
        duration: stopwatch.elapsed,
        logs: logs,
        exitCode: exitCode,
      );
    } catch (e) {
      stopwatch.stop();
      return JobResult(
        success: false,
        error: e.toString(),
        duration: stopwatch.elapsed,
        logs: logs,
      );
    } finally {
      await configFile.delete().catchError((_) => configFile);
    }
  }

  /// Run the worker just far enough to emit the generated `.vpy`, then kill it
  /// and return the script contents. The worker writes the script before vspipe
  /// starts, so we poll for it.
  static Future<String> generateScript(
    Map<String, dynamic> jobJson, {
    Duration pollFor = const Duration(seconds: 30),
  }) async {
    final id = jobJson['id']?.toString() ?? 'job';
    final configFile = File(p.join(Directory.systemTemp.path, 'vb_script_$id.json'));
    await configFile.writeAsString(jsonEncode(jobJson));
    final scriptPath = p.join(Directory.systemTemp.path, '$id.vpy');

    final process = await Process.start(
      workerPath,
      ['--config', configFile.path],
      environment: workerEnv,
      workingDirectory: File(workerPath).parent.path,
    );

    final logLines = <String>[];
    process.stdout.transform(utf8.decoder).listen((data) {
      for (final line in data.split('\n').where((l) => l.trim().isNotEmpty)) {
        logLines.add(line);
      }
    });
    process.stderr.transform(utf8.decoder).listen((_) {});

    String? scriptContent;
    final attempts = (pollFor.inMilliseconds / 500).ceil();
    for (var i = 0; i < attempts; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final f = File(scriptPath);
      if (await f.exists()) {
        scriptContent = await f.readAsString();
        break;
      }
      // If the worker already exited without writing the script, stop early.
      if (logLines.any((l) => l.contains('"type":"error"'))) break;
    }

    await ProcessTree.killTree(process);
    await process.exitCode.timeout(const Duration(seconds: 5), onTimeout: () {
      Process.killPid(process.pid, ProcessSignal.sigkill);
      return -1;
    });
    await configFile.delete().catchError((_) => configFile);
    final sf = File(scriptPath);
    if (await sf.exists()) await sf.delete().catchError((_) => sf);

    if (scriptContent == null) {
      throw StateError('Script not generated at $scriptPath\n'
          'Worker output:\n${logLines.join('\n')}');
    }
    return scriptContent;
  }

  // ---------------------------------------------------------------------------
  // ffprobe / ffmpeg verification helpers
  // ---------------------------------------------------------------------------

  /// The worker's [SourceModel] of [path] (`--probe-source`, task #50): what
  /// the app reads every source fact from.
  static Future<SourceModel> sourceModel(String path) async {
    final r = await Process.run(workerPath, ['--probe-source', path],
        environment: workerEnv, workingDirectory: p.dirname(workerPath));
    final model = SourceModel.parse(r.stdout as String);
    if (model == null) {
      throw Exception('--probe-source failed for $path: ${r.stdout}${r.stderr}');
    }
    return model;
  }

  /// Run ffprobe and return decoded JSON.
  ///
  /// Bounded (task #99): a measuring ffprobe that hangs is killed after
  /// [timeout] and named, rather than holding the test to its own limit.
  static Future<Map<String, dynamic>> ffprobeJson(List<String> args,
      {Duration timeout = const Duration(seconds: 120)}) async {
    final result = await runBounded(ffprobePath, args,
        label: 'ffprobe', timeout: timeout, environment: ffmpegEnv);
    if (result.exitCode != 0) {
      throw Exception('ffprobe failed: ${result.stderr}');
    }
    return jsonDecode(result.stdout as String) as Map<String, dynamic>;
  }

  /// The two bytes of the first video sample entry's MOV/MP4 `fiel` atom, as
  /// hex (`0209` TFF, `020e` BFF, `0100` progressive), or null if it has none.
  ///
  /// Walks the box tree (`moov/trak/mdia/minf/stbl/stsd/<entry>/fiel`). A plain
  /// search for the bytes "fiel" misreads an HEVC file: x265 writes its
  /// options into the stream as text, and its `field=0` contains them.
  static String? movFielAtom(String path) {
    final d = File(path).readAsBytesSync();
    final bd = ByteData.sublistView(d);
    const containers = {'moov', 'trak', 'mdia', 'minf', 'stbl'};
    String? find(int off, int end, {bool sampleEntries = false}) {
      while (off + 8 <= end) {
        var size = bd.getUint32(off);
        final type = String.fromCharCodes(d.sublist(off + 4, off + 8));
        var header = 8;
        if (size == 1) {
          size = bd.getUint64(off + 8);
          header = 16;
        } else if (size == 0) {
          size = end - off;
        }
        if (size < header || off + size > end) return null;
        String? hit;
        if (sampleEntries) {
          // A visual sample entry: 78 bytes of fields, then its boxes.
          hit = find(off + header + 78, off + size);
        } else if (containers.contains(type)) {
          hit = find(off + header, off + size);
        } else if (type == 'stsd') {
          // Version/flags and the entry count, then the sample entries.
          hit = find(off + header + 8, off + size, sampleEntries: true);
        } else if (type == 'fiel') {
          hit = d
              .sublist(off + header, off + header + 2)
              .map((b) => b.toRadixString(16).padLeft(2, '0'))
              .join();
        }
        if (hit != null) return hit;
        off += size;
      }
      return null;
    }

    return find(0, d.length);
  }

  /// How often each value of the named bitstream header fields occurs in
  /// [path]'s first video stream, from FFmpeg's `trace_headers` bitstream
  /// filter: `{'pic_struct': {'3': 10}, 'frame_mbs_only_flag': {'0': 1}}`.
  ///
  /// Only what the stream itself says, which is what a player that ignores
  /// the container reads.
  static Future<Map<String, Map<String, int>>> bitstreamHeaderCounts(
      String path, List<String> fields) async {
    final r = await Process.run(
      ffmpegPath,
      ['-hide_banner', '-v', 'debug', '-i', path, '-map', '0:v:0', '-c', 'copy',
       '-bsf:v', 'trace_headers', '-f', 'null', '-'],
      environment: ffmpegEnv,
    );
    if (r.exitCode != 0) throw Exception('trace_headers $path: ${r.stderr}');
    final counts = <String, Map<String, int>>{for (final f in fields) f: {}};
    // e.g. "[trace_headers @ 0x..] 73  frame_mbs_only_flag   1 = 1"
    final line = RegExp(r'\]\s+\d+\s+(\w+)\s+[01]+\s+=\s+(-?\d+)\s*$');
    for (final l in (r.stderr as String).split('\n')) {
      final m = line.firstMatch(l);
      if (m == null) continue;
      final values = counts[m.group(1)];
      if (values == null) continue;
      values.update(m.group(2)!, (n) => n + 1, ifAbsent: () => 1);
    }
    return counts;
  }

  /// Whether the bundled ffmpeg lists [encoder] in `-encoders` (e.g.
  /// `libsvtav1`, which the macOS x64 FFmpeg lacks).
  static Future<bool> hasEncoder(String encoder) async {
    final r = await Process.run(ffmpegPath, ['-hide_banner', '-encoders'],
        environment: ffmpegEnv);
    if (r.exitCode != 0) return false;
    return RegExp('^\\s*V\\S*\\s+${RegExp.escape(encoder)}\\s', multiLine: true)
        .hasMatch(r.stdout as String);
  }

  /// First stream of [selector] (e.g. `a:0`, `v:0`) as a map, or null.
  static Future<Map<String, dynamic>?> firstStream(
    String videoPath, {
    required String selector,
    required List<String> entries,
    bool countFrames = false,
  }) async {
    final json = await ffprobeJson([
      '-v', 'error',
      '-select_streams', selector,
      if (countFrames) '-count_frames',
      '-show_entries', 'stream=${entries.join(',')}',
      '-of', 'json',
      videoPath,
    ]);
    final streams = json['streams'] as List?;
    if (streams == null || streams.isEmpty) return null;
    return streams.first as Map<String, dynamic>;
  }

  /// Mean luma and chroma of one frame, via ffmpeg's `signalstats`.
  ///
  /// The only way to check a colour operation actually moved colour in the
  /// direction it claims — a valid-output assertion would pass just as happily
  /// with the sign inverted.
  ///
  /// The file is fed through `-i`, which takes it as a plain argument and needs
  /// no escaping. Reading it with a `movie=` filtergraph source instead would
  /// require escaping the path for the graph parser, and no amount of escaping
  /// survives a Windows drive letter — the colon splits the graph and ffmpeg
  /// reports `Failed to avformat_open_input 'D'`.
  static Future<({double y, double u, double v})> frameAverages(
    String videoPath, {
    int frame = 2,
  }) async {
    final result = await Process.run(
      ffmpegPath,
      [
        '-v', 'error',
        '-i', videoPath,
        '-frames:v', '${frame + 1}',
        // `file=-` puts the metadata on stdout; the default writes it to the
        // log, which `-v error` would swallow.
        '-vf', 'signalstats,metadata=print:file=-',
        '-f', 'null', '-',
      ],
      environment: ffmpegEnv,
    );
    if (result.exitCode != 0) {
      throw Exception('signalstats probe failed: ${result.stderr}');
    }

    // One block per frame, each headed by `frame:N`. Take the last, so the
    // requested frame is the one measured rather than the first decoded.
    final blocks = (result.stdout as String).split(RegExp(r'^frame:', multiLine: true));
    final last = blocks.lastWhere((b) => b.contains('lavfi.signalstats.YAVG'),
        orElse: () => throw Exception(
            'signalstats produced no YAVG for $videoPath:\n${result.stdout}'));

    double tag(String name) {
      final m = RegExp('lavfi\\.signalstats\\.$name=([-0-9.]+)').firstMatch(last);
      if (m == null) {
        throw Exception('signalstats missing $name for $videoPath');
      }
      return double.parse(m.group(1)!);
    }

    return (y: tag('YAVG'), u: tag('UAVG'), v: tag('VAVG'));
  }

  /// Counts [runPreview] calls, so each gets its own config file (task #93).
  static int _previewCalls = 0;

  /// Run the worker in `--preview` mode and return the PNG bytes it writes to
  /// stdout, or a failure with the worker's stderr.
  ///
  /// The preview path is a separate script + separate ffmpeg invocation from the
  /// encode path, so a filter can render fine and still fail the preview (or
  /// vice versa). Anything asserted about one should be asserted about both.
  static Future<PreviewResult> runPreview(
    Map<String, dynamic> jobJson, {
    required int frame,
    int subFrame = 0,
    int? outputFrame,
    String label = 'preview',
    Duration timeout = const Duration(minutes: 5),
    Map<String, String> extraEnv = const {},
  }) async {
    final id = jobJson['id']?.toString() ?? 'preview';
    // One file per call: a test may run several previews of one job at once
    // (the IVTC repeat test), and they wrote, read and deleted one file
    // (task #93).
    final configFile = File(p.join(Directory.systemTemp.path,
        'vb_pv_${id}_${pid}_${DateTime.now().microsecondsSinceEpoch}_${_previewCalls++}.json'));
    await configFile.writeAsString(jsonEncode(jobJson));
    try {
      final process = await Process.start(
        workerPath,
        [
          '--config', configFile.path, '--preview',
          // Output frame N of the job's output timeline (task #146), else
          // the source frame and which of its outputs.
          if (outputFrame != null) ...['--output-frame', '$outputFrame']
          else ...['--frame', '$frame', '--sub-frame', '$subFrame'],
        ],
        environment: {...workerEnv, ...extraEnv},
        workingDirectory: File(workerPath).parent.path,
      );

      // Collect both pipes concurrently — stdout is the PNG and can be several
      // hundred KB, which deadlocks if stderr is left unread.
      final stdoutFuture = process.stdout
          .fold<BytesBuilder>(BytesBuilder(), (b, chunk) => b..add(chunk));
      // Collected as it arrives, not joined: a join() completes only when
      // the pipe closes, which a worker stuck waiting for vspipe never does,
      // so a timeout lost everything the worker had said (task #122). A
      // normal exit still waits for the end of the pipe, briefly.
      final said = StringBuffer();
      final stderrDone = Completer<void>();
      process.stderr.transform(utf8.decoder).listen(said.write,
          onDone: () => stderrDone.isCompleted ? null : stderrDone.complete(),
          onError: (_) => stderrDone.isCompleted ? null : stderrDone.complete());
      Future<String> stderrSoFar(Duration wait) async {
        await stderrDone.future.timeout(wait, onTimeout: () {});
        return said.toString();
      }

      final exitCode = await process.exitCode.timeout(timeout, onTimeout: () async {
        // Where each process of the tree is stuck, before it is killed, and
        // what the worker had said (task #120: the sweep's pitch-auto row
        // hung on a Windows runner and said nothing at all).
        // cdb takes 5-10 s to attach to each process of the tree on the
        // Windows runners (task #120), so the default 20 s budget cut the
        // vspipe stacks short.
        final hang = await describeHang(process.pid,
            budget: const Duration(seconds: 75), perProcess: const Duration(seconds: 25));
        await ProcessTree.killTree(process, ProcessSignal.sigkill);
        final tail = stderrTail(await stderrSoFar(const Duration(seconds: 5)));
        throw TimeoutException('$label timed out after ${timeout.inSeconds}s'
            '${tail.isEmpty ? '' : '\nits stderr ended:\n$tail'}'
            '${hang.isEmpty ? '' : '\n$hang'}');
      });
      final png = (await stdoutFuture
              .timeout(const Duration(seconds: 30), onTimeout: () => BytesBuilder()))
          .takeBytes();
      final logs = await stderrSoFar(const Duration(seconds: 30));

      if (exitCode != 0 || png.isEmpty) {
        return PreviewResult(
          png: null,
          error: exitCode != 0
              ? 'preview exited with $exitCode'
              : 'preview produced no PNG',
          logs: logs,
        );
      }
      return PreviewResult(png: png, logs: logs);
    } catch (e) {
      return PreviewResult(png: null, error: e.toString(), logs: '');
    } finally {
      await configFile.delete().catchError((_) => configFile);
    }
  }

  /// Decode a PNG (or any image ffmpeg reads) to packed 8-bit RGB samples.
  ///
  /// Comparing two of these is how a filter's *result* is checked rather than
  /// just its exit code — a filter can run cleanly and still produce the wrong
  /// picture, which is the whole failure mode of an unscaled 8-bit threshold on
  /// a 10-bit clip. rgb24 also normalizes bit depth, so an 8-bit and a 16-bit
  /// PNG become directly comparable.
  static Future<Uint8List> imageToRgb24(Uint8List imageBytes,
      {String label = 'img'}) async {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final src = File(p.join(Directory.systemTemp.path, 'vb_${label}_$stamp.png'));
    final dst = File(p.join(Directory.systemTemp.path, 'vb_${label}_$stamp.rgb'));
    try {
      await src.writeAsBytes(imageBytes);
      final result = await Process.run(
        ffmpegPath,
        [
          '-y', '-v', 'error', '-i', src.path,
          '-f', 'rawvideo', '-pix_fmt', 'rgb24', dst.path,
        ],
        environment: ffmpegEnv,
      );
      if (result.exitCode != 0) {
        throw Exception('rgb24 conversion failed for $label: ${result.stderr}');
      }
      return await dst.readAsBytes();
    } finally {
      for (final f in [src, dst]) {
        if (await f.exists()) await f.delete().catchError((_) => f);
      }
    }
  }

  /// Mean absolute per-sample difference between two rgb24 buffers, 0-255.
  ///
  /// Throws when the sizes differ, since that is itself a failure (a frame or
  /// format desync) rather than a difference worth averaging.
  static double meanAbsDiff(Uint8List a, Uint8List b) {
    if (a.length != b.length) {
      throw Exception(
          'buffers differ in size (${a.length} vs ${b.length}) — frame/format desync');
    }
    if (a.isEmpty) throw Exception('empty buffers');
    var total = 0;
    for (var i = 0; i < a.length; i++) {
      total += (a[i] - b[i]).abs();
    }
    return total / a.length;
  }

  /// One frame of a video as packed rgb24, addressed by absolute frame index.
  ///
  /// Decodes from the start and picks by index rather than seeking: an input
  /// seek lands on the nearest keyframe, which for these comparisons would
  /// silently compare the wrong frame. The fixtures are short enough that the
  /// full decode costs little.
  ///
  /// Pairs with [imageToRgb24] and [meanAbsDiff] to answer "is this the frame
  /// the pipeline says it is" rather than merely "did something render".
  ///
  /// Converts to RGB with ffmpeg's defaults. **Not for the side a preview is
  /// compared with**: the preview converts with its own flags, and the two
  /// conversions of one frame differ by 0.2–0.5 levels on camera 8-bit 4:2:0,
  /// ~0.9 on chroma-detailed 10-bit 4:2:2 and ~2.5 on testsrc2 (task #67).
  /// Use [previewFrameRgb24] there.
  static Future<Uint8List> frameRgb24(String videoPath, int index,
          {String label = 'frame'}) =>
      _frameRgb24(videoPath, index, label: label);

  /// The swscale flags of the preview's YUV -> RGB step
  /// (`preview_scale_filter` in worker/src/pipeline_executor.rs, task #56 F8).
  /// `preview_scale_filter_test.dart` reads them from the Rust source.
  static const previewScaleFlags = 'accurate_rnd+full_chroma_int';

  /// The preview's `scale` filter for an SDR picture tagged [matrix],
  /// [primaries] and [range]: the twin of
  /// `preview_scale_filter(&swscale_input_opts())`, rule for rule. The matrix
  /// is [previewScaleMatrix]'s; the range is `pc` for a full-range tag and
  /// `tv` for anything else. Takes ffprobe's raw values.
  /// `preview_scale_filter_test.dart` checks it against
  /// `Tests/TestResources/preview_scale_cases.json`, as the Rust does.
  static String previewScaleFilter(
      {String? matrix, String? primaries, String? range}) {
    final r = range?.trim().toLowerCase();
    final full = r == 'pc' || r == 'jpeg' || r == 'full';
    final m = previewScaleMatrix(matrix, primaries);
    return 'scale=${[
      if (m != null) 'in_color_matrix=$m',
      'in_range=${full ? 'pc' : 'tv'}',
      'out_range=pc',
      'flags=$previewScaleFlags',
    ].join(':')}';
  }

  /// The twin of `ColorMetadata::swscale_matrix` (task #73): the matrix the
  /// preview's `scale` names for raw tags [matrix] / [primaries], or null to
  /// leave it out (swscale then reads BT.601). The app's own copy,
  /// [ColorTags.scaleMatrix], which its decode neutraliser derives from
  /// (task #76).
  static String? previewScaleMatrix(String? matrix, String? primaries) =>
      ColorTags.scaleMatrix(matrix, primaries);

  /// [previewScaleFilter] for the tags [videoPath]'s first video stream
  /// carries. An encode carries the tags the worker stamped, which are the
  /// job's output colour metadata, the same decision the preview's conversion
  /// reads; a source carries the tags an every-pass-off preview reads. So no
  /// test needs a copy of the worker's output-tag logic, and a wrongly
  /// stamped tag still fails the comparison.
  ///
  /// Throws for a PQ or HLG stream: the preview tone-maps those
  /// (`display_tonemap_filter`) rather than scaling them.
  static Future<String> previewScaleFilterFor(String videoPath) async {
    final tags = await _colourTags(videoPath);
    final trc = tags.transfer?.trim().toLowerCase();
    if (trc == 'smpte2084' || trc == 'arib-std-b67') {
      throw ArgumentError(
          '$videoPath is HDR ($trc): the preview tone-maps it, not this scale');
    }
    return previewScaleFilter(
        matrix: tags.matrix, primaries: tags.primaries, range: tags.range);
  }

  /// Frame [index] of [videoPath] as packed rgb24, converted to RGB exactly as
  /// the preview converts its picture: the frame, then
  /// [previewScaleFilterFor]'s `scale`, then a PNG at the depth that leaves
  /// (rgb24, or rgb48be for a deeper picture, as the preview's PNG is), then
  /// [imageToRgb24], which the preview's PNG goes through too.
  ///
  /// Use it for the side a preview is compared with; a lossless encode then
  /// compares 0.00 with its preview. [matrix] / [range] override the file's
  /// own tags (pass both, or the file's are used for the other).
  static Future<Uint8List> previewFrameRgb24(String videoPath, int index,
      {String label = 'pvframe', String? matrix, String? range}) async {
    final String scale;
    if (matrix != null || range != null) {
      final tags = await _colourTags(videoPath);
      scale = previewScaleFilter(
          matrix: matrix ?? tags.matrix,
          primaries: tags.primaries,
          range: range ?? tags.range);
    } else {
      scale = await previewScaleFilterFor(videoPath);
    }
    return _frameRgb24(videoPath, index, label: label, scale: scale);
  }

  /// ffprobe's raw colour tags for [videoPath]'s first video stream.
  static Future<({String? matrix, String? range, String? transfer, String? primaries})>
      _colourTags(String videoPath) async {
    final s = await firstStream(videoPath,
        selector: 'v:0',
        entries: ['color_space', 'color_range', 'color_transfer', 'color_primaries']);
    if (s == null) throw Exception('no video stream in $videoPath');
    return (
      matrix: s['color_space'] as String?,
      range: s['color_range'] as String?,
      transfer: s['color_transfer'] as String?,
      primaries: s['color_primaries'] as String?,
    );
  }

  /// [frameRgb24]'s decode, with [scale] (if any) after the frame pick. A
  /// tag FFmpeg's scaler can't convert (`reserved`, or a matrix such as
  /// `ycgco`) is fixed first by the app's own decode neutraliser
  /// ([ColorTags.decodeNeutraliser], tasks #5 and #76), as every decode of
  /// the source is; with [scale] naming the matrix itself, that changes no
  /// pixel. Every other file's arguments are as before.
  static Future<Uint8List> _frameRgb24(String videoPath, int index,
      {required String label, String? scale}) async {
    final png = File(p.join(Directory.systemTemp.path,
        'vb_${label}_${DateTime.now().microsecondsSinceEpoch}_$index.png'));
    final tags = await _colourTags(videoPath);
    final neutraliser = ColorTags.decodeNeutraliser(
        matrix: tags.matrix,
        primaries: tags.primaries,
        transfer: tags.transfer);
    try {
      final r = await Process.run(
        ffmpegPath,
        [
          '-y', '-v', 'error',
          '-i', videoPath,
          '-vf', [
            if (neutraliser != null) neutraliser,
            'select=eq(n\\,$index)',
            if (scale != null) scale,
          ].join(','),
          '-frames:v', '1',
          png.path,
        ],
        environment: ffmpegEnv,
      );
      if (r.exitCode != 0) {
        throw Exception('extracting frame $index from $videoPath: ${r.stderr}');
      }
      if (!await png.exists()) {
        throw Exception('no frame $index in $videoPath (past the end?)');
      }
      return await imageToRgb24(await png.readAsBytes(), label: '$label$index');
    } finally {
      if (await png.exists()) await png.delete().catchError((_) => png);
    }
  }

  /// Extract one frame as PNG and return its md5 hash.
  static Future<String> frameHash(String videoPath, {int frame = 5}) async {
    final framePath = p.join(Directory.systemTemp.path,
        'vb_frame_${DateTime.now().microsecondsSinceEpoch}_$frame.png');
    try {
      final result = await Process.run(
        ffmpegPath,
        ['-i', videoPath, '-vf', 'select=eq(n\\,$frame)', '-vframes', '1', '-y', framePath],
        environment: ffmpegEnv,
      );
      if (result.exitCode != 0) {
        throw Exception('frame extract failed: ${result.stderr}');
      }
      final bytes = await File(framePath).readAsBytes();
      return md5.convert(bytes).toString();
    } finally {
      final f = File(framePath);
      if (await f.exists()) await f.delete().catchError((_) => f);
    }
  }

  // ---------------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------------

  static String _findRepoRoot() {
    var dir = Directory.current;
    while (!File(p.join(dir.path, 'CLAUDE.md')).existsSync()) {
      final parent = dir.parent;
      if (parent.path == dir.path) {
        throw StateError('Could not find repo root (looking for CLAUDE.md)');
      }
      dir = parent;
    }
    return dir.path;
  }

  static String _scriptSuffix() {
    if (Platform.isWindows) return 'windows.ps1';
    if (Platform.isMacOS) return 'macos.sh';
    return 'linux.sh';
  }

  /// Critical files that must exist for a deps dir to count as usable.
  /// Includes a file that exists only in the R78 layout, so a stale pre-R78
  /// deps tree is rejected rather than used and failing later at job time.
  static List<String> _criticalFiles() {
    if (Platform.isWindows) {
      return [
        'vapoursynth/Lib/site-packages/vapoursynth/vspipe.exe',
        'vapoursynth/Lib/site-packages/vapoursynth/libvapoursynthfilters.dll',
        'vapoursynth/vs-plugins',
        'ffmpeg/ffmpeg.exe',
      ];
    }
    final filters = Platform.isMacOS
        ? 'vapoursynth/libvapoursynthfilters.dylib'
        : 'vapoursynth/libvapoursynthfilters.so';
    return [
      'vapoursynth/vspipe',
      filters,
      'vapoursynth/__init__.py',
      'vapoursynth/plugins',
      'ffmpeg/ffmpeg',
    ];
  }

  static bool _depsValid(String dir) {
    if (!Directory(dir).existsSync()) return false;
    for (final f in _criticalFiles()) {
      final fp = p.join(dir, f.replaceAll('/', p.separator));
      if (!File(fp).existsSync() && !Directory(fp).existsSync()) return false;
    }
    return true;
  }

  static Future<String?> _resolveDepsDir() async {
    // 1. Explicit override (CI).
    final override = Platform.environment['VAPOURBOX_DEPS_DIR'];
    if (override != null && override.isNotEmpty && _depsValid(override)) {
      return override;
    }

    // 2. Repo-local deps/<platform>.
    final local = p.join(repoRoot, 'deps', platform);
    if (_depsValid(local)) return local;

    // 3. Download the pinned release into deps/<platform>.
    if (Platform.environment['VAPOURBOX_SKIP_DEPS_DOWNLOAD'] == '1') return null;
    // ignore: avoid_print
    print('WorkerHarness: deps missing — downloading pinned release for $platform…');
    try {
      await _downloadDeps(local);
    } catch (e) {
      // ignore: avoid_print
      print('WorkerHarness: deps download failed: $e');
      return null;
    }
    return _depsValid(local) ? local : null;
  }

  static String? _resolveWorker() {
    final name = 'vapourbox-worker$_ext';
    // Prefer debug: it's the dev/CI canonical build (`cargo test`/`cargo build`
    // produce it), and preferring release would let a stale release binary
    // shadow a freshly-built debug one.
    for (final build in ['debug', 'release']) {
      final candidate = p.join(repoRoot, 'worker', 'target', build, name);
      if (File(candidate).existsSync()) return candidate;
    }
    return null;
  }

  static DepsVersionInfo _loadDepsVersion() {
    final file = File(p.join(repoRoot, 'app', 'assets', 'deps-version.json'));
    final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    return DepsVersionInfo.fromJson(json);
  }

  /// Download + extract the pinned deps into [destDir], composed exactly as
  /// the app composes them: one bundle, or for a v2 tier of a delta-format
  /// release the v3 bundle with the v2 delta extracted over it
  /// (`DependencyManager.installAssetIds`).
  static Future<void> _downloadDeps(String destDir) async {
    final info = _loadDepsVersion();
    final tier = await depsTier();
    final assetId = DependencyManager.assetIdFor(platform, tier);
    final assetIds = DependencyManager.installAssetIds(platform, tier,
        delta: info.tierIsDelta);

    final tmp = await Directory.systemTemp.createTemp('vb_deps_');
    try {
      final dest = Directory(destDir);
      if (dest.existsSync()) dest.deleteSync(recursive: true);
      dest.createSync(recursive: true);

      String? baseSha;
      for (final id in assetIds) {
        final url = info.getDownloadUrl(id);
        final expectedSha = await _fetchSidecarSha(info.getManifestUrl(id));
        // ignore: avoid_print
        print('WorkerHarness: downloading $url');
        final bytes = await _httpGetBytes(url);
        final actual = sha256.convert(bytes).toString();
        if (expectedSha != null && actual != expectedSha) {
          throw StateError(
              'deps sha256 mismatch for $id (expected $expectedSha, got $actual)');
        }

        final archive = ZipDecoder().decodeBytes(bytes);
        if (id == assetIds.first) {
          baseSha = actual;
        } else {
          final wanted = DependencyManager.deltaBaseSha256(archive);
          if (wanted != baseSha) {
            throw StateError('$id was cut against bundle $wanted, but the '
                'bundle downloaded is $baseSha');
          }
        }
        for (final f in archive) {
          final outPath = p.join(destDir, f.name);
          if (f.isFile) {
            final outFile = File(outPath);
            outFile.parent.createSync(recursive: true);
            outFile.writeAsBytesSync(f.content as List<int>);
            if (!Platform.isWindows && _isExecutable(f.name)) {
              await Process.run('chmod', ['+x', outPath]);
            }
          } else {
            Directory(outPath).createSync(recursive: true);
          }
        }
      }

      if (Platform.isMacOS) {
        await Process.run('xattr', ['-cr', destDir]);
        // Ad-hoc re-sign dylibs/.so + known executables (Gatekeeper on Sequoia+).
        await Process.run('/bin/sh', [
          '-c',
          'find "\$1" -type f \\( -name "*.dylib" -o -name "*.so" \\) '
              '-exec codesign --force --sign - {} \\; 2>/dev/null',
          '--',
          destDir,
        ]);
        for (final exe in ['ffmpeg/ffmpeg', 'ffmpeg/ffprobe', 'vapoursynth/vspipe-bin']) {
          final f = p.join(destDir, exe);
          if (File(f).existsSync()) {
            await Process.run('codesign', ['--force', '--sign', '-', f]);
          }
        }
      }

      // Stamp installed version so a normal app run treats it as up-to-date.
      File(p.join(destDir, 'version.json')).writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert({
          'version': info.versionFor(assetId),
          'installedAt': DateTime.now().toIso8601String(),
          if (tier != null) 'tier': tier,
        }),
      );
    } finally {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  static bool _isExecutable(String fileName) {
    final name = p.basename(fileName).toLowerCase();
    return name == 'ffmpeg' ||
        name == 'ffprobe' ||
        name == 'vspipe' ||
        name == 'vspipe-bin' ||
        name.endsWith('.sh') ||
        !name.contains('.');
  }

  static Future<String?> _fetchSidecarSha(String url) async {
    try {
      final bytes = await _httpGetBytes(url);
      final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final sha = json['sha256'] as String?;
      return (sha != null && sha.isNotEmpty) ? sha : null;
    } catch (_) {
      return null; // best-effort: install without hash check (HTTPS-trusted)
    }
  }

  /// GET [url] following redirects manually so a GitHub auth token is only sent
  /// to github.com hosts (and stripped on the redirect to the CDN). Works for
  /// public release assets anonymously; honors $GH_TOKEN / $GITHUB_TOKEN for
  /// private repos.
  static Future<List<int>> _httpGetBytes(String url) => harnessGetBytes(url,
      token: Platform.environment['GH_TOKEN'] ?? Platform.environment['GITHUB_TOKEN']);

  /// Warn when the worker binary predates the Rust sources or templates.
  ///
  /// These tests exec `worker/target/{release,debug}/vapourbox-worker`, whereas
  /// `cargo test` compiles the *library* into its own test binary. So the Rust
  /// suite can pass against new code while this suite silently exercises an old
  /// executable — and the symptom is misleading: a generated script full of
  /// unsubstituted `{{PLACEHOLDER}}` and a bare Python SyntaxError out of
  /// vspipe, which reads like a template bug rather than a stale build.
  ///
  /// A warning rather than a throw: CI builds immediately before running, and a
  /// clock-skewed checkout shouldn't fail the suite over it.
  static void _warnIfWorkerIsStale() {
    final worker = File(_workerPath!);
    if (!worker.existsSync()) return;
    final built = worker.lastModifiedSync();

    DateTime? newest;
    String? newestPath;
    for (final dir in [
      p.join(repoRoot, 'worker', 'src'),
      p.join(repoRoot, 'worker', 'templates'),
    ]) {
      final d = Directory(dir);
      if (!d.existsSync()) continue;
      for (final file in d.listSync(recursive: true).whereType<File>()) {
        final path = file.path;
        if (!path.endsWith('.rs') &&
            !path.endsWith('.vpy') &&
            !path.endsWith('.py')) {
          continue;
        }
        final modified = file.lastModifiedSync();
        if (newest == null || modified.isAfter(newest)) {
          newest = modified;
          newestPath = path;
        }
      }
    }

    if (newest != null && newest.isAfter(built)) {
      stderr.writeln(
        '\n*** WARNING: the worker binary is older than the sources ***\n'
        '  binary: $_workerPath\n'
        '          built $built\n'
        '  newer:  $newestPath\n'
        '          saved $newest\n'
        '  These tests run the BINARY, not the library, so they are about to\n'
        '  exercise stale code. Rebuild first:  (cd worker && cargo build)\n',
      );
    }
  }
}

/// Result of a full encode [WorkerHarness.runJob].
class JobResult {
  final bool success;
  final String? outputPath;
  final String? error;
  final Duration duration;
  final List<String> logs;
  final int? exitCode;

  JobResult({
    required this.success,
    this.outputPath,
    this.error,
    required this.duration,
    required this.logs,
    this.exitCode,
  });

  @override
  String toString() => success
      ? 'SUCCESS in ${duration.inSeconds}s -> $outputPath'
      : 'FAILED: $error (exit code: $exitCode)';
}

/// The last few lines of a failed preview's stderr (the VapourSynth error,
/// without the traceback noise above it), led by the worker's own
/// `Error generating preview:` line when that has scrolled out of them. That
/// line carries vspipe's exit status (task #56 F9b); in the 2026-11-16
/// nightly the tail held only plugin warnings and vspipe's "Output 1 frames"
/// line, so the status that said "crashed after writing" was never shown
/// (task #65).
String previewErrorTail(String logs, String? error) {
  final lines = logs
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  // A preview killed at its timeout has no logs; say so rather than nothing.
  if (lines.isEmpty) return error ?? '';
  final tail = lines.length <= 4 ? lines : lines.sublist(lines.length - 4);
  final head = lines.indexWhere((l) => l.contains('Error generating preview:'));
  if (head < 0 || head >= lines.length - tail.length) return tail.join(' | ');
  return [lines[head], '…', ...tail].join(' | ');
}

/// The worker's whole error for a failed preview: its `Error generating
/// preview:` line and everything after it (the message's traceback and
/// vspipe's exit status; in preview mode the worker prints nothing after
/// it), at most [maxLines] lines. Without that line, [previewErrorTail].
/// [previewErrorTail] keeps four lines, which cut a traceback short (task
/// #93).
String previewWorkerError(String logs, String? error, {int maxLines = 40}) {
  final lines = logs.split('\n').map((l) => l.trimRight()).toList();
  final head = lines.lastIndexWhere((l) => l.contains('Error generating preview:'));
  if (head < 0) return previewErrorTail(logs, error);
  final block = lines.sublist(head).where((l) => l.trim().isNotEmpty).toList();
  return (block.length > maxLines ? [...block.take(maxLines), '…'] : block).join('\n');
}

/// Outcome of a `--preview` run: the PNG bytes, or an error plus the worker's
/// stderr (which carries the VapourSynth traceback for a failed pass).
class PreviewResult {
  final Uint8List? png;
  final String? error;
  final String logs;

  PreviewResult({required this.png, this.error, required this.logs});

  bool get success => png != null && png!.isNotEmpty;

  /// The worker's own error line and the last few stderr lines; see
  /// [previewErrorTail].
  String get errorTail => previewErrorTail(logs, error);

  /// The worker's whole error, multi-line: see [previewWorkerError].
  String get workerError => previewWorkerError(logs, error);

  @override
  String toString() => success ? 'SUCCESS (${png!.length} bytes)' : 'FAILED: $error\n$workerError';
}

/// The last [lines] non-blank lines of a process's stderr, for a timeout
/// report (task #122).
String stderrTail(String text, {int lines = 20}) {
  final all = text.trimRight().split('\n').where((l) => l.trim().isNotEmpty).toList();
  return all.sublist(all.length > lines ? all.length - lines : 0).join('\n');
}
