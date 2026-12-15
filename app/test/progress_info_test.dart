import 'package:flutter_test/flutter_test.dart';
import 'package:vapourbox/models/progress_info.dart';

/// The worker's progress message as the app reads it.
void main() {
  test('an encode reports the encoder\'s count beside the frame (task #179)', () {
    // The worker's JSON line (worker/src/models/progress_info.rs).
    final info = WorkerMessage.fromJson(const {
      'type': 'progress',
      'frame': 50,
      'totalFrames': 125,
      'fps': 2.2,
      'eta': 34.1,
      'encodedFrame': 25,
    }).toProgressInfo()!;
    expect(info.frame, 50);
    expect(info.encodedFrame, 25);
    expect(info.framesWritten, 25);
  });

  test('without it (an older worker, another phase) frames written is the frame', () {
    final info = WorkerMessage.fromJson(const {
      'type': 'progress',
      'frame': 60,
      'totalFrames': 100,
      'fps': 0,
      'eta': 0,
      'phase': 'audio',
    }).toProgressInfo()!;
    expect(info.encodedFrame, isNull);
    expect(info.framesWritten, 60);
    expect(info.etaFormatted, '--', reason: 'no ETA is shown as --');
  });
}
