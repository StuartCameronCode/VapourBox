// The Track selection panel (task #185): its rows, Copy / Convert, the
// restored lock, the "Convert this track" note, the AVI and image-subtitle
// notes, All / None and "Apply to N other videos".
//
// Run with: flutter test test/track_selection_panel_test.dart

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/source_model.dart';
import 'package:vapourbox/models/video_job.dart';
import 'package:vapourbox/viewmodels/main_viewmodel.dart';
import 'package:vapourbox/views/pass_settings/track_selection_panel.dart';

import 'fakes/fake_job_runner.dart';

SourceModel _film(String path) => SourceModel.fromJson({
      'schema': SourceModel.schema,
      'identity': {'path': path, 'sizeBytes': 1, 'modifiedMs': 2},
      'formatName': 'matroska,webm',
      'video': {'frameRate': 25.0, 'frameCount': 100, 'width': 160, 'height': 120},
      'audioStreams': [
        {'index': 1, 'codec': 'aac', 'sampleRate': 48000, 'channels': 2, 'language': 'eng', 'default': true},
        {'index': 2, 'codec': 'truehd', 'sampleRate': 48000, 'channels': 8, 'language': 'eng', 'title': 'Atmos'},
      ],
      'subtitleStreams': [
        {'index': 3, 'codec': 'subrip', 'language': 'eng'},
        {'index': 4, 'codec': 'hdmv_pgs_subtitle', 'language': 'fre', 'forced': true},
      ],
    })!;

void main() {
  late MainViewModel vm;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    vm = MainViewModel(runner: FakeJobRunner());
  });
  tearDown(() => vm.dispose());

  Future<void> pump(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 1200));
    await tester.pumpWidget(ChangeNotifierProvider<MainViewModel>.value(
      value: vm,
      child: const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: TrackSelectionPanel())),
      ),
    ));
  }

  void add(String path) => vm.debugAddQueueItemForTest(path,
      width: 160, height: 120, frameCount: 100, frameRate: 25, source: _film(path));

  testWidgets('the Forced tag explains itself on hover', (tester) async {
    add('/f1.mkv');
    await pump(tester);
    final tip = find.ancestor(of: find.text('Forced'), matching: find.byType(Tooltip));
    expect(tip, findsOneWidget);
    expect(tester.widget<Tooltip>(tip).message, forcedSubtitleHint);
    expect(forcedSubtitleHint, contains('switched off'));
  });

  testWidgets('no video selected', (tester) async {
    await pump(tester);
    expect(find.textContaining('Select a video'), findsOneWidget);
  });

  testWidgets('rows, Copy / Convert and leaving a track out', (tester) async {
    add('/e1.mkv');
    vm.updateEncodingSettings(
        vm.encodingSettings.copyWith(container: ContainerFormat.mkv, audioMode: AudioMode.passthrough));
    await pump(tester);
    expect(find.text('Atmos'), findsOneWidget);
    expect(find.textContaining('TrueHD'), findsOneWidget);
    expect(find.text('2 of 2 kept'), findsNWidgets(2));
    expect(find.text('Copy'), findsNWidgets(2));

    await tester.tap(find.text('Convert').last);
    await tester.pump();
    expect(vm.trackSelection.audioModes, {1: AudioMode.convert});

    await tester.tap(find.byType(Checkbox).first);
    await tester.pump();
    expect(vm.trackSelection.keepsAudio(0), isFalse);
    expect(find.text('1 of 2 kept'), findsOneWidget);

    await tester.tap(find.text('None').first);
    await tester.pump();
    expect(find.textContaining('no sound'), findsOneWidget);
  });

  testWidgets('a copy the container refuses offers to convert that track', (tester) async {
    add('/e1.mkv');
    vm.updateEncodingSettings(
        vm.encodingSettings.copyWith(container: ContainerFormat.mp4, audioMode: AudioMode.passthrough));
    await pump(tester);
    expect(find.text('Convert this track'), findsOneWidget);
    expect(find.textContaining('Image subtitles'), findsOneWidget);
    await tester.tap(find.text('Convert this track'));
    await tester.pump();
    expect(vm.trackSelection.audioModes, {1: AudioMode.convert});
    expect(find.text('Convert this track'), findsNothing);
  });

  testWidgets('AVI disables the subtitle list', (tester) async {
    add('/e1.mkv');
    vm.updateEncodingSettings(vm.encodingSettings.copyWith(container: ContainerFormat.avi));
    await pump(tester);
    expect(find.textContaining('can\u2019t hold subtitle tracks'), findsWidgets);
    final boxes = tester.widgetList<Checkbox>(find.byType(Checkbox)).toList();
    expect(boxes.sublist(2).every((c) => c.onChanged == null), isTrue);
  });

  testWidgets('the restored track is locked', (tester) async {
    add('/e1.mkv');
    final p = vm.processingPipeline;
    vm.updateProcessingPipeline(p.copyWith(audio: p.audio.copyWith(enabled: true, declip: true)));
    await pump(tester);
    expect(find.text('Restored'), findsOneWidget);
    expect(tester.widget<Checkbox>(find.byType(Checkbox).first).onChanged, isNull);
    // The pipeline change schedules a preview update.
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('apply to the other videos with these tracks', (tester) async {
    add('/e1.mkv');
    add('/e2.mkv');
    add('/e3.mkv');
    await pump(tester);
    expect(find.text('Apply to 2 other videos with these tracks'), findsOneWidget);
    vm.setSubtitleTrackKept(1, false);
    await tester.tap(find.text('Apply to 2 other videos with these tracks'));
    await tester.pump();
    expect(vm.queue.where((q) => !q.trackSelection.keepsSubtitle(1)).length, 3);
  });
}
