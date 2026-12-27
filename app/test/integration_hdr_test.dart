/// HDR10 sources (issue #133): the encode keeps the HDR10 static metadata
/// whatever the encoder (task #198),
/// and the preview shows the picture tone-mapped, the same way as the app's
/// own "before" frame.
///
/// A Dolby Vision Profile 8.1 file is this same HDR10 picture plus an RPU
/// track the decoder ignores, so the fixture is plain HDR10 — making one with
/// an RPU needs dovi_tool, which CI doesn't have. The Dolby Vision parsing is
/// covered by unit tests on both sides (`hdr_metadata.rs`,
/// `hdr_display_test.dart`) against ffprobe's real output for such a file.
///
/// Heavy (full-encode) — runs in the nightly workflow, not the push gate.
@Tags(['heavy'])
library;

// ignore_for_file: avoid_print — these tests print diagnostics to the test log.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/hdr_display.dart';
import 'package:vapourbox/models/source_model.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/qtgmc_parameters.dart';
import 'package:vapourbox/models/video_job.dart';
import 'package:vapourbox/services/hardware_encoder_detector.dart';
import 'package:vapourbox/services/preview_generator.dart';

import 'support/worker_harness.dart';

String get _outDir => '${WorkerHarness.outputDir}/hdr';
String get _fixture => '$_outDir/hdr10_bars.mkv';

const _width = 1280;
const _height = 720;
const _frames = 24;

/// What the fixture declares, in x265's units.
const _masterDisplay =
    'G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1)';

/// SMPTE HD bars converted into a real PQ / BT.2020 picture (reference white
/// at 203 nits), so a correct tone-map has saturated bars to show and an
/// untone-mapped one shows them grey.
Future<void> _makeFixture() async {
  final r = await Process.run(
    WorkerHarness.ffmpegPath,
    [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'smptehdbars=s=${_width}x$_height:r=24,format=gbrpf32le',
      '-vf',
      'zscale=tin=bt709:pin=bt709:min=gbr:t=smpte2084:p=bt2020:m=bt2020nc'
          ':r=limited:npl=203,format=yuv420p10le',
      '-frames:v', '$_frames',
      '-c:v', 'libx265',
      '-x265-params',
      'log-level=error:crf=16:colorprim=bt2020:transfer=smpte2084'
          ':colormatrix=bt2020nc:master-display=$_masterDisplay:max-cll=1000,400',
      _fixture,
    ],
    environment: WorkerHarness.ffmpegEnv,
  );
  if (r.exitCode != 0) throw Exception('HDR10 fixture failed: ${r.stderr}');
}

/// Side data types on the stream and the first decoded frame.
Future<List<Map<String, dynamic>>> _sideData(String path) async {
  final json = await WorkerHarness.ffprobeJson([
    '-v', 'error',
    '-select_streams', 'v:0',
    '-read_intervals', '%+#8',
    '-show_streams', '-show_frames',
    '-of', 'json',
    path,
  ]);
  final all = <Map<String, dynamic>>[];
  for (final s in [...(json['streams'] as List), ...(json['frames'] as List? ?? [])]) {
    for (final d in (s as Map)['side_data_list'] as List? ?? const []) {
      all.add(Map<String, dynamic>.from(d as Map));
    }
  }
  return all;
}

double _frac(Object? v) {
  final parts = '$v'.split('/');
  return double.parse(parts[0]) / (parts.length > 1 ? double.parse(parts[1]) : 1);
}

/// Every copy of the metadata in [side] states the fixture's values, and
/// there is one. Values, not ffprobe's fractions: Matroska stores floats and
/// SVT-AV1 chromaticities in 1/65536 and luminance in 1/256 and 1/16384.
void _expectFixtureMetadata(List<Map<String, dynamic>> side, String what) {
  final displays = side.where((d) => d['side_data_type'] == 'Mastering display metadata');
  final lights = side.where((d) => d['side_data_type'] == 'Content light level metadata');
  expect(displays, isNotEmpty, reason: '$what: no mastering display metadata: $side');
  expect(lights, isNotEmpty, reason: '$what: no content light level: $side');
  const expected = {
    'red_x': 0.68, 'red_y': 0.32,
    'green_x': 0.265, 'green_y': 0.69,
    'blue_x': 0.15, 'blue_y': 0.06,
    'white_point_x': 0.3127, 'white_point_y': 0.329,
    'min_luminance': 0.0001,
  };
  for (final d in displays) {
    expected.forEach((k, v) => expect(_frac(d[k]), closeTo(v, 0.0001), reason: '$what: $k'));
    expect(_frac(d['max_luminance']), closeTo(1000, 0.01), reason: what);
  }
  for (final d in lights) {
    expect((d['max_content'], d['max_average']), (1000, 400), reason: what);
  }
}

