import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;
import 'package:uuid/uuid.dart';

import '../models/color_tags.dart';
import '../models/encoding_settings.dart';
import '../models/output_timeline.dart';
import '../models/hdr_display.dart';
import '../models/preview_frame_info.dart';
import '../models/processing_pipeline.dart';
import '../models/source_model.dart';
import '../models/video_job.dart';
import 'field_order_detector.dart';
import 'temp_directory_service.dart';
import 'process_tree.dart';
import 'tool_locator.dart';

/// Service for generating video thumbnails and processed previews.
class PreviewGenerator {
  Process? _thumbnailProcess;
  Process? _previewProcess;

  /// Every preview worker still running, including ones already superseded.
  ///
  /// `_previewProcess` alone is not enough to guarantee cleanup. It is assigned
  /// *after* `await Process.start(...)` returns, so a seek that arrives inside
  /// that window cancels whatever the field held at the time — not the process
  /// currently being spawned — and the next assignment then overwrites the
  /// reference to it. That process is never tracked and never killed. Scrubbing
  /// the timeline cancels a preview on every move, so those strays accumulate,
  /// which is what "a bunch of vspipe and ffmpeg processes" looks like.
  ///
  /// Registering at spawn and discarding on exit closes that window: a process
  /// is reachable for cancellation from the moment it exists.
  final Set<Process> _livePreviews = {};

  /// Input options (before `-i`) for every ffmpeg that shows the user the
  /// source picture: decode the full stored frame, ignoring container cropping
  /// (a QuickTime clean aperture, a Matroska PixelCrop). The worker decodes the
  /// same way (`worker/src/source_decode.rs`), so the "before" frame is the
  /// same picture — same width, same columns — as the processed "after", and
  /// the size ffprobe reports is the size shown. Left at ffmpeg's default, a
  /// 720x576 clean-aperture source would show 702 columns here and 720 there.
  static const sourceDecodeOptions = ['-apply_cropping', 'codec'];

  String? _ffmpegPath;
  String? _workerPath;
  String? _tempDir;

  /// Cached thumbnails for the current video.
  final Map<int, Uint8List> _thumbnailCache = {};

  /// Currently loaded video path.
  String? _currentVideoPath;

  /// The worker's model of the loaded source, written for
  /// `--preview --source`.
  String? _modelPath;

  /// The model [_modelPath] holds, so reselecting a video doesn't rewrite it.
  SourceModel? _modelWritten;

  /// Video duration in seconds.
  double _duration = 0;

  /// Video frame rate.
  double _frameRate = 29.97;

  /// Total frame count.
  int _totalFrames = 0;

  /// Seconds the video's first picture starts after the file's start (its
  /// sound starts first; see [VideoStart]). Every seek of the source adds it.
  double _videoStartOffset = 0;

  /// How seeks reach a frame on an MPEG-TS/PS (issue #169), null for every
  /// other format. See [SeekPlan].
  SeekPlan? _seekPlan;

  /// The source's frame grid (issue #174), null when it has none (packets
  /// without timestamps), which seeks as before. See [SourceGrid].
  SourceGrid? _sourceGrid;

  /// Frames late the decoder stamps each picture of an AVI that stores
  /// decode-order timestamps (issue #173), 0 for every other source. Every
  /// seek of the source adds it.
  int _decoderDelayFrames = 0;

  /// The crop to the chroma grid below a source stored off it (task #97),
  /// null for every other source. See [beforeFrameArgs].
  String? _gridCrop;

  /// Video dimensions and pixel format (for pipe source).
  int _videoWidth = 0;
  int _videoHeight = 0;
  String _pixelFormat = 'yuv420p';

  /// Source colour tags, as ffprobe reports them (null when untagged). The
  /// preview job carries them so the worker converts the "after" frame with
  /// the source's real matrix and range — the "before" frame's ffmpeg reads
  /// them from the file — and, for an HDR source, tone-maps it the same way
  /// as the "before" frame and the timeline (issue #133).
  String? _colorMatrix;
  String? _colorPrimaries;
  String? _colorTransfer;
  String? _colorRange;

  /// Source sample aspect ratio ("16:15"), null for square pixels. Sent with
  /// the preview job so the script fits the frame by the same display aspect
  /// as the encode — without it `{{SOURCE_SAR}}` fell back to 1, and Square
  /// pixel aspect previewed a different frame from the one encoded (#149).
  String? _sar;

