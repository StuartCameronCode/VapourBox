import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;

import '../models/dvd_info.dart';
import '../models/dynamic_parameters.dart';
import '../models/gpu_plugin_status.dart';
import '../models/crop_detect_report.dart';
import '../models/filter_registry.dart';
import '../models/native_res_report.dart';
import '../models/noise_halo_report.dart';
import '../models/encoding_settings.dart';
import '../models/output_timeline.dart';
import '../models/parameter_converter.dart';
import '../models/preview_frame_info.dart';
import '../models/progress_info.dart';
import '../models/qtgmc_parameters.dart';
import '../models/queue_item.dart';
import '../models/source_model.dart';
import '../models/late_sound.dart';
import '../models/panel_row.dart';
import '../models/track_selection.dart';
import '../models/processing_pipeline.dart';
import '../models/frame_rate_parameters.dart';
import '../models/unblend_parameters.dart';
import '../models/subtitle_parameters.dart';
import '../models/video_job.dart';
import '../models/processing_preset.dart';
import '../services/coreml_cache_service.dart';
import '../services/disc_detector.dart';
import '../services/encoding_settings_store.dart';
import '../services/dvd_service.dart';
import '../services/field_order_detector.dart';
import '../services/frame_math.dart';
import '../services/image_dimensions.dart';
import '../services/timeline_math.dart';
import '../services/pitch_factor_file.dart';
import '../services/preset_service.dart';
import '../services/preview_generator.dart';
import '../services/temp_directory_service.dart';
import '../services/failure_log_writer.dart';
import '../services/job_runner.dart';
import '../services/stall_timeout_service.dart';
import '../services/sleep_guard.dart';
import '../services/system_shutdown.dart';
import '../services/timestamp_continuity_service.dart';
import '../services/worker_manager.dart';
import '../widgets/comparison_view_mode.dart';
import '../widgets/comparison_zoom_controller.dart';
import 'package:uuid/uuid.dart';
import '../models/timed_preview.dart';
import '../services/theme_service.dart';
import '../services/timed_preview/timed_preview_controller.dart';

/// The display aspect a processed preview is drawn at: its stored size with
/// the aspect the worker reported for it applied, i.e. the shape the encode
/// will have. Null — draw it at its own pixel shape — when there is no image,
/// its size can't be read, or the worker reported nothing (issue #149).
@visibleForTesting
double? processedDisplayAspect(Uint8List? image, PreviewFrameInfo? info) {
  if (image == null || info == null) return null;
  final pixels = encodedImageSize(image);
  if (pixels == null || pixels.isEmpty) return null;
  return info.displayAspectFor(pixels);
}

/// Main view model managing application state.
class MainViewModel extends ChangeNotifier {
  /// Runs jobs. Injectable so the queue state machine can be driven from a
  /// test — see JobRunner for why that matters.
  final JobRunner _workerManager;
  final FieldOrderDetector _fieldOrderDetector;

  /// Scans an MPEG-PS/TS for timestamp resets and joins them (task #21).
  final TimestampContinuityService _continuity;
  final PreviewGenerator _previewGenerator;
  final DvdService _dvdService = DvdService();
  final DiscDetector _discDetector = DiscDetector();
  final SystemShutdown _systemShutdown;

  /// Keeps the computer out of idle sleep while it works unattended
  /// (issue #322); held and released from [notifyListeners].
  final SleepGuard _sleepGuard;

  /// Whether this run has already logged that the guard failed, so a failure
  /// is said once, not on every change.
  bool _sleepGuardWarned = false;

  // Queue state (replaces single-video state)
  final List<QueueItem> _queue = [];
  String? _selectedItemId;
  bool _isQueueProcessing = false;
  int _currentProcessingIndex = -1;

  // Processing state
  ProcessingState _state = ProcessingState.idle;
  ProgressInfo? _currentProgress;
  final List<LogMessage> _logMessages = [];

  // Settings
  QTGMCParameters _qtgmcParams = const QTGMCParameters();
  // Starts from the settings the last session saved (issue #264).
  EncodingSettings _encodingSettings;
  // Remembers the settings for the next launch on every change.
  final void Function(EncodingSettings settings) _saveEncodingSettings;
  // The encode's stall limit (issue #314), read when each job starts.
  final int? Function() _stallTimeoutSecs;
  bool _autoFieldOrder = true;
  FieldOrder _manualFieldOrder = FieldOrder.topFieldFirst;

  // Processing pipeline
  ProcessingPipeline _processingPipeline = const ProcessingPipeline();
  final void Function(ProcessingPipeline pipeline) _prepareAiModels;
  /// Row whose settings are expanded inline in the pass list (a pass or a
  /// section such as Track selection), or null when every row is collapsed.
  /// Starts collapsed, and collapses again whenever a preset or source
  /// auto-configuration rewrites the pipeline, so the list opens as a plain
  /// checklist of what's switched on.
  PanelRow? _expandedRow;
  bool _advancedMode = false;

  // Scan-type auto-configuration of the deinterlace pipeline runs ONCE, for the
  // first file analyzed into an (otherwise empty) queue. Re-running it for every
  // subsequently dropped file would silently overwrite settings the user has
  // already configured for the queue (issue #12). Reset when the queue empties.
  bool _scanTypeAutoApplied = false;

  // Dynamic parameters for UI state (preserves null values for optional params)
  final Map<String, DynamicParameters> _dynamicParams = {};

  // Track whether the last completed job was subtitle-only
  bool _lastJobSubtitleOnly = false;

  /// The queue item the current (or last) run picked up, so the progress
  /// panel names its output rather than whichever video is selected
  /// (task #148). Kept after the run stops; cleared by [reset].
  String? _runItemId;

  /// Whether the current item's job was handed to the worker, and what was
  /// at its output path then (its modified time, or null for nothing), so a
  /// cancel can tell the job's partial output from an older file.
  bool _runJobStarted = false;
  DateTime? _runOutputBefore;

  /// Whether the cancelled job wrote [runOutputPath].
  bool _runOutputExists = false;

  // GPU capabilities probed once at startup via the worker. null = not yet
  // probed; true/false = result. `_openclAvailable` gates the QTGMC OpenCL
  // (NNEDI3CL) warning; `_knlmAvailable` gates the knlmeanscl-denoiser warning
  // (a distinct capability — KNLMeansCL can fail where NNEDI3CL succeeds).
  bool? _openclAvailable;
  bool? _knlmAvailable;
  // Why the KNLMeans noise-reduction method cannot run here (null when it can,
  // or before the probe has answered).
  String? _knlmMethodMessage;

  // Whether each GPU feature (RIFE, AI upscaling) runs here, with the worker's
  // explanation and remedy when it doesn't. Absent = not yet probed.
  final Map<GpuPlugin, GpuPluginStatus> _gpuStatus = {};
  final Set<GpuPlugin> _gpuChecking = {};

  // Descale's Detect: the native resolution found for a video, keyed by the
  // queue item it was measured on, so it never applies to a different one.
  final Future<NativeResReport> Function(VideoJob job) _detectNative;
  ({String itemId, NativeResReport report})? _nativeRes;
  String? _detectingNativeResFor;

  // Crop & Resize's Detect (app 1.7.0), keyed the same way.
  final Future<CropDetectReport> Function(VideoJob job) _detectCrop;
  ({String itemId, CropDetectReport report})? _cropReport;
  String? _detectingCropFor;

  // How noisy each source is and how strongly its edges ring (app 1.7.0),
  // measured in the background after a source is analysed, one source at a
  // time in the order they were added; the result lives on its QueueItem.
  final Future<NoiseHaloReport> Function(VideoJob job) _detectNoiseHalo;
  Future<void> _noiseHaloQueue = Future.value();

  /// Deferred timestamp-reset scans, one at a time (task #55).
  Future<void> _continuityQueue = Future.value();

  /// The queue item whose job is waiting for its reset scan, and the way to
  /// stop waiting (Cancel).
  ({QueueItem item, Completer<void> cancelled})? _continuityWait;

  /// The queue item whose job is waiting for its timestamp check, or null.
  QueueItem? get waitingForContinuity => _continuityWait?.item;

  // Set in dispose() so the async OpenCL probe doesn't notifyListeners() after
  // teardown (the top-level view model normally lives for the app's lifetime).
  bool _disposed = false;

  // Preview generation state (shared across queue items)
  bool _isGeneratingPreview = false;
  CancelToken? _previewCancelToken;
  Timer? _previewDebounceTimer;
  int _previewGeneration = 0;
  // What the worker said it rendered, and for which request (task #146).
  PreviewFrameInfo? _previewFrameInfo;
  ({String itemId, int frame, int? output})? _previewFrameInfoFor;
  // The output timeline the step controls move through (task #146), the key
  // it was asked for (item, pipeline, in/out points), and the output frame
  // the step controls last selected.
  OutputTimeline? _outputTimeline;
  String? _outputTimelineKey;
  String? _outputTimelineItemId;
  ({String itemId, int frame})? _selectedOutput;
  Timer? _zoomDebounceTimer;
  bool _isLoadingZoomedThumbnails = false;

  /// Fit / 1:1 on the before/after preview (issue #8). The zoom itself is
  /// view state held by the comparison; this lets the shortcuts reach it.
  final ComparisonZoomController previewZoom = ComparisonZoomController();

  /// Original / Split / Processed on the before/after preview. Held here, not
  /// in the comparison or on a queue item, so it survives scrubber moves, new
  /// previews and switching videos.
  ComparisonViewMode _previewViewMode = ComparisonViewMode.split;
  ComparisonViewMode get previewViewMode => _previewViewMode;

  void setPreviewViewMode(ComparisonViewMode mode) {
    if (mode == _previewViewMode) return;
    _previewViewMode = mode;
    notifyListeners();
  }

  // Shut down when the queue finishes (issue #123). Armed for one run only:
  // _stopProcessing disarms it, so a run the user cancelled can't leave it
  // armed, invisibly, for the next one.
  bool _shutdownWhenDone = false;
  int? _shutdownSecondsLeft;
  Timer? _shutdownTimer;
  String? _shutdownError;

  // Each video's own log lines, by queue item id, so a failed one can be
  // written beside its output before an unattended shutdown. The shared
  // `_logMessages` interleaves every video and is capped, so it can't say which
  // lines belong to which file.
  final Map<String, List<LogMessage>> _itemLogs = {};
  List<LogMessage>? _currentItemLog;

  /// How long the user has to stop a shutdown once the queue finishes.
  static const shutdownCountdown = Duration(seconds: 60);

  // Subscriptions
  StreamSubscription<ProgressInfo>? _progressSub;
  StreamSubscription<LogMessage>? _logSub;
  StreamSubscription<CompletionResult>? _completionSub;

  /// The Preview button's clip and its player window (task #169).
  final TimedPreviewController timedPreview;

  // Queue getters
  List<QueueItem> get queue => List.unmodifiable(_queue);
  String? get selectedItemId => _selectedItemId;
  QueueItem? get selectedItem =>
      _selectedItemId != null ? _queue.where((q) => q.id == _selectedItemId).firstOrNull : null;
  bool get isQueueProcessing => _isQueueProcessing;
  int get currentProcessingIndex => _currentProcessingIndex;
  /// Count of items that will be processed when Go is clicked.
  /// Includes ready, failed, completed, and cancelled items.
  int get queueReadyCount =>
      _queue.where((q) => q.canProcess || q.canReprocess).length;
  int get queueCompletedCount => _queue.where((q) => q.status == QueueItemStatus.completed).length;

  // Computed getters that delegate to selected item
  String? get inputPath => selectedItem?.inputPath;

  /// Settings' warning for the selected video when the output will play its
  /// sound early because it starts after its picture and can't be padded
  /// there (a compressed copy into AVI; task #162), or null. Advisory only.
  String? get lateSoundWarningText {
    final item = selectedItem;
    final audio = _processingPipeline.audio;
    return lateSoundWarning(
      item?.sourceModel,
      _encodingSettings,
      startFrame: item?.inPointFrame,
      restoredStream: restoredAudioStream,
      startWithPicture: audio.enabled && audio.startWithPicture,
      selection: item?.trackSelection ?? TrackSelection.all,
    );
  }

  /// The file the selected video is decoded from ([QueueItem.decodePath]).
  String? get decodePath => selectedItem?.decodePath;
  String? get outputPath => selectedItem?.outputPath;

  /// The output of the video the current (or last) run worked on: the file
  /// the progress panel shows and reveals (task #148). Falls back to the
  /// selected video's before any run.
  String? get runOutputPath {
    final id = _runItemId;
    if (id != null) {
      final item = _queue.where((q) => q.id == id).firstOrNull;
      if (item != null) return item.outputPath;
    }
    return outputPath;
  }

  /// After a cancel: whether the partial output was left on disk.
  bool get runOutputExists => _runOutputExists;
  VideoInfo? get videoInfo => selectedItem?.videoInfo;
  bool get isExtracting =>
      _queue.any((q) => q.status == QueueItemStatus.extracting);
  /// Whether the selected video's timestamp-reset scan is still running
  /// (task #55): its timeline, seeks and jobs wait for it.
  bool get continuityPending => selectedItem?.continuityPending ?? false;

  /// What the timeline says while [continuityPending].
  String get timestampCheckText {
    final item = selectedItem;
    if (item == null || !item.continuityPending) return '';
    if (item.continuityTask == null) {
      return 'Timestamp check queued \u2014 the timeline opens once it is done';
    }
    return 'Checking timestamps\u2026 ${(item.continuityProgress * 100).round()}% '
        '\u2014 the whole file is read once; the timeline opens when it is done';
  }

  bool get isAnalyzing =>
      selectedItem?.status == QueueItemStatus.analyzing ||
      _queue.any((q) => q.status == QueueItemStatus.analyzing);

  // State getters
  ProcessingState get state => _state;
  ProgressInfo? get currentProgress => _currentProgress;
  List<LogMessage> get logMessages => List.unmodifiable(_logMessages);
  QTGMCParameters get qtgmcParams => _qtgmcParams;
  EncodingSettings get encodingSettings => _encodingSettings;
  bool get autoFieldOrder => _autoFieldOrder;
  FieldOrder get manualFieldOrder => _manualFieldOrder;
  ProcessingPipeline get processingPipeline => _processingPipeline;
  PanelRow? get expandedRow => _expandedRow;

  /// The expanded row's pass, or null when none is expanded or the
  /// expanded row is a section.
  PassType? get selectedPass => switch (_expandedRow) {
        PassRow(:final pass) => pass,
        _ => null,
      };
  bool get advancedMode => _advancedMode;

  /// Whether a usable OpenCL device was detected (gates the QTGMC OpenCL
  /// warning). null while the probe is still running.
  bool? get openclAvailable => _openclAvailable;

  /// Whether the knlmeanscl denoiser is usable here (gates its warning). null
  /// while the probe is still running.
  bool? get knlmAvailable => _knlmAvailable;

  /// Why the KNLMeans noise-reduction method cannot run here — the worker's
  /// wording, the same text it refuses such a job with — or null.
  String? get knlmMethodMessage => _knlmMethodMessage;

  @visibleForTesting
  void debugSetKnlmMethodMessage(String? message) {
    _knlmMethodMessage = message;
    notifyListeners();
  }

  /// Whether a GPU feature runs here, and if not why (gates the panels'
  /// notices). null while the first probe is still running.
  GpuPluginStatus? gpuPluginStatus(GpuPlugin plugin) => _gpuStatus[plugin];

  /// Whether a probe for [plugin] is in flight.
  bool gpuPluginChecking(GpuPlugin plugin) => _gpuChecking.contains(plugin);

  /// Set a probe result directly, for widget tests of the notices.
  @visibleForTesting
  void debugSetGpuPluginStatus(GpuPlugin plugin, GpuPluginStatus? status,
      {bool checking = false}) {
    status == null ? _gpuStatus.remove(plugin) : _gpuStatus[plugin] = status;
    checking ? _gpuChecking.add(plugin) : _gpuChecking.remove(plugin);
    notifyListeners();
  }

