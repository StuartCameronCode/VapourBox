// Track selection (task #185, issue #293): encodes a source with two audio
// tracks (a 440 Hz AC-3 stereo "eng", a 1000 Hz MP2 mono "fre") and two
// subtitle tracks, and checks what reaches the file: the tracks left out are
// gone, each kept one is the right one (by its tone and language), a mixed
// Copy / Convert job writes each stream in its own mode, into AVI too (the
// converted stream read late by the encoder's priming, the copied one not),
// and leaving every audio track out makes a silent file.
//
// The sync group is the output conformance matrix's oracle on two streams
// (task #49's flash/click content): every container x {copy + convert,
// convert + copy} x trim {none, from 2, from 40}, and one case per container
// with a stream left out, checking each output stream's codec, its tone (so
// the streams can't be confused) and every click on its flash. It lives here
// rather than in the matrix, whose oracle reads one audio stream.
//
// The subtitles group checks what a kept subtitle track holds: every cue's
// words and times as the source has them (copied into MKV, converted to
// mov_text in MP4/MOV), shifted by a trim; and that a generated transcript is
// added after the kept tracks, tagged with its language, in every container
// that takes subtitles. The transcript comes from the worker's
// VAPOURBOX_TEST_TRANSCRIPT stand-in, so Whisper is not needed: the encode
// and the mux are the job's own.
//
// The arguments themselves are tested in Rust (pipeline_executor's
// track_selection_* and mixed_modes_* tests); this checks FFmpeg agrees.
@Tags(['heavy'])
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'package:vapourbox/models/audio_restoration_parameters.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/qtgmc_parameters.dart';
import 'package:vapourbox/models/video_job.dart';

import 'support/av_sync.dart';
import 'support/bounded_process.dart';
import 'support/worker_harness.dart';

String get _outDir => '${WorkerHarness.outputDir}/track_selection';
String get _source => '$_outDir/two_tracks.mkv';
String get _syncSource => '$_outDir/two_tracks_sync.mkv';
const _fps = 25.0;
const _frames = 75;
const _off = QTGMCParameters(enabled: false);

/// The source's tracks: audio a:0 440 Hz, a:1 1000 Hz.
const _tones = [440.0, 1000.0];

typedef _Cue = ({int start, int end, String text});

/// The source's subtitle tracks' cues (ms): s:0 English, s:1 French. Each
/// track has a cue before and after 1 s, the trimmed case's in-point.
const List<List<_Cue>> _sourceCues = [
  [(start: 200, end: 800, text: 'Hello'), (start: 1500, end: 2300, text: 'How are you')],
  [(start: 300, end: 900, text: 'Bonjour'), (start: 1700, end: 2600, text: 'Comment allez-vous')],
];

/// The stand-in transcript's cues.
const List<_Cue> _transcriptCues = [
  (start: 400, end: 1100, text: 'Guten Tag'),
  (start: 1800, end: 2500, text: 'Wie geht es Ihnen'),
];

String _srt(List<_Cue> cues) {
  String t(int ms) =>
      '${(ms ~/ 3600000).toString().padLeft(2, '0')}:${(ms ~/ 60000 % 60).toString().padLeft(2, '0')}:'
      '${(ms ~/ 1000 % 60).toString().padLeft(2, '0')},${(ms % 1000).toString().padLeft(3, '0')}';
  return [
    for (final (i, c) in cues.indexed) '${i + 1}\n${t(c.start)} --> ${t(c.end)}\n${c.text}\n',
  ].join('\n');
}

/// Subtitle stream [k]'s cues, decoded to SRT by ffmpeg.
Future<List<_Cue>> _cues(String path, int k) async {
  final r = await runBounded(WorkerHarness.ffmpegPath, ['-v', 'error', '-i', path, '-map', '0:s:$k', '-f', 'srt', '-'],
      label: 'decode s:$k', environment: WorkerHarness.ffmpegEnv);
  expect(r.exitCode, 0, reason: '${r.stderr}');
  int ms(String t) {
    final m = RegExp(r'(\d+):(\d+):(\d+)[,.](\d+)').firstMatch(t)!;
    return ((int.parse(m[1]!) * 60 + int.parse(m[2]!)) * 60 + int.parse(m[3]!)) * 1000 + int.parse(m[4]!);
  }
  final cues = <_Cue>[];
  final blocks = (r.stdout as String).replaceAll('\r\n', '\n').trim().split(RegExp(r'\n\s*\n'));
  for (final block in blocks.where((b) => b.trim().isNotEmpty)) {
    final lines = block.split('\n');
    final times = lines.indexWhere((l) => l.contains('-->'));
    final [from, to] = lines[times].split('-->');
    cues.add((start: ms(from), end: ms(to), text: lines.sublist(times + 1).join('\n').trim()));
  }
  return cues;
}

