// The pass list's Output stage (task #185; planned as task #186): what the
// Settings dialog's Output tab held, as five rows with summaries. Settings
// keeps what belongs to the computer: General, Input, Add-ons, Changes.
//
// Run with: flutter test test/output_stage_test.dart

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/output_part.dart';
import 'package:vapourbox/models/panel_row.dart';
import 'package:vapourbox/models/video_job.dart';
import 'package:vapourbox/services/advanced_mode_service.dart';
import 'package:vapourbox/services/theme_service.dart';
import 'package:vapourbox/viewmodels/main_viewmodel.dart';
import 'package:vapourbox/views/output_settings/output_settings_panel.dart';
import 'package:vapourbox/views/pass_list/pass_list_panel.dart';
import 'package:vapourbox/views/settings/settings_dialog.dart';

import 'fakes/fake_job_runner.dart';

void main() {
  late MainViewModel vm;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AdvancedModeService.instance.initialize();
    await AdvancedModeService.instance.setEnabled(false);
    vm = MainViewModel(runner: FakeJobRunner());
  });
  tearDown(() => vm.dispose());

  Widget host(Widget child) => MultiProvider(
        providers: [
          ChangeNotifierProvider<MainViewModel>.value(value: vm),
          ChangeNotifierProvider<ThemeService>.value(value: ThemeService.instance),
          ChangeNotifierProvider<AdvancedModeService>.value(value: AdvancedModeService.instance),
        ],
        child: MaterialApp(home: Scaffold(body: child)),
      );

  group('summaries', () {
    test('file & container', () {
      const s = EncodingSettings(container: ContainerFormat.mkv, filenamePattern: '{input_filename}_processed');
      expect(OutputPart.file.summary(s), 'MKV · same folder · {name}_processed');
      expect(OutputPart.file.summary(s.copyWith(outputDirectory: '/Volumes/Archive/out')),
          'MKV · out · {name}_processed');
    });

    test('video codec: codec, speed and quality; none for fixed-quality codecs', () {
      const x265 = EncodingSettings(codec: VideoCodec.h265, encoderPreset: 'medium', quality: 20);
      expect(OutputPart.videoCodec.summary(x265),
          '${VideoCodec.h265.displayName} · ${VideoCodec.h265.presetLabel('medium')} · CRF 20');
      final ffv1 = OutputPart.videoCodec.summary(const EncodingSettings(codec: VideoCodec.ffv1));
      expect(ffv1, isNot(contains('CRF')));
      expect(ffv1, startsWith(VideoCodec.ffv1.displayName));
    });

    test('audio', () {
      const s = EncodingSettings();
      expect(OutputPart.audio.summary(s.copyWith(audioMode: AudioMode.passthrough)),
          'Copy when possible · else Automatic (FLAC)');
      expect(
          OutputPart.audio.summary(s.copyWith(
              audioMode: AudioMode.convert,
              audioCodecAuto: false, audioCodec: AudioCodec.aac, audioQuality: AudioQuality.high)),
          'Convert all · AAC ${AudioQuality.high.bitrate} kb/s');
      expect(
          OutputPart.audio
              .summary(s.copyWith(audioMode: AudioMode.convert, audioCodecAuto: false, audioCodec: AudioCodec.flac)),
          'Convert all · FLAC');
      expect(OutputPart.audio.summary(s.copyWith(audioMode: AudioMode.none)), 'No audio');
      expect(OutputPart.subtitles.summary(s), 'In the video');
      expect(
          OutputPart.subtitles.summary(s.copyWith(
              subtitleDelivery: SubtitleDelivery.srtFiles, burnIn: BurnInChoice.sourceLanguage, burnInLanguage: 'eng')),
          '.srt files · burn in eng');
    });

    test('colour format and advanced', () {
      const s = EncodingSettings(chromaSubsampling: ChromaSubsampling.yuv420);
      expect(OutputPart.colourFormat.summary(s), ChromaSubsampling.yuv420.label);
      expect(OutputPart.advanced.summary(s), 'None set');
      expect(OutputPart.advanced.summary(s.copyWith(customFfmpegArgs: '-level 4.1')), 'Custom FFmpeg args');
    });
  });

  group('the stage in the pass list', () {
    Future<void> pumpList(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(500, 6000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(host(const SingleChildScrollView(child: PassListPanel())));
      await tester.pumpAndSettle();
    }

    testWidgets('four rows; Advanced only in advanced mode', (tester) async {
      await pumpList(tester);
      for (final part in OutputPart.values.where((p) => p != OutputPart.advanced)) {
        expect(find.byKey(ValueKey('output-row-${part.name}')), findsOneWidget, reason: part.title);
      }
      expect(find.byKey(const ValueKey('output-row-advanced')), findsNothing);
      await AdvancedModeService.instance.setEnabled(true);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('output-row-advanced')), findsOneWidget);
    });

    testWidgets('a row expands in place, one open at a time', (tester) async {
      await pumpList(tester);
      await tester.tap(find.text(OutputPart.videoCodec.summary(vm.encodingSettings)));
      await tester.pumpAndSettle();
      expect(vm.expandedRow, const SectionRow(PanelSection.outputVideoCodec));
      expect(find.byType(OutputSettingsPanel), findsOneWidget);
      expect(find.text('Video Codec'), findsOneWidget);

      await tester.tap(find.text(OutputPart.audio.summary(vm.encodingSettings)));
      await tester.pumpAndSettle();
      expect(vm.expandedRow, const SectionRow(PanelSection.outputAudio));
      expect(find.byType(OutputSettingsPanel), findsOneWidget);
      expect(find.text('Video Codec'), findsNothing);
    });

    testWidgets('each part renders at the pass panel\'s width', (tester) async {
      await AdvancedModeService.instance.setEnabled(true);
      await tester.binding.setSurfaceSize(const Size(380, 4000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      for (final part in OutputPart.values) {
        await tester.pumpWidget(host(SingleChildScrollView(child: OutputSettingsPanel(part: part))));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: part.title);
      }
    });
  });

  group('Settings', () {
    testWidgets('has four tabs, and addonsTab opens Add-ons', (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(host(const SettingsDialog(initialTab: SettingsDialog.addonsTab)));
      await tester.pump();
      final tabs = tester.widget<TabBar>(find.byType(TabBar)).tabs;
      expect(tabs, hasLength(4));
      expect(find.widgetWithText(Tab, 'Output'), findsNothing);
      final controller = DefaultTabController.maybeOf(tester.element(find.byType(TabBar)));
      final index = controller?.index ??
          tester.widget<TabBar>(find.byType(TabBar)).controller!.index;
      expect(index, SettingsDialog.addonsTab);
    });
  });

  group('codecs', () {
    test('a codec the container can\'t take says which can', () {
      expect(unsupportedContainerReason(VideoCodec.proresHQ, ContainerFormat.mkv),
          'Not supported in MKV: save as MOV');
      expect(unsupportedContainerReason(VideoCodec.av1, ContainerFormat.mov),
          'Not supported in MOV: save as MP4 or MKV');
    });

    testWidgets('every intermediate and lossless codec is listed in every container, '
        'advanced mode off', (tester) async {
      tester.view.physicalSize = const Size(800, 4000);
      addTearDown(tester.view.resetPhysicalSize);
      for (final container in ContainerFormat.values) {
        vm.updateEncodingSettings(vm.encodingSettings.copyWith(container: container, codec: VideoCodec.h264));
        await tester.pumpWidget(host(const SingleChildScrollView(child: OutputSettingsPanel(part: OutputPart.videoCodec))));
        await tester.pumpAndSettle();
        for (final codec in VideoCodec.values.where((c) => c.isProRes || c.isUncompressed || c.isLossless)) {
          expect(find.text(codec.displayName), findsOneWidget, reason: '${codec.name} in ${container.name}');
        }
        if (!VideoCodec.proresHQ.supportsContainer(container)) {
          expect(find.textContaining(unsupportedContainerReason(VideoCodec.proresHQ, container)), findsWidgets);
        }
      }
    });
  });
}
