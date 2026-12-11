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

  const TimedPreviewRequest({
    required this.job,
    required this.seconds,
    required this.title,
    required this.viewMode,
    required this.theme,
    this.seeksAllowed,
  });
}

/// The main window's side of the timed preview (task #169): the Preview
/// button's length, the clip's encode (a worker of its own, so it never
/// touches the queue's), the player window, and the clip files.
///
/// One clip at a time: a new preview cancels the running encode and plays in
/// the same window. Closing the window cancels the encode and deletes the
/// file. Starting the queue cancels the encode only (the window keeps what
/// it has). A clip left by quitting is deleted by the next [initialize].
class TimedPreviewController extends ChangeNotifier {
  static const prefsKey = 'timedPreviewSeconds';
  static const scratchFolder = 'timed_preview';

  TimedPreviewController({
    JobRunner Function()? runnerFactory,
    PreviewWindowHost? host,
    Future<Directory> Function()? scratchRoot,
    Future<SharedPreferences> Function()? prefs,
  })  : _runnerFactory = runnerFactory ?? WorkerManager.new,
        _host = host ?? MultiWindowPreviewHost(),
        _scratchRoot = scratchRoot ?? TempDirectoryService.instance.resolve,
        _prefs = prefs ?? SharedPreferences.getInstance {
    _closedSub = _host.closed.listen((_) => _windowClosing = _onWindowClosed());
  }

  final JobRunner Function() _runnerFactory;
  final PreviewWindowHost _host;
  final Future<Directory> Function() _scratchRoot;
  final Future<SharedPreferences> Function() _prefs;
  late final StreamSubscription<void> _closedSub;

  JobRunner? _runner;
  StreamSubscription<ProgressInfo>? _progressSub;
  StreamSubscription<CompletionResult>? _completionSub;
  Completer<void>? _jobDone;

  int _seconds = defaultTimedPreviewSeconds;
  String? _clipId;
  String? _clipPath;
  double _clipSeconds = 0;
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
  String? get clipPath => _clipPath;

  /// Why the last clip's encode failed, or null.
  String? get lastError => _lastError;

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

  /// Encodes and plays [request], replacing any clip already playing.
  Future<void> start(TimedPreviewRequest request) async {
    await _stopEncode();
    await _deleteClip();
    final clipId = const Uuid().v4();
    final dir = Directory(p.join((await _scratchRoot()).path, scratchFolder));
    await dir.create(recursive: true);
    final path = p.join(dir.path, '$clipId.mkv');
    _clipId = clipId;
    _clipPath = path;
    _clipSeconds = request.seconds;
    _lastError = null;
    _encoding = true;
    notifyListeners();

    await _host.open(theme: request.theme);
    await _host.send(
      TimedPreviewMessages.load,
      TimedPreviewLoad(
        clipId: clipId,
        path: path,
        title: request.title,
        totalSeconds: request.seconds,
        viewMode: request.viewMode,
      ).toMap(),
    );
    await _sendStatus(TimedPreviewStatus(clipId: clipId));

    final wait = request.seeksAllowed;
    if (wait != null) await wait;
    if (_clipId != clipId || _disposed) return;

    final runner = _runner ??= _attach(_runnerFactory());
    _jobDone = Completer<void>();
    try {
      await runner.startJob(request.job(path));
    } catch (e) {
      _finish(clipId, CompletionResult(success: false, errorMessage: '$e'));
    }
  }

  JobRunner _attach(JobRunner runner) {
    _progressSub = runner.progressStream.listen(_onProgress);
    _completionSub = runner.completionStream.listen((r) {
      final clipId = _clipId;
      if (clipId != null) _finish(clipId, r);
    });
    return runner;
  }

  void _onProgress(ProgressInfo info) {
    final clipId = _clipId;
    if (clipId == null || !_encoding) return;
    final total = info.totalFrames;
    final outFps = total > 0 && _clipSeconds > 0 ? total / _clipSeconds : 0.0;
    _sendStatus(TimedPreviewStatus(
      clipId: clipId,
      encodedSeconds: total > 0 ? _clipSeconds * info.frame / total : 0,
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
    if (clipId != _clipId || !_encoding) return;
    _encoding = false;
    if (!result.cancelled && !result.success) {
      _lastError = result.errorMessage ?? 'The preview failed.';
    }
    notifyListeners();
    if (result.cancelled) return;
    _sendStatus(TimedPreviewStatus(
      clipId: clipId,
      encodedSeconds: result.success ? _clipSeconds : 0,
      complete: result.success,
      error: result.success ? null : (result.errorMessage ?? 'The preview failed.'),
    ));
  }

  Future<void> _sendStatus(TimedPreviewStatus s) =>
      _host.send(TimedPreviewMessages.status, s.toMap());

  /// Stops the encode, keeping the window and what it has played (the queue
  /// is starting and needs the machine).
  Future<void> cancelEncode() async {
    final clipId = _clipId;
    await _stopEncode();
    if (clipId != null && clipId == _clipId) {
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

  Future<void> _onWindowClosed() async {
    await _stopEncode();
    await _deleteClip();
    _clipId = null;
    notifyListeners();
  }

  Future<void> _deleteClip() async {
    final path = _clipPath;
    _clipPath = null;
    if (path == null) return;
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
    await _stopEncode();
    await _host.close();
    await _deleteClip();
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
    _progressSub?.cancel();
    _completionSub?.cancel();
    _runner?.dispose();
    super.dispose();
  }
}
