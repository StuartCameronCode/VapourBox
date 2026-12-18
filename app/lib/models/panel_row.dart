/// The rows of the pass list (task #185): a processing pass, or a section
/// that is not a pass and has no on/off switch (Track selection; task #186
/// adds the Output rows).
library;

import 'processing_pipeline.dart';

/// A pass-list section that is not a [PassType]: no switch, never in the
/// pipeline, never in a preset.
enum PanelSection {
  /// The video's audio and subtitle tracks: which the output keeps, and
  /// whether each audio track is copied or converted.
  trackSelection('Track selection');

  const PanelSection(this.title);

  final String title;
}

/// One row of [PassListPanel.stages].
sealed class PanelRow {
  const PanelRow();
}

/// A processing pass's row.
final class PassRow extends PanelRow {
  const PassRow(this.pass);

  final PassType pass;

  @override
  bool operator ==(Object other) => other is PassRow && other.pass == pass;

  @override
  int get hashCode => pass.hashCode;
}

/// A section's row.
final class SectionRow extends PanelRow {
  const SectionRow(this.section);

  final PanelSection section;

  @override
  bool operator ==(Object other) => other is SectionRow && other.section == section;

  @override
  int get hashCode => Object.hash(SectionRow, section);
}