  /// Re-run a GPU feature's probe — after the user has installed a driver or
  /// the VC++ runtime the notice told them to. The worker only caches a
  /// positive answer, so this sees the fix without a reboot.
  Future<void> recheckGpuPlugin(GpuPlugin plugin) async {
    if (_gpuChecking.contains(plugin)) return;
    _gpuChecking.add(plugin);
    notifyListeners();
    final status = await WorkerManager.probeGpuPlugin(plugin);
    if (_disposed) return;
    _gpuStatus[plugin] = status;
    _gpuChecking.remove(plugin);
    notifyListeners();
  }

  /// [itemId]'s own log (what its failure log is written from).
  @visibleForTesting
  List<LogMessage> debugItemLog(String itemId) =>
      List.unmodifiable(_itemLogs[itemId] ?? const []);

  /// Put an analysed video in the queue and select it, for widget tests.
  @visibleForTesting
  QueueItem debugAddQueueItemForTest(String path,
      {required int width,
      required int height,
      int frameCount = 14386,
      double frameRate = 23.976,
      String pixelFormat = 'yuv420p',
      SourceModel? source,
      String? sar,
      String? colorMatrix,
      String? colorPrimaries,
      String? colorTransfer,
      String? colorRange}) {
    final item = QueueItem(
      inputPath: path,
      outputPath: '$path.out.mkv',
      sourceModel: source,
      videoInfo: VideoInfo(
        width: width,
        height: height,
        frameRate: frameRate,
        duration: frameCount / frameRate,
        frameCount: frameCount,
        codec: 'h264',
        pixelFormat: pixelFormat,
        hasAudio: false,
        sar: sar,
        colorMatrix: colorMatrix,
        colorPrimaries: colorPrimaries,
        colorTransfer: colorTransfer,
        colorRange: colorRange,
      ),
    );
    _queue.add(item);
    _selectedItemId = item.id;
    notifyListeners();
    return item;
  }

  /// The job a detector (`--detect-native`, `--detect-crop`,
  /// `--detect-noise-halo`) runs on: the source as probed, its trim unless
  /// [trimmed] is false. It always carries the source's raw colour tags: the
  /// worker clears a `reserved` tag before any decode that converts (FFmpeg
  /// refuses it) only if the job says so, and reads the range to scale luma.
  VideoJob _detectorJob(QueueItem item,
      {ProcessingPipeline? pipeline, FieldOrder? fieldOrder, bool trimmed = true}) {
    final info = item.videoInfo;
    return VideoJob(
      inputPath: item.decodePath,
      source: item.sourceModel,
      continuityChecked: item.continuityChecked,
      outputPath: item.outputPath,
      processingPipeline: pipeline,
      encodingSettings: _encodingSettings,
      detectedFieldOrder: fieldOrder,
      totalFrames: info?.frameCount,
      inputFrameRate: info?.frameRate,
      inputWidth: info?.width,
      inputHeight: info?.height,
      inputPixelFormat: info?.pixelFormat,
      inputSar: info?.sar,
      inputColorMatrix: info?.colorMatrix,
      inputColorPrimaries: info?.colorPrimaries,
      inputColorTransfer: info?.colorTransfer,
      inputColorRange: info?.colorRange,
      startFrame: trimmed ? item.inPointFrame : null,
      endFrame: trimmed ? item.outPointFrame : null,
    );
  }

  /// What Detect found for the selected video, or null (not run for it yet).
  NativeResReport? get nativeResReport =>
      _nativeRes != null && _nativeRes!.itemId == _selectedItemId ? _nativeRes!.report : null;

  /// Whether Detect is running for the selected video.
  bool get detectingNativeRes =>
      _detectingNativeResFor != null && _detectingNativeResFor == _selectedItemId;

  /// Find the resolution and kernel the selected video was upscaled from, for
  /// the Descale pass. Analyses the trimmed range if there is one.
  Future<void> detectNativeResolution() async {
    final item = selectedItem;
    if (item == null || _detectingNativeResFor != null) return;
    _detectingNativeResFor = item.id;
    notifyListeners();
    // A detector samples the whole source by seeking: it waits for the reset
    // scan (task #55), then reads whatever the item is decoded from.
    await item.continuityReady;
    final report = await _detectNative(_detectorJob(item));
    if (_disposed) return;
    _nativeRes = (itemId: item.id, report: report);
    _detectingNativeResFor = null;
    notifyListeners();
  }

  /// Put what Detect found into the Descale pass, switching it on.
  void applyNativeResolution() {
    final report = nativeResReport;
    if (report == null || report.error != null || report.height <= 0) return;
    final current = getDynamicParams('descale');
    updateDynamicParams(
      'descale',
      DynamicParameters(
        filterId: 'descale',
        enabled: true,
        values: {...current.values, ...report.descaleValues},
        enabledOptionalParams: current.enabledOptionalParams,
        lastOptionalValues: current.lastOptionalValues,
      ),
    );
  }

  /// What Crop & Resize's Detect found for the selected video, or null.
  CropDetectReport? get cropReport =>
      _cropReport != null && _cropReport!.itemId == _selectedItemId ? _cropReport!.report : null;

  /// Whether Detect is measuring the selected video's edges.
  bool get detectingCrop => _detectingCropFor != null && _detectingCropFor == _selectedItemId;

  /// Measure the black borders, blanking and head-switching band of the
  /// selected video (its trimmed range if there is one). The job carries the
  /// pipeline and field order, because where the crop lands depends on them:
  /// after Rotate / Flip, and on a still-interlaced 4:2:0 picture in fours.
  Future<void> detectCrop() async {
    final item = selectedItem;
    if (item == null || _detectingCropFor != null) return;
    _detectingCropFor = item.id;
    notifyListeners();
    // Waits for the reset scan, as detectNativeResolution does (task #55).
    await item.continuityReady;
    final fieldOrder = _getEffectiveFieldOrder(item);
    final job = _detectorJob(
      item,
      pipeline: _processingPipeline.copyWith(
        deinterlace: _processingPipeline.deinterlace.copyWith(
          tff: fieldOrder == FieldOrder.topFieldFirst,
        ),
      ),
      fieldOrder: fieldOrder,
    );
    final report = await _detectCrop(job);
    if (_disposed) return;
    _cropReport = (itemId: item.id, report: report);
    _detectingCropFor = null;
    notifyListeners();
  }

  /// The Crop sliders' maximum, from the schema, so an applied value is one
  /// the control can show.
  int _cropMax() {
    final def = FilterRegistry.instance.get('crop_resize')?.parameters['cropLeft'];
    return def?.max?.toInt() ?? 480;
  }

  /// Put one of Detect's suggestions into Crop & Resize (and, for
  /// [CropApply.repairBand], Edge Repair), switching the passes on. Only ever
  /// called from the panel's buttons: nothing is applied on its own.
  void applyCropDetection(CropApply mode) {
    final report = cropReport;
    if (report == null || report.error != null || !report.found) return;
    final sides = switch (mode) {
      CropApply.crop => report.crop,
      CropApply.cropWithBars => report.cropWithBars,
      CropApply.repairBand => report.cropWithRepair,
    };
    if (sides == null) return;
    final max = _cropMax();
    int clamp(int v) => v.clamp(0, max);
    final current = getDynamicParams('crop_resize');
    updateDynamicParams(
      'crop_resize',
      DynamicParameters(
        filterId: 'crop_resize',
        enabled: current.enabled || !sides.isZero,
        values: {
          ...current.values,
          'cropEnabled': !sides.isZero,
          'cropLeft': clamp(sides.left),
          'cropRight': clamp(sides.right),
          'cropTop': clamp(sides.top),
          'cropBottom': clamp(sides.bottom),
        },
        enabledOptionalParams: current.enabledOptionalParams,
        lastOptionalValues: current.lastOptionalValues,
      ),
    );
    final repair = report.edgeRepair;
    if (mode == CropApply.repairBand && repair != null) {
      final er = getDynamicParams('edge_repair');
      updateDynamicParams(
        'edge_repair',
        DynamicParameters(
          filterId: 'edge_repair',
          enabled: true,
          values: {
            ...er.values,
            if (repair.left > 0) 'left': repair.left,
            if (repair.right > 0) 'right': repair.right,
            if (repair.top > 0) 'top': repair.top,
            if (repair.bottom > 0) 'bottom': repair.bottom,
          },
          enabledOptionalParams: er.enabledOptionalParams,
          lastOptionalValues: er.lastOptionalValues,
        ),
      );
    }
  }

  bool get canShutDown => _systemShutdown.isSupported;
  bool get shutdownWhenDone => _shutdownWhenDone;

  /// Seconds until the computer is shut down, or null when no shutdown is
  /// pending.
  int? get shutdownSecondsLeft => _shutdownSecondsLeft;

  /// Why the last shutdown attempt (or check) failed, if it did.
  String? get shutdownError => _shutdownError;

  /// Label for completion message — context-aware based on last job type.
  String get completionLabel {
    if (_lastJobSubtitleOnly) return 'Subtitles saved to:';
    return 'Output saved to:';
  }

  /// Get dynamic parameters for a filter (UI state).
  /// Returns cached params if available, otherwise converts from typed model.
  DynamicParameters getDynamicParams(String filterId) {
    if (_dynamicParams.containsKey(filterId)) {
      return _dynamicParams[filterId]!;
    }
    // Create from typed model on first access
    final params = _convertToParams(filterId);
    _dynamicParams[filterId] = params;
    return params;
  }

  /// Update dynamic parameters for a filter.
  void updateDynamicParams(String filterId, DynamicParameters params) {
    final enabledChanged = getDynamicParams(filterId).enabled != params.enabled;
    _dynamicParams[filterId] = params;
    // Also update the typed model in the pipeline
    _updatePipelineFromDynamic(filterId, params);
    // Subtitle output mode changes can affect output file extension, and so
    // can a pass switching on (subtitle-only detection), as togglePass does.
    if (filterId == 'subtitles' || enabledChanged) {
      _regenerateOutputPath();
    }
    notifyListeners();
    // The preview is picture only: nothing in audio restoration changes it.
    if (filterId != 'audio_restoration') _requestPreviewUpdate();
  }

  DynamicParameters _convertToParams(String filterId) {
    switch (filterId) {
      case 'deinterlace':
        return ParameterConverter.fromQTGMC(_processingPipeline.deinterlace);
      case 'descratch':
        return ParameterConverter.fromDeScratch(_processingPipeline.descratch);
      case 'spotless':
        return ParameterConverter.fromSpotLess(_processingPipeline.spotless);
      case 'noise_reduction':
        return ParameterConverter.fromNoiseReduction(_processingPipeline.noiseReduction);
      case 'chroma_denoise':
        return ParameterConverter.fromChromaDenoise(_processingPipeline.chromaDenoise);
      case 'dehalo':
        return ParameterConverter.fromDehalo(_processingPipeline.dehalo);
      case 'deblock':
        return ParameterConverter.fromDeblock(_processingPipeline.deblock);
      case 'deband':
        return ParameterConverter.fromDeband(_processingPipeline.deband);
      case 'sharpen':
        return ParameterConverter.fromSharpen(_processingPipeline.sharpen);
      case 'anti_alias':
        return ParameterConverter.fromAntiAlias(_processingPipeline.antiAlias);
      case 'stabilize':
        return ParameterConverter.fromStabilize(_processingPipeline.stabilize);
      case 'geometry':
        return ParameterConverter.fromGeometry(_processingPipeline.geometry);
      case 'grain':
        return ParameterConverter.fromGrain(_processingPipeline.grain);
      case 'frame_rate':
        return ParameterConverter.fromFrameRate(_processingPipeline.frameRate);
      case 'unblend':
        return ParameterConverter.fromUnblend(_processingPipeline.unblend);
      case 'deflicker':
        return ParameterConverter.fromDeflicker(_processingPipeline.deflicker);
      case 'edge_repair':
        return ParameterConverter.fromEdgeRepair(_processingPipeline.edgeRepair);
      case 'ghost_removal':
        return ParameterConverter.fromGhostRemoval(_processingPipeline.ghostRemoval);
      case 'descale':
        return ParameterConverter.fromDescale(_processingPipeline.descale);
      case 'color_correction':
        return ParameterConverter.fromColorCorrection(_processingPipeline.colorCorrection);
      case 'chroma_fixes':
        return ParameterConverter.fromChromaFixes(_processingPipeline.chromaFixes);
      case 'crop_resize':
        return ParameterConverter.fromCropResize(_processingPipeline.cropResize);
      case 'face_restore':
        return ParameterConverter.fromFaceRestore(_processingPipeline.faceRestore);
      case 'colorize':
        return ParameterConverter.fromColorize(_processingPipeline.colorize);
      case 'audio_restoration':
        return ParameterConverter.fromAudioRestoration(_processingPipeline.audio);
      case 'subtitles':
        return ParameterConverter.fromSubtitles(_processingPipeline.subtitles);
      default:
        return DynamicParameters(filterId: filterId);
    }
  }

  void _updatePipelineFromDynamic(String filterId, DynamicParameters params) {
    switch (filterId) {
      case 'deinterlace':
        _processingPipeline = _processingPipeline.copyWith(
          deinterlace: ParameterConverter.toQTGMC(params),
        );
        _qtgmcParams = _processingPipeline.deinterlace;
        break;
      case 'descratch':
        _processingPipeline = _processingPipeline.copyWith(
          descratch: ParameterConverter.toDeScratch(params),
        );
        break;
      case 'spotless':
        _processingPipeline = _processingPipeline.copyWith(
          spotless: ParameterConverter.toSpotLess(params),
        );
        break;
      case 'noise_reduction':
        _processingPipeline = _processingPipeline.copyWith(
          noiseReduction: ParameterConverter.toNoiseReduction(params),
        );
        break;
      case 'chroma_denoise':
        _processingPipeline = _processingPipeline.copyWith(
          chromaDenoise: ParameterConverter.toChromaDenoise(params),
        );
        break;
      case 'dehalo':
        _processingPipeline = _processingPipeline.copyWith(
          dehalo: ParameterConverter.toDehalo(params),
        );
        break;
      case 'deblock':
        _processingPipeline = _processingPipeline.copyWith(
          deblock: ParameterConverter.toDeblock(params),
        );
        break;
      case 'deband':
        _processingPipeline = _processingPipeline.copyWith(
          deband: ParameterConverter.toDeband(params),
        );
        break;
      case 'sharpen':
        _processingPipeline = _processingPipeline.copyWith(
          sharpen: ParameterConverter.toSharpen(params),
        );
        break;
      case 'anti_alias':
        _processingPipeline = _processingPipeline.copyWith(
          antiAlias: ParameterConverter.toAntiAlias(params),
        );
        break;
      case 'stabilize':
        _processingPipeline = _processingPipeline.copyWith(
          stabilize: ParameterConverter.toStabilize(params),
        );
        break;
      case 'geometry':
        _processingPipeline = _processingPipeline.copyWith(
          geometry: ParameterConverter.toGeometry(params),
        );
        break;
      case 'grain':
        _processingPipeline = _processingPipeline.copyWith(
          grain: ParameterConverter.toGrain(params),
        );
        break;
      case 'deflicker':
        _processingPipeline = _processingPipeline.copyWith(
          deflicker: ParameterConverter.toDeflicker(params),
        );
        break;
      case 'descale':
        _processingPipeline = _processingPipeline.copyWith(
          descale: ParameterConverter.toDescale(params),
        );
        break;
      case 'face_restore':
        _processingPipeline = _processingPipeline.copyWith(
          faceRestore: ParameterConverter.toFaceRestore(params),
        );
        break;
      case 'colorize':
        _processingPipeline = _processingPipeline.copyWith(
          colorize: ParameterConverter.toColorize(params),
        );
        break;
      case 'edge_repair':
        _processingPipeline = _processingPipeline.copyWith(
          edgeRepair: ParameterConverter.toEdgeRepair(params),
        );
        break;
      case 'ghost_removal':
        // `custom` keeps the job's existing ghost list, so a hand-built one
        // survives a round trip through the preset dropdown.
        _processingPipeline = _processingPipeline.copyWith(
          ghostRemoval: ParameterConverter.toGhostRemoval(
            params,
            existing: _processingPipeline.ghostRemoval.ghosts,
          ),
        );
        break;
      case 'frame_rate':
        // The source rate is carried through rather than round-tripped: it
        // comes from detection, not from the UI, and the worker needs it to
        // report a correct frame map.
        _processingPipeline = _processingPipeline.copyWith(
          frameRate: ParameterConverter.toFrameRate(params).copyWith(
            sourceFpsNum: _processingPipeline.frameRate.sourceFpsNum,
            sourceFpsDen: _processingPipeline.frameRate.sourceFpsDen,
          ),
        );
        break;
      case 'unblend':
        _processingPipeline = _processingPipeline.copyWith(
          unblend: ParameterConverter.toUnblend(params),
        );
        break;
      case 'color_correction':
        _processingPipeline = _processingPipeline.copyWith(
          colorCorrection: ParameterConverter.toColorCorrection(params),
        );
        break;
      case 'chroma_fixes':
        _processingPipeline = _processingPipeline.copyWith(
          chromaFixes: ParameterConverter.toChromaFixes(params),
        );
        break;
      case 'crop_resize':
        _processingPipeline = _processingPipeline.copyWith(
          cropResize: ParameterConverter.toCropResize(params),
        );
        break;
      case 'audio_restoration':
        _processingPipeline = _processingPipeline.copyWith(
          audio: ParameterConverter.toAudioRestoration(params),
        );
        break;
      case 'subtitles':
        _processingPipeline = _processingPipeline.copyWith(
          subtitles: ParameterConverter.toSubtitles(params),
        );
        break;
    }
  }

