import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/face_restore_parameters.dart';
import '../models/processing_pipeline.dart';
import 'addon_service.dart';
import 'dependency_manager.dart';
import 'tool_locator.dart';

/// The add-ons whose model is kept in the Core ML model cache, so it is built
/// in the background when the model is chosen. Must name the models whose restorer asks
/// for the cache in `COREML_SETTINGS` (`worker/templates/face_restore.py`);
/// `ai_runtime_coreml_cache_test.dart` checks they agree.
const coreMlCachedAddonIds = {'face-codeformer'};

/// What a background build of one model's cache did.
enum CoreMlPrepareState { preparing, ready, failed }

/// Settings → Add-ons → Core ML model cache (task #171).
///
/// On an Apple Silicon Mac, Core ML compiles a model for the graphics card
/// every time a process opens it. For CodeFormer that is 40–45 s on an M1, in
/// every job and every preview. The compiled model can be kept on disk
/// instead (~0.9 GB for CodeFormer), and then loads in under a second.
///
/// This service owns the setting (on/off and a size limit shared by every
/// model) and passes it to the worker as `VAPOURBOX_COREML_CACHE_DIR` /
/// `VAPOURBOX_COREML_CACHE_MAX_MB` ([environment], applied by
/// [ToolLocator.workerEnvironment]); the worker's vspipe inherits them and
/// `ai_runtime.py` does the caching. It also builds a model's cache in the
/// background when the model is chosen ([want], `--prepare-ai-model`), so the
/// first preview does not wait for the compile either.
class CoreMlCacheService extends ChangeNotifier {
  static final CoreMlCacheService instance = CoreMlCacheService._();
  CoreMlCacheService._();

  /// A service over [directory], for tests. [platformId] decides whether it
  /// applies; [runPrepare] stands in for the worker.
  @visibleForTesting
  CoreMlCacheService.forTest({
    required Directory directory,
    required String platformId,
    Future<Map<String, dynamic>> Function(String addonId)? runPrepare,
    bool Function(Iterable<String> addonIds)? installed,
  })  : _directoryOverride = directory,
        _platformOverride = platformId,
        _runPrepareOverride = runPrepare,
        _installedOverride = installed,
        _loaded = true;

  static const _enabledKey = 'coremlCacheEnabled';
  static const _maxMbKey = 'coremlCacheMaxMb';

  /// The size limits offered, in MB.
  static const sizeChoicesMb = [1024, 2048, 4096, 8192];

  /// The default limit: CodeFormer (~0.9 GB) with room for one more model.
  static const defaultMaxMb = 2048;

  Directory? _directoryOverride;
  String? _platformOverride;
  Future<Map<String, dynamic>> Function(String addonId)? _runPrepareOverride;
  bool Function(Iterable<String> addonIds)? _installedOverride;

  bool _loaded = false;
  bool _enabled = true;
  int _maxMb = defaultMaxMb;

  final Map<String, CoreMlPrepareState> _states = {};
  final Map<String, String> _errors = {};
  final Set<String> _wanted = {};
  bool _listeningToAddons = false;

  /// Whether the cache means anything here: Core ML is used on Apple Silicon
  /// only (never on Intel Macs, task #94).
  bool get applies => (_platformOverride ?? DependencyManager.instance.platformId) == 'macos-arm64';

  /// Pretend to run on [platformId] (null: the real platform), so a test of
  /// the Settings dialog does not depend on the machine running it.
  @visibleForTesting
  set debugPlatformId(String? platformId) => _platformOverride = platformId;

  bool get enabled => _enabled;
  int get maxMb => _maxMb;

  /// Where compiled models are kept: the user's cache directory, which the
  /// system may clear (a missing entry is just compiled again).
  Directory get directory {
    final override = _directoryOverride;
    if (override != null) return override;
    final home = Platform.environment['HOME'] ?? '/tmp';
    if (Platform.isMacOS) {
      return Directory(path.join(home, 'Library', 'Caches', 'VapourBox', 'coreml-cache'));
    }
    final cache = Platform.environment['XDG_CACHE_HOME'] ?? path.join(home, '.cache');
    return Directory(path.join(cache, 'VapourBox', 'coreml-cache'));
  }

