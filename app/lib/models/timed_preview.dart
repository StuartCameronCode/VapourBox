/// The timed preview's pure decisions (task #169): which frames a preview
/// encodes, and when its player plays, waits or resumes while the clip is
/// still being encoded. Kept free of Flutter so both windows and the tests
/// share one statement.
library;

import 'dart:math' as math;

/// The lengths the Preview button's menu offers, in seconds.
const List<int> timedPreviewLengths = [1, 2, 5, 10, 30];

/// The length used until the user picks one.
const int defaultTimedPreviewSeconds = 5;

/// A preview's source frames, inclusive.
class TimedPreviewRange {
  final int startFrame;
  final int endFrame;

  const TimedPreviewRange(this.startFrame, this.endFrame);

  int get frameCount => endFrame - startFrame + 1;

  @override
  bool operator ==(Object other) =>
      other is TimedPreviewRange &&
      other.startFrame == startFrame &&
      other.endFrame == endFrame;

  @override
  int get hashCode => Object.hash(startFrame, endFrame);

  @override
  String toString() => 'TimedPreviewRange($startFrame..$endFrame)';
}

/// The frames a [seconds]-long preview from [playhead] encodes: from the
/// playhead, `round(seconds × fps)` frames, stopped at the source's last
/// frame, or at the out point when the playhead is inside the in/out range
/// (the preview then shows what the export will end with). Null when there
/// is nothing to encode (no frames, no rate).
TimedPreviewRange? timedPreviewRange({
  required int playhead,
  required int seconds,
  required double fps,
  required int frameCount,
  int? inFrame,
  int? outFrame,
}) {
  if (frameCount <= 0 || fps <= 0 || seconds <= 0) return null;
  final start = playhead.clamp(0, frameCount - 1);
  var last = frameCount - 1;
  final insideRange = (inFrame == null || start >= inFrame) &&
      outFrame != null &&
      start <= outFrame;
  if (insideRange) last = math.min(last, outFrame);
  final length = math.max(1, (seconds * fps).round());
  return TimedPreviewRange(start, math.min(last, start + length - 1));
}

/// When the player plays while the clip is still being encoded. Times are in
/// seconds of the clip; `encoded` is how much of it is written, `speed` how
/// fast the encode runs against real time (1.0 = as fast as it plays).
class TimedPreviewBuffering {
  TimedPreviewBuffering._();

  /// Matroska clusters reach the file up to this long after their frames.
  static const double flushMargin = 0.5;

  /// The player pauses this close to the encoded edge...
  static const double edgeMargin = 0.3;

  /// ...and resumes once this much more is ready.
  static const double resumeLead = 1.0;

  /// How much must be encoded before playback starts: enough that the rest
  /// will be ready before playback reaches it, never less than a second, plus
  /// the flush margin. A slow encode waits for the whole clip.
  static double startThreshold(double total, double speed) {
    if (total <= 0) return 0;
    final s = speed.isFinite ? math.max(0.0, speed) : 0.0;
    final ahead = math.max(1.0, total * (1 - s)) + flushMargin;
    return math.min(total, ahead);
  }

  static bool shouldStart({
    required double encoded,
    required double total,
    required double speed,
    required bool complete,
  }) =>
      complete || encoded >= startThreshold(total, speed);

  /// Pause at the edge of what is written (never once the clip is complete).
  static bool shouldWait({
    required double position,
    required double encoded,
    required bool complete,
  }) =>
      !complete && position > encoded - edgeMargin;

  /// Resume after waiting at the edge.
  static bool shouldResume({
    required double position,
    required double encoded,
    required bool complete,
  }) =>
      complete || encoded - position >= resumeLead;

  /// The furthest a seek may go: the encoded part, less the flush margin.
  static double seekLimit({
    required double encoded,
    required double total,
    required bool complete,
  }) =>
      complete ? total : math.max(0.0, math.min(total, encoded - flushMargin));
}

/// The app version the Preview button shipped in, for its NEW badge. Never
/// change it once shipped.
const String timedPreviewSinceAppVersion = '1.10.0';
