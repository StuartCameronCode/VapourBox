import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../widgets/comparison_view_mode.dart';
import 'timed_preview_player_model.dart';
import 'video_comparison_view.dart';

/// The timed preview's player window (task #169): the picture, play/pause, a
/// seek slider showing how much is encoded, the time, mute, loop and the
/// Original / Split / Processed modes. Keys: Space play/pause, B / S / P the
/// modes, M mute, ← / → a second back or on, Esc close.
class TimedPreviewWindow extends StatefulWidget {
  const TimedPreviewWindow({
    super.key,
    required this.model,
    required this.onClose,
    this.tickInterval = const Duration(milliseconds: 250),
  });

  final TimedPreviewPlayerModel model;
  final VoidCallback onClose;

  /// How often the model's rules run; zero for none (tests call `tick`).
  final Duration tickInterval;

  @override
  State<TimedPreviewWindow> createState() => _TimedPreviewWindowState();
}

class _TimedPreviewWindowState extends State<TimedPreviewWindow> {
  Timer? _timer;
  double? _dragging;

  TimedPreviewPlayerModel get model => widget.model;

  @override
  void initState() {
    super.initState();
    if (widget.tickInterval > Duration.zero) {
      _timer = Timer.periodic(widget.tickInterval, (_) => model.tick());
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Map<ShortcutActivator, VoidCallback> get _bindings => {
        const SingleActivator(LogicalKeyboardKey.space): model.togglePlay,
        const SingleActivator(LogicalKeyboardKey.keyB): () =>
            model.setViewMode(ComparisonViewMode.original),
        const SingleActivator(LogicalKeyboardKey.keyS): () =>
            model.setViewMode(ComparisonViewMode.split),
        const SingleActivator(LogicalKeyboardKey.keyP): () =>
            model.setViewMode(ComparisonViewMode.processed),
        const SingleActivator(LogicalKeyboardKey.keyM): () =>
            model.setMuted(!model.muted),
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => model.stepBy(-1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => model.stepBy(1),
        const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
      };

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: _bindings,
      child: Focus(
        autofocus: true,
        child: ListenableBuilder(
          listenable: model,
          builder: (context, _) => Scaffold(
            backgroundColor: Colors.black,
            body: Column(
              children: [
                Expanded(child: _picture()),
                _controls(context),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _picture() {
    if (!model.started) {
      // A failed encode's message can be a whole traceback: it scrolls
      // rather than overflowing the window.
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (model.error == null) const CircularProgressIndicator(),
              const SizedBox(height: 16),
              SelectableText(
                model.statusText ?? '',
                key: const Key('timed-preview-placeholder'),
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              ),
            ],
          ),
        ),
      );
    }
    return VideoComparisonView(
      video: (key) => model.player.video(key: key),
      frameAspect: model.frameAspect,
      viewMode: model.viewMode,
    );
  }

  static String _time(double s) {
    final t = s < 0 ? 0.0 : s;
    final m = t ~/ 60;
    final rest = t - m * 60;
    return '$m:${rest.toStringAsFixed(1).padLeft(4, '0')}';
  }

  Widget _controls(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final total = model.total;
    final max = total > 0 ? total : 1.0;
    final value = (_dragging ?? model.position).clamp(0.0, max).toDouble();
    final encodedFraction = (model.complete ? total : model.encoded).clamp(0.0, max);
    final status = model.statusText;
    return Material(
      color: scheme.surface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                IconButton(
                  key: const Key('timed-preview-play'),
                  tooltip: model.playing || model.waiting ? 'Pause (Space)' : 'Play (Space)',
                  onPressed: model.started ? model.togglePlay : null,
                  icon: Icon(model.playing || model.waiting ? Icons.pause : Icons.play_arrow),
                ),
                Expanded(
                  child: Slider(
                    key: const Key('timed-preview-slider'),
                    value: value,
                    max: max,
                    secondaryTrackValue: encodedFraction.toDouble(),
                    onChanged: model.started
                        ? (v) => setState(() => _dragging = v.clamp(0.0, model.seekLimit))
                        : null,
                    onChangeEnd: (v) {
                      setState(() => _dragging = null);
                      model.seek(v);
                    },
                  ),
                ),
                Text(
                  '${_time(value)} / ${_time(total)}',
                  key: const Key('timed-preview-time'),
                  style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
                ),
                IconButton(
                  key: const Key('timed-preview-mute'),
                  tooltip: model.muted ? 'Unmute (M)' : 'Mute (M)',
                  onPressed: () => model.setMuted(!model.muted),
                  icon: Icon(model.muted ? Icons.volume_off : Icons.volume_up),
                ),
                IconButton(
                  key: const Key('timed-preview-loop'),
                  tooltip: model.loop ? 'Loop on' : 'Loop off',
                  isSelected: model.loop,
                  onPressed: () => model.setLoop(!model.loop),
                  icon: const Icon(Icons.repeat),
                ),
                const SizedBox(width: 8),
                SegmentedButton<ComparisonViewMode>(
                  key: const Key('timed-preview-mode'),
                  showSelectedIcon: false,
                  style: const ButtonStyle(visualDensity: VisualDensity.compact),
                  segments: [
                    for (final mode in ComparisonViewMode.values)
                      ButtonSegment(
                        value: mode,
                        label: Text(mode.label),
                        tooltip: mode.tooltip,
                      ),
                  ],
                  selected: {model.viewMode},
                  onSelectionChanged: (s) => model.setViewMode(s.first),
                ),
              ],
            ),
            if (status != null && model.started)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 12, bottom: 2),
                  child: Text(
                    status,
                    key: const Key('timed-preview-status'),
                    style: TextStyle(
                      color: model.error != null ? scheme.error : scheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
