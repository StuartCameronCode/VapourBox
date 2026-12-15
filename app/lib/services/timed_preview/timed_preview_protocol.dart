/// Messages between the main window and the timed preview's player window
/// (task #169). The two run separate Flutter engines (desktop_multi_window),
/// so everything crosses as plain maps on one channel.
///
/// Main → window: [TimedPreviewMessages.load] (a new clip), then
/// [TimedPreviewMessages.status] as it is encoded (every clip's, each
/// tagged with its id), [TimedPreviewMessages.clips] (the recent clips the
/// window lists) and [TimedPreviewMessages.close]. Window → main:
/// [TimedPreviewMessages.ready] (its handler is up: the main window replays
/// the last load, status and clips), [TimedPreviewMessages.closed],
/// [TimedPreviewMessages.select] (play another listed clip) and
/// [TimedPreviewMessages.rename].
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
  static const clips = 'clips';
  static const select = 'select';
  static const rename = 'rename';
}

/// One of the recent clips the player window lists, newest first, so
/// settings can be compared (task #169). The main window owns the list and
/// the files; the window shows it and asks to select or rename.
class TimedPreviewClipInfo {
  final String clipId;

  /// The user's name for it; by default the time it was recorded.
  final String name;

  /// What it shows (`small_clip.mp4 at 0:04.0 (5.0 s)`).
  final String title;

  /// When its encode started, local time.
  final DateTime recordedAt;

  /// Its expected length in seconds.
  final double seconds;

  const TimedPreviewClipInfo({
    required this.clipId,
    required this.name,
    required this.title,
    required this.recordedAt,
    this.seconds = 0,
  });

  /// The default name: the time it was recorded, `14:05:09`.
  static String defaultName(DateTime at) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
  }

  Map<String, Object?> toMap() => {
        'clipId': clipId,
        'name': name,
        'title': title,
        'recordedAt': recordedAt.millisecondsSinceEpoch,
        'seconds': seconds,
      };

  factory TimedPreviewClipInfo.fromMap(Map<dynamic, dynamic> m) {
    final at = DateTime.fromMillisecondsSinceEpoch(
        (m['recordedAt'] as num?)?.toInt() ?? 0);
    return TimedPreviewClipInfo(
      clipId: m['clipId'] as String,
      name: m['name'] as String? ?? defaultName(at),
      title: m['title'] as String? ?? '',
      recordedAt: at,
      seconds: (m['seconds'] as num?)?.toDouble() ?? 0,
    );
  }

  /// The list as [TimedPreviewMessages.clips] carries it.
  static Map<String, Object?> listToMap(List<TimedPreviewClipInfo> clips) =>
      {'clips': [for (final c in clips) c.toMap()]};

  static List<TimedPreviewClipInfo> listFromMap(Map<dynamic, dynamic> m) => [
        for (final c in (m['clips'] as List? ?? const []))
          if (c is Map) TimedPreviewClipInfo.fromMap(c),
      ];
}

/// A clip to play: the file being written and what to call it.
class TimedPreviewLoad {
  /// A new id per clip, so a late status of an earlier one is ignored.
  final String clipId;
  final String path;
  final String title;

  /// The clip's length in seconds, once encoded.
  final double totalSeconds;

  /// The view mode to start in (`ComparisonViewMode.name`); null keeps the
  /// window's (a listed clip selected to compare).
  final String? viewMode;

  const TimedPreviewLoad({
    required this.clipId,
    required this.path,
    required this.title,
    required this.totalSeconds,
    this.viewMode,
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
        viewMode: m['viewMode'] as String?,
      );
}

/// How far the clip's encode has got.
class TimedPreviewStatus {
  final String clipId;

  /// Seconds of the clip written to the file: what the player buffers on.
  final double encodedSeconds;

  /// Seconds of the clip VapourSynth has processed (task #179): ahead of
  /// [encodedSeconds] by the encoder's delay, and what the progress line
  /// shows. Never less than [encodedSeconds].
  final double processedSeconds;

  /// The worker has reported its first progress: the pipeline is running
  /// (and is working on the first frame while [processedSeconds] is 0).
  final bool running;

  /// Encode speed against real time (1.0 = as fast as it plays).
  final double speed;

  /// Output frames per second the encode runs at, and seconds left.
  final double fps;
  final double eta;

  /// The worker's phase (`audio` while Audio Restoration renders), the
  /// controller's [waitingForSeekCheck], or null.
  final String? phase;

  /// [phase] while the preview waits for the source's timestamp check
  /// (task #55) before it can start.
  static const waitingForSeekCheck = 'waiting-seek';

  /// The encode has finished and the file is whole.
  final bool complete;

  /// Why the encode failed, or null.
  final String? error;

  const TimedPreviewStatus({
    required this.clipId,
    this.encodedSeconds = 0,
    double? processedSeconds,
    this.running = false,
    this.speed = 0,
    this.fps = 0,
    this.eta = 0,
    this.phase,
    this.complete = false,
    this.error,
  }) : processedSeconds = processedSeconds == null || processedSeconds < encodedSeconds
            ? encodedSeconds
            : processedSeconds;

  Map<String, Object?> toMap() => {
        'clipId': clipId,
        'encodedSeconds': encodedSeconds,
        'processedSeconds': processedSeconds,
        'running': running,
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
        processedSeconds: (m['processedSeconds'] as num?)?.toDouble(),
        running: m['running'] as bool? ?? false,
        speed: (m['speed'] as num?)?.toDouble() ?? 0,
        fps: (m['fps'] as num?)?.toDouble() ?? 0,
        eta: (m['eta'] as num?)?.toDouble() ?? 0,
        phase: m['phase'] as String?,
        complete: m['complete'] as bool? ?? false,
        error: m['error'] as String?,
      );
}
