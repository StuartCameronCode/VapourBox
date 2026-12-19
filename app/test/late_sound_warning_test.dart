// Task #162: the app's late-sound decision against the table the worker
// reads too (`late_sound_cases_match_the_shared_table` in
// worker/src/audio_restoration.rs), and the Settings warning built on it.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/late_sound.dart';
import 'package:vapourbox/models/track_selection.dart';
import 'package:vapourbox/models/source_model.dart';
import 'package:vapourbox/models/video_job.dart';
import 'package:vapourbox/viewmodels/main_viewmodel.dart';

import 'fakes/fake_job_runner.dart';

Map<String, dynamic> _table() {
  final f = File('../Tests/TestResources/late_sound_cases.json');
  return jsonDecode(f.readAsStringSync().replaceAll('\r\n', '\n')) as Map<String, dynamic>;
}

SourceModel _model(Map<String, dynamic> c) => SourceModel.fromJson({
      'schema': SourceModel.schema,
      'identity': {'path': '/x.mkv', 'sizeBytes': 1, 'modifiedMs': 2},
      'formatName': 'matroska,webm',
      'containerStart': c['containerStart'],
      'video': {'frameRate': 25.0, 'frameCount': 100, 'videoStartOffset': c['videoStartOffset'], 'width': 160, 'height': 120},
      'audioStreams': [
        for (final (i, a) in (c['audioStreams'] as List).indexed)
          {'index': i + 1, 'codec': (a as Map)['codec'], 'startTime': a['startTime']},
      ],
    })!;

EncodingSettings _settings(Map<String, dynamic> c) => EncodingSettings(
      container: ContainerFormat.values.firstWhere((k) => k.extension == c['container']),
      audioMode: AudioMode.values.firstWhere((m) => m.name == c['audioMode']),
      customFfmpegArgs: (c['customFfmpegArgs'] as String?) ?? '',
    );

void main() {
  final table = _table();
  final cases = (table['cases'] as List).cast<Map<String, dynamic>>();

  test('the threshold is the worker\'s', () {
    expect(lateSoundMinSecs, table['minSecs']);
  });

  for (final c in cases) {
    test('${c['name']}', () {
      final model = _model(c);
      final settings = _settings(c);
      final start = c['startFrame'] as int?;
      final restored = c['restoredStream'] as int?;
      // Track selection (task #185).
      final selection = TrackSelection(
        droppedAudio: {for (final k in (c['droppedAudioStreams'] as List? ?? const [])) k as int},
        audioModes: {
          for (final m in (c['audioStreamModes'] as List? ?? const []).cast<Map<String, dynamic>>())
            m['stream'] as int: AudioMode.values.firstWhere((v) => v.value == m['mode']),
        },
      );
      final late = lateSoundSecs(model, settings, startFrame: start);
      final want = [for (final x in c['late'] as List) (x as num).toDouble()];
      expect(late, hasLength(want.length));
      for (var i = 0; i < want.length; i++) {
        expect(late[i], closeTo(want[i], 1e-9), reason: 'stream $i');
      }
      final actions =
          lateSoundActions(model, settings, startFrame: start, restoredStream: restored, selection: selection);
      expect(
        [for (final a in actions) [a.output, a.stream, a.padded]],
        [for (final a in (c['actions'] as List).cast<Map<String, dynamic>>()) [a['output'], a['stream'], a['padded']]],
      );
      final warning =
          lateSoundWarning(model, settings, startFrame: start, restoredStream: restored, selection: selection);
      expect(warning != null, actions.any((a) => !a.padded), reason: '$warning');
    });
  }

  test('the warning names the container, the codec and the gap', () {
    final c = cases.firstWhere((c) => c['name'] == 'avi passthrough aac late');
    final w = lateSoundWarning(_model(c), _settings(c))!;
    expect(w, contains('0.50 s after its picture'));
    expect(w, contains('AVI'));
    expect(w, contains('copied aac sound will play 0.50 s early'));
    expect(lateSoundWarning(null, _settings(c)), isNull);
  });

  test('start the sound with the picture changes nothing for a late sound', () {
    final c = cases.firstWhere((c) => c['name'] == 'avi passthrough aac late');
    expect(lateSoundSecs(_model(c), _settings(c), startWithPicture: true), [0.5]);
  });

  test('custom audio arguments are read as the worker reads them', () {
    for (final a in ['-af volume=2', '-filter:a:0 x', '-c:a copy', '-acodec copy', '-c copy', '-lavfi x', '-filter_complex_script g']) {
      expect(customArgsOwnAudio(a), isTrue, reason: a);
    }
    for (final a in ['', '-ar 44100', '-c:v copy', '-c:a aac', '-filter:v x', '-cafoo copy']) {
      expect(customArgsOwnAudio(a), isFalse, reason: a);
    }
  });

  group('Settings reads it for the selected video', () {
    late MainViewModel vm;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      vm = MainViewModel(runner: FakeJobRunner());
    });
    tearDown(() => vm.dispose());

    test('a late compressed copy into AVI warns; MKV, Convert, a later in-point and no video do not', () {
      final c = cases.firstWhere((c) => c['name'] == 'avi passthrough aac late');
      expect(vm.lateSoundWarningText, isNull, reason: 'no selected video');
      final item = vm.debugAddQueueItemForTest('/videos/late.mkv',
          width: 160, height: 120, frameCount: 100, frameRate: 25, source: _model(c));
      vm.updateEncodingSettings(vm.encodingSettings.copyWith(
          container: ContainerFormat.avi, audioMode: AudioMode.passthrough, customFfmpegArgs: ''));
      expect(vm.lateSoundWarningText, contains('0.50 s early'));
      vm.updateEncodingSettings(vm.encodingSettings.copyWith(container: ContainerFormat.mkv));
      expect(vm.lateSoundWarningText, isNull, reason: 'MKV stores the start');
      vm.updateEncodingSettings(
          vm.encodingSettings.copyWith(container: ContainerFormat.avi, audioMode: AudioMode.convert));
      expect(vm.lateSoundWarningText, isNull, reason: 'Convert pads it');
      vm.updateEncodingSettings(vm.encodingSettings.copyWith(audioMode: AudioMode.passthrough));
      item.scrubberPosition = 40 / 99;
      vm.setInPointToCurrent();
      expect(item.inPointFrame, 40);
      expect(vm.lateSoundWarningText, isNull, reason: 'the in-point is past the sound\'s start');
    });
  });
}