  /// The display tone-map for the loaded source, or null for SDR. Applied to
  /// every picture of the source the app draws itself.
  String? get _toneMap => HdrDisplay.toneMapFilter(
        matrix: _colorMatrix,
        primaries: _colorPrimaries,
        transfer: _colorTransfer,
        range: _colorRange,
      );

  /// Fixes a colour tag FFmpeg's scaler can't convert (`reserved`, or a
  /// matrix such as `ycgco`, task #76), or null when every tag is usable. See
  /// [ColorTags.decodeNeutraliser].
  String? get _tagFix => ColorTags.decodeNeutraliser(
        matrix: _colorMatrix,
        primaries: _colorPrimaries,
        transfer: _colorTransfer,
      );

  /// The timeline thumbnail's `scale`, 160 pixels wide (task #86).
  ///
  /// `scale` keeps the source's pixel format, and the HDR tone map starts
  /// with zscale, which refuses a 4:2:0 frame with an odd dimension (zimg
  /// 1027, "image dimensions must be divisible by subsampling factor"). A
  /// 2.40:1 scope source (1920x800, 3840x1600) comes out 160x67 and 720x480
  /// 160x107, so every HDR thumbnail of those was empty. A tone-mapped
  /// thumbnail therefore takes an even height (`-2`); 4:2:2, 4:4:4 and RGB
  /// need it in no direction the width doesn't already cover. (4:1:0 would
  /// need `-4`; no HDR source uses it.) An SDR thumbnail goes straight to the
  /// JPEG encoder, which takes any height, so it keeps `-1`, the nearest
  /// height, and its arguments as they were.
  static String thumbnailScale({required bool toneMapped}) =>
      toneMapped ? 'scale=160:-2' : 'scale=160:-1';

  /// The ffmpeg arguments for one timeline thumbnail at [time] seconds on
  /// the video's own timeline (0 = its first picture). [videoStartOffset] is
  /// added because `-ss` counts from the file's start. [tagFix] precedes
  /// `scale`, which is the step that converts. On an MPEG-TS/PS, [seekPlan]
  /// seeks a GOP early and trims to the moment (issue #169): a plain seek
  /// there decodes from the next keyframe, and past the last one, nothing.
  ///
  /// An AVI that stores decode-order timestamps (issue #173) stamps each
  /// picture [decoderDelayFrames] frames late, so the seek adds them (at
  /// [frameRate]); near its start such a file cannot seek at all, so the
  /// thumbnail decodes from the start and drops pictures by count. A
  /// thumbnail at the very start never seeks.
  ///
  /// The scale is [thumbnailScale]: an HDR thumbnail ([toneMap] given) is
  /// scaled to an even height, or the tone map's zscale refuses it.
  static List<String> thumbnailArgs({
    required String videoPath,
    required double time,
    double videoStartOffset = 0,
    String? toneMap,
    String? tagFix,
    SeekPlan? seekPlan,
    SourceGrid? grid,
    double frameRate = 0,
    int decoderDelayFrames = 0,
    required String outputPath,
  }) {
    // On the source's grid (issue #174), the thumbnail is the frame shown at
    // [time]: the same picture the Original shows for that frame.
    final onGrid = grid != null && grid.isValid
        ? grid.startAt((time * grid.fps).round(), videoStartOffset, seekPlan)
        : null;
    final target = time + videoStartOffset;
    final delayed = seekPlan == null && decoderDelayFrames > 0 && frameRate > 0;
    final ({List<String> input, String? trim})? planned;
    if (onGrid != null) {
      planned = null;
    } else if (seekPlan != null) {
      planned = SeekPlan.seekArgs(target, seekPlan);
    } else if (target <= 0) {
      planned = (input: const <String>[], trim: null);
    } else if (delayed) {
      final t = target + decoderDelayFrames / frameRate;
      planned = t < SeekPlan.countSeekBelow
          ? (input: const <String>[], trim: 'trim=start_frame=${(time * frameRate).round()}')
          : (input: ['-ss', SeekPlan.formatSeek(t)], trim: null);
    } else {
      planned = null;
    }
    return [
      '-y',
      ...?onGrid?.input,
      ...?planned?.input,
      if (planned == null && onGrid == null) ...['-ss', target.toStringAsFixed(3)],
      ...sourceDecodeOptions,
      '-i', videoPath,
      '-vframes', '1',
      // Scaled first: tone-mapping a 4K frame in float costs far more
      // than the 160-pixel thumbnail it ends up as.
      '-vf', [
        if (tagFix != null) tagFix,
        ...?onGrid?.filters,
        if (planned?.trim != null) planned!.trim!,
        thumbnailScale(toneMapped: toneMap != null),
        if (toneMap != null) toneMap,
      ].join(','),
      '-q:v', '5',
      outputPath,
    ];
  }

