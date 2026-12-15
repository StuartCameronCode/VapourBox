// Settings → Add-ons and the AnimeJaNai notice, over a test AddonService: each
// add-on shows its size, licence and any usage restriction; Install and Remove
// do what they say (Remove naming what goes with it); and the Crop & Resize
// notice keeps the non-commercial terms on screen, offering the download only
// while the models are missing.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vapourbox/services/addon_manager.dart';
import 'package:vapourbox/models/face_restore_parameters.dart';
import 'package:vapourbox/services/addon_service.dart';
import 'package:vapourbox/services/coreml_cache_service.dart';
import 'package:vapourbox/views/pass_settings/pass_settings_inline.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/services/whats_new_service.dart';
import 'package:vapourbox/views/settings/addons_settings_tab.dart';
import 'package:vapourbox/widgets/new_badge.dart';

class _Marker implements AddonInstaller {
  @override
  final AddonInfo info;
  _Marker(this.info);
  File _f(Directory d) => File(p.join(d.path, info.id));
  @override
  bool isInstalled(Directory d) => _f(d).existsSync();
  @override
  Future<void> install(Directory d, AddonManager _) => _f(d).writeAsString('x');
  @override
  Future<void> remove(Directory d) => _f(d).delete();
}

AddonInfo _info(String id, String feature,
        {String? usageNote, List<String> requires = const [], int bytes = 25000000}) =>
    AddonInfo(
      id: id,
      name: 'Name of $id',
      feature: feature,
      description: 'Description of $id',
      licence: id == animeJanaiAddonId ? 'CC BY-NC-SA 4.0' : 'MIT',
      usageNote: usageNote,
      credit: 'Credit',
      noticeName: 'Test',
      sourceUrl: 'https://example.invalid/$id',
      downloadBytes: bytes,
      requires: requires,
    );