  // Preview getters (delegate to selected item)
  List<Uint8List> get thumbnails => selectedItem?.thumbnails ?? [];
  Uint8List? get currentFrame => selectedItem?.currentFrame;
  Uint8List? get processedPreview => selectedItem?.processedPreview;

  /// The display aspect of [processedPreview] — the shape the encode will
  /// have — or null when it is drawn at its own pixel shape.
  double? get processedPreviewAspect => selectedItem?.processedPreviewAspect;

  /// The source's display aspect, `width / height * SAR`, for the "before"
  /// frame; null for square pixels or an unreadable SAR.
  double? get sourceDisplayAspect {
    final info = videoInfo;
    if (info == null || info.height <= 0) return null;
    final sar = PreviewFrameInfo.parseRatio(info.sar);
    if (sar == null) return null;
    return info.width / info.height * sar;
  }

  /// The aspect the "after" side of the comparison is drawn at: the processed
  /// frame's own (the encode's shape, which a resize, pad, crop, rotation or
  /// squaring makes different from the source's — issue #149), or, until a
  /// processed frame exists, the source's, since the source frame stands in.
  double? get comparisonAfterAspect =>
      processedPreview != null ? processedPreviewAspect : sourceDisplayAspect;
  double get scrubberPosition => selectedItem?.scrubberPosition ?? 0.0;
  bool get isGeneratingPreview => _isGeneratingPreview;
  double get videoDuration => _previewGenerator.duration;
  List<String> get previewLog => _previewGenerator.previewLog;
  String? get previewError => _previewGenerator.lastError;

  /// What the processed preview of the current frame shows: the output frame
  /// it rendered and whether it is generated. Null while none has rendered
  /// for this frame.
  PreviewFrameInfo? get previewFrameInfo {
    final item = selectedItem;
    if (item == null || _previewFrameInfo == null) return null;
    return _previewFrameInfoFor == _previewRequestFor(item) ? _previewFrameInfo : null;
  }

  /// The request a preview of [item]'s current position makes.
  ({String itemId, int frame, int? output}) _previewRequestFor(QueueItem item) {
    final frame = item.seeksAllowed ? _frameForPosition(item.scrubberPosition) : 0;
    return (itemId: item.id, frame: frame, output: _previewOutputFrame(item));
  }

  /// The output frame number a preview of [item] asks for, or null to ask
  /// by source frame (no rate change, or no timeline yet).
  int? _previewOutputFrame(QueueItem item) {
    final timeline = _timelineFor(item);
    if (timeline == null || timeline.isIdentity || !item.seeksAllowed) return null;
    return currentOutputFrame;
  }

  // ---------------------------------------------------------------------------
  // Output timeline (task #146): the step controls move one output frame at a
  // time. The worker reports the timeline; output N is source frame N when no
  // pass changes the frame rate.
  // ---------------------------------------------------------------------------

  OutputTimeline? _timelineFor(QueueItem item) =>
      _outputTimelineItemId == item.id ? _outputTimeline : null;

  /// The selected video's output timeline, or null until the worker has
  /// reported it (the controls then step source frames).
  OutputTimeline? get outputTimeline {
    final item = selectedItem;
    return item == null ? null : _timelineFor(item);
  }

  /// Whether the step controls move through output frames that differ from
  /// source frames (a pass changes the frame rate).
  bool get stepsOutputFrames =>
      !(outputTimeline?.isIdentity ?? true);

  /// The output frame the step controls are on: the one last stepped to,
  /// while the scrubber is still on its source frame, else the first output
  /// of the current source frame. Source frame index when there is no rate
  /// change.
  int get currentOutputFrame {
    final timeline = outputTimeline;
    final frame = currentFrameIndex;
    if (timeline == null || timeline.isIdentity) return frame;
    final selected = _selectedOutput;
    if (selected != null &&
        selected.itemId == selectedItem?.id &&
        selected.frame >= 0 &&
        selected.frame <= timeline.lastOutput &&
        timeline.sourceFrame(selected.frame) == frame) {
      return selected.frame;
    }
    return timeline.outputForSourceFrame(frame);
  }

  /// The last output frame number (the last source frame without a rate
  /// change).
  int get lastOutputFrame {
    final timeline = outputTimeline;
    if (timeline == null || timeline.isIdentity) return totalFrames - 1;
    return timeline.lastOutput;
  }

  /// Where the current output frame falls, in source frames: fractional
  /// between frames under a rate change.
  double get currentSourcePosition {
    final timeline = outputTimeline;
    if (timeline == null || timeline.isIdentity) return currentFrameIndex.toDouble();
    return timeline.sourcePosition(currentOutputFrame);
  }

  /// The current output frame's time in seconds, on the source's clock.
  double get currentTime {
    if (!stepsOutputFrames) return scrubberPosition * videoDuration;
    final fps = _previewGenerator.frameRate;
    return fps > 0 ? currentSourcePosition / fps : scrubberPosition * videoDuration;
  }

  bool get canStepBack => totalFrames > 0 && currentOutputFrame > 0;
  bool get canStepForward => totalFrames > 0 && currentOutputFrame < lastOutputFrame;

  /// Ask the worker for [item]'s output timeline if the pipeline or its
  /// in/out points changed since it last answered.
  Future<void> _refreshOutputTimeline(QueueItem item) async {
    final key = [
      item.id,
      jsonEncode(_processingPipeline.toJson()),
      item.inPointFrame,
      item.outPointFrame,
      totalFrames,
    ].join('|');
    if (key == _outputTimelineKey) return;
    final timeline = await _previewGenerator.outputTimeline(
      pipeline: _processingPipeline,
      fieldOrder: effectiveFieldOrder,
      encodingSettings: _encodingSettings,
      startFrame: item.inPointFrame,
      endFrame: item.outPointFrame,
    );
    // A newer request, or another video, got there first.
    if (selectedItem?.id != item.id) return;
    _outputTimelineKey = key;
    if (timeline != _outputTimeline || _outputTimelineItemId != item.id) {
      _outputTimeline = timeline;
      _outputTimelineItemId = item.id;
      // A different timeline numbers its outputs differently: start again
      // from the current source frame's first.
      _selectedOutput = null;
      notifyListeners();
    }
  }

  /// Seek to output frame [n] of the output timeline, clamped to it.
  Future<void> seekToOutputFrame(int n) async {
    final item = selectedItem;
    final timeline = outputTimeline;
    if (item == null) return;
    if (timeline == null || timeline.isIdentity) return seekToFrame(n);
    final target = timeline.clamp(n);
    _selectedOutput = (itemId: item.id, frame: target);
    final frame = timeline.sourceFrame(target);
    if (frame == currentFrameIndex) {
      // Same source frame: only the processed side changes.
      notifyListeners();
      _requestPreviewUpdate();
      return;
    }
    await seekToFrame(frame);
  }

  /// Total number of source frames in the loaded video (0 if not loaded).
  int get totalFrames => _previewGenerator.totalFrames;

  /// The integer source frame the scrubber currently points at. This is the
  /// authoritative unit for the preview and step/jump controls — the normalized
  /// scrubberPosition is just the gesture representation.
  int get currentFrameIndex => _frameForPosition(scrubberPosition);

  /// Convert a normalized scrubber position (0.0-1.0) to a source frame index.
  int _frameForPosition(double position) =>
      FrameMath.frameForPosition(position, _previewGenerator.totalFrames);

  /// Convert a source frame index to a normalized scrubber position (0.0-1.0).
  double _positionForFrame(int frame) =>
      FrameMath.positionForFrame(frame, _previewGenerator.totalFrames);

  /// Seek to an exact source frame, clamped to the video's range.
  Future<void> seekToFrame(int frame) async {
    final total = _previewGenerator.totalFrames;
    final clamped = total > 0 ? frame.clamp(0, total - 1) : 0;
    await setScrubberPosition(_positionForFrame(clamped));
  }

  /// Step by a signed number of output frames (e.g. -1 / +1): source frames
  /// when no pass changes the frame rate (task #146).
  Future<void> stepFrame(int delta) => stepsOutputFrames
      ? seekToOutputFrame(currentOutputFrame + delta)
      : seekToFrame(currentFrameIndex + delta);

  /// Jump to the first frame.
  Future<void> goToStart() =>
      stepsOutputFrames ? seekToOutputFrame(0) : seekToFrame(0);

  /// Jump to the last frame.
  Future<void> goToEnd() => stepsOutputFrames
      ? seekToOutputFrame(lastOutputFrame)
      : seekToFrame(totalFrames - 1);

  /// Jump to the in point, if one is set.
  Future<void> goToInPoint() async {
    final point = inPoint;
    if (point != null) await setScrubberPosition(point);
  }

  /// Jump to the out point, if one is set.
  Future<void> goToOutPoint() async {
    final point = outPoint;
    if (point != null) await setScrubberPosition(point);
  }

  // Timeline zoom getters (delegate to selected item)
  double get timelineZoom => selectedItem?.timelineZoom ?? 1.0;
  double get timelineViewStart => selectedItem?.timelineViewStart ?? 0.0;
  double get timelineViewEnd => selectedItem?.timelineViewEnd ?? 1.0;
  bool get isLoadingZoomedThumbnails => _isLoadingZoomedThumbnails;
  double get visibleStartTime => timelineViewStart * videoDuration;
  double get visibleEndTime => timelineViewEnd * videoDuration;
  double get thumbnailRangeStart => selectedItem?.thumbnailRangeStart ?? 0.0;
  double get thumbnailRangeEnd => selectedItem?.thumbnailRangeEnd ?? 1.0;

  // In/out point getters (delegate to selected item)
  double? get inPoint => selectedItem?.inPoint;
  double? get outPoint => selectedItem?.outPoint;
  double get effectiveInPoint => selectedItem?.effectiveInPoint ?? 0.0;
  double get effectiveOutPoint => selectedItem?.effectiveOutPoint ?? 1.0;
  int? get inPointFrame => selectedItem?.inPointFrame;
  int? get outPointFrame => selectedItem?.outPointFrame;
  bool get hasInOutRange => selectedItem?.hasInOutRange ?? false;

  bool get canProcess =>
      _queue.isNotEmpty &&
      queueReadyCount > 0 &&
      _state == ProcessingState.idle;

  bool get isProcessing => _state.isActive;

  FieldOrder get effectiveFieldOrder {
    final item = selectedItem;
    if (_autoFieldOrder && item?.videoInfo?.fieldOrder != null) {
      return item!.videoInfo!.fieldOrder!;
    }
    return _manualFieldOrder;
  }

  MainViewModel({
    JobRunner? runner,
    SystemShutdown? systemShutdown,
    SleepGuard? sleepGuard,
    Future<NativeResReport> Function(VideoJob job)? nativeResDetector,
    Future<CropDetectReport> Function(VideoJob job)? cropDetector,
    Future<NoiseHaloReport> Function(VideoJob job)? noiseHaloDetector,
    TimestampContinuityService? continuityService,
    PreviewGenerator? previewGenerator,
    FieldOrderDetector? fieldOrderDetector,
    EncodingSettings? initialEncodingSettings,
    void Function(EncodingSettings settings)? saveEncodingSettings,
    void Function(ProcessingPipeline pipeline)? prepareAiModels,
    TimedPreviewController? timedPreview,
    int? Function()? stallTimeoutSecs,
  })  : _prepareAiModels = prepareAiModels ?? CoreMlCacheService.instance.want,
        timedPreview = timedPreview ?? TimedPreviewController(),
        _stallTimeoutSecs =
            stallTimeoutSecs ?? (() => StallTimeoutService.instance.jobValue),
        _encodingSettings =
            initialEncodingSettings ?? EncodingSettingsStore.instance.initial,
        _saveEncodingSettings =
            saveEncodingSettings ?? EncodingSettingsStore.instance.save,
        _workerManager = runner ?? WorkerManager(),
        _previewGenerator = previewGenerator ?? PreviewGenerator(),
        _fieldOrderDetector = fieldOrderDetector ?? FieldOrderDetector(),
        _continuity = continuityService ?? const TimestampContinuityService(),
        _systemShutdown = systemShutdown ?? PlatformSystemShutdown(),
        _sleepGuard = sleepGuard ?? PlatformSleepGuard(),
        _detectNative = nativeResDetector ?? WorkerManager.detectNativeResolution,
        _detectCrop = cropDetector ?? WorkerManager.detectCrop,
        _detectNoiseHalo = noiseHaloDetector ?? WorkerManager.detectNoiseHalo {
    _setupSubscriptions();
    // A model kept in the Core ML model cache (CodeFormer) is built in the
    // background as soon as the pipeline uses it, however it got there (the
    // panel, the pass row, a preset), so even the first preview is quick
    // (task #171).
    addListener(() => _prepareAiModels(_processingPipeline));
    _initializePreviewGenerator();
    _probeGpuCapabilities();
    for (final plugin in GpuPlugin.values) {
      recheckGpuPlugin(plugin);
    }
  }

  /// Probe GPU capabilities once at startup so the UI can warn when an
  /// OpenCL-only option is selected on a machine without a usable device.
  Future<void> _probeGpuCapabilities() async {
    final caps = await WorkerManager.probeGpuCapabilities();
    if (_disposed) return;
    _openclAvailable = caps.opencl;
    _knlmAvailable = caps.knlm;
    _knlmMethodMessage = caps.knlmMessage;
    notifyListeners();
  }

  Future<void> _initializePreviewGenerator() async {
    try {
      await _previewGenerator.initialize();
    } catch (e) {
      _logMessages.add(LogMessage(
        level: LogLevel.warning,
        message: 'Failed to initialize preview generator: $e',
      ));
    }
  }

  void _setupSubscriptions() {
    _progressSub = _workerManager.progressStream.listen((progress) {
      _currentProgress = progress;
      notifyListeners();
    });

    _logSub = _workerManager.logStream.listen((message) {
      _logMessages.add(message);
      _appendItemLog(message);
      // Keep last 1000 messages
      if (_logMessages.length > 1000) {
        _logMessages.removeRange(0, _logMessages.length - 1000);
      }
      notifyListeners();
    });

    _completionSub = _workerManager.completionStream.listen((result) {
      if (_isQueueProcessing) {
        // Queue processing mode
        _handleQueueItemCompletion(result);
      } else {
        // Single video processing mode (legacy)
        if (result.cancelled) {
          _enterCancelled();
        } else if (result.success) {
          _state = ProcessingState.completed;
        } else {
          _state = ProcessingState.failed;
          _logMessages.add(LogMessage(
            level: LogLevel.error,
            message: result.errorMessage ?? 'Processing failed',
          ));
        }
        notifyListeners();
      }
    });
  }

