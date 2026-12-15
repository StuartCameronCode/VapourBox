// Settings → Add-ons → Core ML model cache (tasks #171, #173): the
// environment the worker gets, the background build when CodeFormer or
// DDColor (per render size) is chosen, cleanup, and when the limit is too
// small for the models in use (the Settings line and the one-time notice).
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/colorize_parameters.dart';
import 'package:vapourbox/models/face_restore_parameters.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/services/coreml_cache_service.dart';

ProcessingPipeline _face(FaceRestoreModel model, {bool enabled = true}) => ProcessingPipeline(
      faceRestore: FaceRestoreParameters(enabled: enabled, model: model),
    );

ProcessingPipeline _both({int size = 512, ColorizeModel model = ColorizeModel.ddcolor, bool face = true}) =>
    ProcessingPipeline(
      faceRestore: FaceRestoreParameters(enabled: face, model: FaceRestoreModel.codeFormer),
      colorize: ColorizeParameters(enabled: true, model: model, ddcolorRenderSize: size),
    );

const _gb = 1024 * 1024 * 1024;

void main() {
  late Directory dir;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('vb_coreml_service_');
  });
  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('the worker is told the directory and limit on Apple Silicon only', () async {
    final arm = CoreMlCacheService.forTest(directory: dir, platformId: 'macos-arm64');
    expect(arm.environment, {
      'VAPOURBOX_COREML_CACHE_DIR': dir.path,
      'VAPOURBOX_COREML_CACHE_MAX_MB': '${CoreMlCacheService.defaultMaxMb}',
    });
    await arm.setMaxMb(4096);
    expect(arm.environment['VAPOURBOX_COREML_CACHE_MAX_MB'], '4096');
    await arm.setEnabled(false);
    expect(arm.environment, {'VAPOURBOX_COREML_CACHE_DIR': '', 'VAPOURBOX_COREML_CACHE_MAX_MB': ''});
    for (final id in ['macos-x64', 'linux-x64', 'windows-x64']) {
      final other = CoreMlCacheService.forTest(directory: dir, platformId: id);
      expect(other.applies, isFalse);
      expect(other.environment['VAPOURBOX_COREML_CACHE_DIR'], '', reason: id);
    }
  });

  test('the setting is saved', () async {
    final s = CoreMlCacheService.forTest(directory: dir, platformId: 'macos-arm64');
    await s.setEnabled(false);
    await s.setMaxMb(8192);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('coremlCacheEnabled'), isFalse);
    expect(prefs.getInt('coremlCacheMaxMb'), 8192);
  });

  test('CodeFormer is built once, in the background, when the pipeline uses it', () async {
    final runs = <String>[];
    final s = CoreMlCacheService.forTest(
      directory: dir,
      platformId: 'macos-arm64',
      installed: (_) => true,
      runPrepare: (t) async {
        runs.add(t.key);
        return {'prepared': true, 'note': ', compiled', 'coremlCache': {'state': 'built'}};
      },
    );
    s.want(_face(FaceRestoreModel.restoreFormer));
    s.want(_face(FaceRestoreModel.gfpgan));
    s.want(_face(FaceRestoreModel.codeFormer, enabled: false));
    expect(runs, isEmpty);
    s.want(_face(FaceRestoreModel.codeFormer));
    s.want(_face(FaceRestoreModel.codeFormer));
    await pumpEventQueue();
    expect(runs, ['face-codeformer']);
    expect(s.stateOf('face-codeformer'), CoreMlPrepareState.ready);
  });

  test('nothing is built where it does not apply, or with the cache off', () async {
    final runs = <String>[];
    Future<Map<String, dynamic>> run(CoreMlTarget t) async {
      runs.add(t.key);
      return {'prepared': true, 'coremlCache': {'state': 'built'}};
    }

    CoreMlCacheService.forTest(directory: dir, platformId: 'macos-x64', installed: (_) => true, runPrepare: run)
        .want(_face(FaceRestoreModel.codeFormer));
    final off = CoreMlCacheService.forTest(
        directory: dir, platformId: 'macos-arm64', installed: (_) => true, runPrepare: run);
    await off.setEnabled(false);
    off.want(_face(FaceRestoreModel.codeFormer));
    await pumpEventQueue();
    expect(runs, isEmpty);
  });

  test('a failure is reported, and the add-ons must be installed first', () async {
    var installed = false;
    final s = CoreMlCacheService.forTest(
      directory: dir,
      platformId: 'macos-arm64',
      installed: (ids) {
        expect(ids, containsAll(['ai-runtime', 'face-restoration', 'face-codeformer']));
        return installed;
      },
      runPrepare: (_) async => {'prepared': false, 'error': 'boom'},
    );
    s.want(_face(FaceRestoreModel.codeFormer));
    await pumpEventQueue();
    expect(s.stateOf('face-codeformer'), isNull);
    installed = true;
    await s.prepare('face-codeformer');
    expect(s.stateOf('face-codeformer'), CoreMlPrepareState.failed);
    expect(s.errorOf('face-codeformer'), 'boom');
  });

  test('removing an add-on deletes the entries compiled from its files; Clear deletes all', () async {
    final addons = Directory(p.join(dir.path, 'addons'));
    final cache = Directory(p.join(dir.path, 'cache'));
    final s = CoreMlCacheService.forTest(directory: cache, platformId: 'macos-arm64');
    Future<Directory> entry(String name, String model) async {
      final d = Directory(p.join(cache.path, name, '123'));
      await d.create(recursive: true);
      await File(p.join(d.path, 'model.txt')).writeAsString(model);
      await File(p.join(d.path, 'w.bin')).writeAsBytes(List.filled(100, 1));
      return d.parent;
    }

    final cf = await entry('face-codeformer-v0.1.0-1-2-CPUAndGPU',
        p.join(addons.path, 'face-codeformer', 'face-codeformer-v0.1.0.onnx'));
    await File('${cf.path}.lock').writeAsString('');
    final dd = await entry('colorize-ddcolor-1-2-CPUAndGPU',
        p.join(addons.path, 'colorize-ddcolor', 'ddcolor.onnx'));
    // A sibling add-on whose name starts with the same text is not matched.
    final prefix = await entry('face-codeformer-x-1-2-CPUAndGPU',
        p.join(addons.path, 'face-codeformer-extra', 'm.onnx'));
    expect(await s.usageBytes(), greaterThan(300));
    await s.clearForAddon(addons, 'face-codeformer');
    expect(await cf.exists(), isFalse);
    expect(await File('${cf.path}.lock').exists(), isFalse);
    expect(await dd.exists(), isTrue);
    expect(await prefix.exists(), isTrue);
    await s.clear();
    expect(await s.usageBytes(), 0);
  });

  test('DDColor is built once per render size; DeOldify never', () async {
    final runs = <String>[];
    final s = CoreMlCacheService.forTest(
      directory: dir,
      platformId: 'macos-arm64',
      installed: (ids) {
        expect(ids, containsAll(['ai-runtime']));
        return true;
      },
      runPrepare: (t) async {
        runs.add(t.key);
        return {'prepared': true, 'coremlCache': {'state': 'built'}};
      },
    );
    s.want(_both(model: ColorizeModel.deoldify, face: false));
    await pumpEventQueue();
    expect(runs, isEmpty);
    s.want(_both(face: false));
    s.want(_both(face: false));
    s.want(_both(size: 384, face: false));
    s.want(_both());
    await pumpEventQueue();
    expect(runs, ['colorize-ddcolor@512', 'colorize-ddcolor@384', 'face-codeformer']);
    expect(s.stateOf('colorize-ddcolor', renderSize: 384), CoreMlPrepareState.ready);
    expect(s.stateOf('colorize-ddcolor'), isNull);
  });

  test('the worker is asked for the render size', () {
    expect(CoreMlCacheService.prepareArgs(const CoreMlTarget('face-codeformer')),
        ['--prepare-ai-model', 'face-codeformer']);
    expect(CoreMlCacheService.prepareArgs(const CoreMlTarget('colorize-ddcolor', 640)),
        ['--prepare-ai-model', 'colorize-ddcolor', '--render-size', '640']);
  });

  group('a limit too small for the models in use', () {
    CoreMlCacheService service(Map<String, int> bytes, {Set<String> tooLarge = const {}}) =>
        CoreMlCacheService.forTest(
          directory: dir,
          platformId: 'macos-arm64',
          installed: (_) => true,
          runPrepare: (t) async => {
            'prepared': true,
            'coremlCache': {
              'state': tooLarge.contains(t.key) ? 'too-large' : 'built',
              'bytes': bytes[t.key] ?? 0,
            },
          },
        );

    test('is measured from the entries the current pipeline uses', () async {
      final s = service({'face-codeformer': (0.9 * _gb).round(), 'colorize-ddcolor@512': (0.9 * _gb).round(),
          'colorize-ddcolor@640': (0.9 * _gb).round()});
      s.want(_both());
      await pumpEventQueue();
      expect(s.neededBytes, 2 * (0.9 * _gb).round());
      expect(s.limitTooSmall, isFalse); // 2 GB holds both
      s.want(_both(size: 640));
      await pumpEventQueue();
      expect(s.limitTooSmall, isFalse); // 512 is no longer in use
      await s.setMaxMb(1024);
      expect(s.limitTooSmall, isTrue);
      expect(s.suggestedMaxMb, 2048);
      s.want(_both(size: 640, face: false));
      expect(s.limitTooSmall, isFalse);
    });

    test('an entry larger than the whole limit counts too', () async {
      final s = service({'colorize-ddcolor@768': 3 * _gb}, tooLarge: {'colorize-ddcolor@768'});
      s.want(_both(size: 768, face: false));
      await pumpEventQueue();
      expect(s.limitTooSmall, isTrue);
      expect(s.suggestedMaxMb, 4096);
    });

    test('the main window\'s notice is taken once, saved, and again only after lowering the limit', () async {
      final s = service({'face-codeformer': _gb, 'colorize-ddcolor@512': _gb + 1});
      expect(s.takeLimitNotice(), isFalse); // nothing in use yet
      s.want(_both());
      await pumpEventQueue();
      expect(s.limitTooSmall, isTrue);
      expect(s.takeLimitNotice(), isTrue);
      expect(s.takeLimitNotice(), isFalse);
      await pumpEventQueue();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('coremlCacheLimitNoticeShown'), isTrue);
      await s.setMaxMb(4096);
      expect(s.limitTooSmall, isFalse);
      expect(s.takeLimitNotice(), isFalse);
      await s.setMaxMb(1024);
      expect(prefs.getBool('coremlCacheLimitNoticeShown'), isFalse);
      expect(s.takeLimitNotice(), isTrue);
    });

    test('says nothing with the cache off', () async {
      final s = service({'colorize-ddcolor@512': 3 * _gb}, tooLarge: {'colorize-ddcolor@512'});
      s.want(_both(face: false));
      await pumpEventQueue();
      expect(s.limitTooSmall, isTrue);
      await s.setEnabled(false);
      expect(s.limitTooSmall, isFalse);
      expect(s.takeLimitNotice(), isFalse);
    });
  });

  test('removing DDColor\'s add-on deletes every render size\'s entry', () async {
    final addons = Directory(p.join(dir.path, 'addons'));
    final cache = Directory(p.join(dir.path, 'cache'));
    final s = CoreMlCacheService.forTest(directory: cache, platformId: 'macos-arm64');
    final model = p.join(addons.path, 'colorize-ddcolor', 'colorize-ddcolor-tiny.onnx');
    final entries = <Directory>[];
    for (final size in [384, 512]) {
      final d = Directory(p.join(cache.path, 'colorize-ddcolor-tiny-1-2-CPUAndGPU-${size}x$size', '9'));
      await d.create(recursive: true);
      await File(p.join(d.path, 'model.txt')).writeAsString(model);
      entries.add(d.parent);
    }
    await s.clearForAddon(addons, 'colorize-ddcolor');
    for (final e in entries) {
      expect(await e.exists(), isFalse, reason: e.path);
    }
  });

  group('what the worker kept (task #176)', () {
    CoreMlCacheService service(String state, {String? error}) => CoreMlCacheService.forTest(
          directory: dir,
          platformId: 'macos-arm64',
          installed: (_) => true,
          runPrepare: (_) async => {
            'prepared': true,
            'coremlCache': {'state': state, 'error': error},
          },
        );

    for (final state in ['built', 'rebuilt', 'loaded']) {
      test('$state is ready', () async {
        final s = service(state);
        await s.prepare('face-codeformer');
        expect(s.stateOf('face-codeformer'), CoreMlPrepareState.ready);
        expect(s.cacheStateOf('face-codeformer'), isNull);
      });
    }

    test('no-space is not kept, with the worker\'s reason, and said in Settings', () async {
      final s = service('no-space', error: 'only 2.4 GB free on the disk');
      s.want(_face(FaceRestoreModel.codeFormer));
      await pumpEventQueue();
      expect(s.stateOf('face-codeformer'), CoreMlPrepareState.notCached);
      expect(s.cacheStateOf('face-codeformer'), 'no-space');
      expect(s.errorOf('face-codeformer'), 'only 2.4 GB free on the disk');
      expect(s.lacksSpace, isTrue);
    });

    test('unavailable, too-large and a missing cache report are not kept', () async {
      for (final state in ['unavailable', 'too-large']) {
        final s = service(state, error: 'x');
        await s.prepare('face-codeformer');
        expect(s.stateOf('face-codeformer'), CoreMlPrepareState.notCached, reason: state);
        expect(s.lacksSpace, isFalse);
      }
      final bare = CoreMlCacheService.forTest(
          directory: dir,
          platformId: 'macos-arm64',
          installed: (_) => true,
          runPrepare: (_) async => {'prepared': true});
      await bare.prepare('face-codeformer');
      expect(bare.stateOf('face-codeformer'), CoreMlPrepareState.notCached);
      expect(bare.cacheStateOf('face-codeformer'), 'unavailable');
    });
  });

  group('built again when it can be (task #176)', () {
    test('after Clear, what the pipeline uses is built again; nothing else', () async {
      final runs = <String>[];
      final s = CoreMlCacheService.forTest(
        directory: dir,
        platformId: 'macos-arm64',
        installed: (_) => true,
        runPrepare: (t) async {
          runs.add(t.key);
          return {'prepared': true, 'coremlCache': {'state': 'built'}};
        },
      );
      s.want(_both(face: false));
      await pumpEventQueue();
      s.want(_face(FaceRestoreModel.codeFormer));
      await pumpEventQueue();
      expect(runs, ['colorize-ddcolor@512', 'face-codeformer']);
      await s.clear();
      await pumpEventQueue();
      expect(runs, ['colorize-ddcolor@512', 'face-codeformer', 'face-codeformer']);
      expect(s.stateOf('face-codeformer'), CoreMlPrepareState.ready);
      // The same pipeline again builds nothing more.
      s.want(_face(FaceRestoreModel.codeFormer));
      await pumpEventQueue();
      expect(runs, hasLength(3));
    });

    test('after the add-on is removed, it is built when it is installed again', () async {
      final runs = <String>[];
      var installed = true;
      final changes = ChangeNotifier();
      final cache = Directory(p.join(dir.path, 'cache'));
      final s = CoreMlCacheService.forTest(
        directory: cache,
        platformId: 'macos-arm64',
        installed: (_) => installed,
        addonChanges: changes,
        runPrepare: (t) async {
          runs.add(t.key);
          return {'prepared': true, 'coremlCache': {'state': 'built'}};
        },
      );
      s.want(_face(FaceRestoreModel.codeFormer));
      await pumpEventQueue();
      expect(runs, hasLength(1));
      installed = false;
      await s.clearForAddon(Directory(p.join(dir.path, 'addons')), 'face-codeformer');
      await pumpEventQueue();
      expect(runs, hasLength(1), reason: 'not while the add-on is missing');
      expect(s.stateOf('face-codeformer'), isNull);
      installed = true;
      changes.notifyListeners();
      await pumpEventQueue();
      expect(runs, hasLength(2));
      expect(s.stateOf('face-codeformer'), CoreMlPrepareState.ready);
    });

    test('Try again builds a failed or not-kept model again', () async {
      final answers = [
        {'prepared': false, 'error': 'boom'},
        {'prepared': true, 'coremlCache': {'state': 'no-space', 'error': 'only 1 GB free'}},
        {'prepared': true, 'coremlCache': {'state': 'built'}},
      ];
      final s = CoreMlCacheService.forTest(
        directory: dir,
        platformId: 'macos-arm64',
        installed: (_) => true,
        runPrepare: (_) async => answers.removeAt(0),
      );
      s.want(_face(FaceRestoreModel.codeFormer));
      await pumpEventQueue();
      expect(s.stateOf('face-codeformer'), CoreMlPrepareState.failed);
      // A failure is not retried on its own.
      s.want(_face(FaceRestoreModel.codeFormer));
      await pumpEventQueue();
      expect(answers, hasLength(2));
      await s.retry(const CoreMlTarget('face-codeformer'));
      expect(s.stateOf('face-codeformer'), CoreMlPrepareState.notCached);
      await s.retry(const CoreMlTarget('face-codeformer'));
      expect(s.stateOf('face-codeformer'), CoreMlPrepareState.ready);
      expect(s.errorOf('face-codeformer'), isNull);
      expect(s.lacksSpace, isFalse);
    });
  });

  test('the free space the panels name is the worker\'s', () {
    final root = Directory.current.path.endsWith('app') ? Directory.current.parent.path : Directory.current.path;
    final py = File(p.join(root, 'worker', 'templates', 'ai_runtime.py')).readAsStringSync();
    final m = RegExp(r'^COREML_CACHE_MIN_FREE_BYTES = (\d+) \* 1024 \*\* 3$', multiLine: true).firstMatch(py);
    expect(m, isNotNull, reason: 'ai_runtime.COREML_CACHE_MIN_FREE_BYTES is no longer N * 1024 ** 3');
    expect(int.parse(m!.group(1)!), coreMlCacheMinFreeGb);
    expect(coreMlNotKeptText('CodeFormer', 'no-space', 'only 2.4 GB free on the disk'),
        contains('needs $coreMlCacheMinFreeGb GB free'));
  });
}
