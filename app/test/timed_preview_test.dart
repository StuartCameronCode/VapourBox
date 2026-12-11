import 'package:flutter_test/flutter_test.dart';
import 'package:vapourbox/models/timed_preview.dart';

/// Task #169: which frames a timed preview encodes, and when its player
/// plays, waits and resumes.
void main() {
  group('timedPreviewRange', () {
    TimedPreviewRange? range(int playhead, int seconds,
            {double fps = 25, int frames = 1000, int? inFrame, int? outFrame}) =>
        timedPreviewRange(
          playhead: playhead,
          seconds: seconds,
          fps: fps,
          frameCount: frames,
          inFrame: inFrame,
          outFrame: outFrame,
        );

    test('from the playhead, round(seconds x fps) frames', () {
      expect(range(100, 5), const TimedPreviewRange(100, 224));
      expect(range(0, 1, fps: 29.97), const TimedPreviewRange(0, 29));
      expect(range(0, 30, fps: 23.976)!.frameCount, 719);
      for (final s in timedPreviewLengths) {
        expect(range(0, s)!.frameCount, s * 25);
      }
    });

    test('stops at the last frame', () {
      expect(range(950, 5), const TimedPreviewRange(950, 999));
      expect(range(999, 5), const TimedPreviewRange(999, 999));
      expect(range(5000, 5), const TimedPreviewRange(999, 999), reason: 'clamped');
    });

    test('stops at the out point when the playhead is inside the range', () {
      expect(range(100, 5, inFrame: 50, outFrame: 150), const TimedPreviewRange(100, 150));
      expect(range(100, 5, outFrame: 150), const TimedPreviewRange(100, 150));
      // Outside the range the out point does not apply.
      expect(range(200, 5, inFrame: 50, outFrame: 150), const TimedPreviewRange(200, 324));
      expect(range(10, 5, inFrame: 50, outFrame: 150), const TimedPreviewRange(10, 134));
    });

    test('nothing to preview without frames or a rate', () {
      expect(range(0, 5, frames: 0), isNull);
      expect(range(0, 5, fps: 0), isNull);
      expect(range(0, 0), isNull);
    });
  });

  group('TimedPreviewBuffering', () {
    test('a fast encode starts after a second and a half', () {
      expect(TimedPreviewBuffering.startThreshold(5, 4), 1.5);
      expect(TimedPreviewBuffering.startThreshold(30, 1), 1.5);
    });

    test('a slower encode waits until the rest will be ready in time', () {
      // 0.5x: half of a 10 s clip has to be ready first.
      expect(TimedPreviewBuffering.startThreshold(10, 0.5), 5.5);
      expect(TimedPreviewBuffering.startThreshold(10, 0.2), closeTo(8.5, 1e-9));
    });

    test('a very slow encode waits for the whole clip', () {
      expect(TimedPreviewBuffering.startThreshold(5, 0.01), 5);
      expect(TimedPreviewBuffering.startThreshold(5, 0), 5);
      expect(TimedPreviewBuffering.startThreshold(5, double.nan), 5);
      expect(TimedPreviewBuffering.startThreshold(1, 10), 1, reason: 'never past the clip');
    });

    test('shouldStart, always once complete', () {
      expect(
          TimedPreviewBuffering.shouldStart(encoded: 1.4, total: 5, speed: 4, complete: false),
          isFalse);
      expect(
          TimedPreviewBuffering.shouldStart(encoded: 1.5, total: 5, speed: 4, complete: false),
          isTrue);
      expect(
          TimedPreviewBuffering.shouldStart(encoded: 0, total: 5, speed: 0, complete: true),
          isTrue);
    });

    test('waits at the edge and resumes a second later', () {
      expect(TimedPreviewBuffering.shouldWait(position: 2.6, encoded: 3, complete: false), isFalse);
      expect(TimedPreviewBuffering.shouldWait(position: 2.8, encoded: 3, complete: false), isTrue);
      expect(TimedPreviewBuffering.shouldWait(position: 2.8, encoded: 3, complete: true), isFalse);
      expect(TimedPreviewBuffering.shouldResume(position: 2.8, encoded: 3.7, complete: false), isFalse);
      expect(TimedPreviewBuffering.shouldResume(position: 2.8, encoded: 3.8, complete: false), isTrue);
      expect(TimedPreviewBuffering.shouldResume(position: 2.8, encoded: 2.8, complete: true), isTrue);
    });

    test('seeks stay inside what is written', () {
      expect(TimedPreviewBuffering.seekLimit(encoded: 3, total: 5, complete: false), 2.5);
      expect(TimedPreviewBuffering.seekLimit(encoded: 0.2, total: 5, complete: false), 0);
      expect(TimedPreviewBuffering.seekLimit(encoded: 3, total: 5, complete: true), 5);
    });
  });
}
