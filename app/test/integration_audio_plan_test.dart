// Integration test: audio restoration's arguments, from the worker itself
// (`--audio-plan`: the probes run on a real source, nothing is rendered).
// Script-level, like integration_filter_parameters_test — runs in the
// per-push gate. The audio itself is measured in
// integration_audio_restoration_test.dart (heavy).
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vapourbox/services/manifest_addon.dart';
import 'dart:io';

import 'support/audio_fixtures.dart';
import 'support/worker_harness.dart';

/// The `-af` argument of an ffmpeg argument list, asserting there is one.
String af(List<dynamic> args) {
  final idx = [for (var i = 0; i < args.length; i++) if (args[i] == '-af') i];
  expect(idx, hasLength(1), reason: 'one -af per ffmpeg run: $args');
  return args[idx.single + 1] as String;
}

void main() {
  late String deadRightHum;
  late String twoStreams;

  setUpAll(() async {
    await WorkerHarness.ensureReady();
    // Left: a 1 kHz tone over 50 Hz hum. Right: nothing.
    deadRightHum = await AudioFixtures.source('plan_dead_right_hum',
        filterComplex: 'sine=f=1000:r=48000:d=6[t];sine=f=50:r=48000:d=6[h];'
            "[t][h]amix=inputs=2:weights='1 0.3':normalize=0,"
            'pan=stereo|c0=c0|c1=0*c0[a]');
    // Two audio streams: mono 48 kHz, then stereo 44.1 kHz.
    twoStreams = await AudioFixtures.source('plan_two_streams',
        audioStreams: 2,
        filterComplex: 'sine=f=440:r=48000:d=6[a0];'
            'sine=f=660:r=44100:d=6,pan=stereo|c0=c0|c1=c0[a1]');
  });

  test('a pass with nothing chosen plans nothing', () async {
    final plan = await AudioFixtures.plan(AudioFixtures.job(deadRightHum, {}));
    expect(plan['active'], isFalse);
  });

  test('automatic channel fix and hum removal follow the source', () async {
    final plan = await AudioFixtures.plan(AudioFixtures.job(deadRightHum, {
      'channelFix': 'auto',
      'humRemoval': true,
      'humFrequency': 'auto',
      'declick': true,
      'declickThreshold': 4,
      'rumbleFilter': true,
      'rumbleCutoffHz': 60,
      'declip': true,
      'denoise': true,
      'denoiseStrength': 20,
      'limiter': true,
      'limiterCeilingDb': -3,
    }));
    expect(plan['active'], isTrue);
    // afftdn's floor is measured from the source (here the tone itself: it
    // has no pauses, so the clamp's -30 dB).
    final chain = af(plan['restore'] as List)
        .replaceAll(RegExp(r'afftdn=nr=20:nf=-\d+'), 'afftdn=nr=20:nf=<measured>');
    expect(af(plan['restore'] as List), contains('afftdn=nr=20:nf=-30'));
    expect(chain.split(','), [
      'aresample=first_pts=0:min_hard_comp=0.01',
      'pan=stereo|c0=c0|c1=c0',
      'adeclip',
      'adeclick=t=4',
      'highpass=f=60:poles=2',
      'bandreject=f=50:width_type=q:w=8',
      'bandreject=f=100:width_type=q:w=8',
      'bandreject=f=150:width_type=q:w=8',
      'afftdn=nr=20:nf=<measured>',
      'atrim=start_sample=1200',
      'asetpts=PTS-STARTPTS',
      'alimiter=limit=0.7079:level=0:latency=1',
      // 6 s at 48 kHz: the picture's length.
      'apad=whole_len=288000',
      'atrim=end_sample=288000',
    ]);
    expect(plan['finish'], isNull, reason: 'one ffmpeg run writes the track');
    expect(plan['notes'], contains(contains('right channel is silent')));
    expect(plan['notes'], contains(contains('50 Hz')));
    expect(plan['notes'], contains(contains('noise floor')));
  });

  test('tracking hum removal splits the first run around the stage (task #150)', () async {
    final plan = await AudioFixtures.plan(AudioFixtures.job(deadRightHum, {
      'channelFix': 'auto',
      'humRemoval': true,
      'humMethod': 'tracking',
      'rumbleFilter': true,
      'denoise': true,
      'limiter': true,
    }));
    expect(plan['active'], isTrue);
    final restore = (plan['restore'] as List).cast<String>();
    // The first half: up to rumble, written as raw float for the stage.
    expect(af(restore).split(','), [
      'aresample=first_pts=0:min_hard_comp=0.01',
      'pan=stereo|c0=c0|c1=c0',
      'highpass=f=40:poles=2',
    ]);
    expect(restore.join(' '), endsWith('-f f32le prehum.f32'));
    expect(restore.join(' '), isNot(contains('bandreject')));
    expect(plan['humTracking'], {'baseHz': 0.0, 'harmonics': 8, 'channels': 2, 'channelLayout': 'stereo'});
    // The second half reads it back from the stage's pipe and carries on.
    final after = (plan['afterHum'] as List).cast<String>();
    expect(after.join(' '), contains('-f f32le -ar 48000 -ch_layout stereo -i pipe:0'));
    final chain = af(after).split(',');
    expect(chain.first, startsWith('afftdn='));
    expect(chain.sublist(chain.length - 3), [
      'alimiter=limit=0.8913:level=0:latency=1',
      'apad=whole_len=288000',
      'atrim=end_sample=288000',
    ]);
    expect(after.last, 'restored.wav');
    expect(plan['notes'], contains(contains('Hum removal (tracking)')));
  });

  // Each plan measures the skew (two minutes' worth of GCC blocks) in the
  // debug worker: ~1 s a plan on an M1, past the default 30 s for the eight
  // plans below on the macOS x64 runner (PR #302's first CI run).
  const stereoTimeout = Timeout(Duration(minutes: 3));

  group('stereo alignment (task #151)', () {
    late String skewed;
    late String aligned;
    late String realStereo;

    setUpAll(() async {
      skewed = await AudioFixtures.skewedStereo('plan_skew_14_3', lateSamples480k: 143);
      aligned = await AudioFixtures.skewedStereo('plan_skew_0');
      realStereo = await AudioFixtures.skewedStereo('plan_independent', independent: true);
    });

    test('a measured skew splits the first run before the channel fix', () async {
      final plan = await AudioFixtures.plan(
          AudioFixtures.job(skewed, {'stereoAlign': true, 'channelFix': 'mix', 'humRemoval': true, 'humMethod': 'tracking'}));
      final align = plan['stereoAlign'] as Map<String, dynamic>;
      expect((align['rightAdvanceSamples'] as num).toDouble(), closeTo(14.3, 0.2));
      expect((align['ms'] as num).toDouble(), closeTo(0.298, 0.005));
      final restore = (plan['restore'] as List).cast<String>();
      expect(af(restore), 'aresample=first_pts=0:min_hard_comp=0.01');
      expect(restore.join(' '), endsWith('-f f32le prealign.f32'));
      // The run after the stage starts with the channel fix and hands on to
      // the hum stage.
      final after = (plan['afterAlign'] as List).cast<String>();
      expect(after.join(' '), contains('-f f32le -ar 48000 -ch_layout stereo -i pipe:0'));
      expect(af(after), startsWith('pan=stereo|c0=0.5*c0+0.5*c1'));
      expect(after.join(' '), endsWith('-f f32le prehum.f32'));
      expect(plan['afterHum'], isNotNull);
      expect(plan['notes'], contains(contains('right channel is 0.298 ms')));
    }, timeout: stereoTimeout);

    test('no stage when it cannot or need not act', () async {
      Future<void> expectSkipped(String source, Map<String, dynamic> audio, String note) async {
        final plan = await AudioFixtures.plan(AudioFixtures.job(source, {'stereoAlign': true, 'limiter': true, ...audio}));
        expect(plan['stereoAlign'], isNull, reason: note);
        expect(plan['afterAlign'], isNull, reason: note);
        expect((plan['restore'] as List).join(' '), endsWith('-f wav restored.wav'));
        expect(plan['notes'], contains(allOf(startsWith('Stereo alignment'), contains(note))));
        // The same arguments as without it.
        final off = await AudioFixtures.plan(AudioFixtures.job(source, {'limiter': true, ...audio}));
        expect(plan['restore'], off['restore']);
      }

      await expectSkipped(aligned, {}, 'already aligned');
      await expectSkipped(realStereo, {}, 'alike over too narrow a band');
      await expectSkipped(skewed, {'channelFix': 'leftOnly'}, 'one channel is used for both');
      await expectSkipped(twoStreams, {}, '1 channel(s)');
    }, timeout: stereoTimeout);
  });

  test('fixed notches plan no stage', () async {
    final plan = await AudioFixtures.plan(AudioFixtures.job(deadRightHum, {'humRemoval': true, 'humMethod': 'notch'}));
    expect(plan['humTracking'], isNull);
    expect(plan['afterHum'], isNull);
    expect(af(plan['restore'] as List), contains('bandreject=f=50'));
  });

  test('a negative offset reads later, a positive one adds silence', () async {
    final early = await AudioFixtures.plan(AudioFixtures.job(deadRightHum, {'offsetMs': -400}));
    final restore = (early['restore'] as List).cast<String>();
    expect(restore.indexOf('-ss'), lessThan(restore.indexOf('-i')));
    expect(restore[restore.indexOf('-ss') + 1], '0.400000');
    expect(af(restore), isNot(contains('adelay')));

    final late = await AudioFixtures.plan(AudioFixtures.job(deadRightHum, {'offsetMs': 400}));
    final restoreLate = (late['restore'] as List).cast<String>();
    expect(restoreLate, isNot(contains('-ss')));
    expect(af(restoreLate), contains('adelay=delays=19200S:all=1'));

    // From a trim's in-point at 2 s, a 400 ms delay reads from 1.6 s instead.
    final trimmed = await AudioFixtures.plan(AudioFixtures.job(deadRightHum, {'offsetMs': 400},
        extra: {'startFrame': 50, 'endFrame': 124, 'totalFrames': 75}));
    final restoreTrimmed = (trimmed['restore'] as List).cast<String>();
    expect(restoreTrimmed[restoreTrimmed.indexOf('-ss') + 1], '1.600000');
    expect(af(restoreTrimmed), endsWith('apad=whole_len=144000,atrim=end_sample=144000'));
  });

  test('a video that starts after its sound: kept, or dropped with "start with the picture"',
      () async {
    // late_video.mkv: 100 frames at 25 fps, the video starting 1 s after the
    // sound (Tests/TestResources/generate_video_start_offset.sh).
    final late = p.join(WorkerHarness.repoRoot, 'Tests', 'TestResources', 'late_video.mkv');
    const size = {'inputWidth': 320, 'inputHeight': 240, 'totalFrames': 100};

    // By default the output keeps the sound before the picture, which the
    // encoder delays by as much: the rendered track is that much longer.
    final kept = await AudioFixtures.plan(
        AudioFixtures.job(late, {'limiter': true}, extra: size));
    expect(kept['videoStartOffset'], closeTo(1.0, 1e-6));
    expect(kept['videoDelay'], closeTo(1.0, 1e-6));
    expect(kept['readStart'], 0);
    expect(kept['outSamples'], 5 * 48000);

    // Dropping it reads from the first picture, exactly the picture's length.
    final dropped = await AudioFixtures.plan(
        AudioFixtures.job(late, {'startWithPicture': true}, extra: size));
    expect(dropped['active'], isTrue);
    expect(dropped['videoDelay'], 0);
    expect(dropped['readStart'], closeTo(1.0, 1e-6));
    expect(dropped['outSamples'], 4 * 48000);
    expect((dropped['notes'] as List).join(' '), contains('1.000 s'));

    // A trim reads from the in-point's picture, the gap included.
    final trimmed = await AudioFixtures.plan(AudioFixtures.job(late, {'limiter': true},
        extra: {...size, 'startFrame': 30, 'endFrame': 59, 'totalFrames': 30}));
    expect(trimmed['videoDelay'], 0);
    expect(trimmed['readStart'], closeTo(1.0 + 30 / 25, 1e-6));

    // With nothing to drop, the step alone leaves the sound to the encoder.
    final none = await AudioFixtures.plan(
        AudioFixtures.job(deadRightHum, {'startWithPicture': true}));
    expect(none['active'], isFalse);
  });

  test('a delayed AVI trimmed near its start skips its sound after decoding', () async {
    // avi_h264_bframes.avi: H.264 with B-frames in AVI (decoder delay 2),
    // PCM at 32 kHz. An input -ss under ~0.12 s fails there and loses ~1.3 s
    // of sound (source_decode rule 9), so the head is dropped in the chain,
    // right after the padding. From frame 20 it seeks as before.
    final avi = p.join(WorkerHarness.repoRoot, 'Tests', 'TestResources', 'avi_h264_bframes.avi');
    Map<String, dynamic> at(int start) => AudioFixtures.job(avi, {'limiter': true}, extra: {
          'inputFrameRate': 30000 / 1001,
          'inputWidth': 320,
          'inputHeight': 240,
          'startFrame': start,
          'endFrame': 61,
          'totalFrames': 62 - start,
        });
    final near = await AudioFixtures.plan(at(2));
    expect(near['decoderDelay'], 2);
    expect(near['readSkip'], isTrue);
    final restore = (near['restore'] as List).cast<String>();
    expect(restore, isNot(contains('-ss')));
    // An input -t counts from the file's start: the in-point plus the window.
    expect(double.parse(restore[restore.indexOf('-t') + 1]), closeTo(2 * 1001 / 30000 + 2.002 + 1, 1e-5));
    expect(af(restore), startsWith('aresample=first_pts=0:min_hard_comp=0.01,atrim=start_sample=2135,asetpts=PTS-STARTPTS,'));

    final far = await AudioFixtures.plan(at(20));
    expect(far['readSkip'], isFalse);
    final farRestore = (far['restore'] as List).cast<String>();
    expect(double.parse(farRestore[farRestore.indexOf('-ss') + 1]), closeTo(20 * 1001 / 30000, 1e-6));
    expect(af(farRestore), isNot(contains('atrim=start_sample')));
  });

  test('the length follows the encoded picture, not the source frame count', () async {
    // Double-rate deinterlacing doubles the frames and the rate: same length.
    final plan = await AudioFixtures.plan(AudioFixtures.job(deadRightHum, {'limiter': true},
        pipeline: {
          'deinterlace': {'enabled': true, 'method': 'bwdif', 'fpsDivisor': 1},
        },
        extra: {'totalFrames': 150}));
    expect(plan['outSamples'], 288000);
  });

  test('loudness and DeepFilterNet split the work into runs', () async {
    final plan = await AudioFixtures.plan(AudioFixtures.job(twoStreams, {
      'streamIndex': 1,
      'denoise': true,
      'loudnessNormalize': true,
      'loudnessTarget': -23,
      'limiter': true,
    }));
    expect(plan['sourceStreams'], 2);
    expect(plan['stream'], 1);
    final restore = (plan['restore'] as List).cast<String>();
    expect(restore[restore.indexOf('-map') + 1], '0:a:1');
    // 44.1 kHz: afftdn's 25 ms is 1103 samples, and the track keeps the rate.
    expect(af(restore), contains('atrim=start_sample=1103'));
    expect(af(restore), endsWith('apad=whole_len=264600,atrim=end_sample=264600'));
    expect(af(plan['measure'] as List), 'loudnorm=I=-23:TP=-1.5:LRA=11:print_format=json');
    expect(af(plan['finish'] as List),
        'aresample=44100,alimiter=limit=0.8913:level=0:latency=1,'
        'apad=whole_len=264600,atrim=end_sample=264600');
    expect(plan['outRate'], 44100);
  });

  test('DeepFilterNet needs its add-on, and runs at 48 kHz with -D', () async {
    final job = AudioFixtures.job(twoStreams, {'streamIndex': 1, 'deepFilter': true, 'deepFilterAttenuation': 24});
    final plan = await AudioFixtures.plan(job);
    final manifest = AddonManifest.loadDirectory(
            Directory(p.join(WorkerHarness.repoRoot, 'app', 'assets', 'addons')))
        .firstWhere((m) => m.id == 'deepfilternet');
    final installed =
        ManifestAddonInstaller(manifest, WorkerHarness.platform).isInstalled(WorkerHarness.addonsDirectory);
    if (!installed) {
      expect(plan['error'], allOf(contains('DeepFilterNet'), contains('Settings → Add-ons')));
      return;
    }
    expect(plan['deepFilter'], ['-D', '-a', '24', '-o', 'dfn', 'restore.wav']);
    expect(plan['deepFilterChunks'], isNull, reason: 'a 6 s track fits in one chunk');
    expect(plan['outRate'], 48000);
    expect(af(plan['finish'] as List), 'aresample=48000,apad=whole_len=288000,atrim=end_sample=288000');
  });

  test('a track longer than one chunk runs DeepFilterNet in pieces (task #156)', () async {
    // 64 s at 44.1 kHz with 2 s chunks (the worker's test knob): longer than
    // 2 s + 2 × 30 s of warm-up.
    final long = await AudioFixtures.source('plan_long_44k1',
        seconds: 64, filterComplex: 'sine=f=440:r=44100:d=64,pan=stereo|c0=c0|c1=c0[a]');
    final job = AudioFixtures.job(long, {'deepFilter': true, 'deepFilterAttenuation': 24});
    final plan = await AudioFixtures.plan(job, extraEnv: {'VAPOURBOX_DFN_CHUNK_SECS': '2'});
    if (plan['error'] != null) {
      expect(plan['error'], contains('DeepFilterNet'), reason: 'only the add-on may be missing');
      return;
    }
    expect(plan['deepFilterChunks'], {
      'count': 32,
      'coreSamples': 2 * 44100,
      'warmupSamples': 30 * 44100,
      'halfFadeSamples': 1102,
      'totalSamples': 64 * 44100,
      'rate': 44100,
      'channels': 2,
      'channelLayout': 'stereo',
    });
    // The default 300 s chunks leave a 64 s track whole.
    expect((await AudioFixtures.plan(job))['deepFilterChunks'], isNull);
    // The track around it is raw float at the source's rate, not WAV.
    final restore = (plan['restore'] as List).cast<String>();
    expect(restore.join(' '), endsWith('-f f32le restore.f32'));
    expect(plan['deepFilter'], ['-D', '-a', '24', '-o', 'dfn', 'chunk0000.wav']);
    final finish = (plan['finish'] as List).cast<String>();
    expect(finish.join(' '), contains('-f f32le -ar 44100 -ch_layout stereo -i dfn.f32'));
    expect(af(finish), 'aresample=48000,apad=whole_len=3072000,atrim=end_sample=3072000');
    expect(plan['notes'], contains(contains('32 pieces of 2 s')));
  });

  test('UVR-DeNoise-Lite needs its add-on and the AI runtime, and resamples around its step', () async {
    final job = AudioFixtures.job(deadRightHum, {'uvrDenoise': true, 'uvrDenoiseAttenuation': 12});
    final plan = await AudioFixtures.plan(job);
    final manifests = AddonManifest.loadDirectory(
        Directory(p.join(WorkerHarness.repoRoot, 'app', 'assets', 'addons')));
    final installed = ['audio-uvr-denoise', 'ai-runtime'].every((id) =>
        ManifestAddonInstaller(manifests.firstWhere((m) => m.id == id), WorkerHarness.platform)
            .isInstalled(WorkerHarness.addonsDirectory));
    if (!installed) {
      expect(plan['error'],
          allOf(contains('Soundtrack noise removal (UVR-DeNoise-Lite)'), contains('Settings → Add-ons')));
      return;
    }
    expect(plan['uvrDenoise'], {
      'attenuationDb': 12,
      'mix': closeTo(1 - 0.2511886, 1e-6),
      'rate': 48000,
      'channels': 2,
      'channelLayout': 'stereo',
    });
    // The first run writes the window's length; the step goes to 44.1 kHz
    // raw float and back; the finish fixes the length again.
    expect(af(plan['restore'] as List), endsWith('apad=whole_len=288000,atrim=end_sample=288000'));
    expect(af(plan['uvrIn'] as List), 'aresample=44100');
    expect(plan['uvrIn'], containsAllInOrder(['-f', 'f32le', 'uvr_in.f32']));
    expect(plan['uvrStep'], containsAllInOrder(['--channels', '2', '--mix', '0.748811357', '--piece', '60']));
    expect(af(plan['uvrOut'] as List), 'aresample=48000');
    expect(plan['uvrOut'], containsAllInOrder(['-ar', '44100', '-i', 'uvr_out.f32']));
    expect(af(plan['finish'] as List), 'aresample=48000,apad=whole_len=288000,atrim=end_sample=288000');
    expect(plan['notes'], contains(contains('up to 12 dB')));
  });
}
