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

Future<void> _makeSource() async {
  final dir = Directory(_outDir)..createSync(recursive: true);
  final srt = [
    for (final (i, text) in ['Hello', 'Bonjour'].indexed)
      (File(p.join(dir.path, 'sub$i.srt'))..writeAsStringSync('1\n00:00:00,500 --> 00:00:02,000\n$text\n')).path,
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
        codec: source != null && !container.isIsoMedia ? VideoCodec.ffv1 : VideoCodec.h264,
        container: container,
        audioMode: mode,
        audioCodec: codec,
      ),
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

Future<String> _run(VideoJob job, String label) async {
  final r = await WorkerHarness.runJob(job.toJson(), label: label, timeout: const Duration(minutes: 3));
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
        final restored = container == ContainerFormat.mkv
            ? 'flac'
            : container == ContainerFormat.avi
                ? 'pcm_s24le'
                : 'aac';
        await check('${container.value}/restore', out, [(restored, 0), (converted, 1)], 2);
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
