import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../models/progress_info.dart';
import '../../models/timed_preview.dart';
import '../../models/video_job.dart';
import '../job_runner.dart';
import '../temp_directory_service.dart';
import '../worker_manager.dart';
import 'preview_window_host.dart';
import 'timed_preview_protocol.dart';

/// What the main window asks the controller to preview.
class TimedPreviewRequest {
  /// The encode job for [outputPath] (`MainViewModel.encodeJobFor`, marked
  /// `previewClip`).
  final VideoJob Function(String outputPath) job;

  /// The clip's length in seconds (its source frames over the source rate).
  final double seconds;
  final String title;

  /// `ComparisonViewMode.name` and `AppTheme.name`.
  final String viewMode;
  final String theme;

  /// Completes when the source may be seeked (task #55's reset scan);
  /// null when it already may.
  final Future<void>? seeksAllowed;

  /// The video it is of (`QueueItem.id`): a clip of another video clears
  /// the list first.
  final String? sourceId;

  const TimedPreviewRequest({
    this.sourceId,
    required this.job,
    required this.seconds,
    required this.title,
    required this.viewMode,
    required this.theme,
    this.seeksAllowed,
  });
}

/// A recent clip: its file, what it shows and how far its encode got.
class _Clip {
  _Clip({
    required this.id,
    required this.path,
    required this.title,
    required this.seconds,
    required this.viewMode,
    required this.recordedAt,
  })  : name = TimedPreviewClipInfo.defaultName(recordedAt),
        status = TimedPreviewStatus(clipId: id);

  final String id;
  final String path;
  final String title;
  final double seconds;
  final String viewMode;
  final DateTime recordedAt;
  String name;

  /// The last status sent for it, so selecting it again shows where it is.
  TimedPreviewStatus status;

  TimedPreviewLoad load({bool keepViewMode = false}) => TimedPreviewLoad(
        clipId: id,
        path: path,
        title: title,
        totalSeconds: seconds,
        viewMode: keepViewMode ? null : viewMode,
      );

  TimedPreviewClipInfo get info => TimedPreviewClipInfo(
      clipId: id, name: name, title: title, recordedAt: recordedAt, seconds: seconds);
}

/// The main window's side of the timed preview (task #169): the Preview
/// button's length, the clip's encode (a worker of its own, so it never
/// touches the queue's), the player window, and the clip files.
///
/// One encode at a time: a new preview cancels the running encode (that
/// clip is dropped) and plays in the same window. The last [maxClips] clips
/// are kept and listed in the window, where the user selects and renames
/// them to compare settings; the oldest is deleted when a new one starts.
/// The list is of one video: [clearClips] when the selected video changes
/// (and a request for another video clears it too). Closing the window
/// cancels the encode and drops that clip, keeping finished ones. Starting
/// the queue cancels the encode only. Clips left by quitting are deleted by
/// the next [initialize].
class TimedPreviewController extends ChangeNotifier {
  static const prefsKey = 'timedPreviewSeconds';
  static const scratchFolder = 'timed_preview';

  /// How many clips the window lists.
  static const maxClips = 5;

  TimedPreviewController({
    JobRunner Function()? runnerFactory,
    PreviewWindowHost? host,
    Future<Directory> Function()? scratchRoot,
    Future<SharedPreferences> Function()? prefs,
    DateTime Function()? clock,
  })  : _runnerFactory = runnerFactory ?? WorkerManager.new,
        _host = host ?? MultiWindowPreviewHost(),
        _scratchRoot = scratchRoot ?? TempDirectoryService.instance.resolve,
        _prefs = prefs ?? SharedPreferences.getInstance,
        _clock = clock ?? DateTime.now {
    _closedSub = _host.closed.listen((_) => _windowClosing = _onWindowClosed());
    _requestSub = _host.requests.listen(_onRequest);
  }

  final JobRunner Function() _runnerFactory;
  final PreviewWindowHost _host;
  final Future<Directory> Function() _scratchRoot;
  final Future<SharedPreferences> Function() _prefs;
  final DateTime Function() _clock;
  late final StreamSubscription<void> _closedSub;
  late final StreamSubscription<(String, Map<String, Object?>)> _requestSub;

  JobRunner? _runner;
  StreamSubscription<ProgressInfo>? _progressSub;
  StreamSubscription<CompletionResult>? _completionSub;
  Completer<void>? _jobDone;

  int _seconds = defaultTimedPreviewSeconds;

  /// Newest first.
  final List<_Clip> _clips = [];
  String? _encodingId;
  String? _activeId;
  String? _sourceId;
  bool _encoding = false;
  bool _disposed = false;
  String? _lastError;
  Future<void> _windowClosing = Future<void>.value();

  /// Completes when the last window close has been handled (encode stopped,
  /// clip deleted); for tests.
  @visibleForTesting
  Future<void> get windowCloseHandled => _windowClosing;