  // ============================================================================
  // QUEUE MANAGEMENT
  // ============================================================================

  /// Adds a single video to the queue.
  Future<void> addToQueue(String filePath) async {
    await addMultipleToQueue([filePath]);
  }

  /// Adds multiple videos to the queue.
  Future<void> addMultipleToQueue(List<String> filePaths) async {
    if (filePaths.isEmpty) return;

    final newItems = <QueueItem>[];
    for (final filePath in filePaths) {
      // Skip if already in queue
      if (_queue.any((q) => q.inputPath == filePath)) continue;

      final outputPath = _generateOutputPath(filePath);
      final item = QueueItem(
        inputPath: filePath,
        outputPath: outputPath,
        pitchFactorsPath: PitchFactorFile.findSidecar(filePath),
        status: QueueItemStatus.pending,
      );
      newItems.add(item);
      _queue.add(item);
    }

    // Select first new item if nothing selected
    if (_selectedItemId == null && newItems.isNotEmpty) {
      _selectedItemId = newItems.first.id;
    }

    notifyListeners();

    // Analyze all new items
    for (final item in newItems) {
      await _analyzeQueueItem(item);
    }
  }

  /// Probes [item] ([QueueItem.sourceModel]). Any format but MPEG-PS/TS is
  /// then complete. A TS/PS's reset scan reads every byte of the file
  /// (77 s for a 2 h DVD title on a network share), so it is deferred (task
  /// #55): the item is marked [QueueItem.continuityPending], which holds
  /// every seek and job until [_runContinuityScan] answers, and analysis
  /// goes on with what needs no seek.
  Future<void> _prepareContinuity(QueueItem item) async {
    if (item.continuityProxy != null) {
      item.sourceModel ??= await _probeSource(item, item.decodePath, copy: true);
      return;
    }
    // One worker call answers everything about the source but its reset
    // scan (task #50); only a source that resets needs a second, of the
    // joined copy.
    final model = await _probeSource(item, item.inputPath, deferScan: true);
    item.sourceModel = model;
    // Unreadable: no scan or copy (the item is failed with the reason).
    if (item.analysisFailed) return;
    if (model != null && model.continuityDeferred) {
      item.beginContinuityScan();
      return;
    }
    await _applyContinuity(item);
  }

  /// Runs `--probe-source` on [path] for [item]. On a failure the worker's
  /// reason and its stderr lines are kept on the item
  /// ([QueueItem.sourceError]) and written to the shared log and the item's
  /// own (task #85), never dropped; null is returned. [copy] says [path] is
  /// the item's joined copy, which the reason then names.
  Future<SourceModel?> _probeSource(QueueItem item, String path,
      {bool deferScan = false, bool copy = false}) async {
    final probe = await _continuity.probeSource(path, deferScan: deferScan);
    final error = probe.error;
    if (probe.ok || error == null) return probe.model;
    item.sourceError = copy ? 'its joined copy could not be read: $error' : error;
    item.sourceErrorLog = probe.log;
    _logForItem(
        LogMessage(
            level: LogLevel.error,
            message: '${item.filename}: could not be read: ${item.sourceError}'),
        item: item);
    for (final line in probe.log) {
      _logForItem(
          LogMessage(level: LogLevel.warning, message: '${item.filename}: worker: $line'),
          item: item);
    }
    return null;
  }

  /// Marks [item] failed because its source could not be read
  /// ([QueueItem.analysisFailed]), and unloads the preview if it is the
  /// selected video, so nothing of the previous video stays on screen.
  void _failAnalysis(QueueItem item) {
    item.status = QueueItemStatus.failed;
    item.errorMessage = 'Could not read this video: ${item.sourceError}';
    if (_selectedItemId == item.id) {
      _cancelPreviewGeneration();
      _previewGenerator.unloadSource();
    }
    notifyListeners();
  }

  /// Analyses [itemId] again (its Retry, after its source could not be
  /// read): the reason, its log and Video Info are cleared, and the source
  /// is probed afresh.
  Future<void> reanalyzeItem(String itemId) async {
    final item = _queue.where((q) => q.id == itemId).firstOrNull;
    if (item == null || item.status == QueueItemStatus.processing ||
        item.status == QueueItemStatus.analyzing) {
      return;
    }
    item.sourceError = null;
    item.sourceErrorLog = const [];
    item.errorMessage = null;
    item.videoInfo = null;
    item.sourceModel = null;
    item.thumbnails = [];
    _itemLogs.remove(item.id);
    await _analyzeQueueItem(item);
  }

  /// Acts on [item]'s scan (in its model): when its timestamps reset, makes
  /// the joined copy it is decoded from ([QueueItem.continuityProxy]) and
  /// probes that. Never blocks: a failed scan or copy leaves the source as it
  /// is, and says so. Returns whether [QueueItem.decodePath] changed.
  Future<bool> _applyContinuity(QueueItem item) async {
    final model = item.sourceModel;
    final r = await _continuity.prepare(
      item.inputPath,
      item.id,
      scanned: model?.continuity,
      model: model,
      onJoining: (scan) {
        _log(LogLevel.info,
            '${item.filename}: timestamps reset ${scan.resetCount == 1 ? "once" : "${scan.resetCount} times"} '
            '(at picture ${scan.videoResetPictures.join(", ")}); joining the segments '
            'into one timeline in the temp folder\u2026');
        item.extractionProgress = 0.0;
        notifyListeners();
      },
      onProgress: (f) {
        item.extractionProgress = f;
        notifyListeners();
      },
    );
    item.continuityChecked = r.checked;
    item.extractionProgress = 0.0;
    if (r.proxy != null) {
      if (!_queue.contains(item)) {
        r.proxy!.delete();
        return false;
      }
      item.continuityProxy = r.proxy;
      _log(LogLevel.info, '${item.filename}: ${r.proxy!.note}');
      item.sourceModel = await _probeSource(item, item.decodePath, copy: true);
      return true;
    } else if (r.error != null) {
      _log(LogLevel.warning,
          '${item.filename}: its timestamps reset, but joining them failed (${r.error}). '
          'Frames after the first reset may be missing or wrong.');
    }
    return false;
  }

  /// Runs [item]'s deferred reset scan (`--complete-source`), one source at a
  /// time (on a network share they would only share the link), after its
  /// analysis has shown what needs no seek. Then joins the segments if the
  /// clock resets, re-reading Video Info from the copy, and lets seeks and
  /// jobs go ahead: thumbnails, noise / halo and the timeline follow.
  void _queueContinuityScan(QueueItem item) {
    if (!item.continuityPending) return;
    // A scan that throws (its join, or the probe of the copy) must not break
    // the chain: every later item would stay pending, and its job wait
    // forever. The item itself is released by _runContinuityScan's finally.
    _continuityQueue = _continuityQueue
        .then((_) => _runContinuityScan(item))
        .catchError((Object e) {
      if (!_disposed) {
        _log(LogLevel.warning, '${item.filename}: the timestamp check failed ($e)');
      }
    });
  }

  Future<void> _runContinuityScan(QueueItem item) async {
    try {
      final model = item.sourceModel;
      if (_disposed || !_queue.contains(item) || !item.continuityPending || model == null) {
        return;
      }
      final task = _continuity.completeSource(model, onProgress: (f) {
        item.continuityProgress = f;
        if (!_disposed) notifyListeners();
      });
      item.continuityTask = task;
      notifyListeners();
      final completed = await task.result;
      if (_disposed || !_queue.contains(item) || task.isCancelled) return;
      if (completed == null || completed.continuityDeferred) {
        item.continuityChecked = false;
        final why = task.error == null ? '' : ' (${task.error})';
        _logForItem(
            LogMessage(
                level: LogLevel.warning,
                message: '${item.filename}: its timestamps could not be checked for '
                    'resets$why; it is decoded as it is (a job will check again and warn)'),
            item: item);
        for (final line in task.log) {
          _logForItem(
              LogMessage(level: LogLevel.warning, message: '${item.filename}: worker: $line'),
              item: item);
        }
        return;
      }
      item.sourceModel = completed;
      final joined = await _applyContinuity(item);
      if (_disposed || !_queue.contains(item)) return;
      if (item.analysisFailed) {
        // The joined copy could not be read: the item has no model.
        _failAnalysis(item);
        return;
      }
      final copy = item.sourceModel;
      if (joined && copy != null) {
        // The copy counts every segment (the source's own count stopped at
        // the first reset): Video Info is read again from it.
        try {
          item.videoInfo = await _fieldOrderDetector.getVideoInfo(item.decodePath, copy);
        } catch (e) {
          _log(LogLevel.warning, 'Failed to analyze the joined copy of ${item.filename}: $e');
        }
      }
    } finally {
      item.endContinuityScan();
      // Answered, failed or never started: what waited for it goes ahead
      // (a removed item, or a disposed view model, has nothing waiting).
      if (!_disposed && _queue.contains(item)) {
        notifyListeners();
        await _afterContinuity(item);
      }
    }
  }

  /// What waited for [item]'s scan: its thumbnails and timeline (when it is
  /// the selected video), its preview from the file it is now decoded from,
  /// and the noise / halo measurement.
  Future<void> _afterContinuity(QueueItem item) async {
    if (item.analysisFailed) return;
    if (_selectedItemId == item.id && item.status != QueueItemStatus.analyzing) {
      final model = item.sourceModel;
      if (model != null) {
        try {
          item.thumbnails =
              await _previewGenerator.loadVideo(item.decodePath, model);
          item.thumbnailRangeStart = 0.0;
          item.thumbnailRangeEnd = 1.0;
          if (item.timelineZoom > 1.0) _requestThumbnailRegeneration();
          item.currentFrame = await _previewGenerator.getFrameAtIndex(
              _frameForPosition(item.scrubberPosition));
        } catch (e) {
          _log(LogLevel.warning, 'Failed to generate thumbnails for ${item.filename}: $e');
        }
        if (_disposed) return;
        notifyListeners();
        _requestPreviewUpdate();
      }
    }
    _measureNoiseHalo(item);
  }

  /// Stops [item]'s reset scan, if one is running or waiting (the item is
  /// leaving the queue).
  void _stopContinuityScan(QueueItem item) {
    item.continuityTask?.cancel();
    item.endContinuityScan();
  }

  void _log(LogLevel level, String message) =>
      _logMessages.add(LogMessage(level: level, message: message));

  /// Analyzes a queue item (loads video info and thumbnails).
  Future<void> _analyzeQueueItem(QueueItem item) async {
    final index = _queue.indexWhere((q) => q.id == item.id);
    if (index == -1) return;

    _queue[index].status = QueueItemStatus.analyzing;
    notifyListeners();

    // A TS/PS whose clock resets mid-file is decoded from a joined copy, so
    // every count, seek and trim below sees one continuous timeline.
    await _prepareContinuity(item);
    // The join can take minutes, so the queue may have changed: work on the
    // item itself from here, not on the index found before it.
    if (!_queue.contains(item)) return;

    // The source could not be read (task #85): the reason is on the item
    // and in its log; with no model there is nothing more to analyse.
    if (item.analysisFailed) {
      _failAnalysis(item);
      return;
    }

    // Analyze video: the worker's model, plus the scan type.
    try {
      final model = item.sourceModel;
      if (model == null) {
        _log(LogLevel.warning,
            'Failed to analyze ${item.filename}: the worker gave no model');
      } else {
        item.videoInfo =
            await _fieldOrderDetector.getVideoInfo(item.decodePath, model);
      }
    } catch (e) {
      _logMessages.add(LogMessage(
        level: LogLevel.warning,
        message: 'Failed to analyze ${item.filename}: $e',
      ));
    }

    // Auto-switch deinterlace method based on detected scan type. Only do this
    // ONCE (for the first analyzed file) so that dropping additional files does
    // not silently overwrite the pipeline the user has already configured for
    // the queue (issue #12).
    final videoInfo = item.videoInfo;
    if (videoInfo != null && !_scanTypeAutoApplied) {
      DeinterlaceMethod? targetMethod;
      bool? targetEnabled;
      String? logMsg;

      switch (videoInfo.scanType) {
        case ScanType.softTelecine:
          if (videoInfo.softTelecineDecimates) {
            targetMethod = DeinterlaceMethod.softTelecine;
            targetEnabled = true;
            logMsg = 'Soft telecine detected \u2014 switched to Soft Telecine';
          } else {
            // Stored at its film rate: the frames already are the film, and
            // removing one in five would drop real frames (issue #174).
            targetEnabled = false;
            logMsg = 'Soft telecine flags at the film rate '
                '(${videoInfo.frameRate.toStringAsFixed(3)} fps) \u2014 the frames '
                'are already progressive film, deinterlacing disabled';
          }
          break;
        case ScanType.telecine:
          targetMethod = DeinterlaceMethod.ivtc;
          targetEnabled = true;
          logMsg = 'Hard telecine detected \u2014 switched to IVTC';
          break;
        case ScanType.interlaced:
          targetMethod = DeinterlaceMethod.qtgmc;
          targetEnabled = true;
          logMsg = 'Interlaced content detected \u2014 switched to QTGMC';
          break;
        case ScanType.progressive:
          targetEnabled = false;
          logMsg = 'Progressive content detected \u2014 deinterlacing disabled';
          break;
        case ScanType.unknown:
          targetMethod = DeinterlaceMethod.qtgmc;
          targetEnabled = true;
          logMsg = 'Scan type unknown \u2014 defaulting to QTGMC';
          break;
      }

      if (targetMethod != null || targetEnabled != null) {
        _processingPipeline = _processingPipeline.copyWith(
          deinterlace: _processingPipeline.deinterlace.copyWith(
            method: targetMethod ?? _processingPipeline.deinterlace.method,
            enabled: targetEnabled ?? _processingPipeline.deinterlace.enabled,
          ),
        );
        _qtgmcParams = _processingPipeline.deinterlace;
        // Auto-config has now been applied; later dropped files won't re-trigger
        // it and clobber the user's configuration (issue #12).
        _scanTypeAutoApplied = true;
        _expandedRow = null;
        // Sync dynamic params cache and notify UI immediately
        _dynamicParams.remove('deinterlace');
        // Deinterlace toggle changes subtitle-only detection and output extension
        _regenerateOutputPath();
        _logMessages.add(LogMessage(
          level: LogLevel.info,
          message: logMsg!,
        ));
        notifyListeners();
      }
    }

    // Load thumbnails if this is the selected item. While the reset scan is
    // pending only frame 0, which never seeks, is decoded (task #55); the
    // thumbnails follow the scan.
    final model = item.sourceModel;
    if (_selectedItemId == item.id && model != null) {
      try {
        if (item.seeksAllowed) {
          item.thumbnails =
              await _previewGenerator.loadVideo(item.decodePath, model);
          item.thumbnailRangeStart = 0.0;
          item.thumbnailRangeEnd = 1.0;
        } else {
          await _previewGenerator.selectSource(item.decodePath, model);
        }
        item.currentFrame = await _previewGenerator.getFrameAtIndex(0);
      } catch (e) {
        _logMessages.add(LogMessage(
          level: LogLevel.warning,
          message: 'Failed to generate thumbnails for ${item.filename}: $e',
        ));
      }
    }

    item.status = QueueItemStatus.ready;
    notifyListeners();

    // Generate initial processed preview if selected
    if (_selectedItemId == item.id) {
      _requestPreviewUpdate();
    }

    if (item.continuityPending) {
      _queueContinuityScan(item);
    } else {
      _measureNoiseHalo(item);
    }
  }

  /// The selected source's noise / halo measurement, or null until it is in
  /// (or when nothing is selected). Only the pass list's suggestions read it.
  NoiseHaloReport? get noiseHaloReport => selectedItem?.noiseHalo;