  /// Log messages from preview generation (stderr output).
  final List<String> _previewLog = [];

  /// Last error message from preview generation.
  String? _lastError;

  /// What the last successful processed preview showed, as the worker
  /// reported it. Null until one has rendered, or after one failed.
  PreviewFrameInfo? _lastFrameInfo;

  double get duration => _duration;
  double get frameRate => _frameRate;
  int get totalFrames => _totalFrames;
  double get videoStartOffset => _videoStartOffset;
  SeekPlan? get seekPlan => _seekPlan;
  SourceGrid? get sourceGrid => _sourceGrid;
  int get decoderDelayFrames => _decoderDelayFrames;

  /// Get all preview log messages.
  List<String> get previewLog => List.unmodifiable(_previewLog);

  /// Get the last error message.
  String? get lastError => _lastError;

  /// See [_lastFrameInfo].
  PreviewFrameInfo? get lastFrameInfo => _lastFrameInfo;

  /// Clear the preview log.
  void clearLog() {
    _previewLog.clear();
    _lastError = null;
  }

  /// Initialize the preview generator with tool paths.
  Future<void> initialize() async {
    final toolLocator = ToolLocator.instance;
    _ffmpegPath = toolLocator.ffmpegPath;
    _workerPath = toolLocator.workerPath;

    // Create temp directory for thumbnails and previews
    final tempRoot = await TempDirectoryService.instance.resolve();
    _tempDir =
        '${tempRoot.path}/vapourbox_preview_${DateTime.now().millisecondsSinceEpoch}';
    await Directory(_tempDir!).create(recursive: true);
  }

  /// Load a video, described by the worker's [model] of it, and extract
  /// thumbnails for the scrubber.
  Future<List<Uint8List>> loadVideo(String videoPath, SourceModel model,
      {int thumbnailCount = 20}) async {
    if (_ffmpegPath == null) {
      throw Exception('FFmpeg tools not found');
    }

    await selectSource(videoPath, model);

    // Generate thumbnails
    return await _extractThumbnails(videoPath, thumbnailCount);
  }

  /// Make [videoPath], described by [model], the source every later call
  /// reads, without extracting thumbnails.
  Future<void> selectSource(String videoPath, SourceModel model) async {
    _currentVideoPath = videoPath;
    _thumbnailCache.clear();
    await _useModel(model);
  }

  /// Forgets the loaded source (task #85): a selected video with no model
  /// shows nothing rather than the previous video's frames, count and
  /// timeline. The written model file is kept for reuse; nothing reads it
  /// until a source is selected again.
  void unloadSource() {
    _currentVideoPath = null;
    _thumbnailCache.clear();
    _totalFrames = 0;
    _duration = 0;
    _frameRate = 29.97;
    _videoStartOffset = 0;
    _decoderDelayFrames = 0;
    _gridCrop = null;
    _seekPlan = null;
    _sourceGrid = null;
    _videoWidth = 0;
    _videoHeight = 0;
    _pixelFormat = 'yuv420p';
    _colorMatrix = null;
    _colorPrimaries = null;
    _colorTransfer = null;
    _colorRange = null;
    _sar = null;
  }

  /// Load thumbnails for a specific time range of the video.
  ///
  /// Used for zoomed timeline views where we want higher density thumbnails
  /// for a portion of the video.
  Future<List<Uint8List>> loadVideoRange({
    required String videoPath,
    required SourceModel model,
    required double startTime,
    required double endTime,
    required int thumbnailCount,
  }) async {
    if (_ffmpegPath == null) {
      throw Exception('FFmpeg tools not found');
    }

    // Ensure video info is loaded
    if (_currentVideoPath != videoPath) {
      _currentVideoPath = videoPath;
      await _useModel(model);
    }

    // Extract thumbnails for the specified range
    return await _extractThumbnailsForRange(
      videoPath,
      startTime,
      endTime,
      thumbnailCount,
    );
  }

