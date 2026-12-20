// Task #192: runs the format sweep's `noise_reduction/fft3dfilter` preview at
// `96x64/yuvj420p/tff` once, the row that crashed vspipe in the 2026-12-19
// Windows nightly. For `.github/workflows/repro-windows-access-violation.yml`,
// which puts the report's vspipe-replay in vspipe's place to capture it.
//
// Skipped unless `VAPOURBOX_REPRO_AV=1` is set.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/format_sweep.dart';
import 'support/worker_harness.dart';

void main() {
  if (Platform.environment['VAPOURBOX_REPRO_AV'] != '1') {
    test('Windows access violation repro (task #192)', () {},
        skip: 'set VAPOURBOX_REPRO_AV=1 to run the FFT3DFilter sweep row once');
    return;
  }
  test('fft3dfilter 96x64/yuvj420p/tff', () async {
    await WorkerHarness.ensureReady();
    final variant = sweepVariants.firstWhere((v) => v.id == 'noise_reduction/fft3dfilter');
    final row =
        nightlyRows(variant.index).firstWhere((r) => r.key == '96x64/yuvj420p/tff');
    final fixture = await sweepFixture(row);
    final job = sweepJob(variant.pipelineFor(row.size.width, row.size.height), row, fixture);
    final r = await WorkerHarness.runPreview(job.toJson(),
        frame: sweepPreviewFrame, label: 'fft3dfilter repro');
    expect(r.success, isTrue, reason: '${r.error}\n${r.logs}');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
