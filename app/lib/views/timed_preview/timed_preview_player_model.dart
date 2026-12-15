import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../models/timed_preview.dart';
import '../../services/timed_preview/timed_preview_protocol.dart';
import '../../widgets/comparison_view_mode.dart';
import 'preview_player.dart';

/// The player window's state and rules (task #169): when the clip opens and
/// starts, where it waits for the encode, and how it recovers when mpv has
/// given up at the encoded edge. Driven by [tick] (a timer in the window, by
/// hand in tests), so it is tested with a fake [PreviewPlayer].
class TimedPreviewPlayerModel extends ChangeNotifier {
  TimedPreviewPlayerModel(
    this.player, {
    bool Function(String path)? fileHasData,
    DateTime Function()? clock,
  })  : _fileHasData = fileHasData ?? _hasData,
        _clock = clock ?? DateTime.now;

  final PreviewPlayer player;
  final bool Function(String path) _fileHasData;
  final DateTime Function() _clock;

  /// When the playing clip's worker first reported (`running`), for the
  /// "Processing the first frame… N s" line.
  DateTime? _runningSince;

  static bool _hasData(String path) {
    try {
      return File(path).lengthSync() > 0;
    } catch (_) {
      return false;
    }
  }

  /// Closer than this to the end counts as the end of the clip.
  static const double endTolerance = 0.15;

  /// mpv is revived only when at least this much more is written.
  static const double reviveLead = 0.5;

  TimedPreviewLoad? _load;
  TimedPreviewStatus? _status;
  ComparisonViewMode _viewMode = ComparisonViewMode.split;
  bool _muted = false;
  bool _loop = true;
  bool _opened = false;
  bool _started = false;
  bool _waiting = false;
  bool _userPaused = false;
  bool _ended = false;
  double _position = 0;
  bool _playing = false;
  double? _aspect;
  bool _busy = false;

  List<TimedPreviewClipInfo> _clips = const [];
  final Map<String, TimedPreviewStatus> _statuses = {};

  TimedPreviewLoad? get clip => _load;

  /// The recent clips the main window keeps, newest first.
  List<TimedPreviewClipInfo> get clips => _clips;

  /// The last status heard for a listed clip, playing or not.
  TimedPreviewStatus? statusOf(String clipId) => _statuses[clipId];

  /// What the list says of a clip: encoding, failed, or its length.
  String clipState(TimedPreviewClipInfo info) {
    final s = _statuses[info.clipId];
    if (s == null) return 'Starting…';
    if (s.error != null) {
      return s.error!.startsWith('Stopped') ? 'Stopped' : 'Failed';
    }
    if (s.complete) return '${info.seconds.toStringAsFixed(1)} s';
    final pct = info.seconds > 0
        ? (100 * s.processedSeconds / info.seconds).clamp(0, 100).round()
        : 0;
    return 'Encoding $pct%';
  }

  void setClips(List<TimedPreviewClipInfo> clips) {
    _clips = List.unmodifiable(clips);
    final ids = {for (final c in clips) c.clipId};
    _statuses.removeWhere((id, _) => !ids.contains(id) && id != _load?.clipId);
    notifyListeners();
  }

  /// The listed clip [step] places after (1) or before (-1) the playing one,
  /// or null.
  String? neighbourClip(int step) {
    final i = _clips.indexWhere((c) => c.clipId == _load?.clipId);
    if (i < 0) return null;
    final j = i + step;
    return j >= 0 && j < _clips.length ? _clips[j].clipId : null;
  }
  ComparisonViewMode get viewMode => _viewMode;
  bool get muted => _muted;
  bool get loop => _loop;
  bool get started => _started;
  bool get waiting => _waiting;
  bool get playing => _playing;
  double get position => _position;

  /// The whole (two-picture) frame's display aspect, once known.
  double? get frameAspect => _aspect;

  /// The clip's length: the player's once the file is whole (the frame
  /// count over the rate is a nominal length; a container's is exact), the
  /// expected length until then.
  double get total {
    final expected = _load?.totalSeconds ?? 0;
    if (!complete || !_opened) return expected;
    final read = player.duration;
    return read > 0 ? read : expected;
  }