  /// Measure [item]'s noise and halos in the background (app 1.7.0). Queued
  /// behind any earlier measurement so a dropped folder doesn't start one
  /// worker per file at once. Never blocks anything and never fails loudly: a
  /// failed measurement is stored as such, and suggests nothing.
  ///
  /// The whole source is sampled, not its trim, so the result stays valid as
  /// the in / out points move. Anything not known to be progressive is
  /// measured field by field, so combing can't be read as noise.
  void _measureNoiseHalo(QueueItem item) {
    final info = item.videoInfo;
    if (info == null || item.noiseHalo != null || !item.seeksAllowed) return;
    _noiseHaloQueue = _noiseHaloQueue.then((_) async {
      if (_disposed || !_queue.any((q) => q.id == item.id)) return;
      final progressive = info.scanType == ScanType.progressive ||
          info.scanType == ScanType.softTelecine;
      final job = _detectorJob(
        item,
        fieldOrder: progressive ? FieldOrder.progressive : FieldOrder.topFieldFirst,
        trimmed: false,
      );
      NoiseHaloReport report;
      try {
        report = await _detectNoiseHalo(job);
      } catch (e) {
        report = NoiseHaloReport.failed('$e');
      }
      if (_disposed) return;
      item.noiseHalo = report;
      notifyListeners();
    });
  }

  /// Removes a video from the queue.
  void removeFromQueue(String itemId) {
    final index = _queue.indexWhere((q) => q.id == itemId);
    if (index == -1) return;

    // Don't remove if currently processing
    if (_queue[index].status == QueueItemStatus.processing) return;

    // Clean up DVD temp file when item leaves the queue
    _cleanupDvdTempFile(_queue[index]);
    _stopContinuityScan(_queue[index]);

    _queue.removeAt(index);

    // Empty queue: allow scan-type auto-config to run again for the next file.
    if (_queue.isEmpty) {
      _scanTypeAutoApplied = false;
    }

    // Update selection if removed item was selected
    if (_selectedItemId == itemId) {
      if (_queue.isEmpty) {
        _selectedItemId = null;
        _cancelPreviewGeneration();
      } else {
        // Select next item or previous if at end
        final newIndex = index.clamp(0, _queue.length - 1);
        _selectedItemId = _queue[newIndex].id;
        _loadSelectedItemPreview();
      }
    }

    notifyListeners();
  }

  /// Selects a queue item for preview.
  Future<void> selectQueueItem(String itemId) async {
    if (_selectedItemId == itemId) return;

    final item = _queue.where((q) => q.id == itemId).firstOrNull;
    if (item == null) return;

    _selectedItemId = itemId;
    _cancelPreviewGeneration();
    notifyListeners();

    await _loadSelectedItemPreview();
  }

  /// Loads preview data for the selected item.
  Future<void> _loadSelectedItemPreview() async {
    final item = selectedItem;
    if (item == null) return;

    final model = item.sourceModel;
    // Load thumbnails if not already loaded
    if (model == null) {
      // Not analysed yet (or unreadable): nothing to show, and nothing of the
      // previous video either (its frames, count and timeline, task #85).
      _previewGenerator.unloadSource();
      notifyListeners();
      return;
    } else if (!item.seeksAllowed) {
      // Its reset scan is pending: frame 0 only, which never seeks; the
      // thumbnails follow the scan (task #55).
      if (item.status != QueueItemStatus.analyzing) {
        try {
          await _previewGenerator.selectSource(item.decodePath, model);
          item.currentFrame = await _previewGenerator.getFrameAtIndex(0);
          notifyListeners();
        } catch (e) {
          // Ignore errors
        }
      }
    } else if (item.thumbnails.isEmpty && item.status != QueueItemStatus.analyzing) {
      try {
        item.thumbnails =
            await _previewGenerator.loadVideo(item.decodePath, model);
        item.thumbnailRangeStart = 0.0;
        item.thumbnailRangeEnd = 1.0;
        if (item.timelineZoom > 1.0) _requestThumbnailRegeneration();
        item.currentFrame = await _previewGenerator.getFrameAtIndex(
          _frameForPosition(item.scrubberPosition),
        );
        notifyListeners();
      } catch (e) {
        _logMessages.add(LogMessage(
          level: LogLevel.warning,
          message: 'Failed to load thumbnails: $e',
        ));
      }
    } else if (item.thumbnails.isNotEmpty) {
      // Point the preview generator at this video (its thumbnails are kept).
      try {
        await _previewGenerator.selectSource(item.decodePath, model);
      } catch (e) {
        // Ignore errors
      }
    }

    _requestPreviewUpdate();
  }

  /// Clears all items from the queue.
  void clearQueue() {
    // Don't clear if processing
    if (_isQueueProcessing) return;

    // Clean up DVD temp files before clearing
    _cleanupDvdTempFiles();
    _queue.forEach(_stopContinuityScan);

    _queue.clear();
    _selectedItemId = null;
    _cancelPreviewGeneration();
    _state = ProcessingState.idle;
    // Empty queue: allow scan-type auto-config to run again for the next file.
    _scanTypeAutoApplied = false;
    notifyListeners();
  }

  /// Requeues a completed, failed, or cancelled item for reprocessing.
  void requeueItem(String itemId) {
    final item = _queue.where((q) => q.id == itemId).firstOrNull;
    if (item == null) return;

    // Its source could not be read: Retry analyses it again (task #85).
    if (item.analysisFailed) {
      reanalyzeItem(itemId);
      return;
    }

    // Only allow requeueing items that have finished processing
    if (item.status == QueueItemStatus.completed ||
        item.status == QueueItemStatus.failed ||
        item.status == QueueItemStatus.cancelled) {
      item.status = QueueItemStatus.ready;
      item.errorMessage = null;
      notifyListeners();
    }
  }

  /// Legacy method for compatibility - adds to queue instead.
  Future<void> setInputFile(String filePath) async {
    await addToQueue(filePath);
  }

  /// Sets the output file path for the selected item.
  void setOutputPath(String filePath) {
    final item = selectedItem;
    if (item == null) return;
    item.outputPath = filePath;
    notifyListeners();
  }

  /// Call after mutating one or more queue items' `outputPath` directly
  /// (e.g. auto-renaming to avoid an overwrite) so the UI reflects it.
  void notifyOutputPathsChanged() {
    notifyListeners();
  }

  /// Clears the current input (alias for clearQueue).
  void clearInput() {
    clearQueue();
  }

  /// Sets the scrubber position and updates the preview.
  Future<void> setScrubberPosition(double position) async {
    final item = selectedItem;
    // Until the reset scan answers, no frame but 0 can be decoded safely
    // (task #55): the timeline stays at the start.
    if (item == null || !item.seeksAllowed) return;

    item.scrubberPosition = position.clamp(0.0, 1.0);

    // Keep the playhead on screen when zoomed — stepping past the edge of the
    // visible range would otherwise leave it moving somewhere you can't see.
    if (item.timelineZoom > 1.0) {
      final revealed = TimelineMath.viewStartToReveal(
          item.scrubberPosition, item.timelineViewStart, item.timelineZoom);
      if (revealed != item.timelineViewStart) {
        item.timelineViewStart = revealed;
        _requestThumbnailRegeneration();
      }
    }

    // Update the unprocessed source frame immediately, seeking to the exact
    // frame the scrubber maps to (same index the processed preview uses, so the
    // before/after comparison stays aligned).
    item.currentFrame =
        await _previewGenerator.getFrameAtIndex(_frameForPosition(item.scrubberPosition));
    notifyListeners();

    // Debounce the processed preview generation
    _requestPreviewUpdate();
  }

  /// Zooms in one step, keeping the playhead where it is on screen.
  void zoomIn() => zoomTimelineBy(TimelineMath.stepFactor);

  /// Zooms out one step, keeping the playhead where it is on screen.
  void zoomOut() => zoomTimelineBy(1.0 / TimelineMath.stepFactor);

  /// Multiplies the timeline zoom by [factor], keeping [anchor] (a normalized
  /// video position) at [anchorFraction] of the way across the timeline.
  ///
  /// Both default to the playhead and where it currently sits on screen (or
  /// the middle, if it is off screen), so the buttons and hotkeys zoom around
  /// the frame being previewed; the mouse wheel passes the point under the
  /// cursor so that point stays under it.
  void zoomTimelineBy(double factor, {double? anchor, double? anchorFraction}) {
    final item = selectedItem;
    if (item == null) return;

    final newZoom = TimelineMath.clampZoom(item.timelineZoom * factor);
    if (newZoom == item.timelineZoom) return;

    final at = anchor ?? item.scrubberPosition;
    var fraction = anchorFraction ??
        TimelineMath.fractionInView(
            at, item.timelineViewStart, item.timelineZoom);
    if (fraction < 0.0 || fraction > 1.0) fraction = 0.5;

    item.timelineZoom = newZoom;
    item.timelineViewStart = TimelineMath.viewStartForAnchor(
      zoom: newZoom,
      anchor: at,
      anchorFraction: fraction,
    );
    notifyListeners();
    _requestThumbnailRegeneration();
  }

  /// Pans the timeline view by [delta] (normalized video length).
  void panTimeline(double delta) {
    final item = selectedItem;
    if (item == null) return;
    if (item.timelineZoom <= 1.0) return;

    final next = (item.timelineViewStart + delta)
        .clamp(0.0, TimelineMath.maxViewStart(item.timelineZoom))
        .toDouble();
    if (next == item.timelineViewStart) return;
    item.timelineViewStart = next;
    notifyListeners();
    _requestThumbnailRegeneration();
  }

  /// Sets the in point to the current scrubber position.
  void setInPointToCurrent() {
    final item = selectedItem;
    if (item == null || !item.seeksAllowed) return;

    item.inPoint = item.scrubberPosition;
    // Ensure in point is before out point
    if (item.outPoint != null && item.inPoint! > item.outPoint!) {
      item.outPoint = null;
    }
    notifyListeners();
  }

  /// Sets the out point to the current scrubber position.
  void setOutPointToCurrent() {
    final item = selectedItem;
    if (item == null || !item.seeksAllowed) return;

    item.outPoint = item.scrubberPosition;
    // Ensure out point is after in point
    if (item.inPoint != null && item.outPoint! < item.inPoint!) {
      item.inPoint = null;
    }
    notifyListeners();
  }

  /// Sets the in point directly (normalized 0.0-1.0).
  void setInPoint(double position) {
    final item = selectedItem;
    if (item == null || !item.seeksAllowed) return;

    item.inPoint = position.clamp(0.0, 1.0);
    if (item.outPoint != null && item.inPoint! > item.outPoint!) {
      item.outPoint = null;
    }
    notifyListeners();
  }

  /// Sets the out point directly (normalized 0.0-1.0).
  void setOutPoint(double position) {
    final item = selectedItem;
    if (item == null || !item.seeksAllowed) return;

    item.outPoint = position.clamp(0.0, 1.0);
    if (item.inPoint != null && item.outPoint! < item.inPoint!) {
      item.inPoint = null;
    }
    notifyListeners();
  }

  /// Clears both in and out points.
  void clearInOutPoints() {
    final item = selectedItem;
    if (item == null) return;

    item.inPoint = null;
    item.outPoint = null;
    notifyListeners();
  }

  /// Requests thumbnail regeneration with debouncing.
  void _requestThumbnailRegeneration() {
    _zoomDebounceTimer?.cancel();
    _zoomDebounceTimer = Timer(const Duration(milliseconds: 300), () {
      _regenerateThumbnailsForZoom();
    });
  }

  /// Regenerates thumbnails for the current zoom level.
  Future<void> _regenerateThumbnailsForZoom() async {
    final item = selectedItem;
    // Thumbnails seek; while the reset scan is pending they wait for it, and
    // it regenerates them for the zoom it finds (task #55).
    if (item == null || !item.seeksAllowed) return;

    _isLoadingZoomedThumbnails = true;
    notifyListeners();

    // Captured before the await: the view can move again while these load,
    // and the strip needs to know which span they actually cover.
    final rangeStart = timelineViewStart;
    final rangeEnd = timelineViewEnd;
    try {
      final model = item.sourceModel;
      if (model == null) return;
      item.thumbnails = await _previewGenerator.loadVideoRange(
        videoPath: item.decodePath,
        model: model,
        startTime: rangeStart * videoDuration,
        endTime: rangeEnd * videoDuration,
        thumbnailCount: 20,
      );
      item.thumbnailRangeStart = rangeStart;
      item.thumbnailRangeEnd = rangeEnd;
    } catch (e) {
      // Ignore errors
    }

    _isLoadingZoomedThumbnails = false;
    notifyListeners();
  }

  /// Resets the timeline zoom to 1x.
  void resetTimelineZoom() {
    final item = selectedItem;
    if (item == null) return;

    item.timelineZoom = 1.0;
    item.timelineViewStart = 0.0;
    notifyListeners();
    _requestThumbnailRegeneration();
  }

  /// Requests a preview update with debouncing.
  void _requestPreviewUpdate() {
    _previewDebounceTimer?.cancel();
    _previewDebounceTimer = Timer(const Duration(milliseconds: 300), () {
      _generateProcessedPreview();
    });
  }

  /// Generates the processed preview at the current scrubber position.
  ///
  /// Uses a generation counter to handle concurrent calls safely. The timer
  /// callback cannot await this async method, so multiple calls can overlap
  /// when filters are toggled rapidly. Only the most recent generation is
  /// allowed to update shared state (_isGeneratingPreview, processedPreview).
  Future<void> _generateProcessedPreview() async {
    final item = selectedItem;
    // No model, no preview: the generator would render the previous video.
    if (item == null || item.sourceModel == null) return;

    // Cancel any existing preview generation
    _cancelPreviewGeneration();

    final generation = ++_previewGeneration;

    _isGeneratingPreview = true;
    notifyListeners();

    final cancelToken = CancelToken();
    _previewCancelToken = cancelToken;

    try {
      // The preview asks by output frame when the pipeline changes the frame
      // rate (task #146), so the timeline must describe this pipeline.
      await _refreshOutputTimeline(item);
      if (generation != _previewGeneration || cancelToken.isCancelled) {
        if (generation == _previewGeneration) {
          _isGeneratingPreview = false;
          notifyListeners();
        }
        return;
      }
      // While the reset scan is pending only frame 0 is decoded (task #55).
      final request = _previewRequestFor(item);
      final frameNumber = request.frame;

      final preview = await _previewGenerator.generateProcessedPreview(
        frameNumber: frameNumber,
        pipeline: _processingPipeline,
        fieldOrder: effectiveFieldOrder,
        encodingSettings: _encodingSettings,
        outputFrame: request.output,
        startFrame: item.inPointFrame,
        endFrame: item.outPointFrame,
        pitchFactorsPath: item.pitchFactorsPath,
        cancelToken: cancelToken,
      );

      if (generation == _previewGeneration && !cancelToken.isCancelled) {
        _acceptProcessedPreview(
            item, preview, preview == null ? null : _previewGenerator.lastFrameInfo);
        _previewFrameInfoFor = request;
      }
    } catch (e) {
      // Ignore errors from cancelled previews
    }

    // Only clear the generating flag if this is still the latest generation.
    // Otherwise a newer call is in flight and owns the flag.
    if (generation == _previewGeneration) {
      _isGeneratingPreview = false;
      notifyListeners();
    }
  }

  /// Store a rendered preview on [item] with the display aspect it is drawn
  /// at. The aspect is kept with the image because [previewFrameInfo] goes
  /// null as soon as the scrubber moves, while this image stays on screen
  /// until the next one replaces it (issue #149).
  void _acceptProcessedPreview(
      QueueItem item, Uint8List? preview, PreviewFrameInfo? info) {
    item.processedPreview = preview;
    _previewFrameInfo = info;
    item.processedPreviewAspect = processedDisplayAspect(preview, info);
  }

  /// Deliver a preview as the worker would have, for tests of what the
  /// comparison is drawn at.
  @visibleForTesting
  void debugAcceptProcessedPreview(Uint8List? preview, PreviewFrameInfo? info) {
    final item = selectedItem;
    if (item == null) return;
    _acceptProcessedPreview(item, preview, info);
    _previewFrameInfoFor = info == null
        ? null
        : (itemId: item.id, frame: info.frame, output: info.output);
    notifyListeners();
  }