  Future<List<Uint8List>> _extractThumbnailsForRange(
    String videoPath,
    double startTime,
    double endTime,
    int count,
  ) async {
    final thumbnails = <Uint8List>[];
    final duration = endTime - startTime;
    final interval = duration / count;

    // Use ffmpeg to extract thumbnails in parallel
    final futures = <Future<Uint8List?>>[];

    for (var i = 0; i < count; i++) {
      final time = startTime + i * interval;
      futures.add(_extractSingleThumbnail(videoPath, time, i));
    }

    final results = await Future.wait(futures);

    for (final result in results) {
      if (result != null) {
        thumbnails.add(result);
      }
    }

    return thumbnails;
  }

  /// The ffmpeg arguments that write source frame [frameIndex] (the "before"
  /// picture) to [outputPath].
  ///
  /// Frame-accurate: seeks to the midpoint of the interval *before* the target
  /// frame ((index - 0.5)/fps) so the first decoded frame (PTS >= seek time) is
  /// exactly `frameIndex`. This matches the worker's preview seek
  /// (`source_decode::seek_time`), so the before/after comparison always shows
  /// the same source frame. Like it, frame 0 does not seek at all (a seek on
  /// an MPEG-TS drops an open GOP's leading pictures), and every other seek
  /// adds [videoStartOffset]: frame N counts from the video's first picture,
  /// while `-ss` counts from the file's start, which is the sound's on a
  /// broadcast capture (see [VideoStart]). An image
  /// output is written with passthrough timing, so unlike the worker's
  /// `rawvideo` decoders it needs no PTS reset after the seek (issue #157).
  ///
  /// On an MPEG-TS/PS, [seekPlan] seeks a GOP early with `-copyts` and drops
  /// to the frame with an absolute `trim` (issue #169): a plain seek there
  /// starts at the next keyframe. Twin of the worker's
  /// `source_decode::decoder_seek`; null leaves the arguments as they were.
  ///
  /// With a [grid] (issue #174, the worker's `source_decode::decode_start`),
  /// the decode copies timestamps, starts [SourceGrid.lookbackSlots] early
  /// and keeps slot [frameIndex] of the grid: a frame inside a run of null
  /// frames or a pulldown repeat is the stored frame before it, exactly as
  /// the encode and the preview decode it. It replaces the plain seek.
  ///
  /// [tagFix] goes first in the one `-vf`: the JPEG/PNG encode converts the
  /// pixel format, which fails on a tag the scaler can't convert (`reserved`,
  /// or a matrix such as `ycgco` or `bt2020c`). The trim follows it,
  /// ahead of the tone map, so dropped frames are never tone-mapped.
  ///
  /// `integration_seek_alignment_test.dart` and
  /// `integration_reserved_colour_tags_test.dart` run exactly these arguments
  /// (with a PNG [outputPath]), so keep every decode option here rather than at
  /// the call site.
  static List<String> beforeFrameArgs({
    required String videoPath,
    required int frameIndex,
    required double frameRate,
    double videoStartOffset = 0,
    String? toneMap,
    String? tagFix,
    SeekPlan? seekPlan,
    SourceGrid? grid,
    int decoderDelayFrames = 0,
    String? gridCrop,
    required String outputPath,
  }) {
    final frame = frameIndex < 0 ? 0 : frameIndex;
    final offset = videoStartOffset > 0 ? videoStartOffset : 0.0;
    // On the source's grid (issue #174) the grid decides; otherwise the seek
    // of #157/#169/#173.
    final onGrid = grid != null && grid.isValid
        ? grid.startAt(frame, offset, seekPlan)
        : null;
    final seek = onGrid != null
        ? null
        : SeekPlan.frameSeekArgs(
            frame: frame,
            frameRate: frameRate,
            videoStartOffset: videoStartOffset,
            decoderDelayFrames: decoderDelayFrames,
            plan: seekPlan,
          );
    final vf = [
      if (tagFix != null) tagFix,
      ...?onGrid?.filters,
      if (seek?.trim != null) seek!.trim!,
      // A source stored off its chroma grid (task #97, `gridCrop` from
      // [SourceModel.gridCropBelow]) is cropped to the grid below for the
      // tone map, whose zscale refuses it (zimg 1027). It then matches the
      // worker's preview (which tone-maps the padded frame) everywhere but
      // its last line. SDR needs no crop and keeps its arguments.
      if (toneMap != null && gridCrop != null) gridCrop,
      if (toneMap != null) toneMap,
    ];
    return [
      '-y',
      ...?onGrid?.input,
      ...?seek?.input,
      ...sourceDecodeOptions,
      '-i', videoPath,
      '-frames:v', '1',
      if (vf.isNotEmpty) ...['-vf', vf.join(',')],
      '-q:v', '2',
      outputPath,
    ];
  }

