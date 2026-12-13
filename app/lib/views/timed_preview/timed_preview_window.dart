import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/timed_preview/timed_preview_protocol.dart';
import '../../widgets/comparison_view_mode.dart';
import 'timed_preview_player_model.dart';
import 'video_comparison_view.dart';

/// The timed preview's player window (task #169): the picture, play/pause, a
/// seek slider showing how much is encoded, the time, mute, loop and the
/// Original / Split / Processed modes, and the recent clips down the side,
/// to switch between and rename. Keys: Space play/pause, B / S / P the
/// modes, M mute, ← / → a frame back or on (paused), ↑ / ↓ the newer or
/// older clip, Esc close. The keys work whatever was clicked: the controls
/// and the list never take the keyboard focus (a focused button would take
/// Space, the slider the arrows).
class TimedPreviewWindow extends StatefulWidget {
  const TimedPreviewWindow({
    super.key,
    required this.model,
    required this.onClose,
    this.onSelectClip,
    this.onRenameClip,
    this.tickInterval = const Duration(milliseconds: 250),
  });

  final TimedPreviewPlayerModel model;
  final VoidCallback onClose;

  /// Below this width the recent-clips list is hidden.
  static const double minWidthForClips = 1060;

  /// The user picked a listed clip to play / renamed one. The main window
  /// owns the list and answers with a load / a new list.
  final void Function(String clipId)? onSelectClip;
  final void Function(String clipId, String name)? onRenameClip;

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
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _timer?.cancel();
    super.dispose();
  }

  ModalRoute<Object?>? _route;

  /// The window's keys, taken from the keyboard itself rather than through
  /// the focus tree: hiding the window moves Flutter's focus to the root
  /// (the engine's view goes inactive) and showing it again did not always
  /// give it back, so focus-bound shortcuts went dead until something was
  /// clicked. Not while a dialog (Rename) is open or text is being typed.
  bool _onKey(KeyEvent event) {
    if (!mounted || event is KeyUpEvent) return false;
    if (_route != null && !_route!.isCurrent) return false;
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused != null &&
        (focused.widget is EditableText ||
            focused.findAncestorWidgetOfExactType<EditableText>() != null)) {
      return false;
    }
    for (final entry in _bindings.entries) {
      if (entry.key.accepts(event, HardwareKeyboard.instance)) {
        entry.value();
        return true;
      }
    }
    return false;
  }

  Map<ShortcutActivator, VoidCallback> get _bindings => {
        const SingleActivator(LogicalKeyboardKey.space, includeRepeats: false):
            model.togglePlay,
        const SingleActivator(LogicalKeyboardKey.keyB): () =>
            model.setViewMode(ComparisonViewMode.original),
        const SingleActivator(LogicalKeyboardKey.keyS): () =>
            model.setViewMode(ComparisonViewMode.split),
        const SingleActivator(LogicalKeyboardKey.keyP): () =>
            model.setViewMode(ComparisonViewMode.processed),
        const SingleActivator(LogicalKeyboardKey.keyM): () =>
            model.setMuted(!model.muted),
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            model.stepFrame(forward: false),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            model.stepFrame(forward: true),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
            _selectNeighbour(-1),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
            _selectNeighbour(1),
        const SingleActivator(LogicalKeyboardKey.escape, includeRepeats: false):
            widget.onClose,
      };

  void _selectNeighbour(int step) {
    final id = model.neighbourClip(step);
    if (id != null) widget.onSelectClip?.call(id);
  }

  Future<void> _rename(TimedPreviewClipInfo info) async {
    final controller = TextEditingController(text: info.name)
      ..selection =
          TextSelection(baseOffset: 0, extentOffset: info.name.length);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename clip'),
        content: TextField(
          key: const Key('timed-preview-rename-field'),
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            hintText: TimedPreviewClipInfo.defaultName(info.recordedAt),
            helperText: 'Leave empty for the time it was recorded',
          ),
          onSubmitted: (v) => Navigator.of(context).pop(v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('timed-preview-rename-ok'),
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('Rename'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name != null) widget.onRenameClip?.call(info.clipId, name);
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: true,
      child: ListenableBuilder(
        listenable: model,
        builder: (context, _) => Scaffold(
          backgroundColor: Colors.black,
          body: LayoutBuilder(
              builder: (context, box) => Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: Column(
                          children: [
                            Expanded(child: _picture()),
                            ExcludeFocus(child: _controls(context)),
                          ],
                        ),
                      ),
                      // The controls need ~840 px; a narrower window drops the list.
                      if (model.clips.isNotEmpty &&
                          box.maxWidth >= TimedPreviewWindow.minWidthForClips)
                        ExcludeFocus(child: _clipList(context)),
                    ],
                  )),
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

  /// The recent clips, newest first: click to play one (in the same view
  /// mode), the pencil to rename it.
  Widget _clipList(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final playing = model.clip?.clipId;
    return Material(
      key: const Key('timed-preview-clips'),
      color: scheme.surfaceContainerLow,
      child: SizedBox(
        width: 220,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
              child: Tooltip(
                message:
                    'The last ${model.clips.length > 1 ? 'clips' : 'clip'} of this '
                    'video, to compare settings (↑ / ↓). Cleared when another '
                    'video is selected or the app closes.',
                child: Text('Recent clips',
                    style: Theme.of(context).textTheme.titleSmall),
              ),
            ),
            Expanded(
              child: ListView(
                children: [
                  for (final info in model.clips)
                    ListTile(
                      key: Key('timed-preview-clip-${info.clipId}'),
                      dense: true,
                      selected: info.clipId == playing,
                      selectedTileColor: scheme.secondaryContainer,
                      title: Text(info.name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                        '${model.clipState(info)}\n${info.title}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      isThreeLine: true,
                      onTap: info.clipId == playing
                          ? null
                          : () => widget.onSelectClip?.call(info.clipId),
                      trailing: IconButton(
                        key: Key('timed-preview-rename-${info.clipId}'),
                        tooltip: 'Rename',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.edit, size: 16),
                        onPressed: () => _rename(info),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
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
    final encodedFraction =
        (model.complete ? total : model.encoded).clamp(0.0, max);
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
                  tooltip: model.playing || model.waiting
                      ? 'Pause (Space)'
                      : 'Play (Space)',
                  onPressed: model.started ? model.togglePlay : null,
                  icon: Icon(model.playing || model.waiting
                      ? Icons.pause
                      : Icons.play_arrow),
                ),
                Expanded(
                  child: Slider(
                    key: const Key('timed-preview-slider'),
                    value: value,
                    max: max,
                    secondaryTrackValue: encodedFraction.toDouble(),
                    onChanged: model.started
                        ? (v) => setState(
                            () => _dragging = v.clamp(0.0, model.seekLimit))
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
                  style: const TextStyle(
                      fontFeatures: [FontFeature.tabularFigures()]),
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
                  style:
                      const ButtonStyle(visualDensity: VisualDensity.compact),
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
                      color: model.error != null
                          ? scheme.error
                          : scheme.onSurfaceVariant,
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
