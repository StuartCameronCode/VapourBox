// Audio fixtures and measurements for the audio restoration tests: sources
// made with ffmpeg's lavfi generators (nothing committed), decoded back to
// float samples, and measured here in Dart — level per channel, energy in a
// narrow band, and the lag between two signals by cross-correlation.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'worker_harness.dart';

class AudioFixtures {
  static Directory get dir =>
      Directory(p.join(WorkerHarness.outputDir, 'audio_fixtures'))..createSync(recursive: true);

  /// Run the bundle's ffmpeg; throws with its stderr on failure.
  static Future<void> ffmpeg(List<String> args) async {
    final r = await Process.run(
        WorkerHarness.ffmpegPath, ['-hide_banner', '-nostdin', '-y', '-v', 'error', ...args],
        environment: WorkerHarness.ffmpegEnv);
    if (r.exitCode != 0) throw StateError('ffmpeg ${args.join(' ')}\n${r.stderr}');
  }

  /// A source with a small picture (25 fps) and the audio [filterComplex]
  /// labels `[a]` (or several `[a0]`, `[a1]`… when [audioStreams] > 1).
  /// [inputs] are files read as inputs 1, 2, … (`[1:a]` in the graph), so a
  /// path never has to be escaped into a filtergraph. Made once per name.
  static Future<String> source(
    String name, {
    required String filterComplex,
    double seconds = 6,
    int audioStreams = 1,
    String audioCodec = 'flac',
    List<String> inputs = const [],
  }) async {
    final out = p.join(dir.path, '$name.mkv');
    if (File(out).existsSync()) return out;
    await ffmpeg([
      '-f', 'lavfi', '-i', 'testsrc2=s=160x120:r=25:d=$seconds',
      for (final input in inputs) ...['-i', input],
      '-filter_complex', filterComplex,
      '-map', '0:v',
      if (audioStreams == 1) ...['-map', '[a]'] else
        for (var i = 0; i < audioStreams; i++) ...['-map', '[a$i]'],
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'ultrafast',
      '-c:a', audioCodec,
      '-t', '$seconds',
      out,
    ]);
    return out;
  }

  /// A job for [input] with [audio] as its audio restoration settings and
  /// nothing done to the picture.
  static Map<String, dynamic> job(
    String input,
    Map<String, dynamic> audio, {
    String container = 'mkv',
    String label = 'audio',
    Map<String, dynamic> encoding = const {},
    Map<String, dynamic> extra = const {},
    Map<String, dynamic> pipeline = const {},
  }) {
    final out = p.join(WorkerHarness.outputDir, 'audio_restoration', '$label.$container');
    Directory(p.dirname(out)).createSync(recursive: true);
    return {
      'id': const Uuid().v4(),
      'inputPath': input,
      'outputPath': out,
      'qtgmcParameters': {'enabled': false},
      'processingPipeline': {
        'deinterlace': {'enabled': false},
        ...pipeline,
        'audio': {'enabled': true, ...audio},
      },
      'encodingSettings': {
        'container': container,
        'codec': 'libx264',
        'encoderPreset': 'ultrafast',
        ...encoding,
      },
      'inputFrameRate': 25.0,
      'inputWidth': 160,
      'inputHeight': 120,
      'inputPixelFormat': 'yuv420p',
      ...extra,
    };
  }

  /// `vapourbox-worker --audio-plan` for [jobJson]: the decoded JSON.
  static Future<Map<String, dynamic>> plan(Map<String, dynamic> jobJson,
      {Map<String, String> extraEnv = const {}}) async {
    final cfg = File(p.join(Directory.systemTemp.path, 'vb_plan_${jobJson['id']}.json'))
      ..writeAsStringSync(jsonEncode(jobJson));
    try {
      final r = await Process.run(WorkerHarness.workerPath, ['--audio-plan', '--config', cfg.path],
          environment: {...WorkerHarness.workerEnv, ...extraEnv}, stdoutEncoding: utf8, stderrEncoding: utf8);
      final line = (r.stdout as String).trim().split('\n').last;
      return jsonDecode(line) as Map<String, dynamic>;
    } finally {
      cfg.deleteSync();
    }
  }

  /// Decode audio stream [stream] of [path] to float samples at [rate],
  /// one list per channel (or downmixed to one with [mono]).
  static Future<List<Float32List>> decode(String path,
      {int stream = 0, int rate = 48000, bool mono = false}) async {
    final probe = await WorkerHarness.ffprobeJson(
        ['-v', 'error', '-of', 'json', '-select_streams', 'a:$stream', '-show_entries', 'stream=channels', path]);
    final channels = mono ? 1 : ((probe['streams'] as List).first['channels'] as int);
    final r = await Process.run(
      WorkerHarness.ffmpegPath,
      ['-v', 'error', '-nostdin', '-i', path, '-map', '0:a:$stream', '-ac', '$channels',
       '-ar', '$rate', '-f', 'f32le', '-'],
      stdoutEncoding: null,
      environment: WorkerHarness.ffmpegEnv,
    );
    if (r.exitCode != 0) throw StateError('decode $path: ${r.stderr}');
    final bytes = Uint8List.fromList(r.stdout as List<int>);
    final all = bytes.buffer.asFloat32List(0, bytes.lengthInBytes ~/ 4);
    final frames = all.length ~/ channels;
    return [
      for (var c = 0; c < channels; c++)
        Float32List.fromList([for (var i = 0; i < frames; i++) all[i * channels + c]]),
    ];
  }

  static double rmsDb(Float32List x, {int from = 0, int? to}) {
    final end = to ?? x.length;
    var sum = 0.0;
    for (var i = from; i < end; i++) {
      sum += x[i] * x[i];
    }
    final rms = math.sqrt(sum / math.max(1, end - from));
    return 20 * math.log(rms + 1e-12) / math.ln10;
  }