  double get encoded {
    final status = _status;
    if (status == null) return 0;
    return status.complete ? total : status.encodedSeconds;
  }
  bool get complete => _status?.complete ?? false;
  String? get error => _status?.error;

  /// The furthest the slider may go.
  double get seekLimit => TimedPreviewBuffering.seekLimit(
      encoded: encoded, total: total, complete: complete);

  /// The status line under the controls, or null when there is nothing to say.
  String? get statusText {
    final status = _status;
    if (_load == null) return 'Waiting for a preview…';
    if (status == null) return 'Starting…';
    if (status.error != null) return status.error;
    if (status.complete) return null;
    if (status.phase == 'audio') return 'Preparing audio…';
    if (status.phase == TimedPreviewStatus.waitingForSeekCheck) {
      return 'Waiting for the timestamp check…';
    }
    // Before the first frame (task #179): the pipeline is starting, then
    // working on the first frame, which a slow pass can take many seconds.
    if (!status.running) return 'Starting the encode…';
    if (status.processedSeconds <= 0) {
      final since = _runningSince;
      final secs = since == null ? 0 : _clock().difference(since).inSeconds;
      return secs >= 1
          ? 'Processing the first frame… $secs s'
          : 'Processing the first frame…';
    }
    final processed = status.processedSeconds;
    final pct = total > 0 ? (100 * processed / total).clamp(0, 100).round() : 0;
    final parts = <String>['Encoding $pct%'];
    if (status.fps > 0) parts.add('${status.fps.toStringAsFixed(1)} fps');
    // No ETA until the worker has measured the rate past start-up.
    // At 100% the encoder is finishing: nothing left to estimate.
    if (status.eta > 0) {
      parts.add('${status.eta.ceil()} s left');
    } else if (processed < total) {
      parts.add('estimating time left');
    }
    final line = parts.join(' · ');
    if (_waiting) return 'Buffering… $line';
    if (!_started && status.speed > 0 && status.speed < 1 && status.encodedSeconds > 0) {
      return '$line · ${status.speed.toStringAsFixed(1)}× real time, '
          'playing when enough is ready';
    }
    return line;
  }

  /// A new clip: everything starts again (the mode, mute and loop stay).
  Future<void> load(TimedPreviewLoad clip) async {
    if (clip.clipId == _load?.clipId) return;
    // The new clip is taken before anything is awaited, so a status that
    // arrives meanwhile is applied to it (task #179).
    final wasOpened = _opened;
    _load = clip;
    // A status for this clip can arrive before the clip (the window's
    // handlers interleave): keep it (task #179).
    _status = _statuses[clip.clipId];
    _runningSince = _status?.running == true ? _clock() : null;
    final mode = clip.viewMode;
    if (mode != null) {
      _viewMode = ComparisonViewMode.values.asNameMap()[mode] ?? _viewMode;
    }
    _opened = _started = _waiting = _userPaused = _ended = false;
    _position = 0;
    _playing = false;
    _aspect = null;
    notifyListeners();
    if (wasOpened) await player.pause();
  }

  /// The window was closed (it is hidden, never destroyed: see
  /// `TimedPreviewApp`): stop playing and let go of the file, which the main
  /// window deletes. The mode, mute and loop stay for the next clip.
  Future<void> unload() async {
    if (_load == null) return;
    final opened = _opened;
    _load = null;
    _status = null;
    _runningSince = null;
    _opened = _started = _waiting = _userPaused = _ended = false;
    _position = 0;
    _playing = false;
    _aspect = null;
    notifyListeners();
    if (opened) await player.stop();
  }

  Future<void> updateStatus(TimedPreviewStatus status) async {
    final before = _statuses[status.clipId];
    _statuses[status.clipId] = status;
    if (status.clipId != _load?.clipId) {
      // Another listed clip's encode: only its line in the list changes.
      if (before?.complete != status.complete ||
          before?.error != status.error ||
          // The list's percentage follows the processed count (task #179).
          (before?.processedSeconds ?? -1).floor() != status.processedSeconds.floor()) {
        notifyListeners();
      }
      return;
    }
    _status = status;
    if (status.running) {
      _runningSince ??= _clock();
    } else {
      _runningSince = null;
    }
    notifyListeners();
    await tick();
  }