Future<void> _makeSource() async {
  final dir = Directory(_outDir)..createSync(recursive: true);
  final srt = [
    for (final (i, cues) in _sourceCues.indexed)
      (File(p.join(dir.path, 'sub$i.srt'))..writeAsStringSync(_srt(cues))).path,
  ];
  final r = await runBounded(WorkerHarness.ffmpegPath, [
    '-y', '-v', 'error',
    '-f', 'lavfi', '-i', 'testsrc=size=160x120:rate=25:duration=3',
    '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=3',
    '-f', 'lavfi', '-i', 'sine=frequency=1000:sample_rate=48000:duration=3',
    '-i', srt[0], '-i', srt[1],
    '-map', '0:v', '-map', '1:a', '-map', '2:a', '-map', '3:s', '-map', '4:s',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-g', '25',
    '-c:a:0', 'ac3', '-ac:a:0', '2', '-b:a:0', '192k',
    '-c:a:1', 'mp2', '-ac:a:1', '1', '-b:a:1', '128k',
    '-c:s', 'srt',
    '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=fre',
    '-metadata:s:s:0', 'language=eng', '-metadata:s:s:1', 'language=fre',
    _source,
  ], label: 'make two-track source', environment: WorkerHarness.ffmpegEnv);
  expect(r.exitCode, 0, reason: '${r.stderr}');
}

/// The conformance matrix's content (`generate_output_conformance.sh`:
/// white frames at 5, 30, 55, 80, a click on each) with two sounds: a:0 AAC
/// over a quiet 200 Hz tone, a:1 AC-3 over 300 Hz.
Future<void> _makeSyncSource() async {
  const flashes = "eq(n\\,5)+eq(n\\,30)+eq(n\\,55)+eq(n\\,80)";
  String sound(int hz) {
    final clicks = [0.2, 1.2, 2.2, 3.2].map((t) => 'between(t\\,$t\\,${t + 0.02})').join('+');
    return 'aevalsrc=0.05*sin(2*PI*$hz*t)+0.6*sin(2*PI*1000*t)*($clicks):s=48000:d=4:c=mono';
  }

  final r = await runBounded(WorkerHarness.ffmpegPath, [
    '-y', '-v', 'error',
    '-f', 'lavfi', '-i', "testsrc2=size=160x120:rate=25:duration=4,drawbox=c=white:t=fill:enable='$flashes'",
    '-f', 'lavfi', '-i', sound(200),
    '-f', 'lavfi', '-i', sound(300),
    '-map', '0:v', '-map', '1:a', '-map', '2:a', '-pix_fmt', 'yuv420p',
    '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '30', '-g', '25', '-bf', '2',
    '-c:a:0', 'aac', '-b:a:0', '96k', '-c:a:1', 'ac3', '-b:a:1', '96k',
    _syncSource,
  ], label: 'make two-track sync source', environment: WorkerHarness.ffmpegEnv);
  expect(r.exitCode, 0, reason: '${r.stderr}');
}

/// A sync case's window: untrimmed, from picture 2, from picture 40.
const _trims = [(null, null), (2, 51), (40, 89)];

