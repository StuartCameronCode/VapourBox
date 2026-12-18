import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/encoding_settings.dart';
import '../models/panel_row.dart';
import '../models/processing_preset.dart';
import '../models/progress_info.dart';
import '../models/queue_item.dart';
import '../models/track_selection.dart';
import '../services/audio_compatibility_service.dart';
import '../services/overwrite_behavior_service.dart';
import '../services/preset_service.dart';
import '../services/theme_service.dart';
import '../models/app_shortcut.dart';
import '../widgets/app_shortcut_scope.dart';
import '../widgets/dynamic_range_badge.dart';
import '../widgets/comparison_view_mode.dart';
import 'keyboard_shortcuts_dialog.dart';
import 'video_file_picker.dart';
import '../viewmodels/main_viewmodel.dart';
import '../services/disc_detector.dart';
import 'audio_compatibility_dialog.dart';
import 'coreml_cache_limit_notice.dart';
import 'drop_zone.dart';
import 'dvd_title_picker.dart';
import 'overwrite_warning_dialog.dart';
import 'pass_list/pass_list_panel.dart';
import 'preview_panel.dart';
import 'progress_panel.dart';
import 'queue_panel.dart';
import 'settings/settings_dialog.dart';
import '../widgets/resizable_split.dart';
import '../widgets/warning_banner.dart';

class MainWindow extends StatelessWidget {
  const MainWindow({super.key});