  /// Give the selected video an output timeline as the worker would, for
  /// tests of the step controls (task #146).
  @visibleForTesting
  void debugSetOutputTimeline(OutputTimeline? timeline) {
    final item = selectedItem;
    if (item == null) return;
    _outputTimeline = timeline;
    _outputTimelineItemId = item.id;
    _selectedOutput = null;
    notifyListeners();
  }

  /// Cancels any ongoing preview generation.
  void _cancelPreviewGeneration() {
    _previewDebounceTimer?.cancel();
    _previewCancelToken?.cancel();
    _previewGenerator.cancelPreviewGeneration();
  }

  /// Updates QTGMC parameters.
  void updateQtgmcParams(QTGMCParameters params) {
    _qtgmcParams = params;
    notifyListeners();
    // Regenerate preview with new settings
    _requestPreviewUpdate();
  }

  /// Updates encoding settings.
  void updateEncodingSettings(EncodingSettings settings) {
    final previous = _encodingSettings;
    _encodingSettings = settings;
    _saveEncodingSettings(settings);
    // Log audio setting changes so a recurrence of the "audio reverted to copy"
    // class of bug (issue #12) is diagnosable from a user's log.
    if (previous.audioMode != settings.audioMode ||
        previous.audioCodec != settings.audioCodec ||
        previous.audioQuality != settings.audioQuality) {
      _logMessages.add(LogMessage(
        level: LogLevel.info,
        message: 'Audio settings changed: '
            '${_audioSettingsSummary(previous)} -> '
            '${_audioSettingsSummary(settings)}',
      ));
    }
    // A track's own mode that now equals Output → Audio's is no longer an
    // override (task #185).
    if (previous.audioMode != settings.audioMode) {
      for (final q in _queue) {
        q.trackSelection = q.trackSelection.normalizedFor(settings.audioMode);
      }
    }
    // Regenerate output path with new settings
    _regenerateOutputPath();
    notifyListeners();
  }

  /// Human-readable one-line summary of the audio portion of [s], for logging.
  String _audioSettingsSummary(EncodingSettings s) {
    switch (s.audioMode) {
      case AudioMode.passthrough:
        return 'passthrough (copy original)';
      case AudioMode.none:
        return 'none (no audio)';
      case AudioMode.convert:
        final bitrate =
            s.audioCodec.isLossless ? '' : ' @ ${s.audioQuality.bitrate}kbps';
        return 'convert -> ${s.audioCodec.displayName}$bitrate';
    }
  }

  /// Sets auto field order detection mode.
  void setAutoFieldOrder(bool auto) {
    _autoFieldOrder = auto;
    notifyListeners();
    // Regenerate preview with new field order
    _requestPreviewUpdate();
  }

  /// Sets manual field order.
  void setManualFieldOrder(FieldOrder fieldOrder) {
    _manualFieldOrder = fieldOrder;
    notifyListeners();
    // Regenerate preview with new field order
    _requestPreviewUpdate();
  }

  /// Updates the processing pipeline.
  void updateProcessingPipeline(ProcessingPipeline pipeline) {
    _processingPipeline = pipeline;
    // Keep qtgmcParams in sync with deinterlace settings
    _qtgmcParams = pipeline.deinterlace;
    // Pipeline changes affect subtitle-only detection and output extension
    _regenerateOutputPath();
    notifyListeners();
    _requestPreviewUpdate();
  }

  /// Toggles a pass on or off.
  void togglePass(PassType pass, bool enabled) {
    final wasEnabled = _processingPipeline.isPassEnabled(pass);
    _processingPipeline = _processingPipeline.togglePass(pass, enabled);
    if (pass == PassType.frameRate && enabled && !wasEnabled) {
      _startFrameRateFromSource();
    }
    // Keep qtgmcParams in sync
    _qtgmcParams = _processingPipeline.deinterlace;
    // Sync dynamic params cache with new enabled state
    final filterId = _passTypeToFilterId(pass);
    if (_dynamicParams.containsKey(filterId)) {
      _dynamicParams[filterId] = _dynamicParams[filterId]!.withEnabled(enabled);
    }
    // Regenerate output paths (subtitle-only changes the extension)
    _regenerateOutputPath();
    notifyListeners();
    _requestPreviewUpdate();
  }

  /// Switching the Frame Rate pass on with a video selected starts it at
  /// about twice the rate it receives (task #139), when its target would
  /// otherwise convert nothing visible (`startingFrameRateTarget`). The
  /// cached panel parameters are rebuilt so the dropdown shows the new target
  /// and a later panel edit doesn't write the old one back.
  void _startFrameRateFromSource() {
    final info = videoInfo;
    if (info == null || info.frameRate <= 0) return;
    final input = frameRateInputFps(_processingPipeline.deinterlace,
        _processingPipeline.unblend, info.frameRate,
        softTelecineDecimates: info.softTelecineDecimates);
    final started =
        startingFrameRateTarget(_processingPipeline.frameRate, input);
    if (started == null) return;
    _processingPipeline = _processingPipeline.copyWith(frameRate: started);
    _dynamicParams['frame_rate'] = ParameterConverter.fromFrameRate(started);
  }

  /// Convert PassType to filter ID.
  String _passTypeToFilterId(PassType pass) {
    switch (pass) {
      case PassType.deinterlace:
        return 'deinterlace';
      case PassType.descratch:
        return 'descratch';
      case PassType.spotless:
        return 'spotless';
      case PassType.noiseReduction:
        return 'noise_reduction';
      case PassType.chromaDenoise:
        return 'chroma_denoise';
      case PassType.dehalo:
        return 'dehalo';
      case PassType.deblock:
        return 'deblock';
      case PassType.deband:
        return 'deband';
      case PassType.sharpen:
        return 'sharpen';
      case PassType.antiAlias:
        return 'anti_alias';
      case PassType.stabilize:
        return 'stabilize';
      case PassType.geometry:
        return 'geometry';
      case PassType.grain:
        return 'grain';
      case PassType.frameRate:
        return 'frame_rate';
      case PassType.unblend:
        return 'unblend';
      case PassType.deflicker:
        return 'deflicker';
      case PassType.edgeRepair:
        return 'edge_repair';
      case PassType.ghostRemoval:
        return 'ghost_removal';
      case PassType.descale:
        return 'descale';
      case PassType.colorCorrection:
        return 'color_correction';
      case PassType.chromaFixes:
        return 'chroma_fixes';
      case PassType.cropResize:
        return 'crop_resize';
      case PassType.faceRestore:
        return 'face_restore';
      case PassType.colorize:
        return 'colorize';
      case PassType.audioRestoration:
        return 'audio_restoration';
      case PassType.subtitles:
        return 'subtitles';
    }
  }

  /// Sets (or with null, clears) the selected video's pitch factor file for
  /// the Stabilize pass's "From File" mode. Per video, never per preset.
  void setPitchFactorsPath(String? path) {
    final item = selectedItem;
    if (item == null) return;
    item.pitchFactorsPath = (path == null || path.isEmpty) ? null : path;
    notifyListeners();
    _requestPreviewUpdate();
  }

  /// Expands a pass's settings inline, collapsing whichever was open. Selecting
  /// the pass that is already expanded collapses it.
  void selectPass(PassType pass) => toggleRow(PassRow(pass));

  /// Expands [row] (a pass or a section), collapsing whichever was open;
  /// the row already expanded collapses.
  void toggleRow(PanelRow row) {
    _expandedRow = _expandedRow == row ? null : row;
    notifyListeners();
  }

  /// Expands [row], collapsing whichever was open; never collapses it (the
  /// Output strip's Edit opens the Video codec row).
  void expandRow(PanelRow row) {
    if (_expandedRow == row) return;
    _expandedRow = row;
    notifyListeners();
  }

  // ============================================================================
  // TRACK SELECTION (task #185)
  // ============================================================================

  /// The selected video's track selection.
  TrackSelection get trackSelection => selectedItem?.trackSelection ?? TrackSelection.all;

  /// The audio stream Audio Restoration renders, or null when the pass does
  /// nothing (the worker's `VideoJob::restored_audio_stream`).
  int? get restoredAudioStream {
    final audio = _processingPipeline.audio;
    return audio.hasEffect ? audio.streamIndex : null;
  }

  void _setTrackSelection(TrackSelection selection) {
    final item = selectedItem;
    if (item == null || item.trackSelection == selection) return;
    item.trackSelection = selection;
    notifyListeners();
  }

  /// Keeps or leaves out the selected video's audio track [k]. The restored
  /// track is always kept.
  void setAudioTrackKept(int k, bool kept) {
    if (!kept && k == restoredAudioStream) return;
    _setTrackSelection(trackSelection.withAudioKept(k, kept));
  }

  /// Keeps or leaves out the selected video's subtitle track [k].
  void setSubtitleTrackKept(int k, bool kept) =>
      _setTrackSelection(trackSelection.withSubtitleKept(k, kept));

  /// Keeps or leaves out every audio track (the restored one stays).
  void setAllAudioTracksKept(bool kept) {
    final count = selectedItem?.sourceModel?.audioStreams.length ?? 0;
    var next = trackSelection.withAllAudioKept(kept, count);
    final restored = restoredAudioStream;
    if (!kept && restored != null) next = next.withAudioKept(restored, true);
    _setTrackSelection(next);
  }

  /// Keeps or leaves out every subtitle track.
  void setAllSubtitleTracksKept(bool kept) => _setTrackSelection(trackSelection
      .withAllSubtitlesKept(kept, selectedItem?.sourceModel?.subtitleStreams.length ?? 0));

  /// Copies or converts audio track [k] ([AudioMode.passthrough] or
  /// [AudioMode.convert]); the same mode as Output → Audio keeps no override.
  void setAudioTrackMode(int k, AudioMode mode) {
    if (mode == AudioMode.convert) {
      convertAudioTracks([k]);
    } else {
      _setTrackSelection(trackSelection.withAudioMode(k, mode, _encodingSettings.audioMode));
    }
  }

  /// The Track selection row's summary ("All tracks kept", "Audio 1 of 2
  /// · Subtitles 0 of 3").
  String get trackSelectionSummary => describeTrackSelection(
      selectedItem?.sourceModel, trackSelection, _encodingSettings,
      restoredStream: restoredAudioStream);

  /// The other queued videos with the selected one's tracks
  /// ([TrackSignature]), which "Apply to N other videos" changes: not the
  /// selected one, and not one that is processing or done.
  List<QueueItem> get trackSelectionMatches {
    final model = selectedItem?.sourceModel;
    if (model == null) return const [];
    final signature = TrackSignature(model);
    if (!signature.hasTracks) return const [];
    final selectedId = selectedItem!.id;
    return [
      for (final q in _queue)
        if (q.id != selectedId &&
            q.status != QueueItemStatus.processing &&
            q.status != QueueItemStatus.completed &&
            q.sourceModel != null &&
            TrackSignature(q.sourceModel!) == signature)
          q,
    ];
  }

  /// Gives every [trackSelectionMatches] video the selected one's track
  /// selection; returns how many changed.
  int applyTrackSelectionToMatching() {
    final selection = trackSelection;
    final matches = trackSelectionMatches;
    for (final q in matches) {
      q.trackSelection = selection;
    }
    if (matches.isNotEmpty) {
      _logMessages.add(LogMessage(
        level: LogLevel.info,
        message: 'Track selection applied to ${matches.length} other '
            '${matches.length == 1 ? 'video' : 'videos'} with the same tracks.',
      ));
      notifyListeners();
    }
    return matches.length;
  }

  /// Converts the selected video's audio tracks [streams] (the pre-run
  /// check's "Convert only the tracks that can't be copied"), with a Convert
  /// codec the container holds: Output → Audio's, or its fallback for the
  /// container when it can't (the worker would refuse the job otherwise).
  void convertAudioTracks(List<int> streams) {
    var next = trackSelection;
    for (final k in streams) {
      next = next.withAudioMode(k, AudioMode.convert, _encodingSettings.audioMode);
    }
    final settings = _encodingSettings;
    if (!settings.audioCodec.supportsContainer(settings.container)) {
      updateEncodingSettings(
          settings.copyWith(audioCodec: settings.audioCodec.fallbackFor(settings.container)));
    }
    _setTrackSelection(next);
  }

  /// Sets the advanced mode.
  void setAdvancedMode(bool advanced) {
    _advancedMode = advanced;
    notifyListeners();
  }

  // ============================================================================
  // QUEUE PROCESSING
  // ============================================================================

  /// Starts processing all ready items in the queue.
  Future<void> startQueueProcessing() async {
    if (!canProcess || _isQueueProcessing) return;

    // Reset completed/cancelled items to ready so they get reprocessed
    for (final item in _queue) {
      if (item.canReprocess) {
        item.status = QueueItemStatus.ready;
        item.errorMessage = null;
      }
    }

    _isQueueProcessing = true;
    _currentProcessingIndex = -1;
    _sleepGuardWarned = false;
    // The queue needs the machine: a timed preview stops encoding (its
    // window keeps what it has).
    unawaited(timedPreview.cancelEncode());
    _logMessages.clear();
    // An unreadable source's log (its reason, the worker's lines) is kept:
    // it is still failed, and its failure log is written from it.
    _itemLogs.removeWhere((id, _) =>
        !_queue.any((q) => q.id == id && q.analysisFailed));
    _clearShutdown();
    notifyListeners();

    await _processNextItem();
  }

  /// The user is back at the machine: drop any pending shutdown and its error.
  void _clearShutdown() {
    _shutdownTimer?.cancel();
    _shutdownTimer = null;
    _shutdownSecondsLeft = null;
    _shutdownError = null;
  }

  /// The timed preview's clips are of one video: another selected (or the
  /// selection removed) clears them, whichever path changed it (task #169).
  @override
  void notifyListeners() {
    final clipsOf = timedPreview.sourceId;
    if (clipsOf != null && clipsOf != _selectedItemId) {
      unawaited(timedPreview.clearClips());
    }
    _reconcileSleepGuard();
    super.notifyListeners();
  }

  /// Whether the computer must stay awake (issue #322): a queue run (the wait
  /// for a timestamp check included), a cancel finishing its partial file,
  /// the shutdown countdown (which starts after the run has stopped, and
  /// would never end in a shutdown if the machine slept), a DVD import.
  /// Previews, detectors and scans are short, or the user is there.
  bool get wantsAwake =>
      _isQueueProcessing ||
      _state == ProcessingState.cancelling ||
      _shutdownSecondsLeft != null ||
      isExtracting;

  /// Hold or release the sleep guard to match [wantsAwake]. Every start and
  /// stop path ends in [notifyListeners], so none can forget it; the guard
  /// acts only on a change. A failure is logged once a run, never a refusal.
  void _reconcileSleepGuard() {
    if (_disposed) return;
    final awake = wantsAwake;
    final reason = _isQueueProcessing || _shutdownSecondsLeft != null
        ? 'VapourBox is processing a video queue'
        : 'VapourBox is importing a DVD title';
    unawaited(_sleepGuard.setHeld(awake, reason: reason).then((problem) {
      if (problem == null || _sleepGuardWarned || _disposed) return;
      _sleepGuardWarned = true;
      _logMessages.add(LogMessage(
        level: LogLevel.warning,
        message: "Couldn't keep the computer awake ($problem). Turn off "
            'automatic sleep while the queue runs, or it may stop part-way.',
      ));
      notifyListeners();
    }, onError: (Object e) {}));
  }

  /// The timed preview's range from the playhead (task #169), or null when
  /// the selected video can't be previewed yet.
  TimedPreviewRange? get timedPreviewRangeNow {
    final item = selectedItem;
    final info = item?.videoInfo;
    if (item == null || info == null || item.analysisFailed) return null;
    return timedPreviewRange(
      playhead: item.seeksAllowed
          ? FrameMath.frameForPosition(item.scrubberPosition, info.frameCount)
          : 0,
      seconds: timedPreview.seconds,
      fps: info.frameRate,
      frameCount: info.frameCount,
      inFrame: item.inPointFrame,
      outFrame: item.outPointFrame,
    );
  }