VideoJob _job(
  String name,
  ContainerFormat container, {
  String? source,
  int? start,
  int? end,
  AudioMode mode = AudioMode.passthrough,
  AudioCodec codec = AudioCodec.aac,
  List<int>? droppedAudio,
  List<int>? droppedSubtitles,
  List<AudioStreamModeDto>? modes,
  bool restore = false,
  SubtitleSettingsDto? subtitles,
  SubtitleDelivery delivery = SubtitleDelivery.inVideo,
  BurnInChoice burnIn = BurnInChoice.off,
  String? burnInLanguage,
  String? burnInTrack,
  VideoCodec? video,
}) =>
    VideoJob(
      id: const Uuid().v4(),
      inputPath: source ?? _source,
      outputPath: '$_outDir/$name.${container.extension}',
      qtgmcParameters: _off,
      // Restore: drift correction only, which these sources never trigger
      // (as the conformance matrix's restore cases): a render of every sample.
      processingPipeline: ProcessingPipeline(
        deinterlace: _off,
        audio: restore
            ? const AudioRestorationParameters(enabled: true, driftCorrection: true)
            : const AudioRestorationParameters(),
      ),
      encodingSettings: EncodingSettings(
        // The sync cases time the picture, which H.264 in AVI stores in
        // decode order: FFV1 there and in MKV, as the conformance matrix.
        codec: video ?? (source != null && !container.isIsoMedia ? VideoCodec.ffv1 : VideoCodec.h264),
        container: container,
        audioMode: mode,
        audioCodec: codec,
        audioCodecAuto: false,
        subtitleDelivery: delivery,
        burnIn: burnIn,
        burnInLanguage: burnInLanguage,
      ),
      burnInTrack: burnInTrack,
      inputWidth: 160,
      inputHeight: 120,
      inputPixelFormat: 'yuv420p',
      inputFrameRate: _fps,
      startFrame: start,
      endFrame: end,
      totalFrames: start != null && end != null ? end - start + 1 : (source == null ? _frames : 100),
      droppedAudioStreams: droppedAudio,
      droppedSubtitleStreams: droppedSubtitles,
      audioStreamModes: modes,
      subtitleSettings: subtitles,
    );

/// Each stream of [type] (`a`, `s`): codec, language and start time.
Future<List<({String codec, String? language, double start})>> _streams(String path, String type) async {
  final j = await WorkerHarness.ffprobeJson([
    '-v', 'error', '-select_streams', type,
    '-show_entries', 'stream=codec_name,start_time:stream_tags=language', '-of', 'json', path,
  ]);
  return [
    for (final s in (j['streams'] as List).cast<Map<String, dynamic>>())
      (
        codec: s['codec_name'] as String,
        language: (s['tags'] as Map?)?['language'] as String?,
        start: double.tryParse('${s['start_time']}') ?? 0,
      ),
  ];
}

/// Audio stream [k]'s tone, Hz: zero crossings over [length] s from [from].
Future<double> _tone(String path, int k, {double from = 0.5, double length = 1}) async {
  final r = await runBounded(WorkerHarness.ffmpegPath, [
    // Decoded from the start and cut after (an input seek in an AVI with
    // several sounds can land past them).
    '-v', 'error', '-i', path, '-map', '0:a:$k', '-ss', '$from', '-t', '$length',
    '-ac', '1', '-ar', '48000', '-f', 's16le', '-',
  ], label: 'decode a:$k', environment: WorkerHarness.ffmpegEnv, binaryStdout: true);
  expect(r.exitCode, 0, reason: '${r.stderr}');
  final bytes = r.stdout as List<int>;
  final samples = Uint8List.fromList(bytes).buffer.asInt16List(0, bytes.length ~/ 2);
  // Over 10 ms pieces of the tone alone: a piece louder than the quiet tone
  // (a click on the sync source) is left out.
  const piece = 480;
  var crossings = 0;
  var kept = 0;
  for (var start = 0; start + piece <= samples.length; start += piece) {
    var peak = 0;
    for (var i = start; i < start + piece; i++) {
      if (samples[i].abs() > peak) peak = samples[i].abs();
    }
    if (peak > 0.3 * 32768) continue;
    for (var i = start == 0 ? 1 : start; i < start + piece; i++) {
      if ((samples[i - 1] < 0) != (samples[i] < 0)) crossings++;
    }
    kept += piece;
  }
  return crossings / 2 / (kept / 48000);
}

Future<String> _run(VideoJob job, String label, {Map<String, String> env = const {}}) async {
  final r = await WorkerHarness.runJob(job.toJson(),
      label: label, timeout: const Duration(minutes: 3), extraEnv: env);
  expect(r.success, isTrue, reason: r.error);
  return r.outputPath!;
}