  /// Get the unprocessed source frame at an exact frame index — see
  /// [beforeFrameArgs].
  Future<Uint8List?> getFrameAtIndex(int frameIndex) async {
    if (_currentVideoPath == null || _ffmpegPath == null) return null;

    final frame = frameIndex < 0 ? 0 : frameIndex;

    // Check cache
    if (_thumbnailCache.containsKey(frame)) {
      return _thumbnailCache[frame];
    }

    // Extract frame
    final outputPath = '$_tempDir/frame_$frame.jpg';

    try {
      final result = await Process.run(
        _ffmpegPath!,
        beforeFrameArgs(
          videoPath: _currentVideoPath!,
          frameIndex: frame,
          frameRate: _frameRate,
          videoStartOffset: _videoStartOffset,
          toneMap: _toneMap,
          tagFix: _tagFix,
          seekPlan: _seekPlan,
          grid: _sourceGrid,
          decoderDelayFrames: _decoderDelayFrames,
          gridCrop: _gridCrop,
          outputPath: outputPath,
        ),
      );

      if (result.exitCode == 0 && await File(outputPath).exists()) {
        final bytes = await File(outputPath).readAsBytes();
        _thumbnailCache[frame] = bytes;
        return bytes;
      }
    } catch (e) {
      // Ignore errors
    }

    return null;
  }

  /// The job a preview of the loaded video runs, shared by the preview and
  /// [outputTimeline] so both describe the same pipeline.
  VideoJob _previewJob({
    required ProcessingPipeline pipeline,
    required FieldOrder fieldOrder,
    required EncodingSettings encodingSettings,
    int? startFrame,
    int? endFrame,
    String? pitchFactorsPath,
  }) {
    // Set TFF based on field order for QTGMC
    final tff = fieldOrder == FieldOrder.topFieldFirst;
    final deinterlaceWithTff = pipeline.deinterlace.copyWith(tff: tff);
    final pipelineWithTff = pipeline.copyWith(deinterlace: deinterlaceWithTff);

    // Create a job config for the worker
    return VideoJob(
      id: const Uuid().v4(),
      inputPath: _currentVideoPath!,
      outputPath: '$_tempDir/preview_output.avi', // Not used in preview mode
      qtgmcParameters: deinterlaceWithTff,
      processingPipeline: pipelineWithTff,
      encodingSettings: encodingSettings,
      detectedFieldOrder: fieldOrder,
      inputFrameRate: _frameRate,
      totalFrames: _totalFrames,
      inputWidth: _videoWidth,
      inputHeight: _videoHeight,
      inputPixelFormat: _pixelFormat,
      inputColorMatrix: _colorMatrix,
      inputColorPrimaries: _colorPrimaries,
      inputColorTransfer: _colorTransfer,
      inputColorRange: _colorRange,
      inputSar: _sar,
      // Not a trim: the worker's preview only uses it as the point the
      // encode's retime and decimation start from, so a generated frame is
      // previewed at the moment the encode makes it, and a decimated one
      // is the frame the encode keeps (task #46).
      startFrame: startFrame,
      // Not a trim either: where the encode's picture ends, so a
      // decimation (IVTC, Soft Telecine) cuts its last cycle where the
      // encode's is cut (task #46). Without it the worker takes the end
      // of the source (`totalFrames`).
      endFrame: endFrame,
      // The selected video's factor file for Stabilize's "From File" pitch
      // mode, so the preview corrects with the same factors as the encode.
      pitchFactorsPath: pitchFactorsPath,
    );
  }