  /// Energy (dB) at [freq], by the Goertzel algorithm with a Hann window,
  /// over [x] sampled at [rate].
  static double bandDb(Float32List x, int rate, double freq) {
    final n = x.length;
    final w = 2 * math.pi * freq / rate;
    final coeff = 2 * math.cos(w);
    var s1 = 0.0, s2 = 0.0;
    for (var i = 0; i < n; i++) {
      final win = 0.5 - 0.5 * math.cos(2 * math.pi * i / (n - 1));
      final s = x[i] * win + coeff * s1 - s2;
      s2 = s1;
      s1 = s;
    }
    final power = (s1 * s1 + s2 * s2 - coeff * s1 * s2) / (n * n);
    return 10 * math.log(power + 1e-30) / math.ln10;
  }

  /// Positions (seconds) of the onsets of the clicks in [x]: the first sample
  /// above [threshold] after at least [gap] seconds below it.
  static List<double> onsets(Float32List x, int rate, {double threshold = 0.3, double gap = 0.1}) {
    final out = <double>[];
    var last = -1e9;
    for (var i = 0; i < x.length; i++) {
      if (x[i].abs() > threshold) {
        final t = i / rate;
        if (t - last > gap) out.add(t);
        last = t;
      }
    }
    return out;
  }

  /// Lag of [sig] against [ref] in samples (+ = [sig] late), by direct
  /// cross-correlation within ±[maxLag].
  static int lag(Float32List ref, Float32List sig, int maxLag) {
    final n = math.min(ref.length, sig.length);
    var best = 0;
    var bestScore = -double.infinity;
    for (var l = -maxLag; l <= maxLag; l++) {
      var score = 0.0;
      for (var i = math.max(0, -l); i < n && i + l < n; i += 4) {
        score += ref[i] * sig[i + l];
      }
      if (score > bestScore) {
        bestScore = score;
        best = l;
      }
    }
    return best;
  }

  /// A stereo source carrying one mono recording (pink noise, [seconds]
  /// long) with the right channel [lateSamples480k] samples at 480 kHz late:
  /// made at 10x the rate and resampled to 48 kHz, so 143 is an exact 14.3
  /// samples there. With [independent], the right channel is a different
  /// noise instead (real stereo, nothing to align).
  static Future<String> skewedStereo(String name,
      {int lateSamples480k = 0, double seconds = 20, bool independent = false}) {
    final right = independent
        ? 'anoisesrc=color=pink:r=480000:d=$seconds:a=0.3:seed=11[y]'
        : '[y0]adelay=delays=${lateSamples480k}S[y]';
    return source(name,
        seconds: seconds,
        filterComplex: 'anoisesrc=color=pink:r=480000:d=$seconds:a=0.3:seed=7'
            '${independent ? '[x]' : ',asplit[x][y0]'};$right;'
            '[x][y]join=inputs=2:channel_layout=stereo,aresample=48000[a]');
  }

  /// Lag of [sig] against [ref] in samples (+ = [sig] late), to a fraction
  /// of a sample: the cross-correlation's peak within ±[maxLag], refined by
  /// a parabola through it and its neighbours.
  static double subSampleLag(Float32List ref, Float32List sig, int maxLag) {
    final n = math.min(ref.length, sig.length);
    double score(int l) {
      var s = 0.0;
      for (var i = math.max(0, -l); i < n && i + l < n; i++) {
        s += ref[i] * sig[i + l];
      }
      return s;
    }

    final scores = [for (var l = -maxLag; l <= maxLag; l++) score(l)];
    var best = 1;
    for (var i = 1; i < scores.length - 1; i++) {
      if (scores[i] > scores[best]) best = i;
    }
    final (a, b, c) = (scores[best - 1], scores[best], scores[best + 1]);
    final denom = a - 2 * b + c;
    final delta = denom.abs() > 1e-12 ? 0.5 * (a - c) / denom : 0.0;
    return best - maxLag + delta.clamp(-1.0, 1.0);
  }

  /// How much quieter the 8-16 kHz band of [path]'s mono sum ((L+R)/2) is
  /// than its left channel's, in dB: a skew between two copies of one
  /// recording comb-filters the sum.
  static Future<double> monoSumLossDb(String path) async =>
      await bandDb816(path, 'pan=mono|c0=c0') - await bandDb816(path, 'pan=mono|c0=0.5*c0+0.5*c1');

  /// The 8-16 kHz level (dB) of [path]'s first audio stream through [pan],
  /// leaving out its first and last second.
  static Future<double> bandDb816(String path, String pan) async {
      final r = await Process.run(
        WorkerHarness.ffmpegPath,
        ['-v', 'error', '-nostdin', '-i', path, '-map', '0:a:0',
         '-af', '$pan,highpass=f=8000:poles=2,highpass=f=8000:poles=2,lowpass=f=16000:poles=2,lowpass=f=16000:poles=2',
         '-f', 'f32le', '-'],
        stdoutEncoding: null,
        environment: WorkerHarness.ffmpegEnv,
      );
      if (r.exitCode != 0) throw StateError('band $path: ${r.stderr}');
      final bytes = Uint8List.fromList(r.stdout as List<int>);
      final x = bytes.buffer.asFloat32List(0, bytes.lengthInBytes ~/ 4);
      return rmsDb(x, from: 48000, to: x.length - 48000);
  }

  /// The output's duration in seconds, by its audio sample count.
  static Future<double> audioSeconds(String path, {int stream = 0}) async =>
      (await decode(path, stream: stream, mono: true)).first.length / 48000;
}
