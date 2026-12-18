import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/colorize_parameters.dart';
import '../../models/face_restore_parameters.dart';
import '../../models/filter_registry.dart';
import '../../models/gpu_plugin_status.dart';
import '../../models/output_part.dart';
import '../../models/panel_row.dart';
import '../../models/pass_relevance.dart';
import '../../models/processing_pipeline.dart';
import '../../services/advanced_mode_service.dart';
import '../../services/whats_new_service.dart';
import '../../services/whisper_addon_manager.dart';
import '../../viewmodels/main_viewmodel.dart';
import '../pass_settings/pass_settings_inline.dart';
import '../output_settings/output_settings_panel.dart';
import '../pass_settings/track_selection_panel.dart';
import '../../widgets/new_badge.dart';
import '../addon_dialogs.dart';
import 'pass_list_item.dart';

/// Panel showing the list of processing passes that can be enabled/disabled.
///
/// Each pass expands in place to reveal its settings — only one at a time, and
/// only the expanded pass's settings are built.
///
/// The rows are grouped into stages under headers. The order of the list is the
/// order the passes actually run in, so **the groups have to be contiguous runs
/// of that order** — they are labels over the existing sequence, not a
/// reordering. Nothing here may change which pass runs when; that lives in
/// `script_generator.rs`. Grouping is what keeps the panel scannable as passes
/// are added: five labelled stages read as shorter than thirteen ungrouped
/// rows, and the count beside each header shows where something is switched on
/// without reading every row.
class PassListPanel extends StatelessWidget {
  const PassListPanel({super.key});

  /// The stage labels and the rows under each, in pipeline order: a pass
  /// ([PassRow]) or a section that is not a pass ([SectionRow], task #185).
  ///
  /// Public so `pass_list_stages_test.dart` can assert it covers every
  /// [PassType] exactly once — a pass missing from here silently disappears
  /// from the UI rather than failing.
  static const List<({String title, List<PanelRow> rows})> stages = [
    (
      title: 'Deinterlace & Film Damage',
      rows: [
        PassRow(PassType.deinterlace),
        PassRow(PassType.unblend),
        PassRow(PassType.edgeRepair),
        PassRow(PassType.ghostRemoval),
        PassRow(PassType.deflicker),
        PassRow(PassType.descratch),
        PassRow(PassType.spotless),
      ],
    ),
    (
      title: 'Noise & Artifacts',
      rows: [
        PassRow(PassType.descale),
        PassRow(PassType.noiseReduction),
        PassRow(PassType.chromaDenoise),
        PassRow(PassType.dehalo),
        PassRow(PassType.deblock),
        PassRow(PassType.deband),
      ],
    ),
    (
      title: 'Detail & Color',
      rows: [
        PassRow(PassType.antiAlias),
        PassRow(PassType.chromaFixes),
        PassRow(PassType.colorize),
        PassRow(PassType.colorCorrection),
      ],
    ),
    (
      title: 'Framing',
      rows: [
        PassRow(PassType.stabilize),
        PassRow(PassType.geometry),
        PassRow(PassType.cropResize),
      ],
    ),
    (
      title: 'Finishing',
      rows: [
        PassRow(PassType.faceRestore),
        PassRow(PassType.sharpen),
        PassRow(PassType.grain),
        PassRow(PassType.frameRate),
      ],
    ),
    // None of these is a picture pass: the soundtrack is rendered, then
    // (when subtitles are on) transcribed, both before the encode.
    // Restoration comes first because the transcript is of the restored
    // sound.
    (
      title: 'Audio & Subtitles',
      rows: [
        // Which of the source's tracks the output keeps (task #185): first,
        // since it decides what the passes below hear.
        SectionRow(PanelSection.trackSelection),
        PassRow(PassType.audioRestoration),
        PassRow(PassType.subtitles),
      ],
    ),
    // What the encode writes (was Settings → Output): no switches. What a
    // preset saves is in the pass list; what belongs to the computer is in
    // Settings. Advanced shows in advanced mode only.
    (
      title: 'Output',
      rows: [
        SectionRow(PanelSection.outputFile),
        SectionRow(PanelSection.outputVideoCodec),
        SectionRow(PanelSection.outputAudio),
        SectionRow(PanelSection.outputColourFormat),
        SectionRow(PanelSection.outputAdvanced),
      ],
    ),
  ];