  /// The output timeline the frame step controls move through (task #146),
  /// from the worker's `--output-timeline`: the pipeline's frame-rate change
  /// from [startFrame] over the whole source. Null when there is no video or
  /// the worker can't say (an older worker), which reads as source frames.
  Future<OutputTimeline?> outputTimeline({
    required ProcessingPipeline pipeline,
    required FieldOrder fieldOrder,
    required EncodingSettings encodingSettings,
    int? startFrame,
    int? endFrame,
  }) async {
    if (_currentVideoPath == null || _workerPath == null || _totalFrames <= 0) {
      return null;
    }
    final configPath =
        '$_tempDir/timeline_config_${DateTime.now().microsecondsSinceEpoch}.json';
    try {
      final job = _previewJob(
        pipeline: pipeline,
        fieldOrder: fieldOrder,
        encodingSettings: encodingSettings,
        startFrame: startFrame,
        endFrame: endFrame,
      );
      await File(configPath).writeAsString(jsonEncode(job.toJson()));
      final result = await Process.run(
        _workerPath!,
        [
          '--config', configPath,
          '--output-timeline',
          if (_modelPath != null) ...['--source', _modelPath!],
        ],
        environment: ToolLocator.instance.workerEnvironment,
        workingDirectory: path.dirname(_workerPath!),
      );
      if (result.exitCode != 0) {
        _previewLog.add('[output timeline] worker exited with ${result.exitCode}: '
            '${result.stdout}'.trim());
        return null;
      }
      final line = (result.stdout as String)
          .split('\n')
          .lastWhere((l) => l.trim().startsWith('{'), orElse: () => '');
      if (line.isEmpty) return null;
      return OutputTimeline.fromJson(jsonDecode(line) as Map<String, dynamic>);
    } catch (e) {
      _previewLog.add('[output timeline] $e');
      return null;
    } finally {
      try {
        await File(configPath).delete();
      } catch (_) {}
    }
  }

  /// Generate a processed preview frame at the specified time.
  ///
  /// This runs the full processing pipeline via the worker and returns
  /// the processed frame. Uses the same code path as actual video processing
  /// to ensure preview matches the final output.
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
    if (_currentVideoPath == null || _workerPath == null) {
      return null;
    }

    // Dimensions come from the ffprobe pass in loadVideo(). If they aren't
    // populated yet (probe still running — e.g. a slow first-run Gatekeeper
    // assessment of freshly-downloaded ffprobe — or the probe failed), skip
    // rather than spawning the worker with a 0x0 job, which fails with a
    // misleading "Invalid video dimensions" error. The preview is requested
    // again once the video is probed, so this self-heals.
    if (_videoWidth <= 0 || _videoHeight <= 0) {
      return null;
    }

    // Cancel any existing preview generation
    await cancelPreviewGeneration();

    if (cancelToken?.isCancelled ?? false) return null;

    // `frameNumber` is the SOURCE frame index, passed straight to the worker
    // (no time round-trip). The worker decodes a window centred on it and emits
    // the exact output frame it maps to — see generate_preview in the worker.
    final frame = frameNumber < 0 ? 0 : frameNumber;
    final configPath = '$_tempDir/preview_config_${DateTime.now().millisecondsSinceEpoch}.json';
    Process? process;

