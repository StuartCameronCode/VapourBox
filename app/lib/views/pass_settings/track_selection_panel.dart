import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/encoding_settings.dart';
import '../../models/source_model.dart';
import '../../models/subtitle_parameters.dart';
import '../../models/track_selection.dart';
import '../../services/audio_compatibility_service.dart';
import '../../viewmodels/main_viewmodel.dart';

/// Track selection (task #185, issue #293): the selected video's audio and
/// subtitle tracks, each kept or left out, and each audio track copied or
/// converted. Per video: it changes nothing in the pipeline or a preset.
/// "Apply to N other videos" copies it to queued videos with the same
/// tracks ([TrackSignature]).
///
/// It only says what it can see; the worker decides what each stream
/// becomes (`VideoJob::apply_track_selection`, `audio_restoration::output_audio`).
class TrackSelectionPanel extends StatelessWidget {
  const TrackSelectionPanel({super.key});

  /// The release Track selection ships in, for its NEW badge.
  static const sinceAppVersion = '1.11.0';

  @override
  Widget build(BuildContext context) {
    final vm = context.watch<MainViewModel>();
    final theme = Theme.of(context);
    final item = vm.selectedItem;
    final model = item?.sourceModel;
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);

    if (item == null) {
      return Text('Select a video to see its tracks.', style: muted);
    }
    if (model == null) {
      return Text('The tracks show once the video has been analysed.', style: muted);
    }

    final settings = vm.encodingSettings;
    final selection = vm.trackSelection;
    final audio = model.audioStreams;
    final subs = model.subtitleStreams;
    final matches = vm.trackSelectionMatches;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Choose which of this video\u2019s tracks the output keeps. '
          'Applies to this video only.',
          style: muted,
        ),
        const SizedBox(height: 12),
        _AudioSection(model: model, audio: audio, selection: selection, settings: settings),
        const SizedBox(height: 12),
        _SubtitleSection(subs: subs, selection: selection, settings: settings),
        if (vm.processingPipeline.subtitles.enabled &&
            vm.processingPipeline.subtitles.output != SubtitleOutput.srtFile &&
            vm.processingPipeline.subtitles.output != SubtitleOutput.burnIn) ...[
          const SizedBox(height: 8),
          Text(
            'The Subtitles pass adds its generated track after the ones kept here.',
            style: muted,
          ),
        ],
        if (matches.isNotEmpty) ...[
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              icon: const Icon(Icons.done_all, size: 16),
              label: Text('Apply to ${matches.length} other '
                  '${matches.length == 1 ? 'video' : 'videos'} with these tracks'),
              onPressed: () {
                final n = vm.applyTrackSelectionToMatching();
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
                  content: Text('Track selection applied to $n other '
                      '${n == 1 ? 'video' : 'videos'}.'),
                ));
              },
            ),
          ),
        ],
      ],
    );
  }
}

/// A section's heading: "Audio · 2 of 3 kept", with All / None.
class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.title,
    required this.kept,
    required this.total,
    this.onAll,
    this.onNone,
  });

  final String title;
  final int kept;
  final int total;
  final VoidCallback? onAll;
  final VoidCallback? onNone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Text(title, style: theme.textTheme.titleSmall),
        if (total > 0) ...[
          const SizedBox(width: 8),
          Text('$kept of $total kept',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          const Spacer(),
          TextButton(onPressed: kept < total ? onAll : null, child: const Text('All')),
          TextButton(onPressed: kept > 0 ? onNone : null, child: const Text('None')),
        ],
      ],
    );
  }
}

class _AudioSection extends StatelessWidget {
  const _AudioSection({
    required this.model,
    required this.audio,
    required this.selection,
    required this.settings,
  });

  final SourceModel model;
  final List<SourceAudioStream> audio;
  final TrackSelection selection;
  final EncodingSettings settings;