  /// One step of the rules; the window calls it every 250 ms.
  Future<void> tick() async {
    final clip = _load;
    if (clip == null || _busy) return;
    _busy = true;
    try {
      await _step(clip);
    } finally {
      _busy = false;
    }
    // The first-frame line counts seconds: redraw when it changes.
    if (statusText != _drawnText) notifyListeners();
  }

  Future<void> _step(TimedPreviewLoad clip) async {
    final status = _status;
    if (status == null || status.error != null && !_opened) return;
    if (!_opened) {
      final ready = TimedPreviewBuffering.shouldStart(
          encoded: encoded, total: total, speed: status.speed, complete: complete);
      if (!ready || !_fileHasData(clip.path)) return;
      await player.open(clip.path);
      await player.setMuted(_muted);
      _opened = true;
      _started = true;
      await player.play();
      _sync();
      return;
    }
    _sync();
    _aspect ??= await player.displayAspect();

    if (_playing &&
        TimedPreviewBuffering.shouldWait(
            position: _position, encoded: encoded, complete: complete)) {
      await player.pause();
      _waiting = true;
    } else if (_waiting &&
        TimedPreviewBuffering.shouldResume(
            position: _position, encoded: encoded, complete: complete)) {
      _waiting = false;
      await _resume();
    } else if (!_playing && !_waiting && !_userPaused && !_ended &&
        await player.atEnd()) {
      if (complete && _position >= total - endTolerance) {
        if (_loop) {
          await player.seek(0);
          await player.play();
        } else {
          _ended = true;
        }
      } else if (complete || encoded >= _position + reviveLead) {
        // mpv gave up at the encoded edge; there is more now.
        await _resume();
      }
    }
    _sync();
  }

  /// Seeking to where playback is makes mpv read on past the old end.
  Future<void> _resume() async {
    await player.seek(_position);
    await player.play();
  }

  /// The status line as last drawn ([notifyListeners]).
  String? _drawnText;

  @override
  void notifyListeners() {
    _drawnText = statusText;
    super.notifyListeners();
  }

  void _sync() {
    final position = player.position;
    final playing = player.isPlaying;
    if (position != _position || playing != _playing) {
      _position = position;
      _playing = playing;
      notifyListeners();
    } else {
      notifyListeners();
    }
  }

  Future<void> togglePlay() async {
    if (!_opened) return;
    if (_playing || _waiting) {
      _waiting = false;
      _userPaused = true;
      await player.pause();
    } else {
      _userPaused = false;
      if (_ended || (complete && _position >= total - endTolerance)) {
        _ended = false;
        _position = 0;
        await player.seek(0);
      }
      if (!complete && encoded - _position < TimedPreviewBuffering.resumeLead) {
        _waiting = true;
      } else {
        await _resume();
      }
    }
    _sync();
  }

  /// Seeks within what is encoded.
  Future<void> seek(double seconds) async {
    if (!_opened) return;
    final to = seconds.clamp(0.0, seekLimit).toDouble();
    _ended = false;
    _position = to;
    await player.seek(to);
    notifyListeners();
  }

  Future<void> stepBy(double seconds) => seek(_position + seconds);

  /// One frame on ([forward]) or back, paused, within what is encoded.
  Future<void> stepFrame({required bool forward}) async {
    if (!_opened) return;
    _waiting = false;
    _userPaused = true;
    _ended = false;
    if (_playing) await player.pause();
    if (forward && !complete && _position >= seekLimit) {
      _sync();
      return;
    }
    await player.stepFrame(forward: forward);
    _sync();
  }

  Future<void> setMuted(bool value) async {
    _muted = value;
    notifyListeners();
    if (_opened) await player.setMuted(value);
  }

  void setLoop(bool value) {
    _loop = value;
    notifyListeners();
  }

  void setViewMode(ComparisonViewMode mode) {
    _viewMode = mode;
    notifyListeners();
  }
}
