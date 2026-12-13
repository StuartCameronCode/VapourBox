// Settings → Add-ons → Core ML model cache (task #171): the environment the
// worker gets, the background build when CodeFormer is chosen, and cleanup.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/face_restore_parameters.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/services/coreml_cache_service.dart';

ProcessingPipeline _face(FaceRestoreModel model, {bool enabled = true}) => ProcessingPipeline(
      faceRestore: FaceRestoreParameters(enabled: enabled, model: model),
    );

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
      runPrepare: (id) async {
        runs.add(id);
        return {'prepared': true, 'note': ', compiled'};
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
    Future<Map<String, dynamic>> run(String id) async {
      runs.add(id);
      return {'prepared': true};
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
}
