import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/colorize_parameters.dart';
import '../models/face_restore_parameters.dart';
import '../models/processing_pipeline.dart';
import 'addon_service.dart';
import 'dependency_manager.dart';
import 'tool_locator.dart';

/// The add-ons whose model is kept in the Core ML model cache, so it is built
/// in the background when the model is chosen. Must name the models that ask
/// for the cache in `COREML_SETTINGS` (`worker/templates/face_restore.py`,
/// `worker/templates/colorize.py`); `ai_runtime_coreml_cache_test.dart`
/// checks they agree.
const coreMlCachedAddonIds = {'face-codeformer', 'colorize-ddcolor'};

/// The add-ons whose cache entry is per render size (task #173): DDColor's
/// sessions fix the size, so each size compiles a model of its own.
const coreMlPerRenderSizeAddonIds = {'colorize-ddcolor'};

/// What a background build of one model's cache did.
enum CoreMlPrepareState { preparing, ready, failed }

/// One cache entry the app builds: an add-on's model, at a render size for
/// the models that have one ([coreMlPerRenderSizeAddonIds]).
@immutable
class CoreMlTarget {
  final String addonId;

  /// The Colourisation panel's DDColor size, as the job sends it (the
  /// worker rounds it as the job's own size); null for a model without one.
  final int? renderSize;
  const CoreMlTarget(this.addonId, [this.renderSize]);

  String get key => renderSize == null ? addonId : '$addonId@$renderSize';

  @override
  bool operator ==(Object other) => other is CoreMlTarget && other.key == key;
  @override
  int get hashCode => key.hashCode;
  @override
  String toString() => key;
}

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
/// first preview does not wait for the compile either. DDColor (task #173) is
/// kept per render size (~0.9 GB each), and its previews use Core ML only
/// from a built entry, so a build is what makes them fast.
class CoreMlCacheService extends ChangeNotifier {
  static final CoreMlCacheService instance = CoreMlCacheService._();
  CoreMlCacheService._();

  /// A service over [directory], for tests. [platformId] decides whether it
  /// applies; [runPrepare] stands in for the worker.
  @visibleForTesting
  CoreMlCacheService.forTest({
    required Directory directory,
    required String platformId,
    Future<Map<String, dynamic>> Function(CoreMlTarget target)? runPrepare,
    bool Function(Iterable<String> addonIds)? installed,
  })  : _directoryOverride = directory,
        _platformOverride = platformId,
        _runPrepareOverride = runPrepare,
        _installedOverride = installed,
        _loaded = true;

  static const _enabledKey = 'coremlCacheEnabled';
  static const _maxMbKey = 'coremlCacheMaxMb';
  static const _limitNoticeKey = 'coremlCacheLimitNoticeShown';

  /// The size limits offered, in MB.
  static const sizeChoicesMb = [1024, 2048, 4096, 8192];

  /// The default limit: CodeFormer (~0.9 GB) with room for one more model.
  static const defaultMaxMb = 2048;

  Directory? _directoryOverride;
  String? _platformOverride;
  Future<Map<String, dynamic>> Function(CoreMlTarget target)? _runPrepareOverride;
  bool Function(Iterable<String> addonIds)? _installedOverride;

  bool _loaded = false;
  bool _enabled = true;
  int _maxMb = defaultMaxMb;

  final Map<CoreMlTarget, CoreMlPrepareState> _states = {};
  final Map<CoreMlTarget, String> _errors = {};
  final Set<CoreMlTarget> _wanted = {};
  bool _listeningToAddons = false;