  /// Load the saved setting. Call once at startup; until then the cache is
  /// off and nothing is built.
  Future<void> initialize() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(_enabledKey) ?? true;
      _maxMb = prefs.getInt(_maxMbKey) ?? defaultMaxMb;
    } catch (_) {
      // Unreadable preferences: the defaults.
    }
    _loaded = true;
  }

  /// The variables the worker (and the vspipe it runs) reads. An empty
  /// directory turns the cache off, overriding anything inherited.
  Map<String, String> get environment {
    final on = _loaded && applies && _enabled;
    return {
      'VAPOURBOX_COREML_CACHE_DIR': on ? directory.path : '',
      'VAPOURBOX_COREML_CACHE_MAX_MB': on ? '$_maxMb' : '',
    };
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    notifyListeners();
    await _save((p) => p.setBool(_enabledKey, value));
    if (value) _retryWanted();
  }

  Future<void> setMaxMb(int value) async {
    _maxMb = value;
    notifyListeners();
    await _save((p) => p.setInt(_maxMbKey, value));
  }

  Future<void> _save(Future<bool> Function(SharedPreferences p) write) async {
    try {
      await write(await SharedPreferences.getInstance());
    } catch (_) {
      // Keep the choice for this session even if it can't be saved.
    }
  }

  /// Bytes the cache holds now.
  Future<int> usageBytes() async {
    final dir = directory;
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is File) {
        try {
          total += await e.length();
        } catch (_) {}
      }
    }
    return total;
  }

  /// Delete every compiled model. The next job compiles again.
  Future<void> clear() async {
    final dir = directory;
    if (await dir.exists()) {
      await for (final e in dir.list(followLinks: false)) {
        try {
          await e.delete(recursive: true);
        } catch (_) {}
      }
    }
    _states.clear();
    _errors.clear();
    notifyListeners();
  }

  /// Delete the entries compiled from models inside add-on [addonId]'s
  /// directory under [addonsDir], when that add-on is removed. ONNX Runtime
  /// writes each entry's model path to `<entry>/<hash>/model.txt`.
  Future<void> clearForAddon(Directory addonsDir, String addonId) async {
    _states.remove(addonId);
    _errors.remove(addonId);
    final dir = directory;
    if (!await dir.exists()) return;
    final prefix = path.join(addonsDir.path, addonId) + path.separator;
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is! Directory) continue;
      var match = false;
      await for (final sub in entry.list(followLinks: false)) {
        final txt = File(path.join(sub.path, 'model.txt'));
        if (sub is Directory && await txt.exists()) {
          if ((await txt.readAsString()).trim().startsWith(prefix)) match = true;
        }
      }
      if (match) {
        await entry.delete(recursive: true);
        final lock = File('${entry.path}.lock');
        if (await lock.exists()) await lock.delete();
      }
    }
    notifyListeners();
  }

  /// The background build's state for [addonId], or null if none ran.
  CoreMlPrepareState? stateOf(String addonId) => _states[addonId];
  String? errorOf(String addonId) => _errors[addonId];

  /// The add-ons [pipeline] would like built: CodeFormer's while Face
  /// Restoration is on with it.
  static Set<String> wantedBy(ProcessingPipeline pipeline) {
    final fr = pipeline.faceRestore;
    if (!fr.enabled || !coreMlCachedAddonIds.contains(fr.model.addonId)) return const {};
    return {fr.model.addonId};
  }

  /// Build the cache of whatever [pipeline] uses that is kept in it, once
  /// per app run, in the background. A model whose add-ons are not installed
  /// yet is built as soon as they are.
  void want(ProcessingPipeline pipeline) {
    if (!_loaded || !applies || !_enabled) return;
    final ids = wantedBy(pipeline);
    if (ids.isEmpty || ids.every(_wanted.contains)) return;
    _wanted.addAll(ids);
    _retryWanted();
  }

  void _retryWanted() {
    for (final id in _wanted.toList()) {
      if (_states.containsKey(id)) continue;
      if (!_installed(_requiredFor(id))) {
        _listenToAddons();
        continue;
      }
      unawaited(prepare(id));
    }
  }

  /// What building [addonId]'s model needs installed: the AI runtime, and
  /// the face models' base add-on with its own.
  static List<String> _requiredFor(String addonId) => [
        'ai-runtime',
        for (final m in FaceRestoreModel.values)
          if (m.addonId == addonId) ...faceRestoreAddonIds(m),
      ];

  bool _installed(Iterable<String> ids) {
    final check = _installedOverride;
    if (check != null) return check(ids);
    return ids.every(AddonService.instance.isInstalled);
  }

  void _listenToAddons() {
    if (_listeningToAddons || _installedOverride != null) return;
    _listeningToAddons = true;
    AddonService.instance.addListener(_retryWanted);
  }

  /// Build [addonId]'s cache now (`vapourbox-worker --prepare-ai-model`),
  /// unless it is off, not used here, or already built or building this run.
  Future<void> prepare(String addonId) async {
    if (!_loaded || !applies || !_enabled || !coreMlCachedAddonIds.contains(addonId)) return;
    final state = _states[addonId];
    if (state == CoreMlPrepareState.preparing || state == CoreMlPrepareState.ready) return;
    _states[addonId] = CoreMlPrepareState.preparing;
    _errors.remove(addonId);
    notifyListeners();
    final result = await (_runPrepareOverride ?? _runWorker)(addonId);
    if (result['prepared'] == true) {
      _states[addonId] = CoreMlPrepareState.ready;
      debugPrint('Core ML cache: $addonId${result['note'] ?? ''}');
    } else {
      _states[addonId] = CoreMlPrepareState.failed;
      _errors[addonId] = '${result['error'] ?? 'unknown error'}';
      debugPrint('Core ML cache: $addonId not prepared: ${_errors[addonId]}');
    }
    notifyListeners();
  }

  static Future<Map<String, dynamic>> _runWorker(String addonId) async {
    final locator = ToolLocator.instance;
    final worker = locator.workerPath;
    if (worker == null) return {'prepared': false, 'error': 'the worker was not found'};
    try {
      final result = await Process.run(
        worker,
        ['--prepare-ai-model', addonId],
        environment: locator.workerEnvironment,
        workingDirectory: File(worker).parent.path,
      );
      for (final line in const LineSplitter().convert(result.stdout.toString())) {
        try {
          final decoded = jsonDecode(line.trim());
          if (decoded is Map<String, dynamic> && decoded['prepared'] is bool) return decoded;
        } catch (_) {
          // Not the JSON line.
        }
      }
      return {'prepared': false, 'error': 'the worker exited with ${result.exitCode}'};
    } catch (e) {
      return {'prepared': false, 'error': '$e'};
    }
  }
}
