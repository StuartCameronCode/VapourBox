// Track selection (task #185, issue #293): what the panel shows of each
// track, what the job carries, the view model's per-video state and "Apply to
// N other videos with these tracks". The worker's decision is tested in Rust
// (`pipeline_executor` track_selection_* tests) and against FFmpeg in the
// heavy `integration_track_selection_test.dart`.
//
// Run with: flutter test test/track_selection_test.dart

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/panel_row.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/queue_item.dart';
import 'package:vapourbox/models/source_model.dart';
import 'package:vapourbox/models/track_selection.dart';
import 'package:vapourbox/models/video_job.dart';
import 'package:vapourbox/viewmodels/main_viewmodel.dart';

import 'fakes/fake_job_runner.dart';

/// A film with English AC-3 5.1, a French AAC commentary, English SRT and
/// French PGS subtitles.
SourceModel _film({String frenchAudioCodec = 'aac', String? path}) => SourceModel.fromJson({
      'schema': SourceModel.schema,
      'identity': {'path': path ?? '/film.mkv', 'sizeBytes': 1, 'modifiedMs': 2},
      'formatName': 'matroska,webm',
      'video': {'frameRate': 25.0, 'frameCount': 100, 'width': 160, 'height': 120},
      'audioStreams': [
        {
          'index': 1, 'codec': 'ac3', 'sampleRate': 48000, 'channels': 6, //
          'channelLayout': '5.1(side)', 'bitRate': 448000, 'language': 'eng', 'default': true,
        },
        {
          'index': 2, 'codec': frenchAudioCodec, 'profile': 'LC', 'sampleRate': 48000, //
          'channels': 2, 'language': 'fre', 'title': 'Commentary', 'comment': true,
        },
      ],
      'subtitleStreams': [
        {'index': 3, 'codec': 'subrip', 'language': 'eng'},
        {'index': 4, 'codec': 'hdmv_pgs_subtitle', 'language': 'fre', 'forced': true},
      ],
    })!;