  /// The Preview button's length, in seconds.
  int get seconds => _seconds;

  /// A clip is being encoded.
  bool get isEncoding => _encoding;

  /// The player window is open.
  bool get windowOpen => _host.isOpen;

  /// The player window is open and listening.
  bool get windowReady => _host.isReady;

  /// The file of the clip being played, if any (tests).
  String? get clipPath => _find(_activeId)?.path;

  /// The listed clips, newest first.
  List<TimedPreviewClipInfo> get clips => [for (final c in _clips) c.info];

  /// The video the listed clips are of (`QueueItem.id`).
  String? get sourceId => _sourceId;

  /// Why the last clip's encode failed, or null.
  String? get lastError => _lastError;

  _Clip? _find(String? id) =>
      id == null ? null : _clips.where((c) => c.id == id).firstOrNull;

  /// Loads the saved length and removes clips an earlier session left.
  Future<void> initialize() async {
    try {
      final saved = (await _prefs()).getInt(prefsKey);
      if (saved != null && timedPreviewLengths.contains(saved)) {
        _seconds = saved;
        notifyListeners();
      }
    } catch (_) {
      // Defaults are fine.
    }
    await _deleteScratch();
  }

  Future<void> setSeconds(int value) async {
    if (!timedPreviewLengths.contains(value) || value == _seconds) return;
    _seconds = value;
    notifyListeners();
    try {
      await (await _prefs()).setInt(prefsKey, value);
    } catch (_) {}
  }

  /// Encodes and plays [request], replacing the encode already running.
  Future<void> start(TimedPreviewRequest request) async {
    final replaced = _encoding ? _encodingId : null;
    await _stopEncode();
    if (request.sourceId != _sourceId && _clips.isNotEmpty) await clearClips();
    _sourceId = request.sourceId;
    final clipId = const Uuid().v4();
    final dir = Directory(p.join((await _scratchRoot()).path, scratchFolder));
    await dir.create(recursive: true);
    final clip = _Clip(
      id: clipId,
      path: p.join(dir.path, '$clipId.mkv'),
      title: request.title,
      seconds: request.seconds,
      viewMode: request.viewMode,
      recordedAt: _clock(),
    );
    // An encode cancelled by this one has nothing worth keeping.
    final drop = <_Clip>[
      if (_find(replaced) case final c?) c,
    ];
    _clips.removeWhere(drop.contains);
    _clips.insert(0, clip);
    while (_clips.length > maxClips) {
      drop.add(_clips.removeLast());
    }
    _encodingId = clipId;
    _activeId = clipId;
    _lastError = null;
    _encoding = true;
    notifyListeners();

    await _host.open(theme: request.theme);
    await _host.send(TimedPreviewMessages.load, clip.load().toMap());
    await _sendStatus(TimedPreviewStatus(clipId: clipId));
    await _sendClips();
    // After the window has moved to the new clip.
    for (final c in drop) {
      await _deleteFile(c.path);
    }

    final wait = request.seeksAllowed;
    if (wait != null) {
      // Say what it waits for rather than "Starting…" (task #179).
      await _sendStatus(TimedPreviewStatus(
          clipId: clipId, phase: TimedPreviewStatus.waitingForSeekCheck));
      await wait;
      if (_encodingId == clipId && _encoding && !_disposed) {
        await _sendStatus(TimedPreviewStatus(clipId: clipId));
      }
    }
    if (_encodingId != clipId || !_encoding || _disposed) return;

    final runner = _runner ??= _attach(_runnerFactory());
    _jobDone = Completer<void>();
    try {
      await runner.startJob(request.job(clip.path));
    } catch (e) {
      _finish(clipId, CompletionResult(success: false, errorMessage: '$e'));
    }
  }

  JobRunner _attach(JobRunner runner) {
    _progressSub = runner.progressStream.listen(_onProgress);
    _completionSub = runner.completionStream.listen((r) {
      final clipId = _encodingId;
      if (clipId != null) _finish(clipId, r);
    });
    return runner;
  }

  void _onProgress(ProgressInfo info) {
    final clip = _find(_encodingId);
    if (clip == null || !_encoding) return;
    // Audio Restoration's render reports a percentage, not frames: nothing
    // is in the file yet.
    final encoding = info.phase == null;
    final total = encoding ? info.totalFrames : 0;
    final seconds = clip.seconds;
    final outFps = total > 0 && seconds > 0 ? total / seconds : 0.0;
    // Two counts (task #179): what VapourSynth has processed (the progress
    // line) and what the encoder has written (what the player may play).
    _sendStatus(TimedPreviewStatus(
      clipId: clip.id,
      encodedSeconds: total > 0 ? seconds * info.framesWritten / total : 0,
      processedSeconds: total > 0 ? seconds * info.frame / total : 0,
      running: encoding,
      speed: outFps > 0 ? info.fps / outFps : 0,
      fps: info.fps,
      eta: info.eta,
      phase: info.phase,
    ));
  }