  String _getGoButtonText(MainViewModel viewModel) {
    if (viewModel.isQueueProcessing) {
      final completed = viewModel.queueCompletedCount;
      final total = viewModel.queue.length;
      return 'Processing ${completed + 1}/$total...';
    }

    final readyCount = viewModel.queueReadyCount;
    if (readyCount > 1) {
      return 'Go ($readyCount)';
    }
    return 'Go';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Consumer<MainViewModel>(
        builder: (context, viewModel, child) {
          return CoreMlCacheLimitNotice(
            isProcessing: viewModel.isProcessing,
            openAddonsSettings: () =>
                _showSettings(context, viewModel, initialTab: SettingsDialog.addonsTab),
            child: AppShortcutScope(
            bindings: _shortcutBindings(context, viewModel),
            child: Column(
              children: [
                // Top toolbar
                _buildToolbar(context, viewModel),

                // Main content area
                Expanded(
                  child: viewModel.queue.isEmpty
                      ? const DropZone()
                      : _buildMainContent(context, viewModel),
                ),

                // Bottom status bar
                _buildStatusBar(context, viewModel),
              ],
            ),
            ),
          );
        },
      ),
    );
  }

  /// What each keyboard shortcut does right now (issue #102). A shortcut that
  /// can't apply — the timeline ones with no preview on screen, Add Videos
  /// mid-job — maps to null, so its key passes through untouched.
  Map<AppShortcut, VoidCallback?> _shortcutBindings(
    BuildContext context,
    MainViewModel viewModel,
  ) {
    final previewing = viewModel.queue.isNotEmpty &&
        !viewModel.isProcessing &&
        viewModel.state != ProcessingState.completed &&
        viewModel.state != ProcessingState.cancelled &&
        viewModel.state != ProcessingState.failed &&
        viewModel.totalFrames > 0;

    VoidCallback? whenPreviewing(VoidCallback action) =>
        previewing ? action : null;

    return {
      AppShortcut.previousFrame: whenPreviewing(() => viewModel.stepFrame(-1)),
      AppShortcut.nextFrame: whenPreviewing(() => viewModel.stepFrame(1)),
      AppShortcut.back10Frames: whenPreviewing(() => viewModel.stepFrame(-10)),
      AppShortcut.forward10Frames:
          whenPreviewing(() => viewModel.stepFrame(10)),
      AppShortcut.goToStart: whenPreviewing(viewModel.goToStart),
      AppShortcut.goToEnd: whenPreviewing(viewModel.goToEnd),
      AppShortcut.setInPoint: whenPreviewing(viewModel.setInPointToCurrent),
      AppShortcut.setOutPoint: whenPreviewing(viewModel.setOutPointToCurrent),
      AppShortcut.goToInPoint: whenPreviewing(viewModel.goToInPoint),
      AppShortcut.goToOutPoint: whenPreviewing(viewModel.goToOutPoint),
      AppShortcut.clearInOut: whenPreviewing(viewModel.clearInOutPoints),
      AppShortcut.previewActualSize:
          whenPreviewing(viewModel.previewZoom.showActualSize),
      AppShortcut.previewFit: whenPreviewing(viewModel.previewZoom.fit),
      for (final mode in ComparisonViewMode.values)
        mode.shortcut:
            whenPreviewing(() => viewModel.setPreviewViewMode(mode)),
      AppShortcut.timedPreview: viewModel.canStartTimedPreview
          ? whenPreviewing(viewModel.startTimedPreview)
          : null,
      AppShortcut.zoomIn: whenPreviewing(viewModel.zoomIn),
      AppShortcut.zoomOut: whenPreviewing(viewModel.zoomOut),
      AppShortcut.zoomToFit: whenPreviewing(viewModel.resetTimelineZoom),
      AppShortcut.addVideos: viewModel.isProcessing
          ? null
          : () async {
              final paths = await pickVideoFiles();
              if (paths.isNotEmpty) viewModel.addMultipleToQueue(paths);
            },
      AppShortcut.startProcessing: viewModel.canProcess
          ? () => _startProcessingWithCompatibilityCheck(context, viewModel)
          : null,
      AppShortcut.openSettings: () => _showSettings(context, viewModel),
      AppShortcut.showShortcuts: () => KeyboardShortcutsDialog.show(context),
    };
  }

  Widget _buildToolbar(BuildContext context, MainViewModel viewModel) {
    // A theme with an accent stripe (Pride) draws it in place of the hairline
    // border, and runs the same colours through the title.
    final stripe = AppDecorations.of(context).accentStripe;

    Widget title = Text(
      'VapourBox',
      style: Theme.of(context).textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.bold,
          ),
    );
    if (stripe != null) {
      title = ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (bounds) =>
            LinearGradient(colors: stripe).createShader(bounds),
        child: title,
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildToolbarRow(context, viewModel, title, stripe == null),
        if (stripe != null)
          Container(
            height: 3,
            decoration: BoxDecoration(
              gradient: LinearGradient(colors: stripe),
            ),
          ),
      ],
    );
  }

  Widget _buildToolbarRow(
    BuildContext context,
    MainViewModel viewModel,
    Widget title,
    bool showBorder,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: showBorder
            ? Border(
                bottom: BorderSide(
                  color: Theme.of(context)
                      .colorScheme
                      .outline
                      .withValues(alpha: 0.2),
                ),
              )
            : null,
      ),
      child: Row(
        children: [
          // App title
          title,

          const Spacer(),

          // Preset dropdown
          PopupMenuButton<String>(
            tooltip: 'Load or save presets',
            icon: const Icon(Icons.tune),
            onSelected: (value) async {
              if (value == 'save') {
                _showSavePresetDialog(context, viewModel);
              } else if (value == 'import') {
                await _importPreset(context, viewModel);
              } else if (value == 'loadErrors') {
                await _showPresetLoadFailures(context);
              } else if (value.startsWith('export:')) {
                final presetId = value.substring(7);
                final preset = viewModel.availablePresets
                    .where((p) => p.id == presetId)
                    .firstOrNull;
                if (preset != null) {
                  await _exportPreset(context, preset);
                }
              } else if (value.startsWith('load:')) {
                final presetId = value.substring(5);
                final preset = viewModel.availablePresets.where((p) => p.id == presetId).firstOrNull;
                if (preset != null) {
                  viewModel.loadPreset(preset);
                }
              } else if (value.startsWith('delete:')) {
                final presetId = value.substring(7);
                final preset = viewModel.availablePresets.where((p) => p.id == presetId).firstOrNull;
                if (preset != null && !preset.isBuiltIn) {
                  await viewModel.deletePreset(preset);
                }
              } else if (value.startsWith('update:')) {
                final presetId = value.substring(7);
                final preset = viewModel.availablePresets.where((p) => p.id == presetId).firstOrNull;
                if (preset != null && !preset.isBuiltIn && context.mounted) {
                  final confirmed = await showDialog<bool>(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: const Text('Update Preset'),
                      content: Text('Update "${preset.name}" with current settings?'),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context, false),
                          child: const Text('Cancel'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(context, true),
                          child: const Text('Update'),
                        ),
                      ],
                    ),
                  );
                  if (confirmed == true) {
                    await viewModel.updatePreset(preset);
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('Preset "${preset.name}" updated')),
                      );
                    }
                  }
                }
              }
            },
            itemBuilder: (context) {
              final presets = viewModel.availablePresets;
              final failures = PresetService.instance.loadFailures;
              final user = presets.where((p) => !p.isBuiltIn).toList();

              // Split the built-ins by what question they answer. "How hard
              // should it try" and "what did you capture" are different
              // decisions, and one flat list of nine makes both harder to pick
              // from. Anything uncategorised falls in with the source presets
              // rather than disappearing.
              final quality = presets
                  .where((p) =>
                      p.isBuiltIn && p.category == PresetCategory.quality)
                  .toList();
              final bySource = presets
                  .where((p) =>
                      p.isBuiltIn && p.category != PresetCategory.quality)
                  .toList();

              PopupMenuItem<String> presetItem(ProcessingPreset p) =>
                  PopupMenuItem<String>(
                    value: 'load:${p.id}',
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: Text(p.name),
                      subtitle: p.description != null
                          ? Text(p.description!,
                              style: const TextStyle(fontSize: 11))
                          : null,
                    ),
                  );

              return [
                if (bySource.isNotEmpty) ...[
                  const PopupMenuItem<String>(
                    enabled: false,
                    child: Text('For Your Source',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                  ),
                  ...bySource.map(presetItem),
                ],
                if (quality.isNotEmpty) ...[
                  const PopupMenuDivider(),
                  const PopupMenuItem<String>(
                    enabled: false,
                    child: Text('Quality Only (deinterlace)',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                  ),
                  ...quality.map(presetItem),
                ],
                if (user.isNotEmpty) ...[
                  const PopupMenuDivider(),
                  const PopupMenuItem<String>(
                    enabled: false,
                    child: Text('My Presets', style: TextStyle(fontWeight: FontWeight.bold)),
                  ),
                  ...user.map((p) => PopupMenuItem<String>(
                        value: 'load:${p.id}',
                        child: Row(
                          children: [
                            Expanded(
                              child: ListTile(
                                contentPadding: EdgeInsets.zero,
                                dense: true,
                                title: Text(p.name),
                                subtitle: p.description != null ? Text(p.description!, style: const TextStyle(fontSize: 11)) : null,
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.sync, size: 18),
                              tooltip: 'Update with current settings',
                              onPressed: () {
                                Navigator.pop(context, 'update:${p.id}');
                              },
                            ),
                            IconButton(
                              icon: const Icon(Icons.ios_share, size: 18),
                              tooltip: 'Export to a file',
                              onPressed: () {
                                Navigator.pop(context, 'export:${p.id}');
                              },
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete, size: 18),
                              tooltip: 'Delete',
                              onPressed: () {
                                Navigator.pop(context, 'delete:${p.id}');
                              },
                            ),
                          ],
                        ),
                      )),
                ],
                const PopupMenuDivider(),
                const PopupMenuItem<String>(
                  value: 'save',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    leading: Icon(Icons.save),
                    title: Text('Save Current Settings...'),
                  ),
                ),
                const PopupMenuItem<String>(
                  value: 'import',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    leading: Icon(Icons.file_open),
                    title: Text('Import Preset...'),
                  ),
                ),
                // Preset files that could not be read. Silence here is what
                // made a corrupt or hand-edited preset indistinguishable from
                // one that was never saved.
                if (failures.isNotEmpty) ...[
                  const PopupMenuDivider(),
                  PopupMenuItem<String>(
                    value: 'loadErrors',
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: Icon(Icons.error_outline,
                          color: Theme.of(context).colorScheme.error),
                      title: Text(
                        failures.length == 1
                            ? '1 preset could not be loaded'
                            : '${failures.length} presets could not be loaded',
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error),
                      ),
                    ),
                  ),
                ],
              ];
            },
          ),

          // Open Disc button
          IconButton(
            icon: const Icon(Icons.album),
            tooltip: 'Open DVD',
            onPressed: viewModel.isProcessing
                ? null
                : () => _openDvd(context, viewModel),
          ),

          IconButton(
            icon: const Icon(Icons.keyboard_outlined),
            tooltip: AppShortcut.showShortcuts.tooltip,
            onPressed: () => KeyboardShortcutsDialog.show(context),
          ),

          // Settings button — About and bug reporting live in its General tab
          IconButton(
            // Marked in the NEW badge's colour while a Settings tab holds
            // something new, so the badge inside is not the only way to find it.
            icon: Badge(
              isLabelVisible: SettingsDialog.hasNew,
              smallSize: 8,
              backgroundColor: Theme.of(context).colorScheme.tertiary,
              child: const Icon(Icons.settings),
            ),
            tooltip: AppShortcut.openSettings.tooltip,
            onPressed: () => _showSettings(context, viewModel),
          ),

          const SizedBox(width: 8),

          // Show Close button when completed/cancelled/failed, otherwise
          // Clear + Go
          if (viewModel.state == ProcessingState.completed ||
              viewModel.state == ProcessingState.cancelled ||
              viewModel.state == ProcessingState.failed) ...[
            FilledButton.icon(
              icon: const Icon(Icons.close),
              label: const Text('Close'),
              onPressed: () => viewModel.reset(),
            ),
          ] else ...[
            // Clear button (if queue has items)
            if (viewModel.queue.isNotEmpty)
              TextButton.icon(
                icon: const Icon(Icons.clear),
                label: const Text('Clear'),
                onPressed:
                    viewModel.isProcessing ? null : () => viewModel.clearQueue(),
              ),

            const SizedBox(width: 8),

            // Go button
            Tooltip(
              message: AppShortcut.startProcessing.tooltip,
              child: FilledButton.icon(
                icon: viewModel.isProcessing
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Theme.of(context).colorScheme.onPrimary,
                        ),
                      )
                    : const Icon(Icons.play_arrow),
                label: Text(_getGoButtonText(viewModel)),
                onPressed: viewModel.canProcess
                    ? () => _startProcessingWithCompatibilityCheck(
                        context, viewModel)
                    : null,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMainContent(BuildContext context, MainViewModel viewModel) {
    if (viewModel.isProcessing ||
        viewModel.state == ProcessingState.completed ||
        viewModel.state == ProcessingState.cancelled ||
        viewModel.state == ProcessingState.failed) {
      return const ProgressPanel();
    }

    // Preview | info panel, with a divider the user can drag. Before it's
    // dragged the preview takes 60% of the width, as the old 3:2 flex did.
    return LayoutBuilder(
      builder: (context, constraints) {
        return ResizableSplit(
          axis: Axis.horizontal,
          storageKey: 'main.preview',
          initialFirstSize: constraints.maxWidth * 0.6,
          minFirstSize: 320,
          minSecondSize: 320,
          first: const PreviewPanel(),
          second: _buildInfoPanel(context, viewModel),
        );
      },
    );
  }

  // Queue sizing. The queue starts just tall enough for the files actually in
  // it — one file shouldn't leave a mostly-empty panel — and stops growing at
  // [_queueMaxAutoHeight], after which the list scrolls. Dragging the divider
  // overrides this; double-clicking it hands the queue back to auto-sizing.
  static const double _queueHeaderHeight = 37;
  static const double _queueRowHeight = 54;
  static const double _queueMinHeight = 72;
  static const double _queueMaxAutoHeight = 260;

  double _queueAutoHeight(int itemCount) {
    final wanted = _queueHeaderHeight + _queueRowHeight * itemCount;
    return wanted.clamp(_queueMinHeight, _queueMaxAutoHeight);
  }

  Widget _buildInfoPanel(BuildContext context, MainViewModel viewModel) {
    return ResizableSplit(
      axis: Axis.vertical,
      storageKey: 'main.queue',
      initialFirstSize: _queueAutoHeight(viewModel.queue.length),
      minFirstSize: _queueMinHeight,
      minSecondSize: 200,
      first: const QueuePanel(),
      second: Column(
        children: [
          // Output settings row
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: Theme.of(context).colorScheme.outline.withValues(alpha: 0.2),
                ),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Output: ${viewModel.encodingSettings.codec.displayName} → ${viewModel.encodingSettings.container.name.toUpperCase()}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                TextButton(
                  key: const ValueKey('output-strip-edit'),
                  onPressed: () => _editOutputCodec(viewModel),
                  child: const Text('Edit'),
                ),
              ],
            ),
          ),

          // Scrollable pass list — each pass expands inline to show its settings
          const Expanded(
            child: SingleChildScrollView(
              padding: EdgeInsets.all(16),
              child: PassListPanel(),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusBar(BuildContext context, MainViewModel viewModel) {
    String statusText = 'Ready';
    bool isClickable = false;

    if (viewModel.isExtracting) {
      final extracting = viewModel.queue.where(
        (q) => q.status == QueueItemStatus.extracting,
      ).first;
      final pct = (extracting.extractionProgress * 100).round();
      statusText = 'Extracting DVD title... $pct%';
    } else if (viewModel.isAnalyzing) {
      statusText = 'Analyzing videos...';
    } else if (viewModel.waitingForContinuity == null &&
        viewModel.queue.any((q) => q.continuityPending)) {
      final checking = viewModel.queue.firstWhere(
          (q) => q.continuityPending && q.continuityTask != null,
          orElse: () => viewModel.queue.firstWhere((q) => q.continuityPending));
      statusText = 'Checking timestamps of ${checking.displayName}'
          ' (${(checking.continuityProgress * 100).round()}%)...';
    } else if (viewModel.isGeneratingPreview) {
      statusText = 'Generating preview... (click for log)';
      isClickable = true;
    } else if (viewModel.previewError != null) {
      statusText = 'Preview failed (click for details)';
      isClickable = true;
    } else if (viewModel.waitingForContinuity != null) {
      final item = viewModel.waitingForContinuity!;
      statusText = 'Waiting for the timestamp check of ${item.displayName}'
          ' (${(item.continuityProgress * 100).round()}%)...';
    } else if (viewModel.isProcessing) {
      final progress = viewModel.currentProgress;
      final queueInfo = viewModel.isQueueProcessing
          ? ' (${viewModel.queueCompletedCount + 1}/${viewModel.queue.length})'
          : '';
      if (progress != null) {
        statusText =
            'Processing$queueInfo: ${progress.percentComplete}% - ${progress.fpsFormatted} - ETA: ${progress.etaFormatted}';
      } else {
        statusText = 'Processing$queueInfo...';
      }
    } else if (viewModel.state == ProcessingState.completed) {
      final completed = viewModel.queueCompletedCount;
      final total = viewModel.queue.length;
      statusText = total > 1 ? 'Complete! ($completed/$total processed)' : 'Complete!';
    } else if (viewModel.state == ProcessingState.cancelled) {
      statusText = 'Cancelled';
    } else if (viewModel.state == ProcessingState.failed) {
      statusText = 'Failed';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: Border(
          top: BorderSide(
            color: Theme.of(context).colorScheme.outline.withValues(alpha: 0.2),
          ),
        ),
      ),
      child: Row(
        children: [
          if (viewModel.isProcessing || viewModel.isGeneratingPreview || viewModel.isExtracting) ...[
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 8),
          ],
          if (viewModel.previewError != null && !viewModel.isGeneratingPreview)
            Icon(
              Icons.error_outline,
              size: 16,
              color: Theme.of(context).colorScheme.error,
            ),
          if (viewModel.previewError != null && !viewModel.isGeneratingPreview)
            const SizedBox(width: 8),
          isClickable
              ? InkWell(
                  onTap: () => _showPreviewLog(context, viewModel),
                  child: Text(
                    statusText,
                    style: TextStyle(
                      color: viewModel.previewError != null
                          ? Theme.of(context).colorScheme.error
                          : Theme.of(context).colorScheme.primary,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                )
              : Text(statusText),
          const Spacer(),
          if (viewModel.selectedItem?.videoInfo case final info?)
            if (DynamicRangeBadge.shows(info)) ...[
              DynamicRangeBadge(info: info),
              const SizedBox(width: 12),
            ],
          if (viewModel.selectedItem != null && viewModel.selectedItem!.videoInfo != null)
            Text(
              viewModel.selectedItem!.videoInfo!.resolution,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
            ),
        ],
      ),
    );
  }

  void _showPreviewLog(BuildContext context, MainViewModel viewModel) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.article_outlined),
            const SizedBox(width: 8),
            const Text('Preview Generation Log'),
            const Spacer(),
            IconButton(
              icon: const Icon(Icons.close),
              onPressed: () => Navigator.of(context).pop(),
            ),
          ],
        ),
        content: SizedBox(
          width: 600,
          height: 400,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (viewModel.previewError != null) ...[
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.error,
                          color: Theme.of(context).colorScheme.onErrorContainer,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            viewModel.previewError!,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.onErrorContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
                const Text(
                  'Worker Output:',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  constraints: const BoxConstraints(minHeight: 200),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: viewModel.previewLog.isEmpty
                      ? const Center(child: Text('No log output yet'))
                      : SelectableText(
                          viewModel.previewLog.join('\n'),
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12,
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () {
              final fullLog = StringBuffer();
              if (viewModel.previewError != null) {
                fullLog.writeln('ERROR: ${viewModel.previewError}');
                fullLog.writeln('');
              }
              fullLog.writeln(viewModel.previewLog.join('\n'));
              Clipboard.setData(ClipboardData(text: fullLog.toString()));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Log copied to clipboard'),
                  duration: Duration(seconds: 2),
                ),
              );
            },
            icon: const Icon(Icons.copy),
            label: const Text('Copy to Clipboard'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  /// The Output strip's Edit: the Video codec row of the pass list's Output
  /// stage, expanded and scrolled into view.
  void _editOutputCodec(MainViewModel viewModel) {
    viewModel.expandRow(const SectionRow(PanelSection.outputVideoCodec));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final row = PassListPanel.videoCodecRowKey.currentContext;
      if (row != null && row.mounted) {
        Scrollable.ensureVisible(row,
            duration: const Duration(milliseconds: 250), alignment: 0.05);
      }
    });
  }

  void _showSettings(BuildContext context, MainViewModel viewModel, {int initialTab = 0}) {
    showDialog(
      context: context,
      builder: (context) => ChangeNotifierProvider.value(
        value: viewModel,
        child: SettingsDialog(initialTab: initialTab),
      ),
    );
  }

  Future<void> _openDvd(BuildContext context, MainViewModel viewModel) async {
    final discs = await viewModel.detectDiscs();

    if (!context.mounted) return;

    if (discs.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('No DVD discs detected'),
          backgroundColor: Theme.of(context).colorScheme.error,
        ),
      );
      return;
    }

    String mountPoint;
    if (discs.length == 1) {
      mountPoint = discs.first.mountPoint;
    } else {
      final disc = await showDialog<DvdDisc>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Select DVD'),
          content: SizedBox(
            width: 300,
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: discs.length,
              itemBuilder: (context, index) {
                final disc = discs[index];
                return ListTile(
                  leading: const Icon(Icons.album),
                  title: Text(disc.volumeLabel),
                  subtitle: Text(disc.mountPoint),
                  onTap: () => Navigator.pop(context, disc),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
          ],
        ),
      );
      if (disc == null || !context.mounted) return;
      mountPoint = disc.mountPoint;
    }

    // Show loading dialog
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 16),
            Text('Reading DVD structure...'),
          ],
        ),
      ),
    );

    try {
      final dvdInfo = await viewModel.getDvdInfo(mountPoint);

      if (!context.mounted) return;
      Navigator.of(context).pop(); // Close loading dialog

      final result = await DvdTitlePicker.show(
        context: context,
        dvdInfo: dvdInfo,
      );

      if (result != null) {
        viewModel.addDvdTitle(
          dvdInfo: dvdInfo,
          titleIndex: result.titleIndex,
          startChapter: result.startChapter,
          endChapter: result.endChapter,
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.of(context).pop(); // Close loading dialog
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to read DVD: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  /// Write a preset to a file the user picks, so it can be shared.
  Future<void> _exportPreset(BuildContext context, ProcessingPreset preset) async {
    final messenger = ScaffoldMessenger.of(context);
    // Captured before any await: the context may be gone by the time a
    // failure needs reporting.
    final errorColour = Theme.of(context).colorScheme.error;
    try {
      final destination = await FilePicker.platform.saveFile(
        dialogTitle: 'Export "${preset.name}"',
        fileName: PresetService.suggestedExportFilename(preset),
        type: FileType.custom,
        allowedExtensions: const ['json'],
      );
      // A cancelled picker returns null; that is not a failure.
      if (destination == null) return;

      // Some platforms return the name without the extension the filter implies.
      final path =
          destination.toLowerCase().endsWith('.json') ? destination : '$destination.json';

      await PresetService.instance.exportPreset(preset, path);
      messenger.showSnackBar(
        SnackBar(content: Text('Exported "${preset.name}"')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        content: Text('Could not export the preset: $e'),
        backgroundColor: errorColour,
      ));
    }
  }

  /// Read a preset file the user picks, confirm anything executable in it, and
  /// install it.
  Future<void> _importPreset(BuildContext context, MainViewModel viewModel) async {
    final messenger = ScaffoldMessenger.of(context);
    final errorColour = Theme.of(context).colorScheme.error;

    final result = await FilePicker.platform.pickFiles(
      dialogTitle: 'Import a preset',
      type: FileType.custom,
      allowedExtensions: const ['json'],
    );
    if (result == null || result.files.isEmpty) return;
    final sourcePath = result.files.first.path;
    if (sourcePath == null) return;

    final preview = await PresetService.instance.inspectPresetFile(sourcePath);
    if (!preview.ok) {
      messenger.showSnackBar(SnackBar(
        content: Text(preview.error ?? 'That file is not a preset.'),
        backgroundColor: errorColour,
      ));
      return;
    }

    if (!context.mounted) return;
    final decision = await _confirmImport(context, preview);
    if (decision == null) return;

    try {
      final imported = await viewModel.importPreset(
        preview,
        stripCustomCode: decision == _ImportChoice.withoutCustomCode,
      );
      messenger.showSnackBar(SnackBar(
        content: Text(preview.existingWithSameId != null
            ? 'Updated "${imported.name}"'
            : 'Imported "${imported.name}"'),
      ));
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        content: Text('Could not import the preset: $e'),
        backgroundColor: errorColour,
      ));
    }
  }

  /// Ask before installing an imported preset.
  ///
  /// A plain preset gets a short confirmation. One carrying custom VapourSynth
  /// gets the code shown verbatim, because that is Python the worker will run
  /// — importing someone's preset is closer to running their script than to
  /// loading their settings, and nothing else in the app would reveal it: the
  /// custom-code fields are hidden unless advanced mode is on.
  Future<_ImportChoice?> _confirmImport(
      BuildContext context, PresetImportPreview preview) async {
    final preset = preview.preset!;
    final theme = Theme.of(context);

    return showDialog<_ImportChoice>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(preview.existingWithSameId != null
            ? 'Update "${preview.existingWithSameId!.name}"?'
            : 'Import "${preset.name}"?'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (preset.description != null &&
                    preset.description!.trim().isNotEmpty) ...[
                  Text(preset.description!),
                  const SizedBox(height: 12),
                ],
                Text(
                  '${preset.pipeline.enabledPassCount} processing '
                  '${preset.pipeline.enabledPassCount == 1 ? "pass" : "passes"}, '
                  'output as ${preset.encodingSettings.codec.displayName}.',
                  style: theme.textTheme.bodySmall,
                ),
                if (preview.existingWithSameId != null) ...[
                  const SizedBox(height: 12),
                  const WarningBanner(
                    message: 'You already have this preset. Importing replaces '
                        'it with the version in this file.',
                  ),
                ] else if (preview.existingWithSameName != null) ...[
                  const SizedBox(height: 12),
                  WarningBanner(
                    message: 'You already have a different preset called '
                        '"${preset.name}". Both will be kept, so the menu will '
                        'show the name twice.',
                  ),
                ],
                if (preview.carriesCustomCode) ...[
                  const SizedBox(height: 16),
                  const WarningBanner(
                    message: 'This preset carries custom code, which runs on '
                        'your machine when you process a video. Only accept it '
                        'from someone you trust.',
                  ),
                  const SizedBox(height: 12),
                  if (preview.customVapoursynth.trim().isNotEmpty)
                    _codeBlock(context, 'Custom VapourSynth (Python)',
                        preview.customVapoursynth),
                  if (preview.customFfmpegArgs.trim().isNotEmpty)
                    _codeBlock(context, 'Custom FFmpeg arguments',
                        preview.customFfmpegArgs),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          // Offered only when there is something to leave out. Taking the
          // filter settings without the code is the useful middle option, and
          // without it the choice is trust-everything or nothing.
          if (preview.carriesCustomCode)
            TextButton(
              onPressed: () =>
                  Navigator.pop(context, _ImportChoice.withoutCustomCode),
              child: const Text('Import without the code'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(context, _ImportChoice.asIs),
            child: Text(preview.existingWithSameId != null ? 'Replace' : 'Import'),
          ),
        ],
      ),
    );
  }

  Widget _codeBlock(BuildContext context, String label, String code) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: theme.textTheme.labelSmall),
          const SizedBox(height: 4),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(4),
            ),
            child: SelectableText(
              code.trim(),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  /// List the preset files that could not be read, and where they are.
  Future<void> _showPresetLoadFailures(BuildContext context) async {
    final failures = PresetService.instance.loadFailures;
    if (failures.isEmpty) return;

    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(failures.length == 1
            ? 'A preset could not be loaded'
            : '${failures.length} presets could not be loaded'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final f in failures) ...[
                  Text(f.filename,
                      style: const TextStyle(fontWeight: FontWeight.bold)),
                  Text(f.reason),
                  const SizedBox(height: 4),
                  SelectableText(
                    f.path,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.6),
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  void _showSavePresetDialog(BuildContext context, MainViewModel viewModel) {
    final nameController = TextEditingController();
    final descriptionController = TextEditingController();

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Save Preset'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameController,
              decoration: const InputDecoration(
                labelText: 'Preset Name',
                hintText: 'My Custom Preset',
              ),
              autofocus: true,
            ),
            const SizedBox(height: 16),
            TextField(
              controller: descriptionController,
              decoration: const InputDecoration(
                labelText: 'Description (optional)',
                hintText: 'What is this preset for?',
              ),
              maxLines: 2,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () async {
              final name = nameController.text.trim();
              if (name.isEmpty) return;

              final description = descriptionController.text.trim().isNotEmpty
                  ? descriptionController.text.trim()
                  : null;

              // Check for existing preset with same name
              final existing = PresetService.instance.findByName(name);
              if (existing != null && !existing.isBuiltIn && context.mounted) {
                final overwrite = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('Overwrite Preset'),
                    content: Text('A preset named "$name" already exists. Overwrite it?'),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('Cancel'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('Overwrite'),
                      ),
                    ],
                  ),
                );
                if (overwrite != true) return;
                // Update existing preset
                await viewModel.updatePreset(existing.copyWith(
                  description: description,
                ));
              } else {
                await viewModel.saveAsPreset(name, description: description);
              }

              if (context.mounted) {
                Navigator.pop(context);
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Preset "$name" saved')),
                );
              }
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  /// Check for overwrites and audio compatibility, then start processing.
  /// Shows warning dialogs as needed before starting.
  Future<void> _startProcessingWithCompatibilityCheck(
    BuildContext context,
    MainViewModel viewModel,
  ) async {
    // Check for existing output files that would be overwritten
    final conflictingItems = await _getConflictingItems(viewModel.queue);
    if (conflictingItems.isNotEmpty) {
      switch (OverwriteBehaviorService.instance.behavior) {
        case OverwriteBehavior.overwrite:
          // Proceed silently - the existing files will be replaced.
          break;
        case OverwriteBehavior.rename:
          // Give each conflicting item a fresh, non-colliding output path
          // instead of touching what's already there.
          for (final item in conflictingItems) {
            item.outputPath = await OverwriteBehaviorService.instance
                .uniquePath(item.outputPath);
          }
          viewModel.notifyOutputPathsChanged();
          break;
        case OverwriteBehavior.ask:
          if (!context.mounted) return;
          final shouldOverwrite = await OverwriteWarningDialog.show(
            context: context,
            existingFiles: conflictingItems.map((i) => i.outputPath).toList(),
          );
          if (!shouldOverwrite) {
            return; // User cancelled
          }
      }
    }

    // Likewise a video codec FFmpeg can't write to the container (task #49):
    // offer the codec's own container rather than a refusal per item.
    final videoProblem = viewModel.encodingSettings.videoContainerProblem;
    if (videoProblem != null) {
      if (!context.mounted) return;
      final settings = viewModel.encodingSettings;
      final target = settings.codec.preferredContainer;
      final useTarget = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Container not supported'),
          content: Text(videoProblem),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text('Save as ${target.shortName}'),
            ),
          ],
        ),
      );
      if (useTarget != true) return;
      viewModel.updateEncodingSettings(settings.withContainer(target));
    }

    // A Convert codec the container can't hold (task #39) — only a preset can
    // still pair them, since the Settings list is filtered. Offer the
    // fallback rather than let the worker refuse every queued item in turn.
    final audioProblem = viewModel.encodingSettings.audioContainerProblem;
    if (audioProblem != null) {
      if (!context.mounted) return;
      final settings = viewModel.encodingSettings;
      final fallback = settings.audioCodec.fallbackFor(settings.container);
      final useFallback = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Audio codec not supported'),
          content: Text(audioProblem),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text('Use ${fallback.shortName}'),
            ),
          ],
        ),
      );
      if (useFallback != true) return;
      viewModel.updateEncodingSettings(settings.copyWith(audioCodec: fallback));
    }

    // Check audio compatibility when something may be copied: Passthrough,
    // or a track set to Copy under Convert (Track selection, task #185,
    // which needs the source model to know).
    final audioMode = viewModel.encodingSettings.audioMode;
    if (audioMode == AudioMode.none ||
        (audioMode != AudioMode.passthrough && viewModel.selectedItem?.sourceModel == null)) {
      viewModel.startProcessing();
      return;
    }

    // Check audio compatibility: from the source model, every track the
    // run copies (Track selection, task #185); else by probing the first.
    final model = viewModel.selectedItem?.sourceModel;
    final settings = viewModel.encodingSettings;
    final AudioCompatibilityResult compatibility;
    int? uncopyable;
    if (model != null) {
      final streams = uncopyableAudioStreams(model, viewModel.trackSelection, settings,
          restoredStream: viewModel.restoredAudioStream);
      if (streams.isEmpty) {
        viewModel.startProcessing();
        return;
      }
      final first = model.audioStreams[streams.first];
      compatibility = AudioCompatibilityService.resultFor(
        audioInfo: AudioInfo(
          codec: first.codec,
          sampleRate: first.sampleRate,
          channels: first.channels,
          bitrate: first.bitRate,
        ),
        outputContainer: settings.container,
        audioMode: AudioMode.passthrough,
        videoCodec: settings.codec,
      );
      final copied = [
        for (var k = 0; k < model.audioStreams.length; k++)
          if (viewModel.trackSelection.keepsAudio(k) && k != viewModel.restoredAudioStream) k,
      ];
      if (copied.length > streams.length) uncopyable = streams.length;
    } else {
      final service = AudioCompatibilityService();
      compatibility = await service.checkCompatibility(
        inputPath: viewModel.decodePath!,
        outputContainer: settings.container,
        audioMode: settings.audioMode,
        videoCodec: settings.codec,
      );
    }

    // If compatible or no audio, proceed directly
    if (compatibility.isCompatible) {
      viewModel.startProcessing();
      return;
    }

    // Show dialog for user to choose
    if (!context.mounted) return;

    final result = await AudioCompatibilityDialog.show(
      context: context,
      compatibility: compatibility,
      uncopyableTracks: uncopyable,
    );

    if (result == null || result.choice == AudioCompatibilityChoice.cancel) {
      // User cancelled
      return;
    }

    switch (result.choice) {
      case AudioCompatibilityChoice.reencode:
        // Update settings to re-encode audio
        viewModel.updateEncodingSettings(
          viewModel.encodingSettings.copyWith(
            audioMode: AudioMode.convert,
            audioCodec: AudioCodec.values.firstWhere(
              (c) => c.value == compatibility.suggestedCodec,
              orElse: () => AudioCodec.aac,
            ),
          ),
        );
        // A track set to Copy keeps its own mode under Convert (task #185):
        // re-encode those too.
        if (model != null) {
          viewModel.convertAudioTracks(uncopyableAudioStreams(
              model, viewModel.trackSelection, viewModel.encodingSettings,
              restoredStream: viewModel.restoredAudioStream));
        }
        break;

      case AudioCompatibilityChoice.convertTracks:
        if (model != null) {
          viewModel.convertAudioTracks(uncopyableAudioStreams(
              model, viewModel.trackSelection, viewModel.encodingSettings,
              restoredStream: viewModel.restoredAudioStream));
        }
        break;

      case AudioCompatibilityChoice.changeContainer:
        // Update settings to use compatible container
        if (result.newContainer != null) {
          viewModel.updateEncodingSettings(
            viewModel.encodingSettings.copyWith(
              container: result.newContainer,
            ),
          );
        }
        break;

      case AudioCompatibilityChoice.cancel:
        return;
    }

    // Start processing with updated settings
    viewModel.startProcessing();
  }

  /// Returns queue items (from those that will be processed) whose output
  /// file already exists on disk.
  Future<List<QueueItem>> _getConflictingItems(List<QueueItem> queue) async {
    final conflicting = <QueueItem>[];
    for (final item in queue) {
      // Check items that will be processed (ready, failed, completed, cancelled)
      if (item.canProcess || item.canReprocess) {
        if (await File(item.outputPath).exists()) {
          conflicting.add(item);
        }
      }
    }
    return conflicting;
  }
}

/// What the user chose in the import confirmation.
enum _ImportChoice {
  /// Install the preset exactly as the file describes it.
  asIs,

  /// Install it without the custom VapourSynth and FFmpeg arguments — the
  /// useful middle option between trusting everything and importing nothing.
  withoutCustomCode,
}