void main() {
  setUpAll(() async {
    await WorkerHarness.ensureReady();
    await _makeSource();
    expect((await _streams(_source, 'a')).map((s) => s.codec), ['ac3', 'mp2']);
    expect((await _streams(_source, 's')).length, 2);
  });

  test('MKV: a left-out audio and subtitle track are gone, the others kept', () async {
    final out = await _run(
        _job('drop', ContainerFormat.mkv, droppedAudio: [0], droppedSubtitles: [1]), 'track_selection_drop');
    final audio = await _streams(out, 'a');
    expect(audio.map((s) => (s.codec, s.language)), [('mp2', 'fre')]);
    expect(await _tone(out, 0), closeTo(_tones[1], 10));
    final subs = await _streams(out, 's');
    expect(subs.map((s) => s.language), ['eng']);
  });

  test('MKV: a mixed job copies one track and converts the other', () async {
    final out = await _run(
        _job('mixed', ContainerFormat.mkv,
            modes: [const AudioStreamModeDto(stream: 1, mode: AudioMode.convert)]),
        'track_selection_mixed');
    final audio = await _streams(out, 'a');
    expect(audio.map((s) => (s.codec, s.language)), [('ac3', 'eng'), ('aac', 'fre')]);
    expect(await _tone(out, 0), closeTo(_tones[0], 10));
    expect(await _tone(out, 1), closeTo(_tones[1], 10));
    expect((await _streams(out, 's')).length, 2, reason: 'every subtitle kept');
  });

  test('MKV: Convert with one track copied', () async {
    final out = await _run(
        _job('mixed_convert', ContainerFormat.mkv,
            mode: AudioMode.convert,
            modes: [const AudioStreamModeDto(stream: 0, mode: AudioMode.passthrough)]),
        'track_selection_mixed_convert');
    expect((await _streams(out, 'a')).map((s) => s.codec), ['ac3', 'aac']);
  });

  test('AVI: a mixed job keeps each stream at the start', () async {
    final out = await _run(
        _job('mixed_avi', ContainerFormat.avi,
            codec: AudioCodec.mp3,
            modes: [const AudioStreamModeDto(stream: 1, mode: AudioMode.convert)]),
        'track_selection_mixed_avi');
    final audio = await _streams(out, 'a');
    expect(audio.map((s) => s.codec), ['ac3', 'mp3']);
    for (final s in audio) {
      expect(s.start, closeTo(0, 0.005), reason: '${s.codec} starts with the picture');
    }
    expect(await _tone(out, 0), closeTo(_tones[0], 10));
    expect(await _tone(out, 1), closeTo(_tones[1], 10));
    expect(await _streams(out, 's'), isEmpty, reason: 'AVI holds no subtitles');
  });

  test('every audio track left out makes a silent file', () async {
    final out = await _run(_job('silent', ContainerFormat.mkv, droppedAudio: [0, 1]), 'track_selection_silent');
    expect(await _streams(out, 'a'), isEmpty);
    expect((await _streams(out, 's')).length, 2);
  });

  test('MP4: subtitles left out are not converted to mov_text', () async {
    final out = await _run(
        _job('mp4', ContainerFormat.mp4, droppedSubtitles: [0], droppedAudio: [1]), 'track_selection_mp4');
    final subs = await _streams(out, 's');
    expect(subs.map((s) => (s.codec, s.language)), [('mov_text', 'fre')]);
    expect((await _streams(out, 'a')).map((s) => s.codec), ['ac3']);
  });

  group('subtitles', () {
    /// The containers that hold subtitles, and the codec a kept track has.
    const kinds = [
      (ContainerFormat.mkv, 'subrip'),
      (ContainerFormat.mp4, 'mov_text'),
      (ContainerFormat.mov, 'mov_text'),
    ];

    for (final (container, codec) in kinds) {
      test('${container.value}: kept tracks keep every cue\'s words and times', () async {
        final out = await _run(_job('subs_${container.value}', container), 'track_selection_subs_${container.value}');
        final subs = await _streams(out, 's');
        // MOV stores French as `fra` (its own table's spelling).
        final fre = container == ContainerFormat.mov ? 'fra' : 'fre';
        expect(subs.map((s) => (s.codec, s.language)), [(codec, 'eng'), (codec, fre)]);
        for (final k in [0, 1]) {
          expect(await _cues(out, k), _sourceCues[k], reason: 's:$k');
        }
      });

      test('${container.value}: a trim moves every cue by its in-point', () async {
        // Frames 25..74: from 1 s. A cue after the in-point is 1 s earlier,
        // to the frame; one before it (ended before 1 s) is gone.
        final out = await _run(
            _job('subs_trim_${container.value}', container, start: 25, end: 74, droppedSubtitles: [1]),
            'track_selection_subs_trim_${container.value}');
        // Measured from the picture's start: Matroska stores a copied
        // sound's pre-roll before it, as a later video start.
        final video = (await WorkerHarness.ffprobeJson([
          '-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=start_time', '-of', 'json', out,
        ]))['streams'][0]['start_time'];
        final origin = ((double.tryParse('$video') ?? 0) * 1000).round();
        final cues = await _cues(out, 0);
        expect(cues.map((c) => c.text), ['How are you']);
        expect(cues.single.start - origin, closeTo(500, 40));
        expect(cues.single.end - origin, closeTo(1300, 40));
      });

      test('${container.value}: a transcript is added after the kept tracks, tagged with its language', () async {
        final transcript = File('$_outDir/transcript_${container.value}.srt')..writeAsStringSync(_srt(_transcriptCues));
        final out = await _run(
            _job('subs_generated_${container.value}', container,
                droppedSubtitles: [0],
                subtitles: const SubtitleSettingsDto(enabled: true, output: 'embed', language: 'de')),
            'track_selection_subs_generated_${container.value}',
            env: {'VAPOURBOX_TEST_TRANSCRIPT': transcript.path});
        final subs = await _streams(out, 's');
        final fre = container == ContainerFormat.mov ? 'fra' : 'fre';
        expect(subs.map((s) => (s.codec, s.language)), [(codec, fre), (codec, 'ger')],
            reason: 'the kept French track, then the German transcript');
        expect(await _cues(out, 0), _sourceCues[1]);
        expect(await _cues(out, 1), _transcriptCues);
        // Every other stream survives the mux.
        expect((await _streams(out, 'a')).length, 2);
      });
    }

    test('mkv: .srt files take the text tracks out of the video, every cue kept', () async {
      final out = await _run(_job('subs_srt_files', ContainerFormat.mkv, delivery: SubtitleDelivery.srtFiles),
          'track_selection_subs_srt_files');
      expect(await _streams(out, 's'), isEmpty);
      final stem = p.withoutExtension(out);
      expect(await _cues('$stem.eng.srt', 0), _sourceCues[0]);
      expect(await _cues('$stem.fre.srt', 0), _sourceCues[1]);
    });

    test('mp4: both, trimmed: the .srt file is timed as the video', () async {
      final out = await _run(
          _job('subs_srt_trim', ContainerFormat.mp4,
              start: 25, end: 74, delivery: SubtitleDelivery.both, droppedSubtitles: [1]),
          'track_selection_subs_srt_trim');
      final inVideo = await _cues(out, 0);
      final file = await _cues('${p.withoutExtension(out)}.eng.srt', 0);
      expect(file.map((c) => c.text), ['How are you']);
      expect(file.single.start, closeTo(500, 40));
      expect(file.single.end, closeTo(1300, 40));
      expect(inVideo.map((c) => c.text), ['How are you']);
      expect(File('${p.withoutExtension(out)}.fre.srt').existsSync(), isFalse, reason: 'left out');
    });

    test('mkv: burning in a language draws its track into the picture', () async {
      final plain = await _run(
          _job('subs_burn_plain', ContainerFormat.mkv, delivery: SubtitleDelivery.none, video: VideoCodec.ffv1),
          'track_selection_subs_burn_plain');
      final burnt = await _run(
          _job('subs_burn_fre', ContainerFormat.mkv,
              delivery: SubtitleDelivery.none,
              burnIn: BurnInChoice.sourceLanguage,
              burnInLanguage: 'fra',
              video: VideoCodec.ffv1),
          'track_selection_subs_burn_fre');
      expect(await _streams(burnt, 's'), isEmpty);
      // Frame 15 (0.6 s) is inside "Bonjour" (0.3–0.9 s); frame 30 (1.2 s)
      // is between cues.
      // Over the bottom third of the 160x120 picture, where a cue is drawn.
      Future<double> bottom(String a, String b, int n) async {
        const rowBytes = 160 * 3;
        final x = await WorkerHarness.frameRgb24(a, n), y = await WorkerHarness.frameRgb24(b, n);
        return WorkerHarness.meanAbsDiff(x.sublist(80 * rowBytes), y.sublist(80 * rowBytes));
      }

      final during = await bottom(plain, burnt, 15);
      final between = await bottom(plain, burnt, 30);
      // FFV1: lossless, so only a drawn cue changes a frame.
      expect(during, greaterThan(1), reason: 'the cue is drawn');
      expect(between, 0, reason: 'nothing between cues');
      // A video's own choice wins: none burnt.
      final none = await _run(
          _job('subs_burn_none', ContainerFormat.mkv,
              delivery: SubtitleDelivery.none,
              burnIn: BurnInChoice.sourceLanguage,
              burnInLanguage: 'fra',
              burnInTrack: 'none',
              video: VideoCodec.ffv1),
          'track_selection_subs_burn_none');
      expect(await bottom(plain, none, 15), 0);
    });

    test('avi: a transcript is written as an .srt file (AVI holds no subtitles)', () async {
      final transcript = File('$_outDir/transcript_avi.srt')..writeAsStringSync(_srt(_transcriptCues));
      final out = await _run(
          _job('subs_generated_avi', ContainerFormat.avi,
              codec: AudioCodec.mp3,
              subtitles: const SubtitleSettingsDto(enabled: true, output: 'embed', language: 'de')),
          'track_selection_subs_generated_avi',
          env: {'VAPOURBOX_TEST_TRANSCRIPT': transcript.path});
      expect(await _streams(out, 's'), isEmpty);
      expect((await _streams(out, 'a')).length, 2);
      expect(await _cues('${p.withoutExtension(out)}.srt', 0), _transcriptCues);
    });
  });

  group('sync', () {
    setUpAll(_makeSyncSource);

    /// Checks each output stream: its codec, its tone (by the source stream
    /// it came from) and every click on its flash, within one AAC packet.
    Future<void> check(String id, String out, List<(String, int)> streams, int flashes) async {
      final audio = await _streams(out, 'a');
      expect(audio.map((s) => s.codec), streams.map((s) => s.$1), reason: id);
      for (final (j, (_, source)) in streams.indexed) {
        // Between two clicks: from just after the first flash's.
        final e = await events(out, stream: j);
        expect(e.flashes, isNotEmpty, reason: id);
        final from = e.flashes.first + 0.1;
        expect(await _tone(out, j, from: from, length: 0.6), closeTo(const [200.0, 300.0][source], 15),
            reason: '$id: a:$j is source a:$source');
        await expectInSync('$id a:$j', out, flashes: flashes, stream: j, tolerance: 1024 / 48000 + 0.002);
      }
    }

    for (final container in ContainerFormat.values) {
      final convert = container == ContainerFormat.avi ? AudioCodec.mp3 : AudioCodec.aac;
      final converted = convert == AudioCodec.mp3 ? 'mp3' : 'aac';
      for (final convertFirst in [false, true]) {
        for (final (start, end) in _trims) {
          final order = convertFirst ? 'convert+copy' : 'copy+convert';
          final id = '${container.value}/$order/${start ?? 'untrimmed'}';
          test(id, () async {
            final job = _job('sync_${container.value}_${order}_${start ?? 0}', container,
                source: _syncSource,
                start: start,
                end: end,
                codec: convert,
                modes: [AudioStreamModeDto(stream: convertFirst ? 0 : 1, mode: AudioMode.convert)]);
            final out = await _run(job, 'track_selection_$id');
            final flashes = [5, 30, 55, 80].where((n) => n >= (start ?? 0) && n <= (end ?? 99)).length;
            await check(id, out, [
              (convertFirst ? converted : 'aac', 0),
              (convertFirst ? 'ac3' : converted, 1),
            ], flashes);
          });
        }
      }

      test('${container.value}/a:0 restored, a:1 converted', () async {
        // The restored track goes first; the other keeps its own mode.
        final job = _job('sync_${container.value}_restore', container,
            source: _syncSource,
            start: 2,
            end: 51,
            codec: convert,
            restore: true,
            modes: [const AudioStreamModeDto(stream: 1, mode: AudioMode.convert)]);
        final out = await _run(job, 'track_selection_${container.value}_restore');
        // The restored track takes the codec for converted tracks (task #185).
        await check('${container.value}/restore', out, [(converted, 0), (converted, 1)], 2);
      });

      test('${container.value}/a:0 left out', () async {
        final job = _job('sync_${container.value}_drop', container,
            source: _syncSource, start: 2, end: 51, droppedAudio: [0]);
        final out = await _run(job, 'track_selection_${container.value}_drop');
        await check('${container.value}/drop', out, [('ac3', 1)], 2);
      });
    }
  });
}
