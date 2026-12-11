/// Messages between the main window and the timed preview's player window
/// (task #169). The two run separate Flutter engines (desktop_multi_window),
/// so everything crosses as plain maps on one channel.
///
/// Main → window: [TimedPreviewMessages.load] (a new clip), then
/// [TimedPreviewMessages.status] as it is encoded, and
/// [TimedPreviewMessages.close]. Window → main: [TimedPreviewMessages.ready]
/// (its handler is up: the main window replays the last load and status) and
/// [TimedPreviewMessages.closed].
library;

/// The channel both engines register (bidirectional: they pair up).
const String timedPreviewChannel = 'vapourbox/timed_preview';

/// The `arguments` a player window is created with; [main] branches on it.
const String timedPreviewWindowKind = 'timedPreview';

class TimedPreviewMessages {
  TimedPreviewMessages._();
  static const load = 'load';
  static const status = 'status';
  static const close = 'close';
  static const ready = 'ready';
  static const closed = 'closed';
}

/// A clip to play: the file being written and what to call it.
class TimedPreviewLoad {
  /// A new id per clip, so a late status of an earlier one is ignored.
  final String clipId;
  final String path;
  final String title;

  /// The clip's length in seconds, once encoded.
  final double totalSeconds;

  /// The view mode to start in (`ComparisonViewMode.name`).
  final String viewMode;

  const TimedPreviewLoad({
    required this.clipId,
    required this.path,
    required this.title,
    required this.totalSeconds,
    required this.viewMode,
  });

  Map<String, Object?> toMap() => {
        'clipId': clipId,
        'path': path,
        'title': title,
        'totalSeconds': totalSeconds,
        'viewMode': viewMode,
      };

  factory TimedPreviewLoad.fromMap(Map<dynamic, dynamic> m) => TimedPreviewLoad(
        clipId: m['clipId'] as String,
        path: m['path'] as String,
        title: m['title'] as String? ?? '',
        totalSeconds: (m['totalSeconds'] as num).toDouble(),
        viewMode: m['viewMode'] as String? ?? 'split',
      );
}

/// How far the clip's encode has got.
class TimedPreviewStatus {
  final String clipId;

  /// Seconds of the clip written to the file.
  final double encodedSeconds;

  /// Encode speed against real time (1.0 = as fast as it plays).
  final double speed;

  /// Output frames per second the encode runs at, and seconds left.
  final double fps;
  final double eta;

  /// The worker's phase (`audio` while Audio Restoration renders), or null.
  final String? phase;

  /// The encode has finished and the file is whole.
  final bool complete;

  /// Why the encode failed, or null.
  final String? error;

  const TimedPreviewStatus({
    required this.clipId,
    this.encodedSeconds = 0,
    this.speed = 0,
    this.fps = 0,
    this.eta = 0,
    this.phase,
    this.complete = false,
    this.error,
  });

  Map<String, Object?> toMap() => {
        'clipId': clipId,
        'encodedSeconds': encodedSeconds,
        'speed': speed,
        'fps': fps,
        'eta': eta,
        'phase': phase,
        'complete': complete,
        'error': error,
      };

  factory TimedPreviewStatus.fromMap(Map<dynamic, dynamic> m) =>
      TimedPreviewStatus(
        clipId: m['clipId'] as String,
        encodedSeconds: (m['encodedSeconds'] as num?)?.toDouble() ?? 0,
        speed: (m['speed'] as num?)?.toDouble() ?? 0,
        fps: (m['fps'] as num?)?.toDouble() ?? 0,
        eta: (m['eta'] as num?)?.toDouble() ?? 0,
        phase: m['phase'] as String?,
        complete: m['complete'] as bool? ?? false,
        error: m['error'] as String?,
      );
}