    try {
      final job = _previewJob(
        pipeline: pipeline,
        fieldOrder: fieldOrder,
        encodingSettings: encodingSettings,
        startFrame: startFrame,
        endFrame: endFrame,
        pitchFactorsPath: pitchFactorsPath,
      );

      // Write job config to file
      final configJson = jsonEncode(job.toJson());
      await File(configPath).writeAsString(configJson);

      if (cancelToken?.isCancelled ?? false) return null;

      // Clear log for this preview generation
      _previewLog.clear();
      _lastError = null;
      _lastFrameInfo = null;
      _previewLog.add('[${DateTime.now().toIso8601String()}] Starting preview generation for frame $frame');

      // Run worker in preview mode
      // Use local variable to avoid race conditions when another preview request cancels this one
      // Set workingDirectory to the worker's parent directory so relative deps paths resolve correctly
      process = await Process.start(
        _workerPath!,
        [
          '--config', configPath,
          '--preview',
          // On the output timeline when the pipeline changes the frame
          // rate (task #146): the worker works out the source frame.
          if (outputFrame != null) ...['--output-frame', outputFrame.toString()]
          else ...['--frame', frame.toString()],
          if (_modelPath != null) ...['--source', _modelPath!],
        ],
        environment: ToolLocator.instance.workerEnvironment,
        workingDirectory: path.dirname(_workerPath!),
      );
      _previewProcess = process;
      _livePreviews.add(process);

      if (cancelToken?.isCancelled ?? false) {
        // Whole tree: killing the worker alone strands vspipe/ffmpeg.
        await ProcessTree.killTree(process);
        _previewProcess = null;
        _livePreviews.remove(process);
        await ProcessTree.waitForExit(process);
        return null;
      }

      // Collect PNG output from stdout and capture stderr for logging
      final pngBytes = <int>[];
      final stderrBuffer = StringBuffer();

      // Listen to stderr asynchronously (use local variable to avoid race conditions)
      final stderrFuture = process.stderr
          .transform(utf8.decoder)
          .forEach((data) {
        stderrBuffer.write(data);
        // Add each line to the log
        for (final line in data.split('\n')) {
          if (line.trim().isNotEmpty) {
            _previewLog.add(line);
          }
        }
      });

      await for (final chunk in process.stdout) {
        if (cancelToken?.isCancelled ?? false) {
          // Whole group: killing the worker alone strands vspipe/ffmpeg.
          await ProcessTree.killTree(process);
          _previewProcess = null;
          _livePreviews.remove(process);
          await ProcessTree.waitForExit(process);
          return null;
        }
        pngBytes.addAll(chunk);
      }

      // Wait for stderr to finish
      await stderrFuture;

      // Wait for process to complete (use local variable to avoid race conditions)
      final exitCode = await process.exitCode;
      if (_previewProcess == process) {
        _previewProcess = null;
        _livePreviews.remove(process);
      }

      // Log the result
      _previewLog.add('[${DateTime.now().toIso8601String()}] Process exited with code $exitCode, output size: ${pngBytes.length} bytes');

      // Clean up config file
      await File(configPath).delete().catchError((_) => File(configPath));

      if (cancelToken?.isCancelled ?? false) return null;

      if (exitCode == 0 && pngBytes.isNotEmpty) {
        _lastFrameInfo = PreviewFrameInfo.parse(stderrBuffer.toString());
        return Uint8List.fromList(pngBytes);
      } else if (exitCode != 0) {
        _lastError = 'Preview generation failed (exit code $exitCode)';
        final said = previewErrorText(stderrBuffer.toString());
        if (said.isNotEmpty) {
          _lastError = '$_lastError:\n$said';
        }
      }
    } catch (e) {
      _lastError = 'Preview generation error: $e';
      _previewLog.add('[ERROR] $e');
    } finally {
      if (_previewProcess == process) {
        _previewProcess = null;
        _livePreviews.remove(process);
      }
      // Clean up config file on error
      try {
        await File(configPath).delete();
      } catch (_) {}
    }