/// The container's own copy: side data on the stream, not on a frame.
Future<List<Map<String, dynamic>>> _containerSideData(String path) async {
  final json = await WorkerHarness.ffprobeJson(
      ['-v', 'error', '-select_streams', 'v:0', '-show_streams', '-of', 'json', path]);
  return [
    for (final d in ((json['streams'] as List).first as Map)['side_data_list'] as List? ?? const [])
      Map<String, dynamic>.from(d as Map),
  ];
}

bool _isHdr10(Map<String, dynamic> d) =>
    d['side_data_type'] == 'Mastering display metadata' ||
    d['side_data_type'] == 'Content light level metadata';

/// A hash per decoded frame, with its timestamp.
Future<List<String>> _decodedFrames(String path) async {
  final r = await Process.run(WorkerHarness.ffmpegPath,
      ['-v', 'error', '-i', path, '-map', '0:v:0', '-f', 'framemd5', '-'],
      environment: WorkerHarness.ffmpegEnv);
  expect(r.exitCode, 0, reason: '${r.stderr}');
  return const LineSplitter()
      .convert(r.stdout as String)
      .where((l) => l.isNotEmpty && !l.startsWith('#'))
      .toList();
}

Future<List<Object?>> _packets(String path) async {
  final json = await WorkerHarness.ffprobeJson([
    '-v', 'error', '-select_streams', 'v:0',
    '-show_entries', 'packet=pts,dts,duration,flags', '-of', 'json', path,
  ]);
  return json['packets'] as List;
}

/// Whether VideoToolbox HEVC really encodes here. A CI runner's virtual Mac
/// can list the encoder and refuse to open it, so this runs the app's probe.
Future<bool> _videotoolboxWorks() async {
  if (!Platform.isMacOS) return false;
  final r = await Process.run(WorkerHarness.ffmpegPath,
      HardwareEncoderDetector.probeArgs(VideoCodec.h265Videotoolbox.value),
      environment: WorkerHarness.ffmpegEnv);
  return r.exitCode == 0;
}

/// The pixel at (x, y) of an rgb24 buffer.
List<int> _px(Uint8List rgb, int x, int y) {
  final i = (y * _width + x) * 3;
  return [rgb[i], rgb[i + 1], rgb[i + 2]];
}

/// x of the green bar's centre in SMPTE HD bars, y inside the top band.
const _greenBar = (x: 640, y: 200);

