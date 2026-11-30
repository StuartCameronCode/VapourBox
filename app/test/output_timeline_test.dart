// Task #146: the step controls move through the worker's output timeline.
// The arithmetic is pinned to the worker's by the vectors file its
// `the_vectors_file_is_current` test writes.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vapourbox/models/output_timeline.dart';

void main() {
  final vectorsFile = File('../Tests/TestResources/output_timeline_vectors.json');

  test('agrees with the worker on every vector', () {
    final cases = jsonDecode(vectorsFile.readAsStringSync()) as List;
    expect(cases, isNotEmpty);
    for (final c in cases.cast<Map<String, dynamic>>()) {
      final t = OutputTimeline.fromJson(c['timeline'] as Map<String, dynamic>)!;
      final sourceFrame = (c['sourceFrame'] as List).cast<int>();
      final outputFor = (c['outputForSourceFrame'] as List).cast<int>();
      expect(sourceFrame.length, t.lastOutput + 1);
      for (var n = 0; n <= t.lastOutput; n++) {
        expect(t.sourceFrame(n), sourceFrame[n],
            reason: '${c['timeline']}: output $n');
      }
      for (var f = 0; f < outputFor.length; f++) {
        expect(t.outputForSourceFrame(f), outputFor[f],
            reason: '${c['timeline']}: source frame $f');
      }
    }
  });

  test('positions are fractional between source frames', () {
    const t = OutputTimeline(
        rateNum: 5, rateDen: 2, origin: 0, firstOutput: 0, lastOutput: 24, sourceFrames: 10);
    expect(t.isIdentity, isFalse);
    expect(t.sourcePosition(0), 0);
    expect(t.sourcePosition(1), closeTo(0.4, 1e-12));
    expect(t.sourcePosition(31), closeTo(12.4, 1e-12));
    expect(t.clamp(-3), 0);
    expect(t.clamp(99), 24);
  });

  test('an in-point keeps the trimmed export\'s phase', () {
    // In-point 3 at 5/2: export output 0 at 3.0 is numbered floor(7.5) = 7.
    const t = OutputTimeline(
        rateNum: 5, rateDen: 2, origin: 3, firstOutput: 7, lastOutput: 23, sourceFrames: 10);
    expect(t.sourcePosition(7), 3);
    expect(t.sourcePosition(0), closeTo(0.2, 1e-12));
  });

  test('rejects what is not a timeline', () {
    expect(OutputTimeline.fromJson({'error': 'boom'}), isNull);
    expect(
        OutputTimeline.fromJson({
          'rateNum': 0, 'rateDen': 1, 'origin': 0,
          'firstOutput': 0, 'lastOutput': 0, 'sourceFrames': 1,
        }),
        isNull);
  });

  test('formats a source position for the readout', () {
    expect(formatSourcePosition(12), '12');
    expect(formatSourcePosition(12.5), '12.5');
    expect(formatSourcePosition(12.4), '12.4');
    expect(formatSourcePosition(12.416666), '12.42');
    expect(formatSourcePosition(12.999), '13');
  });
}