  /// The Video codec row's key, so the Output strip's Edit can scroll to it.
  static final videoCodecRowKey = GlobalKey(debugLabel: 'output-row-videoCodec');

  /// The icon of an Output row.
  static IconData outputIcon(OutputPart part) => switch (part) {
        OutputPart.file => Icons.save_outlined,
        OutputPart.videoCodec => Icons.movie_outlined,
        OutputPart.audio => Icons.volume_up_outlined,
        OutputPart.colourFormat => Icons.palette_outlined,
        OutputPart.advanced => Icons.terminal,
      };

  @override
  Widget build(BuildContext context) {
    return Consumer<MainViewModel>(
      builder: (context, viewModel, child) {
        final pipeline = viewModel.processingPipeline;

        /// Builds one row, wiring up expansion and the inline settings.
        Widget item(
          PassType passType,
          String title,
          String subtitle,
          bool isEnabled, {
          ValueChanged<bool>? onToggle,
        }) {
          final isExpanded = viewModel.selectedPass == passType;
          final schema =
              FilterRegistry.instance.get(PassSettingsInline.filterIdFor(passType));
          return PassListItem(
            passType: passType,
            title: title,
            subtitle: subtitle,
            isEnabled: isEnabled,
            isExpanded: isExpanded,
            relevance: relevanceFor(passType, viewModel.videoInfo,
                measured: viewModel.noiseHaloReport,
                container: viewModel.encodingSettings.container),
            isNew: WhatsNewService.instance.isSchemaNew(schema),
            onToggle: onToggle ?? (enabled) => viewModel.togglePass(passType, enabled),
            onTap: () => viewModel.selectPass(passType),
            expandedChild: isExpanded ? PassSettingsInline(passType: passType) : null,
          );
        }

        /// Builds one row for a pass, looking its title and summary up so the
        /// stage table stays a plain list of pass types.
        Widget row(PassType passType) {
          switch (passType) {
            case PassType.deinterlace:
              return item(passType, 'Deinterlace',
                  _getDeinterlaceSummary(pipeline), pipeline.deinterlace.enabled);
            case PassType.descratch:
              return item(passType, 'DeScratch', pipeline.descratch.summary,
                  pipeline.descratch.enabled);
            case PassType.spotless:
              return item(passType, 'SpotLess', pipeline.spotless.summary,
                  pipeline.spotless.enabled);
            case PassType.noiseReduction:
              return item(passType, 'Noise Reduction',
                  pipeline.noiseReduction.summary, pipeline.noiseReduction.enabled);
            case PassType.chromaDenoise:
              return item(passType, 'Chroma Denoise',
                  pipeline.chromaDenoise.summary, pipeline.chromaDenoise.enabled);
            case PassType.dehalo:
              return item(passType, 'Dehalo', pipeline.dehalo.summary,
                  pipeline.dehalo.enabled);
            case PassType.deblock:
              return item(passType, 'Deblock', pipeline.deblock.summary,
                  pipeline.deblock.enabled);
            case PassType.deband:
              return item(passType, 'Deband', pipeline.deband.summary,
                  pipeline.deband.enabled);
            case PassType.sharpen:
              return item(passType, 'Sharpen', pipeline.sharpen.summary,
                  pipeline.sharpen.enabled);
            case PassType.antiAlias:
              return item(passType, 'Anti-Aliasing', pipeline.antiAlias.summary,
                  pipeline.antiAlias.enabled);
            case PassType.stabilize:
              return item(passType, 'Stabilize', pipeline.stabilize.summary,
                  pipeline.stabilize.enabled);
            case PassType.geometry:
              return item(passType, 'Rotate / Flip', pipeline.geometry.summary,
                  pipeline.geometry.enabled);
            case PassType.grain:
              return item(passType, 'Film Grain', pipeline.grain.summary,
                  pipeline.grain.enabled);
            case PassType.frameRate:
              return item(passType, 'Frame Rate', pipeline.frameRate.summary,
                  pipeline.frameRate.enabled,
                  onToggle: (enabled) =>
                      _handleModelAddonToggle(context, viewModel, passType, enabled));
            case PassType.unblend:
              return item(passType, 'Unblend (SRestore)', pipeline.unblend.summary,
                  pipeline.unblend.enabled);
            case PassType.deflicker:
              return item(passType, 'Deflicker', pipeline.deflicker.summary,
                  pipeline.deflicker.enabled);
            case PassType.descale:
              return item(passType, 'Descale', pipeline.descale.summary,
                  pipeline.descale.enabled);
            case PassType.edgeRepair:
              return item(passType, 'Edge Repair', pipeline.edgeRepair.summary,
                  pipeline.edgeRepair.enabled);
            case PassType.ghostRemoval:
              return item(passType, 'Ghost Removal',
                  pipeline.ghostRemoval.summary, pipeline.ghostRemoval.enabled);
            case PassType.chromaFixes:
              return item(passType, 'Chroma Fixes', pipeline.chromaFixes.summary,
                  pipeline.chromaFixes.enabled);
            case PassType.colorCorrection:
              return item(passType, 'Color Correction',
                  pipeline.colorCorrection.summary,
                  pipeline.colorCorrection.enabled);
            case PassType.cropResize:
              return item(passType, 'Crop / Resize', pipeline.cropResize.summary,
                  pipeline.cropResize.enabled,
                  onToggle: (enabled) =>
                      _handleModelAddonToggle(context, viewModel, passType, enabled));
            case PassType.faceRestore:
              return item(
                passType,
                'Face Restoration',
                pipeline.faceRestore.summary,
                pipeline.faceRestore.enabled,
                onToggle: (enabled) =>
                    _handleFaceRestoreToggle(context, viewModel, enabled),
              );
            case PassType.colorize:
              return item(
                passType,
                'Colourisation',
                pipeline.colorize.summary,
                pipeline.colorize.enabled,
                onToggle: (enabled) =>
                    _handleColorizeToggle(context, viewModel, enabled),
              );
            case PassType.audioRestoration:
              return item(passType, 'Audio Restoration', pipeline.audio.summary,
                  pipeline.audio.enabled);
            case PassType.subtitles:
              return item(
                passType,
                'Subtitles',
                pipeline.subtitles.summary,
                pipeline.subtitles.enabled,
                onToggle: (enabled) =>
                    _handleSubtitlesToggle(context, viewModel, enabled),
              );
          }
        }

        final advanced = context.watch<AdvancedModeService>().enabled;

        /// A section's row: no switch, its own settings.
        Widget sectionRow(PanelSection section) {
          final expanded = viewModel.expandedRow == SectionRow(section);
          final part = section.outputPart;
          if (part != null) {
            if (part == OutputPart.advanced && !advanced) return const SizedBox.shrink();
            return PassListItem(
              key: part == OutputPart.videoCodec
                  ? videoCodecRowKey
                  : ValueKey('output-row-${part.name}'),
              icon: outputIcon(part),
              title: section.title,
              subtitle: part.summary(viewModel.encodingSettings),
              isEnabled: true,
              isExpanded: expanded,
              isNew: part == OutputPart.videoCodec && OutputPart.isCodecNew,
              onTap: () => viewModel.toggleRow(SectionRow(section)),
              expandedChild: expanded ? OutputSettingsPanel(part: part) : null,
            );
          }
          return switch (section) {
            PanelSection.trackSelection => PassListItem(
                icon: Icons.playlist_add_check,
                title: section.title,
                subtitle: viewModel.trackSelectionSummary,
                isEnabled: true,
                isExpanded: expanded,
                isNew: WhatsNewService.instance.isNew(TrackSelectionPanel.sinceAppVersion),
                onTap: () => viewModel.toggleRow(SectionRow(section)),
                expandedChild: expanded ? const TrackSelectionPanel() : null,
              ),
            _ => const SizedBox.shrink(),
          };
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Pass list header
            Text(
              'Video Pipeline',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
            ),

            for (final stage in stages) ...[
              _buildStageHeader(
                context,
                stage.title,
                enabledCount: stage.rows
                    .whereType<PassRow>()
                    .where((r) => pipeline.isPassEnabled(r.pass))
                    .length,
                isFirst: stage == stages.first,
                isNew: stage.title == 'Output' && OutputPart.isStageNew,
              ),
              for (final r in stage.rows)
                switch (r) {
                  PassRow(:final pass) => row(pass),
                  SectionRow(:final section) => sectionRow(section),
                },
            ],

            const SizedBox(height: 16),

            // Pass count summary
            Text(
              _getPassSummary(pipeline),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
            ),
          ],
        );
      },
    );
  }

  /// A stage label over the pass rows, with a count when anything in the stage
  /// is switched on — so "where did I turn something on" is answerable without
  /// reading every row.
  Widget _buildStageHeader(
    BuildContext context,
    String title, {
    required int enabledCount,
    required bool isFirst,
    bool isNew = false,
  }) {
    final muted = Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.5);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!isFirst) const Divider(height: 24) else const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.only(left: 16, bottom: 4),
          child: Row(
            children: [
              Text(
                title,
                style: Theme.of(context)
                    .textTheme
                    .labelSmall
                    ?.copyWith(color: muted),
              ),
              if (isNew) ...[
                const SizedBox(width: 6),
                const NewBadge(),
              ],
              if (enabledCount > 0) ...[
                const SizedBox(width: 6),
                Text(
                  '· $enabledCount on',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _handleSubtitlesToggle(
    BuildContext context,
    MainViewModel viewModel,
    bool enabled,
  ) async {
    if (enabled) {
      final modelId = viewModel.processingPipeline.subtitles.model.value;
      final ready = await AddonPrompt.ensure(
        context,
        [WhisperAddonManager.modelAddonId(modelId)],
        reason: 'Subtitle generation needs the Whisper speech recognition add-on.',
      );
      if (!ready) return;
    }
    viewModel.togglePass(PassType.subtitles, enabled);
  }

  /// Frame Rate with RIFE, and Crop & Resize with an AI upscaler, run models
  /// that are add-ons: switching the pass on with such a method chosen offers
  /// the download, as choosing the method does. That is also how a pipeline
  /// saved before the models became add-ons (deps 1.16.0) gets them. Declining
  /// leaves the pass off.
  Future<void> _handleModelAddonToggle(
    BuildContext context,
    MainViewModel viewModel,
    PassType passType,
    bool enabled,
  ) async {
    if (enabled) {
      final filterId = PassSettingsInline.filterIdFor(passType);
      final addon = modelAddonSelectedBy(filterId, viewModel.getDynamicParams(filterId).values);
      if (addon != null) {
        final ready = await AddonPrompt.ensure(
          context,
          [addon],
          reason: upscaleAddonReason(addon),
        );
        if (!ready) return;
      }
    }
    viewModel.togglePass(passType, enabled);
  }

  /// Face Restoration's models are add-ons: switching the pass on offers to
  /// download the ones its chosen model needs (with their licence terms; the
  /// GFPGAN and CodeFormer ones are non-commercial). Declining leaves it off.
  Future<void> _handleFaceRestoreToggle(
    BuildContext context,
    MainViewModel viewModel,
    bool enabled,
  ) async {
    if (enabled) {
      final ready = await AddonPrompt.ensure(
        context,
        viewModel.processingPipeline.faceRestore.addonIds,
        reason: faceRestoreAddonReason,
      );
      if (!ready) return;
    }
    viewModel.togglePass(PassType.faceRestore, enabled);
  }

  /// Colourisation's models are add-ons: switching the pass on offers to
  /// download the chosen model (and the AI runtime it runs on). Declining
  /// leaves it off.
  Future<void> _handleColorizeToggle(
    BuildContext context,
    MainViewModel viewModel,
    bool enabled,
  ) async {
    if (enabled) {
      final ready = await AddonPrompt.ensure(
        context,
        [viewModel.processingPipeline.colorize.addonId],
        reason: colorizeAddonReason,
      );
      if (!ready) return;
    }
    viewModel.togglePass(PassType.colorize, enabled);
  }

  String _getPassSummary(ProcessingPipeline pipeline) {
    final videoCount = pipeline.videoPassCount;
    final hasSubtitles = pipeline.subtitles.enabled;

    if (videoCount > 0 && hasSubtitles) {
      return '$videoCount video pass${videoCount == 1 ? '' : 'es'}, subtitles enabled';
    } else if (videoCount > 0) {
      return '$videoCount pass${videoCount == 1 ? '' : 'es'} enabled';
    } else if (hasSubtitles) {
      return 'Subtitle generation only';
    } else {
      return 'Format conversion only';
    }
  }

  String _getDeinterlaceSummary(ProcessingPipeline pipeline) {
    if (!pipeline.deinterlace.enabled) return 'Off';
    return pipeline.deinterlace.preset.displayName;
  }
}
