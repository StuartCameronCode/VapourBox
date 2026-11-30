/// The output timeline the frame step controls move through (task #146), as
/// the worker's `--output-timeline` reports it.
///
/// The encode's output frame `k` (0 at its in-point, [origin]) sits at source
/// position `origin + k * rateDen / rateNum`. Output frames are numbered
/// `N = k + firstOutput`, so without an in-point `N` is the export's own frame
/// number, and with one the numbers still count from the start of the source
/// in the trimmed export's phase.
///
/// The ratio is the worker's (`ProcessingPipeline::rate_ratio`); this class
/// only does arithmetic on it, pinned to the worker's by
/// `Tests/TestResources/output_timeline_vectors.json`.
class OutputTimeline {
  final int rateNum;
  final int rateDen;
  final int origin;
  final int firstOutput;
  final int lastOutput;
  final int sourceFrames;

  const OutputTimeline({
    required this.rateNum,
    required this.rateDen,
    required this.origin,
    required this.firstOutput,
    required this.lastOutput,
    required this.sourceFrames,
  });

  /// The worker's JSON, or null if it is not a timeline (an error line, a
  /// worker from before task #146).
  static OutputTimeline? fromJson(Map<String, dynamic> json) {
    int? i(String key) => (json[key] as num?)?.toInt();
    final rateNum = i('rateNum'), den = i('rateDen');
    final origin = i('origin'), first = i('firstOutput');
    final last = i('lastOutput'), frames = i('sourceFrames');
    if (rateNum == null || den == null || origin == null || first == null ||
        last == null || frames == null || rateNum <= 0 || den <= 0) {
      return null;
    }
    return OutputTimeline(
      rateNum: rateNum,
      rateDen: den,
      origin: origin,
      firstOutput: first,
      lastOutput: last,
      sourceFrames: frames,
    );
  }

  /// No pass changes the frame rate: output N is source frame N.
  bool get isIdentity => rateNum == rateDen;

  /// [n] within the outputs there are.
  int clamp(int n) => n.clamp(0, lastOutput < 0 ? 0 : lastOutput);

  int _encodeIndex(int n) => n - firstOutput;

  /// Output [n]'s position in source frames (fractional between frames).
  double sourcePosition(int n) => origin + _encodeIndex(n) * rateDen / rateNum;

  /// The source frame output [n] falls in, within the source.
  int sourceFrame(int n) {
    final t = origin + _floorDiv(_encodeIndex(n) * rateDen, rateNum);
    return t.clamp(0, sourceFrames > 0 ? sourceFrames - 1 : 0);
  }

  /// The output a source frame shows on its own: the first in `[t, t + 1)`,
  /// or the one before when it has none.
  int outputForSourceFrame(int t) {
    final kt = t - origin;
    var lo = _ceilDiv(kt * rateNum, rateDen);
    if (lo * rateDen >= (kt + 1) * rateNum) lo -= 1;
    return clamp(lo + firstOutput);
  }

  static int _floorDiv(int a, int b) {
    final q = a ~/ b;
    return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q;
  }

  static int _ceilDiv(int a, int b) => -_floorDiv(-a, b);

  @override
  bool operator ==(Object other) =>
      other is OutputTimeline &&
      other.rateNum == rateNum &&
      other.rateDen == rateDen &&
      other.origin == origin &&
      other.firstOutput == firstOutput &&
      other.lastOutput == lastOutput &&
      other.sourceFrames == sourceFrames;

  @override
  int get hashCode =>
      Object.hash(rateNum, rateDen, origin, firstOutput, lastOutput, sourceFrames);
}

/// A source position as the readout shows it: whole frames plainly, a
/// fractional one to two decimals with trailing zeros dropped (`12`, `12.5`,
/// `12.42`).
String formatSourcePosition(double position) {
  final text = position.toStringAsFixed(2);
  if (!text.contains('.')) return text;
  return text.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
}