void main() {
  setUpAll(() async {
    await WorkerHarness.ensureReady();
    await Directory(_outDir).create(recursive: true);
    await _makeFixture();
  });

  VideoJob job(
    String name,
    VideoCodec codec, {
    bool tagged = true,
    ContainerFormat container = ContainerFormat.mkv,
    String customArgs = '',
    SubtitleSettingsDto? subtitles,
  }) =>
      VideoJob(
        id: const Uuid().v4(),
        inputPath: _fixture,
        outputPath: '$_outDir/$name',
        processingPipeline: const ProcessingPipeline(
          deinterlace: QTGMCParameters(enabled: false),
        ),
        encodingSettings: EncodingSettings(
          codec: codec,
          container: container,
          audioMode: AudioMode.none,
          customFfmpegArgs: customArgs,
        ),
        subtitleSettings: subtitles,
        totalFrames: _frames,
        inputFrameRate: 24,
        inputWidth: _width,
        inputHeight: _height,
        inputPixelFormat: 'yuv420p10le',
        inputColorMatrix: tagged ? 'bt2020nc' : null,
        inputColorPrimaries: tagged ? 'bt2020' : null,
        inputColorTransfer: tagged ? 'smpte2084' : null,
        inputColorRange: tagged ? 'tv' : null,
      );

  test('fixture carries HDR10 metadata (otherwise nothing here is exercised)',
      () async {
    final types = (await _sideData(_fixture)).map((d) => d['side_data_type']);
    expect(types, contains('Mastering display metadata'));
    expect(types, contains('Content light level metadata'));
  });

  test('H.265 keeps the mastering display and light levels', () async {
    final j = job('hdr10_x265.mkv', VideoCodec.h265);
    final result = await WorkerHarness.runJob(j.toJson(), label: 'hdr10 x265');
    expect(result.success, isTrue, reason: '${result.error}\n${result.logs.join('\n')}');

    final tags = await WorkerHarness.firstStream(j.outputPath, selector: 'v:0', entries: [
      'pix_fmt', 'color_space', 'color_primaries', 'color_transfer',
    ]);
    expect(tags!['color_transfer'], 'smpte2084');
    expect(tags['color_primaries'], 'bt2020');
    expect(tags['pix_fmt'], 'yuv420p10le');

    _expectFixtureMetadata(await _sideData(j.outputPath), 'x265');
    _expectFixtureMetadata(await _containerSideData(j.outputPath), 'x265 container');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('AV1 (SVT-AV1) keeps the mastering display and light levels', () async {
    if (!await WorkerHarness.hasEncoder('libsvtav1')) {
      markTestSkipped('this FFmpeg has no libsvtav1 (macOS x64)');
      return;
    }
    final j = job('hdr10_av1.mkv', VideoCodec.av1);
    final result = await WorkerHarness.runJob(j.toJson(), label: 'hdr10 av1');
    expect(result.success, isTrue, reason: '${result.error}\n${result.logs.join('\n')}');

    final tags = await WorkerHarness.firstStream(j.outputPath, selector: 'v:0', entries: [
      'codec_name', 'pix_fmt', 'color_primaries', 'color_transfer',
    ]);
    expect(tags!['codec_name'], 'av1');
    expect(tags['color_transfer'], 'smpte2084');
    expect(tags['color_primaries'], 'bt2020');
    expect(tags['pix_fmt'], 'yuv420p10le');

    _expectFixtureMetadata(await _sideData(j.outputPath), 'av1');
    _expectFixtureMetadata(await _containerSideData(j.outputPath), 'av1 container');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('H.264 (x264) keeps the tags and the metadata too', () async {
    final j = job('hdr10_x264.mkv', VideoCodec.h264);
    final result = await WorkerHarness.runJob(j.toJson(), label: 'hdr10 x264');
    expect(result.success, isTrue, reason: '${result.error}\n${result.logs.join('\n')}');
    final tags = await WorkerHarness.firstStream(j.outputPath,
        selector: 'v:0', entries: ['color_transfer']);
    expect(tags!['color_transfer'], 'smpte2084');
    _expectFixtureMetadata(await _sideData(j.outputPath), 'x264');
  }, timeout: const Timeout(Duration(minutes: 5)));

  // VideoToolbox writes nothing in the stream, so the container's copy is all
  // there is (task #198, docs/reports/task-198-hdr10-static-metadata).
  group('H.265 (VideoToolbox)', () {
    late final bool available;
    setUpAll(() async => available = await _videotoolboxWorks());

    Future<String> encode(VideoJob j, String label, {Map<String, String> env = const {}}) async {
      final result = await WorkerHarness.runJob(j.toJson(), label: label, extraEnv: env);
      expect(result.success, isTrue, reason: '${result.error}\n${result.logs.join('\n')}');
      return j.outputPath;
    }

    for (final container in [ContainerFormat.mkv, ContainerFormat.mp4, ContainerFormat.mov]) {
      final ext = container.value;
      test('$ext: keeps the metadata, and nothing else changes', () async {
        if (!available) {
          markTestSkipped('no working hevc_videotoolbox here');
          return;
        }
        final out = await encode(
            job('hdr10_vt.$ext', VideoCodec.h265Videotoolbox, container: container), 'hdr10 vt $ext');
        _expectFixtureMetadata(await _containerSideData(out), 'videotoolbox $ext');
        final tags = await WorkerHarness.firstStream(out,
            selector: 'v:0', entries: ['pix_fmt', 'color_transfer']);
        expect((tags!['pix_fmt'], tags['color_transfer']), ('yuv420p10le', 'smpte2084'));

        // The same job without the metadata: naming one of its options in the
        // custom arguments (here as an inert tag) makes the worker leave the
        // source's out.
        final plain = await encode(
            job('hdr10_vt_plain.$ext', VideoCodec.h265Videotoolbox,
                container: container, customArgs: '-metadata vbtest=max-cll'),
            'hdr10 vt plain $ext');
        expect((await _sideData(plain)).where(_isHdr10), isEmpty, reason: 'the control');
        expect(await _packets(out), await _packets(plain));
        final frames = await _decodedFrames(out);
        expect(frames, hasLength(_frames));
        expect(frames, await _decodedFrames(plain));
      }, timeout: const Timeout(Duration(minutes: 5)));

      test('$ext: the metadata survives the subtitle mux', () async {
        if (!available) {
          markTestSkipped('no working hevc_videotoolbox here');
          return;
        }
        final srt = File('$_outDir/transcript_$ext.srt')
          ..writeAsStringSync('1\n00:00:00,100 --> 00:00:00,800\nHello\n');
        final out = await encode(
            job('hdr10_vt_subs.$ext', VideoCodec.h265Videotoolbox,
                container: container,
                subtitles: const SubtitleSettingsDto(enabled: true, output: 'embed', language: 'en')),
            'hdr10 vt subs $ext',
            env: {'VAPOURBOX_TEST_TRANSCRIPT': srt.path});
        expect(await WorkerHarness.firstStream(out, selector: 's:0', entries: ['codec_name']), isNotNull,
            reason: 'the mux must have run');
        _expectFixtureMetadata(await _containerSideData(out), 'after the mux, $ext');
      }, timeout: const Timeout(Duration(minutes: 5)));
    }

    test('an SDR job gets none', () async {
      if (!available) {
        markTestSkipped('no working hevc_videotoolbox here');
        return;
      }
      // The picture's tags decide, whatever side data the file carries.
      final sdr = job('sdr_vt.mp4', VideoCodec.h265Videotoolbox, container: ContainerFormat.mp4)
          .copyWith(inputColorMatrix: 'bt709', inputColorPrimaries: 'bt709', inputColorTransfer: 'bt709');
      final out = await encode(sdr, 'sdr vt');
      expect((await _sideData(out)).where(_isHdr10), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  test('the preview is tone-mapped, and matches the app\'s "before" frame',
      () async {
    const frame = 5;
    final preview = await WorkerHarness.runPreview(
        job('unused.mkv', VideoCodec.h265).toJson(), frame: frame);
    expect(preview.png, isNotNull, reason: '${preview.error}\n${preview.logs}');
    final after = await WorkerHarness.imageToRgb24(preview.png!, label: 'hdr_after');

    // The control: the same preview without the tags is what every HDR
    // source looked like before — PQ read as SDR, grey and desaturated.
    // The worker fills a job's missing tags from the source model (task #50),
    // so the control sends a model with them cleared too.
    final model = (await WorkerHarness.sourceModel(_fixture)).toJson();
    final untagged = jsonDecode(jsonEncode(model)) as Map<String, dynamic>;
    for (final k in ['colorMatrix', 'colorPrimaries', 'colorTransfer', 'colorRange']) {
      (untagged['video'] as Map<String, dynamic>)[k] = null;
    }
    final raw = await WorkerHarness.runPreview(
        job('unused.mkv', VideoCodec.h265, tagged: false)
            .copyWith(source: SourceModel.fromJson(untagged))
            .toJson(),
        frame: frame);
    final washed = await WorkerHarness.imageToRgb24(raw.png!, label: 'hdr_raw');

    // The app's "before" frame: PreviewGenerator.getFrameAtIndex's command.
    final beforeJpg = File('$_outDir/before.jpg');
    final r = await Process.run(
      WorkerHarness.ffmpegPath,
      [
        '-y', '-v', 'error',
        '-ss', ((frame - 0.5) / 24).toStringAsFixed(6),
        ...PreviewGenerator.sourceDecodeOptions,
        '-i', _fixture,
        '-frames:v', '1',
        '-vf', HdrDisplay.toneMapFilter(
            matrix: 'bt2020nc', primaries: 'bt2020', transfer: 'smpte2084', range: 'tv')!,
        '-q:v', '2',
        beforeJpg.path,
      ],
      environment: WorkerHarness.ffmpegEnv,
    );
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final before =
        await WorkerHarness.imageToRgb24(await beforeJpg.readAsBytes(), label: 'hdr_before');

    final g = _px(after, _greenBar.x, _greenBar.y);
    final w = _px(washed, _greenBar.x, _greenBar.y);
    final b = _px(before, _greenBar.x, _greenBar.y);
    print('  green bar  after $g  before $b  untone-mapped $w');

    expect(g[1] - g[0], greaterThan(100), reason: 'the green bar should be green: $g');
    expect(w[1] - w[0], lessThan(60),
        reason: 'control: without tags the bar should be the old washed-out grey: $w');
    for (var c = 0; c < 3; c++) {
      expect((g[c] - b[c]).abs(), lessThanOrEqualTo(4),
          reason: 'before $b and after $g differ in channel $c (JPEG matrix?)');
    }
    final diff = WorkerHarness.meanAbsDiff(after, before);
    print('  mean |after - before| = ${diff.toStringAsFixed(2)}');
    expect(diff, lessThan(3.0));
  }, timeout: const Timeout(Duration(minutes: 5)));
}