void main() {
  late Directory tmp;
  late AddonService service;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('vb_addons_ui_');
    service = AddonService.forTest(addonsDir: tmp, installers: [
      _Marker(_info('whisper', 'Subtitles', bytes: 3400000)),
      _Marker(_info('whisper-model-small', 'Subtitles', requires: ['whisper'], bytes: 466000000)),
      _Marker(_info(animeJanaiAddonId, 'AI upscaling',
          usageNote: 'Free for non-commercial use only.')),
    ]);
    await service.load();
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<void> pump(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
    await tester.pumpAndSettle();
  }

  testWidgets('lists every add-on by feature with size, licence and restriction', (tester) async {
    await pump(tester, AddonsSettingsTab(service: service));
    expect(find.text('Subtitles'), findsOneWidget);
    expect(find.text('AI upscaling'), findsOneWidget);
    expect(find.text('Name of whisper-model-small'), findsOneWidget);
    expect(find.text('466 MB'), findsOneWidget);
    expect(find.text('CC BY-NC-SA 4.0'), findsOneWidget);
    expect(find.text('Free for non-commercial use only.'), findsOneWidget);
    expect(find.text('Install'), findsNWidgets(3));
  });

  testWidgets('Install installs, then offers Remove; Remove names what goes with it',
      (tester) async {
    await pump(tester, AddonsSettingsTab(service: service));
    await tester.tap(find.byKey(const ValueKey('install-whisper-model-small')));
    // The install is real file I/O, requirement first. While it runs the row
    // shows an indeterminate progress bar, which never settles, so wait for it
    // to finish before pumpAndSettle. A fixed 200 ms was too short on the
    // macOS x64 runner (pumpAndSettle timed out there).
    for (var i = 0;
        i < 100 &&
            (service.installingId != null ||
                !service.isInstalled('whisper-model-small'));
        i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pumpAndSettle();
    expect(service.isInstalled('whisper'), isTrue, reason: 'its requirement came first');
    expect(service.isInstalled('whisper-model-small'), isTrue);
    expect(find.byKey(const ValueKey('remove-whisper')), findsOneWidget);
    expect(find.text('Installed'), findsNWidgets(2));

    await tester.tap(find.byKey(const ValueKey('remove-whisper')));
    await tester.pumpAndSettle();
    expect(find.textContaining('This also removes: Name of whisper-model-small'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await tester.pumpAndSettle();
    // The removal itself is real file I/O, one step per file, after the
    // dialog closes: let each step's I/O complete and its continuation run.
    for (var i = 0; i < 10 && service.isInstalled('whisper'); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(service.isInstalled('whisper'), isFalse);
    expect(service.isInstalled('whisper-model-small'), isFalse);
  });

  testWidgets('the AnimeJaNai notice shows its terms, and Download only while missing',
      (tester) async {
    await pump(tester, AnimeJanaiNotice(service: service));
    expect(find.text('Free for non-commercial use only.'), findsOneWidget);
    expect(find.textContaining('not installed'), findsOneWidget);
    expect(find.textContaining('Download (25 MB)'), findsOneWidget);

    await tester.runAsync(() => service.install(animeJanaiAddonId));
    await tester.pumpAndSettle();
    expect(find.text('Free for non-commercial use only.'), findsOneWidget,
        reason: 'the restriction applies to every job, not just the download');
    expect(find.textContaining('Download'), findsNothing);
    expect(find.text('AnimeJaNai models installed.'), findsOneWidget);
  });

  testWidgets('an add-on upscaler\'s notice names its add-on and offers it while missing',
      (tester) async {
    final own = AddonService.forTest(addonsDir: tmp, installers: [
      _Marker(_info('upscale-general', 'AI upscaling', bytes: 11400000)),
    ]);
    await own.load();
    await pump(tester, UpscaleAddonNotice(
        addonId: 'upscale-general', reason: upscaleAddonReason('upscale-general'), service: own));
    expect(find.text('Name of upscale-general: not installed.'), findsOneWidget);
    expect(find.textContaining('Download (11 MB)'), findsOneWidget);
    expect(find.text('MIT'), findsOneWidget, reason: 'the licence is shown with it');

    await tester.runAsync(() => own.install('upscale-general'));
    await tester.pumpAndSettle();
    expect(find.text('Name of upscale-general: installed.'), findsOneWidget);
    expect(find.textContaining('Download'), findsNothing);
  });

  testWidgets('CodeFormer\'s notice says a model that was not kept, with Try again (task #176)',
      (tester) async {
    final own = AddonService.forTest(addonsDir: tmp, installers: [
      _Marker(_info('face-restoration', 'Face restoration')),
      _Marker(_info('face-codeformer', 'Face restoration', usageNote: 'Non-commercial use only.')),
    ]);
    // Both installed (a _Marker's install is its file).
    for (final id in ['face-restoration', 'face-codeformer']) {
      File(p.join(tmp.path, id)).writeAsStringSync('x');
    }
    await own.load();
    final answers = [
      {'prepared': true, 'coremlCache': {'state': 'no-space', 'error': 'only 2.4 GB free on the disk'}},
      {'prepared': true, 'coremlCache': {'state': 'built'}},
    ];
    final cache = CoreMlCacheService.forTest(
      directory: Directory(p.join(tmp.path, 'cache')),
      platformId: 'macos-arm64',
      installed: (_) => true,
      runPrepare: (_) async => answers.removeAt(0),
    );
    await tester.runAsync(() => cache.prepare('face-codeformer'));
    await pump(tester,
        FaceRestoreNotice(model: FaceRestoreModel.codeFormer, service: own, cacheService: cache));
    expect(find.textContaining('could not be kept prepared'), findsOneWidget);
    expect(find.textContaining('only 2.4 GB free on the disk'), findsOneWidget);
    expect(find.byKey(const ValueKey('coreml-cache-retry')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('coreml-cache-retry')));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(find.text('CodeFormer is prepared for the graphics card.'), findsOneWidget);
    expect(find.byKey(const ValueKey('coreml-cache-retry')), findsNothing);
  });

  // The Settings tabs share the dialog's width equally (at most 600 px). A
  // NEW pill set beside "Add-ons" overflowed its tab by 14 px; overlaid, it
  // takes no width. Flutter reports a RenderFlex overflow as a test failure.
  testWidgets('the Add-ons tab label fits its tab with the NEW badge on', (tester) async {
    SharedPreferences.setMockInitialValues(
        {'lastRunAppVersion': '1.4.0', 'lastSeenAppVersion': '1.4.0'});
    PackageInfo.setMockInitialValues(
        appName: 'VapourBox', packageName: 'app.vapourbox.vapourbox',
        version: '1.5.0', buildNumber: '1', buildSignature: '');
    WhatsNewService.instance.resetForTesting();
    await WhatsNewService.instance.initialize();
    for (final width in [600.0, 480.0]) {
      await tester.binding.setSurfaceSize(Size(width, 200));
      await tester.pumpWidget(MaterialApp(
        home: DefaultTabController(
          length: 5,
          child: Scaffold(
            appBar: AppBar(
              bottom: const TabBar(tabs: [
                Tab(text: 'General'),
                Tab(text: 'Output'),
                Tab(text: 'Input'),
                Tab(child: AddonsTabLabel()),
                Tab(text: 'Changes'),
              ]),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'overflow at $width px');
      expect(find.text('NEW'), findsOneWidget);
      expect(find.byType(NewBadge), findsNothing, reason: 'overlaid, not set beside');
    }
    await tester.binding.setSurfaceSize(null);
    WhatsNewService.instance.resetForTesting();
  });
}