  @override
  Widget build(BuildContext context) {
    final vm = context.read<MainViewModel>();
    final theme = Theme.of(context);
    final restored = vm.restoredAudioStream;
    final kept = [for (var k = 0; k < audio.length; k++) if (selection.keepsAudio(k) || k == restored) k];
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionHeader(
          title: 'Audio',
          kept: kept.length,
          total: audio.length,
          onAll: () => vm.setAllAudioTracksKept(true),
          onNone: () => vm.setAllAudioTracksKept(false),
        ),
        if (audio.isEmpty)
          Text('This video has no audio tracks.', style: muted)
        else ...[
          for (var k = 0; k < audio.length; k++)
            _AudioRow(
              k: k,
              stream: audio[k],
              kept: selection.keepsAudio(k) || k == restored,
              restored: k == restored,
              selection: selection,
              settings: settings,
            ),
          if (settings.audioMode == AudioMode.none)
            Text('Output \u2192 Audio is None, so the output has no sound.', style: muted)
          else if (kept.isEmpty)
            Text('No audio track is kept, so the output has no sound.', style: muted),
        ],
      ],
    );
  }
}

class _AudioRow extends StatelessWidget {
  const _AudioRow({
    required this.k,
    required this.stream,
    required this.kept,
    required this.restored,
    required this.selection,
    required this.settings,
  });

  final int k;
  final SourceAudioStream stream;
  final bool kept;
  final bool restored;
  final TrackSelection selection;
  final EncodingSettings settings;

  @override
  Widget build(BuildContext context) {
    final vm = context.read<MainViewModel>();
    final theme = Theme.of(context);
    final mode = selection.audioModeOf(k, settings.audioMode);
    final active = kept && settings.audioMode != AudioMode.none;
    final copyProblem = active && !restored && mode == AudioMode.passthrough && stream.codec != null
        ? AudioCompatibilityService.copyProblem(stream.codec!, settings.container,
            videoCodec: settings.codec)
        : null;
    final dim = kept ? null : theme.colorScheme.onSurface.withValues(alpha: 0.45);
    final detail = [
      describeAudio(stream),
      if (active) '\u2192 ${audioOutcome(k, selection, settings, restoredStream: restored ? k : null)}',
    ].join('  ');

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Tooltip(
            message: restored ? 'Audio Restoration\u2019s track is always kept' : '',
            child: Checkbox(
              value: kept,
              onChanged: restored ? null : (v) => vm.setAudioTrackKept(k, v ?? false),
              visualDensity: VisualDensity.compact,
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('${k + 1}  ${languageName(stream.language)}',
                        style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500, color: dim)),
                    if (stream.title != null) Text(stream.title!, style: theme.textTheme.bodySmall?.copyWith(color: dim)),
                    if (stream.isDefault) const _Chip('Default', tooltip: _defaultAudioHint),
                    if (stream.comment) const _Chip('Commentary', tooltip: _commentaryHint),
                    if (restored) const _Chip('Restored', icon: Icons.lock_outline, tooltip: _restoredHint),
                  ],
                ),
                Text(detail,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: dim ?? theme.colorScheme.onSurfaceVariant)),
                if (copyProblem != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      children: [
                        Text(copyProblem,
                            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
                        TextButton(
                          onPressed: () => vm.convertAudioTracks([k]),
                          child: const Text('Convert this track'),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          if (active)
            SegmentedButton<AudioMode>(
              showSelectedIcon: false,
              style: const ButtonStyle(visualDensity: VisualDensity.compact),
              segments: const [
                ButtonSegment(value: AudioMode.passthrough, label: Text('Copy')),
                ButtonSegment(value: AudioMode.convert, label: Text('Convert')),
              ],
              selected: {mode},
              onSelectionChanged: (s) => vm.setAudioTrackMode(k, s.first),
            ),
        ],
      ),
    );
  }
}

class _SubtitleSection extends StatelessWidget {
  const _SubtitleSection({required this.subs, required this.selection, required this.settings});

  final List<SourceSubtitleStream> subs;
  final TrackSelection selection;
  final EncodingSettings settings;