  /// Whether the Preview button (and Space) can start a clip now.
  bool get canStartTimedPreview =>
      !_isQueueProcessing && timedPreviewRangeNow != null;

  /// Encodes [TimedPreviewController.seconds] from the playhead with the
  /// current settings and plays it in the player window (task #169).
  Future<void> startTimedPreview() async {
    final item = selectedItem;
    final range = timedPreviewRangeNow;
    if (item == null || range == null || _isQueueProcessing) return;
    final fps = item.videoInfo!.frameRate;
    final at = formatTimecode(range.startFrame / fps);
    final seconds = range.frameCount / fps;
    final previewId = const Uuid().v4();
    await timedPreview.start(TimedPreviewRequest(
      job: (outputPath) => encodeJobFor(
        item,
        id: previewId,
        outputPath: outputPath,
        startFrame: range.startFrame,
        endFrame: range.endFrame,
        totalFrames: range.frameCount,
        previewClip: true,
      ),
      seconds: seconds,
      title: '${item.filename} at $at (${seconds.toStringAsFixed(seconds < 10 ? 1 : 0)} s)',
      viewMode: _previewViewMode.name,
      theme: ThemeService.instance.theme.name,
      seeksAllowed: item.seeksAllowed ? null : item.continuityReady,
      sourceId: item.id,
    ));
  }

  /// `m:ss.s`, or `h:mm:ss.s` past an hour.
  static String formatTimecode(double seconds) {
    final t = seconds < 0 ? 0.0 : seconds;
    final h = t ~/ 3600;
    final m = (t - h * 3600) ~/ 60;
    final s = t - h * 3600 - m * 60;
    final ss = s.toStringAsFixed(1).padLeft(4, '0');
    return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$ss' : '$m:$ss';
  }

  /// The encode job for [item] with the current settings: the queue's job,
  /// and the timed preview's (task #169), which marks it `previewClip` and
  /// gives its own range and output. One builder, so a preview processes
  /// exactly what the export will.
  VideoJob encodeJobFor(
    QueueItem item, {
    String? id,
    required String outputPath,
    int? startFrame,
    int? endFrame,
    int? totalFrames,
    bool subtitleOnly = false,
    bool previewClip = false,
  }) {
    final tff = _getEffectiveFieldOrder(item) == FieldOrder.topFieldFirst;
    return VideoJob(
      id: id ?? item.id,
      inputPath: item.decodePath,
      source: item.sourceModel,
      continuityChecked: item.continuityChecked,
      outputPath: outputPath,
      qtgmcParameters: _qtgmcParams.copyWith(tff: tff),
      processingPipeline: _processingPipeline.copyWith(
        deinterlace: _processingPipeline.deinterlace.copyWith(tff: tff),
      ),
      encodingSettings: _encodingSettings,
      detectedFieldOrder: _getEffectiveFieldOrder(item),
      totalFrames: totalFrames,
      inputFrameRate: item.videoInfo?.frameRate,
      inputWidth: item.videoInfo?.width,
      inputHeight: item.videoInfo?.height,
      inputPixelFormat: item.videoInfo?.pixelFormat,
      startFrame: startFrame,
      endFrame: endFrame,
      // A preview clip carries no subtitles (the worker drops them anyway).
      subtitleSettings: _processingPipeline.subtitles.enabled && !previewClip
          ? SubtitleSettingsDto.fromSubtitleParameters(
              _processingPipeline.subtitles)
          : null,
      subtitleOnly: subtitleOnly,
      inputSar: item.videoInfo?.sar,
      inputColorMatrix: item.videoInfo?.colorMatrix,
      inputColorPrimaries: item.videoInfo?.colorPrimaries,
      inputColorTransfer: item.videoInfo?.colorTransfer,
      inputColorRange: item.videoInfo?.colorRange,
      // Burn-in is per job by design: a path held in settings would apply one
      // file's subtitles to every video in a batch.
      burnInSubtitlePath: previewClip ||
              _processingPipeline.subtitles.burnInPath.trim().isEmpty
          ? null
          : _processingPipeline.subtitles.burnInPath.trim(),
      // Per video, never per preset: a factor log belongs to one film.
      pitchFactorsPath: item.pitchFactorsPath,
      // Track selection (task #185): per video too. The worker normalises it
      // and is the one decision of what each stream becomes.
      droppedAudioStreams: item.trackSelection.droppedAudioWire,
      droppedSubtitleStreams: item.trackSelection.droppedSubtitlesWire,
      audioStreamModes: item.trackSelection.audioModesWire(_encodingSettings.audioMode),
      // Per machine, never per preset (issue #314).
      stallTimeoutSecs: _stallTimeoutSecs(),
      previewClip: previewClip,
    );
  }

  /// Processes the next ready item in the queue.
  Future<void> _processNextItem() async {
    // Find next ready item (not failed — failed items require explicit retry)
    final nextIndex = _queue.indexWhere((q) => q.status == QueueItemStatus.ready);

    if (nextIndex == -1) {
      // No more items to process
      final hasFailed = _queue.any((q) => q.status == QueueItemStatus.failed);
      // Read before _stopProcessing disarms it. A failed item still shuts down:
      // the queue ran to its end, and an overnight run is exactly when nobody
      // is there to retry it.
      final shutDown = _shutdownWhenDone;
      _stopProcessing(
        state: hasFailed ? ProcessingState.failed : ProcessingState.completed,
      );
      if (shutDown) _startShutdownCountdown();
      notifyListeners();
      return;
    }

    _currentProcessingIndex = nextIndex;
    final item = _queue[nextIndex];
    _runItemId = item.id;
    _runJobStarted = false;
    _runOutputBefore = null;

    // Never run a job without a model (task #85): the worker would probe
    // again, fail the same way, and guess the count by decoding.
    if (item.analysisFailed) {
      item.status = QueueItemStatus.failed;
      item.errorMessage ??= 'Could not read this video: ${item.sourceError}';
      notifyListeners();
      await _processNextItem();
      return;
    }

    _currentItemLog = _itemLogs[item.id] = [];

    // Mark as processing
    item.status = QueueItemStatus.processing;
    _state = ProcessingState.preparingJob;
    _currentProgress = null;
    notifyListeners();

    // A job decodes and seeks the whole source: it waits for the reset scan,
    // then reads whatever the item is decoded from (task #55). Cancelling
    // while it waits returns the queue to idle; the item never started.
    if (item.continuityPending) {
      final cancelled = Completer<void>();
      _continuityWait = (item: item, cancelled: cancelled);
      _logForItem(LogMessage(
        level: LogLevel.info,
        message: '${item.filename}: waiting for its timestamp check to finish',
      ));
      notifyListeners();
      await Future.any([item.continuityReady, cancelled.future]);
      _continuityWait = null;
      if (cancelled.isCompleted || _disposed) {
        _stopProcessing(state: ProcessingState.cancelled);
        _enterCancelled();
        notifyListeners();
        return;
      }
      if (!_queue.contains(item)) {
        await _processNextItem();
        return;
      }
    }

    // The frame range from the in/out points: the frames the preview showed
    // there (QueueItem.inPointFrame / outPointFrame). The trimmed count makes
    // pipe_source build the right clip length and the progress accurate.
    final startFrame = item.inPointFrame;
    final endFrame = item.outPointFrame;
    final trimmedFrameCount = item.trimmedFrameCount;

    // Subtitle-only mode: no video processing passes enabled, only subtitles
    // Audio restoration needs the full job (it renders the output's
    // soundtrack), so it rules out subtitle-only mode.
    final isSubtitleOnly = _processingPipeline.isSubtitleOnly;
    _lastJobSubtitleOnly = isSubtitleOnly &&
        _processingPipeline.subtitles.output == SubtitleOutput.srtFile;

    // Ensure output path matches current settings (guards against stale extensions)
    item.outputPath = _generateOutputPath(item.inputPath);

    // Build job configuration
    final job = encodeJobFor(
      item,
      outputPath: item.outputPath,
      startFrame: startFrame,
      endFrame: endFrame,
      totalFrames: trimmedFrameCount ?? item.videoInfo?.frameCount,
      subtitleOnly: isSubtitleOnly,
    );

    // Record the audio config each file is actually encoded with. If a file's
    // audio unexpectedly reverts to copy (issue #12), this line pins down which
    // file and what settings were used, directly from the user's log.
    _logForItem(LogMessage(
      level: LogLevel.info,
      message: 'Encoding ${item.filename} audio: '
          '${_audioSettingsSummary(_encodingSettings)}',
    ));

    try {
      _state = ProcessingState.processing;
      _runOutputBefore = _modifiedOrNull(item.outputPath);
      _runJobStarted = true;
      notifyListeners();

      await _workerManager.startJob(job);
    } catch (e) {
      item.status = QueueItemStatus.failed;
      item.errorMessage = 'Failed to start processing: $e';
      _logForItem(LogMessage(
        level: LogLevel.error,
        message: 'Failed to start processing ${item.filename}: $e',
      ));
      // Continue with next item
      await _processNextItem();
    }
  }

  /// Handles completion of a queue item.
  Future<void> _handleQueueItemCompletion(CompletionResult result) async {
    if (_currentProcessingIndex < 0 || _currentProcessingIndex >= _queue.length) {
      // A completion with no item to attribute it to. Dropping it silently is
      // what poisons the app: both latches stay set, `canProcess` stays false
      // and `startQueueProcessing` returns at its guard, so the UI spins with
      // Start disabled and no way back short of a restart.
      //
      // The event is unattributable, not meaningless — the worker has stopped.
      // Stand down rather than latch.
      _stopProcessing();
      notifyListeners();
      return;
    }

    final item = _queue[_currentProcessingIndex];

    if (result.cancelled) {
      item.status = QueueItemStatus.cancelled;
      // Cancel stops the whole queue; remaining ready items stay ready for a
      // later Start. _stopProcessing runs after the status is set, so this item
      // is not caught by its rescue of stranded `processing` items. The panel
      // stays up on `cancelled` until the user presses Done (task #148).
      _stopProcessing(state: ProcessingState.cancelled);
      _enterCancelled();
    } else if (result.success) {
      item.status = QueueItemStatus.completed;
      // Process next item
      await _processNextItem();
      return; // Don't notify yet, _processNextItem will
    } else {
      item.status = QueueItemStatus.failed;
      item.errorMessage = result.errorMessage ?? 'Processing failed';
      _logForItem(LogMessage(
        level: LogLevel.error,
        message: '${item.filename}: ${item.errorMessage}',
      ));
      // Process next item
      await _processNextItem();
      return; // Don't notify yet, _processNextItem will
    }

    notifyListeners();
  }

  /// Return the queue to a state the user can act on.
  ///
  /// Every path that stops processing goes through here, so recovery cannot be
  /// forgotten on one of them. In particular it rescues items stranded in
  /// `processing`: that status is neither `canProcess` nor `canReprocess`, so
  /// `startQueueProcessing`'s reset loop skips it and the item can never be run
  /// again — the queue stays permanently unusable for that file.
  void _stopProcessing({ProcessingState state = ProcessingState.idle}) {
    for (final item in _queue) {
      if (item.status == QueueItemStatus.processing) {
        item.status = QueueItemStatus.ready;
      }
    }
    _isQueueProcessing = false;
    _currentProcessingIndex = -1;
    _state = state;
    _shutdownWhenDone = false;
    _currentItemLog = null;
  }

  /// Add to the shared log and to the current video's own; given an [item],
  /// to that item's own log (outside a run too, e.g. at analysis).
  void _logForItem(LogMessage message, {QueueItem? item}) {
    _logMessages.add(message);
    if (item == null) {
      _appendItemLog(message);
    } else {
      // Only [item]'s own log: never the video being encoded meanwhile,
      // whose failure log must hold only its own lines.
      _appendItemLog(message, log: _itemLogs.putIfAbsent(item.id, () => []));
    }
  }

  void _appendItemLog(LogMessage message, {List<LogMessage>? log}) {
    log ??= _currentItemLog;
    if (log == null) return;
    log.add(message);
    if (log.length > FailureLogWriter.maxLines) {
      log.removeRange(0, log.length - FailureLogWriter.maxLines);
    }
  }

  /// Write each failed video's log beside its output, so an unattended
  /// shutdown doesn't take the only record of why it failed with it.
  Future<void> _writeFailureLogs() async {
    for (final item in _queue) {
      if (item.status != QueueItemStatus.failed) continue;
      final written = await FailureLogWriter.write(
        inputPath: item.inputPath,
        outputPath: item.outputPath,
        errorMessage: item.errorMessage,
        messages: _itemLogs[item.id] ?? const [],
      );
      _logMessages.add(LogMessage(
        level: written == null ? LogLevel.warning : LogLevel.info,
        message: written == null
            ? 'Could not write a log file for ${item.filename}'
            : 'Wrote ${item.filename} failure log to $written',
      ));
    }
  }

  // ============================================================================
  // SHUT DOWN WHEN DONE
  // ============================================================================

  /// Arm or disarm shutting down when the queue finishes.
  ///
  /// Arming checks first that the shutdown would actually happen, and stays
  /// disarmed if not — see [SystemShutdown.check]. Returns the reason it could
  /// not arm, or null.
  Future<String?> setShutdownWhenDone(bool value) async {
    if (!value || !_isQueueProcessing) {
      _shutdownWhenDone = false;
      notifyListeners();
      return null;
    }
    final problem = await _systemShutdown.check();
    // The queue may have finished while a permission prompt was up; arming
    // then would carry over to the next run.
    if (_disposed || !_isQueueProcessing) return problem;
    _shutdownWhenDone = problem == null;
    notifyListeners();
    return problem;
  }

