// What the app says when the Core ML model cache's limit is too small for the
// models in use (task #173): a line in Settings → Add-ons with a button for a
// larger limit, and a one-time SnackBar in the main window whose action opens
// Settings → Add-ons, held while a job runs. Advisory only.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/colorize_parameters.dart';
import 'package:vapourbox/models/face_restore_parameters.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/services/coreml_cache_service.dart';
import 'package:vapourbox/views/coreml_cache_limit_notice.dart';
import 'package:vapourbox/views/settings/addons_settings_tab.dart';

const _gb = 1024 * 1024 * 1024;

final _pipeline = ProcessingPipeline(
  faceRestore: const FaceRestoreParameters(enabled: true, model: FaceRestoreModel.codeFormer),
  colorize: const ColorizeParameters(enabled: true, model: ColorizeModel.ddcolor),
);

Future<CoreMlCacheService> _tooSmall(Directory dir) async {
  final s = CoreMlCacheService.forTest(
    directory: dir,
    platformId: 'macos-arm64',
    installed: (_) => true,
    runPrepare: (t) async => {
      'prepared': true,
      'coremlCache': {'state': 'built', 'bytes': (0.95 * _gb).round()},
    },
  );
  await s.setMaxMb(1024);
  s.want(_pipeline);
  return s;
}

void main() {
  late Directory dir;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('vb_coreml_notice_');
  });
  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  testWidgets('Settings says the limit is too small and offers one that holds them', (tester) async {
    late CoreMlCacheService s;
    await tester.runAsync(() async {
      s = await _tooSmall(dir);
      await pumpEventQueue();
    });
    expect(s.limitTooSmall, isTrue);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: CoreMlCacheSection(service: s))),
    ));
    await tester.pump();
    expect(find.byKey(const ValueKey('coreml-cache-too-small')), findsOneWidget);
    expect(find.textContaining('need about 1.9 GB; with a limit of 1 GB'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('coreml-cache-raise')));
    await tester.pump();
    expect(s.maxMb, 2048);
    expect(find.byKey(const ValueKey('coreml-cache-too-small')), findsNothing);
  });

  testWidgets('the main window shows its notice once, not during a job, and its action opens Settings',
      (tester) async {
    late CoreMlCacheService s;
    await tester.runAsync(() async {
      s = await _tooSmall(dir);
      await pumpEventQueue();
    });
    var opened = 0;
    Widget app(bool processing) => MaterialApp(
          home: Scaffold(
            body: CoreMlCacheLimitNotice(
              service: s,
              isProcessing: processing,
              openAddonsSettings: () => opened++,
              child: const SizedBox.expand(),
            ),
          ),
        );

    await tester.pumpWidget(app(true));
    await tester.pump();
    expect(find.text(CoreMlCacheLimitNotice.text), findsNothing);

    await tester.pumpWidget(app(false));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(CoreMlCacheLimitNotice.text), findsOneWidget);
    await tester.tap(find.text('Settings'));
    await tester.pump();
    expect(opened, 1);

    // Never again, even when the service changes or the app starts again.
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
    await tester.pumpWidget(app(false));
    await tester.pump();
    s.want(_pipeline);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(CoreMlCacheLimitNotice.text), findsNothing);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('coremlCacheLimitNoticeShown'), isTrue);
  });
}