  @override
  Widget build(BuildContext context) {
    final vm = context.read<MainViewModel>();
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final none = settings.container.subtitleForm == 'none';
    final kept = [for (var k = 0; k < subs.length; k++) if (selection.keepsSubtitle(k)) k];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionHeader(
          title: 'Subtitles',
          kept: kept.length,
          total: subs.length,
          onAll: none ? null : () => vm.setAllSubtitleTracksKept(true),
          onNone: none ? null : () => vm.setAllSubtitleTracksKept(false),
        ),
        if (subs.isEmpty)
          Text('This video has no subtitle tracks.', style: muted)
        else ...[
          if (none)
            Text('${settings.container.shortName} can\u2019t hold subtitle tracks, so none are kept.',
                style: muted),
          for (var k = 0; k < subs.length; k++)
            _SubtitleRow(
              k: k,
              stream: subs[k],
              kept: selection.keepsSubtitle(k),
              unavailable: subtitleUnavailableReason(subs[k], settings.container),
              enabled: !none,
            ),
        ],
      ],
    );
  }
}

class _SubtitleRow extends StatelessWidget {
  const _SubtitleRow({
    required this.k,
    required this.stream,
    required this.kept,
    required this.unavailable,
    required this.enabled,
  });

  final int k;
  final SourceSubtitleStream stream;
  final bool kept;
  final String? unavailable;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final vm = context.read<MainViewModel>();
    final theme = Theme.of(context);
    final greyed = !kept || unavailable != null;
    final dim = greyed ? theme.colorScheme.onSurface.withValues(alpha: 0.45) : null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Checkbox(
            value: kept && unavailable == null,
            onChanged: enabled && unavailable == null ? (v) => vm.setSubtitleTrackKept(k, v ?? false) : null,
            visualDensity: VisualDensity.compact,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('${k + 1}  ${languageName(stream.language)}',
                        style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500, color: dim)),
                    if (stream.title != null)
                      Text(stream.title!, style: theme.textTheme.bodySmall?.copyWith(color: dim)),
                    if (stream.isDefault) const _Chip('Default', tooltip: _defaultSubtitleHint),
                    if (stream.forced) const _Chip('Forced', tooltip: forcedSubtitleHint),
                    if (stream.hearingImpaired) const _Chip('SDH', tooltip: _sdhHint),
                  ],
                ),
                Text(describeSubtitle(stream),
                    style: theme.textTheme.bodySmall?.copyWith(color: dim ?? theme.colorScheme.onSurfaceVariant)),
                if (unavailable != null && enabled)
                  Text(unavailable!, style: theme.textTheme.bodySmall?.copyWith(fontStyle: FontStyle.italic)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// What a Forced subtitle track is: the mouse-over hint on its tag.
const forcedSubtitleHint =
    'Forced: shown even when subtitles are switched off. A forced track '
    'subtitles only what the viewer would otherwise not understand (a line '
    'in another language, a sign, a caption on screen), not the whole '
    'dialogue. Players pick it automatically when its language matches the '
    'audio.';

const _defaultSubtitleHint =
    'Default: the subtitle track a player picks when the viewer has not chosen one.';
const _defaultAudioHint =
    'Default: the audio track a player picks when the viewer has not chosen one.';
const _commentaryHint = 'Commentary: marked in the file as a commentary track.';
const _sdhHint =
    'SDH (subtitles for the deaf and hard of hearing): also describes sounds '
    'and says who is speaking.';
const _restoredHint =
    'Audio Restoration renders this track, so it is always kept: the restored '
    'sound replaces it in the output.';

class _Chip extends StatelessWidget {
  const _Chip(this.label, {this.icon, this.tooltip});

  final String label;
  final IconData? icon;

  /// The mouse-over hint explaining the tag.
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final chip = _chip(context);
    final hint = tooltip;
    return hint == null ? chip : Tooltip(message: hint, child: chip);
  }

  Widget _chip(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11, color: scheme.onSecondaryContainer),
            const SizedBox(width: 2),
          ],
          Text(label,
              style: Theme.of(context)
                  .textTheme
                  .labelSmall
                  ?.copyWith(color: scheme.onSecondaryContainer, fontSize: 10)),
        ],
      ),
    );
  }
}