    return null;
  }

  /// Cancel any ongoing preview generation.
  ///
  /// Seeking the scrubber cancels the in-flight preview on every move, so this
  /// runs far more often than a job cancel does — and anything it fails to clean
  /// up accumulates. Killing the worker's pid alone left `vspipe` and `ffmpeg`
  /// running: preview mode installs no signal handler (it returns before ctrlc
  /// is set up in `worker/src/main.rs`), so SIGTERM kills the worker outright
  /// without unwinding, and `generate_preview` holds its children in locals that
  /// `PipelineExecutor::terminate()` never sees. Nothing killed them
  /// deliberately; they just tended to die on EPIPE once their pipes closed,
  /// which does not happen while they are blocked reading a slow source.
  ///
  /// Signal the whole process group instead, and wait for the worker to actually
  /// go — a fire-and-forget kill cannot tell a clean shutdown from a stray.
  /// Signals every live preview and returns as soon as they have been told to
  /// stop — it does NOT wait for them to exit.
  ///
  /// A seek calls this before starting the next preview, so blocking here would
  /// add the full shutdown grace to every scrubber movement and make seeking
  /// feel broken. Signalling is immediate and ordered; reaping is not, so it
  /// runs unawaited. Use [awaitPreviewShutdown] when the wait actually matters.
  Future<void> cancelPreviewGeneration() async {
    final doomed = <Process>{
      ..._livePreviews,
      if (_previewProcess != null) _previewProcess!,
      if (_thumbnailProcess != null) _thumbnailProcess!,
    };
    _livePreviews.clear();
    _previewProcess = null;
    _thumbnailProcess = null;

    for (final p in doomed) {
      // The whole group: signalling the worker alone strands vspipe/ffmpeg,
      // and preview mode has no handler that would clean up after itself.
      await ProcessTree.killTree(p);
      // Reap in the background so a slow shutdown cannot stall the next seek.
      unawaited(ProcessTree.waitForExit(p));
    }
  }

  /// Cancel and wait for everything to actually be gone.
  ///
  /// For shutdown, where leaving strays behind is worse than a brief pause.
  Future<void> awaitPreviewShutdown() async {
    final doomed = <Process>{
      ..._livePreviews,
      if (_previewProcess != null) _previewProcess!,
      if (_thumbnailProcess != null) _thumbnailProcess!,
    };
    await cancelPreviewGeneration();
    await Future.wait(doomed.map(ProcessTree.waitForExit));
  }

  /// Clean up resources.
  Future<void> dispose() async {
    // Shutdown is the one place the wait is worth it: strays outlive the app.
    await awaitPreviewShutdown();
    _thumbnailCache.clear();

    // Clean up temp directory
    if (_tempDir != null) {
      try {
        await Directory(_tempDir!).delete(recursive: true);
      } catch (e) {
        // Ignore cleanup errors
      }
    }
  }

  /// Takes every fact about the loaded source from the worker's [model]
  /// (`--probe-source`, task #50), and writes it where `--preview --source`
  /// reads it, so a preview probes nothing.
  Future<void> _useModel(SourceModel model) async {
    _frameRate = model.frameRate > 0 ? model.frameRate : 29.97;
    _videoStartOffset = model.videoStartOffset;
    _decoderDelayFrames = model.decoderDelayFrames;
    _gridCrop = model.gridCropBelow;
    _seekPlan = model.seekPlan;
    _sourceGrid = model.sourceGrid;
    _totalFrames = model.frameCount;
    // The timeline is the video's: with the sound starting first, the
    // file's duration includes time before the first picture.
    _duration = model.duration;
    _videoWidth = model.width;
    _videoHeight = model.height;
    _pixelFormat = model.pixelFormat ?? 'yuv420p';
    _colorMatrix = model.colorMatrix;
    _colorPrimaries = model.colorPrimaries;
    _colorTransfer = model.colorTransfer;
    _colorRange = model.colorRange;
    _sar = model.sar;
    final dir = _tempDir;
    if (dir != null && !identical(model, _modelWritten)) {
      final previous = _modelPath;
      final file = File('$dir/source_model_${DateTime.now().microsecondsSinceEpoch}.json');
      await model.writeTo(file);
      _modelPath = file.path;
      _modelWritten = model;
      // A preview already started has read it; a late one that misses it
      // probes the source itself (`resolve_source`).
      if (previous != null) {
        try {
          await File(previous).delete();
        } catch (_) {}
      }
    }
  }

  Future<List<Uint8List>> _extractThumbnails(String videoPath, int count) async {
    final thumbnails = <Uint8List>[];
    final interval = _duration / count;

    // Use ffmpeg to extract thumbnails in parallel batches
    final futures = <Future<Uint8List?>>[];

    for (var i = 0; i < count; i++) {
      final time = i * interval;
      futures.add(_extractSingleThumbnail(videoPath, time, i));
    }

    final results = await Future.wait(futures);

    for (final result in results) {
      if (result != null) {
        thumbnails.add(result);
      }
    }

    return thumbnails;
  }

  Future<Uint8List?> _extractSingleThumbnail(String videoPath, double time, int index) async {
    final outputPath = '$_tempDir/thumb_$index.jpg';

    try {
      final result = await Process.run(
        _ffmpegPath!,
        thumbnailArgs(
          videoPath: videoPath,
          time: time,
          videoStartOffset: _videoStartOffset,
          frameRate: _frameRate,
          toneMap: _toneMap,
          tagFix: _tagFix,
          seekPlan: _seekPlan,
          grid: _sourceGrid,
          decoderDelayFrames: _decoderDelayFrames,
          outputPath: outputPath,
        ),
      );

      if (result.exitCode == 0 && await File(outputPath).exists()) {
        return await File(outputPath).readAsBytes();
      }
    } catch (e) {
      // Ignore errors
    }

    return null;
  }

}

/// Token for cancelling preview generation.
class CancelToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
  }
}

/// The worker's stderr for a failed preview's error, without the vspipe
/// lines it echoes as they arrive (`vspipe: +<ms> ms …`, task #122): the
/// worker's own error already quotes what of them matters. They stay in the
/// preview log.
String previewErrorText(String stderr) => stderr
    .split('\n')
    .where((l) => !l.startsWith(vspipeEchoPrefix))
    .join('\n')
    .trim();

/// Twin of the worker's `VSPIPE_ECHO_PREFIX` (`pipeline_executor.rs`).
const vspipeEchoPrefix = 'vspipe: +';