void main() {
  group('the source model', () {
    test('reads the descriptions the worker probes', () {
      final m = _film();
      expect(m.audioStreams[0].language, 'eng');
      expect(m.audioStreams[0].isDefault, isTrue);
      expect(m.audioStreams[1].comment, isTrue);
      expect(m.audioStreams[1].title, 'Commentary');
      expect(m.subtitleStreams.map((s) => s.codec), ['subrip', 'hdmv_pgs_subtitle']);
      expect(m.subtitleStreams[1].forced, isTrue);
    });

    test('a model written before task #185 still reads', () {
      final m = SourceModel.fromJson({
        'schema': SourceModel.schema,
        'identity': {'path': '/x.mp4', 'sizeBytes': 1, 'modifiedMs': 2},
        'video': {'frameRate': 25.0, 'frameCount': 10, 'width': 16, 'height': 16},
        'audioStreams': [
          {'index': 1, 'codec': 'aac'},
        ],
      })!;
      expect(m.subtitleStreams, isEmpty);
      expect(m.audioStreams.single.language, isNull);
      expect(languageName(m.audioStreams.single.language), 'Unknown language');
    });
  });

  group('describing a track', () {
    test('audio and subtitle detail lines', () {
      final m = _film();
      expect(describeAudio(m.audioStreams[0]), 'AC-3 · 5.1 · 48 kHz · 448 kb/s');
      expect(describeAudio(m.audioStreams[1]), 'AAC · Stereo · 48 kHz');
      expect(describeSubtitle(m.subtitleStreams[0]), 'SRT · text');
      expect(describeSubtitle(m.subtitleStreams[1]), 'PGS · image');
      expect(languageName('fre'), 'French');
      expect(languageName('und'), 'Unknown language');
      expect(languageName('xyz'), 'xyz');
    });

    test('a subtitle the container cannot hold says why', () {
      final m = _film();
      expect(subtitleUnavailableReason(m.subtitleStreams[0], ContainerFormat.mkv), isNull);
      expect(subtitleUnavailableReason(m.subtitleStreams[1], ContainerFormat.mkv), isNull);
      expect(subtitleUnavailableReason(m.subtitleStreams[0], ContainerFormat.mp4), isNull);
      expect(subtitleUnavailableReason(m.subtitleStreams[1], ContainerFormat.mp4), contains('Image subtitles'));
      expect(subtitleUnavailableReason(m.subtitleStreams[0], ContainerFormat.avi), contains('AVI'));
    });

    test('the row summary', () {
      final m = _film();
      final s = EncodingSettings(container: ContainerFormat.mkv, audioMode: AudioMode.passthrough);
      expect(describeTrackSelection(null, TrackSelection.all, s), contains('Select a video'));
      expect(describeTrackSelection(m, TrackSelection.all, s), 'All tracks kept');
      final sel = TrackSelection.all.withAudioKept(1, false).withSubtitleKept(1, false);
      expect(describeTrackSelection(m, sel, s), 'Audio 1 of 2 · Subtitles 1 of 2');
      final mixed = TrackSelection.all.withAudioMode(1, AudioMode.convert, AudioMode.passthrough);
      expect(describeTrackSelection(m, mixed, s), 'Audio 2 of 2 (1 converted) · Subtitles 2 of 2');
      final silent = TrackSelection.all.withAllAudioKept(false, 2);
      expect(describeTrackSelection(m, silent, s), endsWith('· silent'));
      // The restored track is always kept.
      expect(describeTrackSelection(m, silent, s, restoredStream: 0), 'Audio 1 of 2 · Subtitles 2 of 2');
    });
  });

  group('the selection', () {
    test('an override equal to Output → Audio is not kept', () {
      final sel = TrackSelection.all
          .withAudioMode(0, AudioMode.passthrough, AudioMode.passthrough)
          .withAudioMode(1, AudioMode.convert, AudioMode.passthrough);
      expect(sel.audioModes, {1: AudioMode.convert});
      expect(sel.normalizedFor(AudioMode.convert).audioModes, isEmpty);
      expect(sel.audioModeOf(1, AudioMode.passthrough), AudioMode.convert);
      expect(sel.audioModeOf(1, AudioMode.none), AudioMode.none);
    });

    test('a left-out track keeps its mode on the wire (it may be the restored one)', () {
      // Untick track 0, then Audio Restoration restores it with Convert:
      // the worker keeps the restored stream, so its mode must reach it.
      final sel = TrackSelection.all
          .withAudioMode(0, AudioMode.convert, AudioMode.passthrough)
          .withAudioKept(0, false);
      expect(sel.droppedAudioWire, [0]);
      expect(sel.audioModesWire(AudioMode.passthrough)!.single.stream, 0);
    });

    test('the job carries nothing when nothing is chosen', () {
      expect(TrackSelection.all.droppedAudioWire, isNull);
      expect(TrackSelection.all.droppedSubtitlesWire, isNull);
      expect(TrackSelection.all.audioModesWire(AudioMode.passthrough), isNull);
      final job = VideoJob(
        inputPath: '/a.mkv',
        outputPath: '/b.mkv',
        qtgmcParameters: ProcessingPipeline().deinterlace,
        encodingSettings: EncodingSettings(),
      );
      final json = job.toJson();
      for (final key in ['droppedAudioStreams', 'droppedSubtitleStreams', 'audioStreamModes']) {
        expect(json.containsKey(key), isFalse, reason: key);
      }
    });

    test('the job carries the lists as the worker reads them', () {
      final sel = TrackSelection.all
          .withAudioKept(2, false)
          .withAudioKept(0, false)
          .withSubtitleKept(1, false)
          .withAudioMode(1, AudioMode.convert, AudioMode.passthrough)
          // A dropped stream's mode is sent too; the worker discards it
          // unless the stream is the restored one.
          .withAudioMode(2, AudioMode.convert, AudioMode.passthrough);
      final job = VideoJob(
        inputPath: '/a.mkv',
        outputPath: '/b.mkv',
        qtgmcParameters: ProcessingPipeline().deinterlace,
        encodingSettings: EncodingSettings(),
        droppedAudioStreams: sel.droppedAudioWire,
        droppedSubtitleStreams: sel.droppedSubtitlesWire,
        audioStreamModes: sel.audioModesWire(AudioMode.passthrough),
      );
      final json = jsonDecode(jsonEncode(job.toJson())) as Map<String, dynamic>;
      expect(json['droppedAudioStreams'], [0, 2]);
      expect(json['droppedSubtitleStreams'], [1]);
      expect(json['audioStreamModes'], [
        {'stream': 1, 'mode': 'convert'},
        {'stream': 2, 'mode': 'convert'},
      ]);
    });

    test('the tracks a run would copy that the container refuses', () {
      final m = _film(frenchAudioCodec: 'truehd');
      final mp4 = EncodingSettings(container: ContainerFormat.mp4, audioMode: AudioMode.passthrough);
      expect(uncopyableAudioStreams(m, TrackSelection.all, mp4), [1]);
      expect(uncopyableAudioStreams(m, TrackSelection.all.withAudioKept(1, false), mp4), isEmpty);
      expect(
          uncopyableAudioStreams(
              m, TrackSelection.all.withAudioMode(1, AudioMode.convert, AudioMode.passthrough), mp4),
          isEmpty);
      expect(uncopyableAudioStreams(m, TrackSelection.all, mp4, restoredStream: 1), isEmpty,
          reason: 'the restored track is encoded, not copied');
      expect(
          uncopyableAudioStreams(
              m, TrackSelection.all, EncodingSettings(container: ContainerFormat.mkv, audioMode: AudioMode.passthrough)),
          isEmpty);
    });

    test('the text subtitle list is the worker\'s (is_text_subtitle)', () {
      final rust = File('../worker/src/pipeline_executor.rs').readAsStringSync().replaceAll('\r\n', '\n');
      final start = rust.indexOf('fn is_text_subtitle');
      final body = rust.substring(start, rust.indexOf('\n    }', start));
      final codecs = RegExp(r'"([a-z0-9_]+)"').allMatches(body).map((m) => m.group(1)!).toSet();
      expect(codecs, textSubtitleCodecs);
    });

    test('the signature matches episodes, not another release', () {
      expect(TrackSignature(_film(path: '/e1.mkv')), TrackSignature(_film(path: '/e2.mkv')));
      expect(TrackSignature(_film()) == TrackSignature(_film(frenchAudioCodec: 'truehd')), isFalse);
    });
  });

  group('the view model', () {
    late MainViewModel vm;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      vm = MainViewModel(runner: FakeJobRunner());
    });
    tearDown(() => vm.dispose());

    QueueItem add(String path, {SourceModel? source}) => vm.debugAddQueueItemForTest(path,
        width: 160, height: 120, frameCount: 100, frameRate: 25, source: source ?? _film(path: path));

    test('the selection is per video and reaches the job', () {
      final a = add('/e1.mkv');
      vm.setAudioTrackKept(1, false);
      vm.setSubtitleTrackKept(0, false);
      vm.setAudioTrackMode(0, AudioMode.convert);
      final b = add('/e2.mkv');
      expect(vm.trackSelection, TrackSelection.all, reason: 'a new video keeps every track');
      final job = vm.encodeJobFor(a, outputPath: '/out.mkv');
      expect(job.droppedAudioStreams, [1]);
      expect(job.droppedSubtitleStreams, [0]);
      expect(job.audioStreamModes, [const AudioStreamModeDto(stream: 0, mode: AudioMode.convert)]);
      final other = vm.encodeJobFor(b, outputPath: '/out2.mkv');
      expect(other.droppedAudioStreams, isNull);
      expect(other.audioStreamModes, isNull);
    });

    test('Audio Restoration\'s track is always kept', () {
      add('/e1.mkv');
      final p = vm.processingPipeline;
      vm.updateProcessingPipeline(
          p.copyWith(audio: p.audio.copyWith(enabled: true, declip: true, streamIndex: 1)));
      expect(vm.restoredAudioStream, 1);
      vm.setAudioTrackKept(1, false);
      expect(vm.trackSelection.keepsAudio(1), isTrue);
      vm.setAllAudioTracksKept(false);
      expect(vm.trackSelection.keepsAudio(0), isFalse);
      expect(vm.trackSelection.keepsAudio(1), isTrue);
    });

    test('a track\'s mode equal to the new Output → Audio is dropped', () {
      add('/e1.mkv');
      vm.updateEncodingSettings(vm.encodingSettings.copyWith(audioMode: AudioMode.passthrough));
      vm.setAudioTrackMode(1, AudioMode.convert);
      expect(vm.trackSelection.audioModes, {1: AudioMode.convert});
      vm.updateEncodingSettings(vm.encodingSettings.copyWith(audioMode: AudioMode.convert));
      expect(vm.trackSelection.audioModes, isEmpty);
    });

    test('converting a track picks a codec the container holds', () {
      add('/e1.mkv');
      vm.updateEncodingSettings(vm.encodingSettings.copyWith(
          container: ContainerFormat.avi, audioMode: AudioMode.passthrough, audioCodec: AudioCodec.opus));
      vm.setAudioTrackMode(1, AudioMode.convert);
      expect(vm.encodingSettings.audioCodec.supportsContainer(ContainerFormat.avi), isTrue);
    });

    test('apply to the other videos with the same tracks', () {
      add('/e1.mkv');
      final e2 = add('/e2.mkv');
      final e3 = add('/e3.mkv')..status = QueueItemStatus.completed;
      final other = add('/other.mkv', source: _film(frenchAudioCodec: 'truehd', path: '/other.mkv'));
      final e4 = add('/e4.mkv');
      expect(vm.trackSelectionMatches.map((q) => q.inputPath), ['/e1.mkv', '/e2.mkv'],
          reason: 'not the selected one, a done one or a different release');
      vm.setSubtitleTrackKept(1, false);
      expect(vm.applyTrackSelectionToMatching(), 2);
      expect(e2.trackSelection.keepsSubtitle(1), isFalse);
      expect(e3.trackSelection, TrackSelection.all);
      expect(other.trackSelection, TrackSelection.all);
      expect(e4.trackSelection.keepsSubtitle(1), isFalse);
    });

    test('a section expands like a pass, one row at a time', () {
      vm.toggleRow(const SectionRow(PanelSection.trackSelection));
      expect(vm.expandedRow, const SectionRow(PanelSection.trackSelection));
      expect(vm.selectedPass, isNull);
      vm.selectPass(PassType.subtitles);
      expect(vm.selectedPass, PassType.subtitles);
      vm.selectPass(PassType.subtitles);
      expect(vm.expandedRow, isNull);
    });
  });
}
