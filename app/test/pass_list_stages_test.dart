// The pass list is grouped into stage headers, and the grouping is a pure
// relabelling of an order that must not change: the rows appear in the order the
// passes actually run.
//
// Two silent failures live here. A PassType missing from `stages` simply does
// not render — no error, the pass is just unreachable and its settings
// uneditable. And reordering the rows would tell the user the pipeline runs in
// an order it does not, which is worse than useless when the whole point of the
// panel is to show the pipeline.
//
// Run with: flutter test test/pass_list_stages_test.dart

import 'package:flutter_test/flutter_test.dart';
import 'package:vapourbox/models/output_part.dart';
import 'package:vapourbox/models/panel_row.dart';
import 'package:vapourbox/models/processing_pipeline.dart';
import 'package:vapourbox/views/pass_list/pass_list_panel.dart';

void main() {
  final flattened = [
    for (final stage in PassListPanel.stages)
      for (final r in stage.rows.whereType<PassRow>()) r.pass,
  ];

  test('every pass appears in a stage', () {
    expect(flattened.toSet(), PassType.values.toSet(),
        reason: 'a PassType missing from PassListPanel.stages does not render '
            'at all — add it to a stage when adding the pass');
  });

  test('no pass appears twice', () {
    expect(flattened.length, flattened.toSet().length);
    expect(flattened.length, PassType.values.length);
  });

  test('rows stay in pipeline order', () {
    // Deliberately a literal list, not derived from PassType.values — the enum
    // declares colorCorrection before chromaFixes while the pipeline applies
    // them the other way round, so the enum is not the authority here. If this
    // fails, confirm against script_generator.rs before changing it.
    expect(flattened, [
      PassType.deinterlace,
      PassType.unblend,
      PassType.edgeRepair,
      PassType.ghostRemoval,
      PassType.deflicker,
      PassType.descratch,
      PassType.spotless,
      PassType.descale,
      PassType.noiseReduction,
      PassType.chromaDenoise,
      PassType.dehalo,
      PassType.deblock,
      PassType.deband,
      PassType.antiAlias,
      PassType.chromaFixes,
      PassType.colorize,
      PassType.colorCorrection,
      PassType.stabilize,
      PassType.geometry,
      PassType.cropResize,
      PassType.faceRestore,
      PassType.sharpen,
      PassType.grain,
      PassType.frameRate,
      PassType.audioRestoration,
      PassType.subtitles,
    ]);
  });

  group('the placements that carry meaning', () {
    int indexOf(PassType p) => flattened.indexOf(p);

    test('unblend runs straight after deinterlacing', () {
      // Its detector reads the blends exactly as the deinterlacer leaves them;
      // anything that averages, sharpens or resizes frames first changes what
      // it measures (docs/reports/2026-11-srestore). Mirrored in
      // ProcessingPipeline.enabledPasses and the Rust test_225.
      expect(indexOf(PassType.unblend), indexOf(PassType.deinterlace) + 1);
    });

    test('anti-aliasing runs before sharpening', () {
      // Sharpening a stair-stepped edge makes the stepping more visible, not
      // less, so the order is not arbitrary. Mirrored in
      // ProcessingPipeline.enabledPasses and asserted end-to-end in the Rust
      // test_110.
      expect(indexOf(PassType.antiAlias),
          lessThan(indexOf(PassType.sharpen)));
    });

    test('sharpening runs after the resize and before the grain', () {
      // Issue #109. Sharpened before the resize, a downscale softens the edges
      // again and an upscale enlarges the halos; sharpened after the grain, the
      // grain is exaggerated.
      expect(indexOf(PassType.sharpen),
          greaterThan(indexOf(PassType.cropResize)));
      expect(indexOf(PassType.sharpen), lessThan(indexOf(PassType.grain)));
    });

    test('rotation settles before any framing decision', () {
      // A quarter turn swaps width and height, so crop, resize and the aspect
      // declaration must all see the final shape.
      expect(indexOf(PassType.geometry),
          lessThan(indexOf(PassType.cropResize)));
      // And it must follow deinterlacing: fields run horizontally, so turning
      // a still-interlaced clip shears them.
      expect(indexOf(PassType.geometry),
          greaterThan(indexOf(PassType.deinterlace)));
    });

    test('stabilisation runs last before framing', () {
      // It shifts the picture within the frame and exposes thin empty edges, so
      // a crop afterwards can remove them.
      expect(indexOf(PassType.stabilize),
          lessThan(indexOf(PassType.cropResize)));
      expect(indexOf(PassType.stabilize),
          greaterThan(indexOf(PassType.colorCorrection)));
    });
  });

  test('faces are restored after the resize and before sharpening', () {
    // At the delivered resolution: an upscale gives the restorer more pixels
    // per face, and nothing resamples its detail away afterwards. Sharpening
    // and grain follow, so they act on the restored face rather than the one
    // it replaced.
    expect(flattened.indexOf(PassType.faceRestore),
        greaterThan(flattened.indexOf(PassType.cropResize)));
    expect(flattened.indexOf(PassType.faceRestore),
        lessThan(flattened.indexOf(PassType.sharpen)));
    expect(flattened.indexOf(PassType.faceRestore),
        lessThan(flattened.indexOf(PassType.grain)));
  });

  test('colourisation follows Chroma Fixes and precedes Colour Correction', () {
    // The model judges the cleaned-up grey picture, its colour replaces the
    // chroma Chroma Fixes repaired, and Colour Correction can grade it.
    expect(flattened.indexOf(PassType.colorize),
        greaterThan(flattened.indexOf(PassType.chromaFixes)));
    expect(flattened.indexOf(PassType.colorize),
        greaterThan(flattened.indexOf(PassType.noiseReduction)));
    expect(flattened.indexOf(PassType.colorize),
        lessThan(flattened.indexOf(PassType.colorCorrection)));
  });

  test('grain is the last video pass', () {
    // Grain added before the resize is resampled away and before the deband is
    // smoothed away, so it has to follow both.
    expect(flattened.indexOf(PassType.grain),
        greaterThan(flattened.indexOf(PassType.cropResize)));
    expect(flattened.indexOf(PassType.grain),
        greaterThan(flattened.indexOf(PassType.deband)));

    // Frame rate conversion is last of the video passes. It resamples the
    // timeline, so any temporal pass after it would be working on invented
    // frames rather than photographed ones.
    // Edge repair must precede every spatial filter, or denoising and
    // sharpening smear the bad rows inward, and must precede the resize, or
    // resampling spreads them across the picture.
    for (final later in [
      PassType.noiseReduction,
      PassType.sharpen,
      PassType.cropResize,
    ]) {
      expect(flattened.indexOf(PassType.edgeRepair),
          lessThan(flattened.indexOf(later)),
          reason: 'edge repair must precede $later');
    }

    // Deflicker must follow deinterlacing — field-doubled frames break every
    // temporal comparison it makes — and precede the passes that assume a
    // stable exposure.
    expect(flattened.indexOf(PassType.deflicker),
        greaterThan(flattened.indexOf(PassType.deinterlace)));
    expect(flattened.indexOf(PassType.deflicker),
        lessThan(flattened.indexOf(PassType.noiseReduction)));

    for (final earlier in [
      PassType.deinterlace,
      PassType.noiseReduction,
      PassType.stabilize,
      PassType.cropResize,
      PassType.grain,
    ]) {
      expect(flattened.indexOf(PassType.frameRate),
          greaterThan(flattened.indexOf(earlier)),
          reason: 'frame rate must follow $earlier');
    }
  });

  test('every stage has a title and at least one row', () {
    for (final stage in PassListPanel.stages) {
      expect(stage.title.trim(), isNotEmpty);
      expect(stage.rows, isNotEmpty, reason: 'an empty stage renders a header over nothing');
    }
  });

  test('Output is the last stage, one row per part, no passes (task #185)', () {
    final output = PassListPanel.stages.last;
    expect(output.title, 'Output');
    expect(output.rows.whereType<PassRow>(), isEmpty);
    expect([for (final r in output.rows.cast<SectionRow>()) r.section.outputPart], OutputPart.values);
  });

  test('Track selection is the first row of Audio & Subtitles (task #185)', () {
    final stage = PassListPanel.stages.firstWhere((s) => s.title == 'Audio & Subtitles');
    expect(stage.rows.first, const SectionRow(PanelSection.trackSelection));
    final sections = [
      for (final s in PassListPanel.stages)
        for (final r in s.rows.whereType<SectionRow>()) r.section,
    ];
    expect(sections.toSet(), PanelSection.values.toSet(),
        reason: 'a PanelSection missing from stages does not render');
    expect(sections.length, PanelSection.values.length);
  });
}
