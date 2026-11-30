// Task #146: the frame step controls move one OUTPUT frame at a time when a
// pass changes the frame rate, the readout shows the source position
// (fractional between frames) and the output frame, and the preview asks the
// worker by output frame. Without a rate change nothing changes.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/encoding_settings.dart';
import 'package:vapourbox/models/output_timeline.dart';
import 'package:vapourbox/models/preview_frame_info.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/models/source_model.dart';
import 'package:vapourbox/models/video_job.dart';
import 'package:vapourbox/services/preview_generator.dart';
import 'package:vapourbox/viewmodels/main_viewmodel.dart';
import 'package:vapourbox/views/preview_panel.dart';

SourceModel _model(String path, int frames) => SourceModel.fromJson({
      'schema': SourceModel.schema,
      'identity': {'path': path, 'sizeBytes': 1, 'modifiedMs': 1},
      'formatName': 'mov,mp4',
      'video': {'width': 720, 'height': 576, 'frameRate': 24.0, 'frameCount': frames},
      'audioStreams': [],
    })!;

class _FakePreview extends PreviewGenerator {
  final requests = <({int frame, int? output})>[];
  final sourceFrames = <int>[];
  OutputTimeline? timeline;

  @override
  Future<void> initialize() async {}

  @override
  Future<Uint8List?> getFrameAtIndex(int frameIndex) async {
    sourceFrames.add(frameIndex);
    return Uint8List(1);
  }

  @override
  Future<OutputTimeline?> outputTimeline({
    required ProcessingPipeline pipeline,
    required FieldOrder fieldOrder,
    required EncodingSettings encodingSettings,
    int? startFrame,
    int? endFrame,
  }) async =>
      timeline;

  @override
  Future<Uint8List?> generateProcessedPreview({
    required int frameNumber,
    required ProcessingPipeline pipeline,
    required FieldOrder fieldOrder,
    required EncodingSettings encodingSettings,
    int? outputFrame,
    int? startFrame,
    int? endFrame,
    String? pitchFactorsPath,
    CancelToken? cancelToken,
  }) async {
    requests.add((frame: frameNumber, output: outputFrame));
    return null;
  }

  @override
  Future<void> cancelPreviewGeneration() async {}

  @override
  Future<void> dispose() async {}
}

// 24 -> 60 over a 10-frame source: outputs at 0, 0.4, 0.8, 1.2, ...
const _fiveHalves = OutputTimeline(
    rateNum: 5, rateDen: 2, origin: 0, firstOutput: 0, lastOutput: 24, sourceFrames: 10);
const _identity = OutputTimeline(
    rateNum: 1, rateDen: 1, origin: 0, firstOutput: 0, lastOutput: 9, sourceFrames: 10);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakePreview preview;
  late MainViewModel vm;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preview = _FakePreview();
    await preview.selectSource('/v/a.mp4', _model('/v/a.mp4', 10));
    vm = MainViewModel(previewGenerator: preview);
    vm.debugAddQueueItemForTest('/v/a.mp4',
        width: 720, height: 576, frameCount: 10, frameRate: 24,
        source: _model('/v/a.mp4', 10));
  });

  tearDown(() => vm.dispose());

  test('steps output frames, moving the scrubber only between source frames', () async {
    vm.debugSetOutputTimeline(_fiveHalves);
    expect(vm.stepsOutputFrames, isTrue);
    expect((vm.currentOutputFrame, vm.currentFrameIndex), (0, 0));

    final seen = <(int, int, double)>[];
    for (var i = 0; i < 5; i++) {
      await vm.stepFrame(1);
      seen.add((vm.currentOutputFrame, vm.currentFrameIndex, vm.currentSourcePosition));
    }
    expect(seen.map((s) => (s.$1, s.$2)).toList(),
        [(1, 0), (2, 0), (3, 1), (4, 1), (5, 2)]);
    expect(seen[0].$3, closeTo(0.4, 1e-9));
    expect(seen[2].$3, closeTo(1.2, 1e-9));

    await vm.stepFrame(-1);
    expect((vm.currentOutputFrame, vm.currentFrameIndex), (4, 1));
    await vm.stepFrame(10);
    expect(vm.currentOutputFrame, 14);
  });

  test('home, end and the range follow the output timeline', () async {
    vm.debugSetOutputTimeline(_fiveHalves);
    await vm.goToEnd();
    expect((vm.currentOutputFrame, vm.currentFrameIndex), (24, 9));
    expect(vm.canStepForward, isFalse);
    expect(vm.canStepBack, isTrue);
    await vm.stepFrame(5);
    expect(vm.currentOutputFrame, 24);
    await vm.goToStart();
    expect((vm.currentOutputFrame, vm.currentFrameIndex), (0, 0));
    expect(vm.canStepBack, isFalse);
  });

  test('a scrubber move shows the first output of the new source frame', () async {
    vm.debugSetOutputTimeline(_fiveHalves);
    await vm.stepFrame(2); // output 2, source frame 0
    await vm.seekToFrame(3);
    // Source frame 3 spans 3.0 .. 4.0: outputs 8 (3.2) and 9 (3.6).
    expect(vm.currentOutputFrame, 8);
  });

  test('the preview asks the worker by output frame', () async {
    preview.timeline = _fiveHalves;
    vm.debugSetOutputTimeline(_fiveHalves);
    await vm.stepFrame(1);
    // The preview is debounced.
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(preview.requests, isNotEmpty);
    expect(preview.requests.last, (frame: 0, output: 1));
  });

  test('without a rate change it steps source frames as before', () async {
    preview.timeline = _identity;
    vm.debugSetOutputTimeline(_identity);
    expect(vm.stepsOutputFrames, isFalse);
    await vm.stepFrame(1);
    await vm.stepFrame(1);
    expect((vm.currentOutputFrame, vm.currentFrameIndex), (2, 2));
    expect(previewFrameReadout(vm), 'Frame 2');
    expect(previewFrameTooltip(vm), 'Frame 2 of 0–9');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(preview.requests.last, (frame: 2, output: null));
  });

  test('the readout shows the fractional source frame and the output frame', () async {
    vm.debugSetOutputTimeline(_fiveHalves);
    await vm.stepFrame(1);
    expect(previewFrameReadout(vm), 'Src 0.4  ·  Dest 1');
    await vm.stepFrame(1);
    await vm.stepFrame(1);
    expect(previewFrameReadout(vm), 'Src 1.2  ·  Dest 3');
    // A generated frame says so.
    vm.debugAcceptProcessedPreview(
        null, PreviewFrameInfo.parse('PREVIEW_INFO:frame=1 generated=1 output=3'));
    expect(previewFrameReadout(vm), 'Src 1.2  ·  Dest 3  ·  generated');
    expect(previewFrameTooltip(vm),
        'Source frame 1.2 of 0–9\nOutput frame 3 of 0–24, generated by the frame rate conversion');
  });

  test('no timeline yet: source frames', () async {
    expect(vm.outputTimeline, isNull);
    await vm.stepFrame(1);
    expect((vm.currentOutputFrame, vm.currentFrameIndex), (1, 1));
    expect(previewFrameReadout(vm), 'Frame 1');
  });
}