  void _finish(String clipId, CompletionResult result) {
    final done = _jobDone;
    _jobDone = null;
    if (done != null && !done.isCompleted) done.complete();
    if (clipId != _encodingId || !_encoding) return;
    _encoding = false;
    if (!result.cancelled && !result.success) {
      _lastError = result.errorMessage ?? 'The preview failed.';
    }
    notifyListeners();
    if (result.cancelled) return;
    _sendStatus(TimedPreviewStatus(
      clipId: clipId,
      encodedSeconds: result.success ? (_find(clipId)?.seconds ?? 0) : 0,
      complete: result.success,
      error: result.success ? null : (result.errorMessage ?? 'The preview failed.'),
    ));
  }

  /// Sends [s] to the window (which shows the playing clip's and lists the
  /// others') and keeps it for when the clip is selected again.
  Future<void> _sendStatus(TimedPreviewStatus s) async {
    _find(s.clipId)?.status = s;
    await _host.send(TimedPreviewMessages.status, s.toMap());
  }

  Future<void> _sendClips() => _host.send(
      TimedPreviewMessages.clips, TimedPreviewClipInfo.listToMap(clips));

  void _onRequest((String, Map<String, Object?>) request) {
    final (method, args) = request;
    final clipId = args['clipId'];
    if (clipId is! String) return;
    switch (method) {
      case TimedPreviewMessages.select:
        unawaited(select(clipId));
      case TimedPreviewMessages.rename:
        unawaited(rename(clipId, args['name'] as String? ?? ''));
    }
  }

  /// Plays the listed clip [clipId] in the window, in its current view mode.
  Future<void> select(String clipId) async {
    final clip = _find(clipId);
    if (clip == null) return;
    _activeId = clipId;
    notifyListeners();
    await _host.send(
        TimedPreviewMessages.load, clip.load(keepViewMode: true).toMap());
    await _host.send(TimedPreviewMessages.status, clip.status.toMap());
  }

  /// Renames the listed clip [clipId]; a blank name restores the default.
  Future<void> rename(String clipId, String name) async {
    final clip = _find(clipId);
    if (clip == null) return;
    final trimmed = name.trim();
    clip.name = trimmed.isEmpty
        ? TimedPreviewClipInfo.defaultName(clip.recordedAt)
        : trimmed;
    notifyListeners();
    await _sendClips();
  }

  /// Stops the encode, keeping the window and what it has played (the queue
  /// is starting and needs the machine).
  Future<void> cancelEncode() async {
    final clipId = _encodingId;
    final wasEncoding = _encoding;
    await _stopEncode();
    if (wasEncoding && clipId != null && clipId == _encodingId) {
      await _sendStatus(TimedPreviewStatus(
        clipId: clipId,
        error: 'Stopped: the queue started.',
      ));
    }
  }

  Future<void> _stopEncode() async {
    if (!_encoding) return;
    _encoding = false;
    final done = _jobDone;
    final runner = _runner;
    if (runner != null && runner.isRunning) {
      await runner.cancel();
      // The worker lets the encoder finish its file; wait for it to exit
      // before the file is deleted or another clip starts.
      if (done != null) {
        await done.future.timeout(const Duration(seconds: 25), onTimeout: () {});
      }
    }
    _jobDone = null;
    notifyListeners();
  }

  /// The window was closed: the encode stops and its clip is dropped;
  /// finished clips stay listed for the next preview.
  Future<void> _onWindowClosed() async {
    final stopped = _encoding ? _find(_encodingId) : null;
    await _stopEncode();
    _activeId = null;
    if (stopped != null) {
      _clips.remove(stopped);
      await _deleteFile(stopped.path);
      await _sendClips();
    }
    notifyListeners();
  }

  /// Empties the list: stops the encode, hides the window and deletes every
  /// clip. The selected video changed (`MainViewModel`), or the app is
  /// quitting.
  Future<void> clearClips() async {
    final gone = List.of(_clips);
    _clips.clear();
    _sourceId = null;
    _activeId = null;
    await _stopEncode();
    _encodingId = null;
    if (_host.isOpen) await _host.close();
    await _sendClips();
    for (final c in gone) {
      await _deleteFile(c.path);
    }
    notifyListeners();
  }

  Future<void> _deleteFile(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }

  Future<void> _deleteScratch() async {
    try {
      final dir = Directory(p.join((await _scratchRoot()).path, scratchFolder));
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// Stop, close the window, delete every clip. Not called yet: the app has
  /// no quit hook, and [initialize] sweeps what a quit leaves.
  Future<void> shutdown() async {
    await clearClips();
    await _deleteScratch();
  }

  @override
  void notifyListeners() {
    // An encode or a window close can finish after the app disposed us.
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _closedSub.cancel();
    _requestSub.cancel();
    _progressSub?.cancel();
    _completionSub?.cancel();
    _runner?.dispose();
    super.dispose();
  }
}