  /// What the current pipeline uses that is kept in the cache (the latest
  /// [want]), the size each entry measured on disk, and the entries that
  /// came back larger than the whole limit.
  Set<CoreMlTarget> _current = const {};
  final Map<CoreMlTarget, int> _entryBytes = {};
  final Set<CoreMlTarget> _tooLarge = {};
  bool _limitNoticeShown = false;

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
      _limitNoticeShown = prefs.getBool(_limitNoticeKey) ?? false;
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
    final lowered = value < _maxMb;
    _maxMb = value;
    // A model too large for the old limit may fit the new one: building it
    // again finds out.
    for (final t in _tooLarge.toList()) {
      if ((_entryBytes[t] ?? 0) <= value * _mb) {
        _tooLarge.remove(t);
        _states.remove(t);
      }
    }
    notifyListeners();
    await _save((p) => p.setInt(_maxMbKey, value));
    if (lowered && _limitNoticeShown) {
      // Lowering the limit is a new choice: if it is too small, say so once more.
      _limitNoticeShown = false;
      await _save((p) => p.setBool(_limitNoticeKey, false));
    }
    _retryWanted();
  }

  static const _mb = 1024 * 1024;

  /// Bytes the entries the current pipeline uses need, from their measured
  /// sizes (an entry not built yet counts nothing).
  int get neededBytes => _current.fold(0, (sum, t) => sum + (_entryBytes[t] ?? 0));

  /// Whether the size limit is too small for the models the current
  /// pipeline uses: together they need more than it (so building one evicts
  /// another, and each is compiled again in turn), or one alone is larger
  /// (`too-large`: never kept). Advisory: shown in Settings → Add-ons and
  /// once in the main window ([takeLimitNotice]); nothing is blocked.
  bool get limitTooSmall =>
      _loaded &&
      applies &&
      _enabled &&
      (_current.any(_tooLarge.contains) || neededBytes > _maxMb * _mb);

  /// Whether the main window should show its one-time notice that the limit
  /// is too small, now: true once per machine (saved), until the user lowers
  /// the limit. Marks it shown.
  bool takeLimitNotice() {
    if (!limitTooSmall || _limitNoticeShown) return false;
    _limitNoticeShown = true;
    unawaited(_save((p) => p.setBool(_limitNoticeKey, true)));
    return true;
  }

  /// The smallest offered limit that holds what the current pipeline needs,
  /// or null if none does.
  int? get suggestedMaxMb {
    final need = neededBytes;
    for (final mb in sizeChoicesMb) {
      if (mb * _mb >= need && mb > _maxMb) return mb;
    }
    return null;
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
    _entryBytes.clear();
    _tooLarge.clear();
    notifyListeners();
  }

  /// Delete the entries compiled from models inside add-on [addonId]'s
  /// directory under [addonsDir], when that add-on is removed. ONNX Runtime
  /// writes each entry's model path to `<entry>/<hash>/model.txt`.
  Future<void> clearForAddon(Directory addonsDir, String addonId) async {
    bool ofAddon(CoreMlTarget t) => t.addonId == addonId;
    _states.removeWhere((t, _) => ofAddon(t));
    _errors.removeWhere((t, _) => ofAddon(t));
    _entryBytes.removeWhere((t, _) => ofAddon(t));
    _tooLarge.removeWhere(ofAddon);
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

  /// The background build's state for [addonId] (at [renderSize] for a
  /// model that has one), or null if none ran.
  CoreMlPrepareState? stateOf(String addonId, {int? renderSize}) => _states[CoreMlTarget(addonId, renderSize)];
  String? errorOf(String addonId, {int? renderSize}) => _errors[CoreMlTarget(addonId, renderSize)];

  /// The entries [pipeline] would like built: CodeFormer's while Face
  /// Restoration is on with it, DDColor's at its render size while
  /// Colourisation is on with it.
  static Set<CoreMlTarget> wantedBy(ProcessingPipeline pipeline) {
    final fr = pipeline.faceRestore;
    final cz = pipeline.colorize;
    return {
      if (fr.enabled && coreMlCachedAddonIds.contains(fr.model.addonId)) CoreMlTarget(fr.model.addonId),
      if (cz.enabled && coreMlCachedAddonIds.contains(cz.model.addonId))
        CoreMlTarget(cz.model.addonId,
            coreMlPerRenderSizeAddonIds.contains(cz.model.addonId) ? cz.ddcolorRenderSize : null),
    };
  }

  /// Build the cache of whatever [pipeline] uses that is kept in it, once
  /// per app run, in the background. A model whose add-ons are not installed
  /// yet is built as soon as they are.
  void want(ProcessingPipeline pipeline) {
    if (!_loaded || !applies || !_enabled) return;
    final targets = wantedBy(pipeline);
    final wasTooSmall = limitTooSmall;
    if (!setEquals(targets, _current)) {
      _current = targets;
      if (limitTooSmall != wasTooSmall) notifyListeners();
    }
    if (targets.isEmpty || targets.every(_wanted.contains)) return;
    _wanted.addAll(targets);
    _retryWanted();
  }

  void _retryWanted() {
    for (final t in _wanted.toList()) {
      if (_states.containsKey(t)) continue;
      if (!_installed(_requiredFor(t.addonId))) {
        _listenToAddons();
        continue;
      }
      unawaited(prepareTarget(t));
    }
  }

  /// What building [addonId]'s model needs installed: the AI runtime, and
  /// the model's own add-ons (the face models' base add-on with theirs).
  static List<String> _requiredFor(String addonId) => [
        'ai-runtime',
        for (final m in FaceRestoreModel.values)
          if (m.addonId == addonId) ...faceRestoreAddonIds(m),
        for (final m in ColorizeModel.values)
          if (m.addonId == addonId) m.addonId,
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
  Future<void> prepare(String addonId, {int? renderSize}) => prepareTarget(CoreMlTarget(addonId, renderSize));

  /// [prepare] for one [target].
  Future<void> prepareTarget(CoreMlTarget target) async {
    if (!_loaded || !applies || !_enabled || !coreMlCachedAddonIds.contains(target.addonId)) return;
    final state = _states[target];
    if (state == CoreMlPrepareState.preparing || state == CoreMlPrepareState.ready) return;
    _states[target] = CoreMlPrepareState.preparing;
    _errors.remove(target);
    notifyListeners();
    final result = await (_runPrepareOverride ?? _runWorker)(target);
    final cache = result['coremlCache'];
    if (cache is Map) {
      final bytes = cache['bytes'];
      if (bytes is num) _entryBytes[target] = bytes.toInt();
      if (cache['state'] == 'too-large') {
        _tooLarge.add(target);
      } else {
        _tooLarge.remove(target);
      }
    }
    if (result['prepared'] == true) {
      _states[target] = CoreMlPrepareState.ready;
      debugPrint('Core ML cache: $target${result['note'] ?? ''}');
    } else {
      _states[target] = CoreMlPrepareState.failed;
      _errors[target] = '${result['error'] ?? 'unknown error'}';
      debugPrint('Core ML cache: $target not prepared: ${_errors[target]}');
    }
    notifyListeners();
  }

  /// The worker's arguments for building [target].
  static List<String> prepareArgs(CoreMlTarget target) => [
        '--prepare-ai-model',
        target.addonId,
        if (target.renderSize != null) ...['--render-size', '${target.renderSize}'],
      ];

  static Future<Map<String, dynamic>> _runWorker(CoreMlTarget target) async {
    final locator = ToolLocator.instance;
    final worker = locator.workerPath;
    if (worker == null) return {'prepared': false, 'error': 'the worker was not found'};
    try {
      final result = await Process.run(
        worker,
        prepareArgs(target),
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