  void _startShutdownCountdown() {
    _shutdownTimer?.cancel();
    _shutdownError = null;
    _shutdownSecondsLeft = shutdownCountdown.inSeconds;
    _logMessages.add(LogMessage(
      level: LogLevel.info,
      message: 'Queue finished; shutting down in $_shutdownSecondsLeft seconds '
          'unless cancelled.',
    ));
    _shutdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final left = (_shutdownSecondsLeft ?? 1) - 1;
      if (left <= 0) {
        shutDownNow();
      } else {
        _shutdownSecondsLeft = left;
        notifyListeners();
      }
    });
  }

  /// Stop a pending shutdown. The computer stays on.
  void cancelShutdown() {
    if (_shutdownSecondsLeft == null) return;
    _shutdownTimer?.cancel();
    _shutdownTimer = null;
    _shutdownSecondsLeft = null;
    _logMessages.add(LogMessage(
      level: LogLevel.info,
      message: 'Shutdown cancelled.',
    ));
    notifyListeners();
  }

  /// Skip the rest of the countdown and shut down.
  Future<void> shutDownNow() async {
    if (_shutdownSecondsLeft == null) return;
    _shutdownTimer?.cancel();
    _shutdownTimer = null;
    _shutdownSecondsLeft = null;
    notifyListeners();

    await _writeFailureLogs();
    final problem = await _systemShutdown.shutDown();
    if (problem == null || _disposed) return;
    _shutdownError = problem;
    _logMessages.add(LogMessage(
      level: LogLevel.warning,
      message: 'Could not shut down: $problem',
    ));
    notifyListeners();
  }

  /// Gets the effective field order for a queue item.
  FieldOrder _getEffectiveFieldOrder(QueueItem item) {
    if (_autoFieldOrder && item.videoInfo?.fieldOrder != null) {
      return item.videoInfo!.fieldOrder!;
    }
    return _manualFieldOrder;
  }

  /// Cancels queue processing.
  Future<void> cancelQueueProcessing() async {
    if (!_isQueueProcessing) return;

    await _workerManager.cancel();
  }

  /// Legacy method for compatibility - starts queue processing.
  Future<void> startProcessing() async {
    await startQueueProcessing();
  }

  /// Cancels the current job.
  Future<void> cancelProcessing() async {
    if (!_state.canCancel) return;

    // Waiting for a source's reset scan: no worker is running yet.
    final wait = _continuityWait;
    if (wait != null) {
      if (!wait.cancelled.isCompleted) wait.cancelled.complete();
      return;
    }

    _state = ProcessingState.cancelling;
    notifyListeners();

    if (_isQueueProcessing) {
      await cancelQueueProcessing();
    } else {
      await _workerManager.cancel();
    }

    // A completion emitted during the cancel is delivered asynchronously
    // (broadcast stream), so checking immediately races it — and winning that
    // race is worse than losing it: the queue's own handler never runs, the item
    // is never marked `cancelled`, and recovery happens by fallback instead of
    // by design. Give delivery a turn of the event loop first.
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    // By now a completion should have retired the `cancelling` latch. If one
    // never arrived, stand down anyway: `cancelling` is neither `idle` nor in
    // `canCancel`, so staying there disables Start *and* Cancel with no way back
    // short of restarting the app. A missed event should cost the user a
    // mislabelled item, not a dead window.
    if (_state == ProcessingState.cancelling) {
      _logMessages.add(LogMessage(
        level: LogLevel.warning,
        message: 'Cancellation completed without a result from the worker; '
            'stopping.',
      ));
      _stopProcessing(state: ProcessingState.cancelled);
      _enterCancelled();
      notifyListeners();
    }
  }

  /// The run was cancelled: note whether its partial output was kept, for
  /// the progress panel's Cancelled step (task #148).
  void _enterCancelled() {
    _state = ProcessingState.cancelled;
    _runOutputExists = _cancelledJobWroteOutput();
  }

  /// Whether the cancelled job wrote its output. A file already at that path
  /// from an earlier run (the job was cancelled before its encode began, or
  /// while waiting for its timestamp check) is not the job's partial output,
  /// and must never be offered for deletion as one.
  bool _cancelledJobWroteOutput() {
    final out = runOutputPath;
    if (!_runJobStarted || out == null || out.isEmpty) return false;
    final now = _modifiedOrNull(out);
    if (now == null) return false;
    // The encoder truncates and rewrites the file, which moves its time.
    return _runOutputBefore == null || now != _runOutputBefore;
  }

  static DateTime? _modifiedOrNull(String? filePath) {
    if (filePath == null || filePath.isEmpty) return null;
    try {
      final stat = File(filePath).statSync();
      return stat.type == FileSystemEntityType.file ? stat.modified : null;
    } on FileSystemException {
      return null;
    }
  }

  /// Delete the partial output a cancelled run left (task #148). Returns the
  /// reason it could not, or null.
  Future<String?> deletePartialOutput() async {
    final out = runOutputPath;
    if (_state != ProcessingState.cancelled ||
        !_runOutputExists ||
        out == null ||
        out.isEmpty) {
      return null;
    }
    try {
      final file = File(out);
      if (await file.exists()) await file.delete();
    } on FileSystemException catch (e) {
      final reason = e.osError?.message ?? e.message;
      _logMessages.add(LogMessage(
        level: LogLevel.warning,
        message: 'Could not delete the partial output $out: $reason',
      ));
      notifyListeners();
      return reason;
    }
    _runOutputExists = false;
    _logMessages.add(LogMessage(
      level: LogLevel.info,
      message: 'Deleted the partial output $out',
    ));
    notifyListeners();
    return null;
  }

  /// Retries all failed items in the queue.
  Future<void> retryFailed() async {
    if (_isQueueProcessing) return;
    _clearShutdown();

    // Unreadable sources are analysed again first (task #85); one that still
    // can't be read stays failed with its reason.
    for (final item in _queue.where((q) => q.analysisFailed).toList()) {
      await reanalyzeItem(item.id);
    }
    if (_isQueueProcessing) return;

    // Reset failed items to ready
    for (final item in _queue) {
      if (item.status == QueueItemStatus.failed && !item.analysisFailed) {
        item.status = QueueItemStatus.ready;
        item.errorMessage = null;
      }
    }

    _isQueueProcessing = true;
    _currentProcessingIndex = -1;
    _logMessages.clear();
    _state = ProcessingState.preparingJob;
    notifyListeners();

    await _processNextItem();
  }

  /// Resets after completion or failure.
  void reset() {
    _clearShutdown();
    _state = ProcessingState.idle;
    _runItemId = null;
    _runJobStarted = false;
    _runOutputBefore = null;
    _runOutputExists = false;
    _currentProgress = null;
    _isQueueProcessing = false;
    _currentProcessingIndex = -1;

    // Reset queue item statuses for failed/cancelled items to ready. An
    // unreadable source stays failed: it has no model to run a job with.
    for (final item in _queue) {
      if (item.analysisFailed) continue;
      if (item.status == QueueItemStatus.failed ||
          item.status == QueueItemStatus.cancelled) {
        item.status = QueueItemStatus.ready;
        item.errorMessage = null;
      }
    }

    notifyListeners();
  }

  String _getOutputExtension() => '.${_encodingSettings.container.extension}';

  /// Generates the output path based on encoding settings and input path.
  String _generateOutputPath(String inputPath) {
    final inputFile = File(inputPath);
    final inputBaseName = path.basenameWithoutExtension(inputPath);

    // Use custom output directory or same as input
    final outputDir = _encodingSettings.outputDirectory ?? inputFile.parent.path;

    // Generate filename from pattern
    final outputFilename = _encodingSettings.generateOutputFilename(inputBaseName);

    // Subtitle-only with SRT output: use .srt extension
    final isSubtitleOnly = _processingPipeline.isSubtitleOnly;
    if (isSubtitleOnly && _processingPipeline.subtitles.output == SubtitleOutput.srtFile) {
      return path.join(outputDir, '$outputFilename.srt');
    }

    // Add extension based on container
    final ext = _getOutputExtension();

    // Use path.join so the separator matches the platform (backslash on Windows)
    // instead of producing mixed separators like "D:\dir/file.mov".
    return path.join(outputDir, '$outputFilename$ext');
  }

  /// Regenerates the output paths for all queue items when settings change.
  void _regenerateOutputPath() {
    for (final item in _queue) {
      item.outputPath = _generateOutputPath(item.inputPath);
    }
  }

  // ============================================================================
  // DVD AND FOLDER IMPORT
  // ============================================================================

  /// Detect mounted DVD discs.
  Future<List<DvdDisc>> detectDiscs() async {
    return _discDetector.detectDiscs();
  }

  /// Open a DVD disc: enumerate titles, show picker, extract, add to queue.
  /// Returns the DvdInfo for the caller to show the title picker.
  Future<DvdInfo> getDvdInfo(String mountPoint) async {
    return _dvdService.getTitleInfo(mountPoint);
  }

  /// Extract a DVD title and add the extracted file to the queue.
  Future<void> addDvdTitle({
    required DvdInfo dvdInfo,
    required int titleIndex,
    int? startChapter,
    int? endChapter,
  }) async {
    // Create temp file for the extraction.
    // Sanitize volume label to remove characters illegal in filenames (e.g., ":" from "D:\").
    final safeLabel = dvdInfo.volumeLabel.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final tempFile = File(
      await TempDirectoryService.instance.filePath(
        'vapourbox_dvd_${safeLabel}_t${titleIndex}_${DateTime.now().millisecondsSinceEpoch}.mpg',
      ),
    );

    final dvdSourceInfo = DvdSourceInfo(
      volumeLabel: dvdInfo.volumeLabel,
      titleIndex: titleIndex,
      startChapter: startChapter,
      endChapter: endChapter,
      tempFilePath: tempFile.path,
    );

    // Create queue item with "extracting" status
    final outputPath = _generateOutputPath(tempFile.path);
    final item = QueueItem(
      inputPath: tempFile.path,
      outputPath: outputPath,
      dvdSourceInfo: dvdSourceInfo,
      status: QueueItemStatus.pending,
    );
    _queue.add(item);

    _selectedItemId ??= item.id;

    notifyListeners();

    // Extract the title
    item.status = QueueItemStatus.extracting;
    item.extractionProgress = 0.0;
    _logMessages.add(LogMessage(
      level: LogLevel.info,
      message: 'Extracting ${dvdSourceInfo.displayName}...',
    ));
    notifyListeners();

    final extractionLog = <String>[];

    try {
      await for (final progress in _dvdService.extractTitle(
        mountPoint: dvdInfo.devicePath,
        titleIndex: titleIndex,
        startChapter: startChapter,
        endChapter: endChapter,
        outputPath: tempFile.path,
      )) {
        if (progress.isLog) {
          // Forward worker log messages to both the app log and the extraction log
          final level = LogLevel.fromString(progress.logLevel ?? 'info');
          _logMessages.add(LogMessage(
            level: level,
            message: progress.logMessage ?? '',
          ));
          extractionLog.add('[${progress.logLevel}] ${progress.logMessage}');
          notifyListeners();
          continue;
        }

        if (progress.isError) {
          extractionLog.add('[error] ${progress.error}');
          item.status = QueueItemStatus.failed;
          item.errorMessage = _buildExtractionErrorMessage(
            progress.error ?? 'Extraction failed',
            extractionLog,
          );
          _logMessages.add(LogMessage(
            level: LogLevel.error,
            message: 'DVD extraction failed: ${progress.error}',
          ));
          notifyListeners();
          return;
        }

        // Update extraction progress on the queue item
        item.extractionProgress = progress.progress;
        notifyListeners();
      }

      _logMessages.add(LogMessage(
        level: LogLevel.info,
        message: 'Extraction complete: ${dvdSourceInfo.displayName}',
      ));

      // Now analyze the extracted file
      await _analyzeQueueItem(item);
    } catch (e) {
      extractionLog.add('[exception] $e');
      item.status = QueueItemStatus.failed;
      item.errorMessage = _buildExtractionErrorMessage(
        'Extraction failed: $e',
        extractionLog,
      );
      _logMessages.add(LogMessage(
        level: LogLevel.error,
        message: 'DVD extraction failed: $e',
      ));
      notifyListeners();
    }
  }

  /// Add a folder: if it's a ripped DVD, treat as DVD; otherwise scan for videos.
  Future<void> addFolder(String folderPath) async {
    // Check if this is a ripped DVD (a VIDEO_TS directory, a folder containing
    // one, or a flat rip holding the VIDEO_TS contents directly).
    final dvdMountPoint = await DiscDetector.findDvdRoot(folderPath);
    if (dvdMountPoint != null) {
      // Route to DVD enumeration flow — caller should show title picker
      // We throw a special exception that the UI can catch to show the DVD picker
      throw DvdFolderDetected(mountPoint: dvdMountPoint);
    }

    // Generic folder: scan for video files
    final videoPaths = await _scanFolderForVideos(folderPath);
    if (videoPaths.isEmpty) {
      _logMessages.add(LogMessage(
        level: LogLevel.warning,
        message: 'No video files found in folder',
      ));
      notifyListeners();
      return;
    }

    await addMultipleToQueue(videoPaths);
  }

  /// Recursively scan a folder for video files.
  Future<List<String>> _scanFolderForVideos(String folderPath) async {
    final videoExtensions = {
      '.avi', '.mov', '.mp4', '.mkv', '.mxf', '.m2v', '.mpg', '.mpeg',
      '.ts', '.vob', '.dv', '.mts', '.m2ts', '.wmv', '.webm', '.flv',
    };

    final videoPaths = <String>[];
    final dir = Directory(folderPath);

    if (!await dir.exists()) return videoPaths;

    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        final ext = path.extension(entity.path).toLowerCase();
        if (videoExtensions.contains(ext)) {
          videoPaths.add(entity.path);
        }
      }
    }

    // Sort by name for consistent ordering
    videoPaths.sort();
    return videoPaths;
  }

  /// Build a detailed error message that includes the extraction log trail.
  String _buildExtractionErrorMessage(String summary, List<String> log) {
    if (log.isEmpty) return summary;
    return '$summary\n\nExtraction log:\n${log.join('\n')}';
  }

  /// Delete the extracted temp file for a single DVD queue item.
  void _cleanupDvdTempFile(QueueItem item) {
    // The joined copy of a source whose timestamps reset is a temp file too.
    item.continuityProxy?.delete();
    item.continuityProxy = null;
    if (item.dvdSourceInfo == null) return;
    final tempFile = File(item.dvdSourceInfo!.tempFilePath);
    if (tempFile.existsSync()) {
      try {
        tempFile.deleteSync();
      } catch (_) {
        // Ignore cleanup errors
      }
    }
  }

  /// Clean up any remaining DVD temp files (called on dispose).
  void _cleanupDvdTempFiles() {
    for (final item in _queue) {
      _cleanupDvdTempFile(item);
    }
  }

  // ============================================================================
  // PRESET MANAGEMENT
  // ============================================================================

  /// Get all available presets.
  List<ProcessingPreset> get availablePresets => PresetService.instance.presets;

  /// Load a preset, applying its settings.
  void loadPreset(ProcessingPreset preset) {
    _processingPipeline = preset.pipeline;
    _qtgmcParams = preset.pipeline.deinterlace;
    // A preset that names no output folder keeps the one the user chose:
    // built-in presets name none, and loading one used to reset the folder
    // to "same as input" (issue #264). A preset with a folder still sets it.
    _encodingSettings = preset.encodingSettings.outputDirectory == null
        ? preset.encodingSettings
            .copyWith(outputDirectory: _encodingSettings.outputDirectory)
        : preset.encodingSettings;
    _saveEncodingSettings(_encodingSettings);
    _expandedRow = null;

    // Clear dynamic params cache to force refresh
    _dynamicParams.clear();

    // Preset application replaces audio settings wholesale; log the result so
    // an unexpected audio config is traceable from the log (issue #12).
    _logMessages.add(LogMessage(
      level: LogLevel.info,
      message: 'Preset "${preset.name}" applied; audio now: '
          '${_audioSettingsSummary(_encodingSettings)}',
    ));

    notifyListeners();
    _requestPreviewUpdate();
  }

  /// Save current settings as a new preset.
  Future<ProcessingPreset> saveAsPreset(String name, {String? description}) async {
    final preset = ProcessingPreset(
      name: name,
      description: description,
      pipeline: _processingPipeline,
      encodingSettings: _encodingSettings,
    );

    await PresetService.instance.savePreset(preset);
    // The preset menu is built from the service, so it has to be told — this
    // was missing, and a newly saved preset only appeared after some unrelated
    // change happened to rebuild the toolbar.
    notifyListeners();
    return preset;
  }

  /// Install a preset read from a file, and tell the UI it exists.
  ///
  /// Deliberately does not apply it: importing is "add this to my presets",
  /// and replacing the user's current pipeline as a side effect of that would
  /// be destructive with no undo. The menu is one click away.
  Future<ProcessingPreset> importPreset(
    PresetImportPreview preview, {
    bool stripCustomCode = false,
  }) async {
    final imported = await PresetService.instance
        .commitImport(preview, stripCustomCode: stripCustomCode);
    notifyListeners();
    return imported;
  }

  /// Update an existing user preset with current settings.
  Future<void> updatePreset(ProcessingPreset existing) async {
    final updated = existing.copyWith(
      pipeline: _processingPipeline,
      encodingSettings: _encodingSettings,
    );
    await PresetService.instance.savePreset(updated);
    notifyListeners();
  }

  /// Delete a user preset.
  Future<void> deletePreset(ProcessingPreset preset) async {
    if (preset.isBuiltIn) return;
    await PresetService.instance.deletePreset(preset);
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _progressSub?.cancel();
    _logSub?.cancel();
    _completionSub?.cancel();
    _previewDebounceTimer?.cancel();
    _zoomDebounceTimer?.cancel();
    _shutdownTimer?.cancel();
    unawaited(_sleepGuard
        .setHeld(false, reason: '')
        .then((_) {}, onError: (Object _) {}));
    _workerManager.dispose();
    _previewGenerator.dispose();
    timedPreview.dispose();
    _cleanupDvdTempFiles();
    _queue.forEach(_stopContinuityScan);
    super.dispose();
  }
}

/// Exception thrown when a dropped folder turns out to be a DVD (VIDEO_TS).
/// The UI catches this to show the DVD title picker instead.
class DvdFolderDetected implements Exception {
  final String mountPoint;
  const DvdFolderDetected({required this.mountPoint});

  @override
  String toString() => 'DvdFolderDetected: $mountPoint';
}
