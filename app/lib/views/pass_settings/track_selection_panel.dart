import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/encoding_settings.dart';
import '../../models/source_model.dart';
import '../../models/track_selection.dart';
import '../../viewmodels/main_viewmodel.dart';

/// Track selection (task #185, issue #293): which of the selected video's
/// audio and subtitle tracks the output keeps. Output → Audio and Output →
/// Subtitles say how tracks are written; each row here shows what happens to
/// its track as a result ([audioTrackResult], [subtitleTrackFate]), so the
/// two can't disagree, and offers a per-video change only where one makes
/// sense: Copy or Convert for an audio track, and which subtitles are burnt
/// in. Per video: it changes nothing in the pipeline or a preset. "Apply to
/// N other videos" copies it to queued videos with the same tracks
/// ([TrackSignature]).
///
/// The worker decides (`VideoJob::apply_track_selection`,
/// `subtitle_delivery::plan`); this only shows the same rules.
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
    final matches = vm.trackSelectionMatches;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Choose which of this video\u2019s tracks the output keeps. How they '
          'are written is set in Output \u2192 Audio and Output \u2192 Subtitles. '
          'Applies to this video only.',
          style: muted,
        ),
        const SizedBox(height: 12),
        _AudioSection(model: model, selection: selection, settings: settings),
        const SizedBox(height: 12),
        _SubtitleSection(model: model, selection: selection, settings: settings),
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
  const _AudioSection({required this.model, required this.selection, required this.settings});

  final SourceModel model;
  final TrackSelection selection;
  final EncodingSettings settings;

  @override
  Widget build(BuildContext context) {
    final vm = context.read<MainViewModel>();
    final theme = Theme.of(context);
    final audio = model.audioStreams;
    final restored = vm.restoredAudioStream;
    final noAudio = settings.audioMode == AudioMode.none;
    final kept = [for (var k = 0; k < audio.length; k++) if (selection.keepsAudio(k) || k == restored) k];
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionHeader(
          title: 'Audio',
          kept: kept.length,
          total: audio.length,
          onAll: noAudio ? null : () => vm.setAllAudioTracksKept(true),
          onNone: noAudio ? null : () => vm.setAllAudioTracksKept(false),
        ),
        if (audio.isEmpty)
          Text('This video has no audio tracks.', style: muted)
        else ...[
          if (noAudio) Text('Output \u2192 Audio is No audio, so the output has no sound.', style: muted),
          for (var k = 0; k < audio.length; k++)
            _AudioRow(
              k: k,
              stream: audio[k],
              result: audioTrackResult(model, k, selection, settings, restoredStream: restored),
              kept: selection.keepsAudio(k) || k == restored,
              restored: k == restored,
              enabled: !noAudio,
            ),
          if (!noAudio && kept.isEmpty) Text('No audio track is kept, so the output has no sound.', style: muted),
        ],
      ],
    );
  }
}

class _AudioRow extends StatelessWidget {
  const _AudioRow({
    required this.k,
    required this.stream,
    required this.result,
    required this.kept,
    required this.restored,
    required this.enabled,
  });

  final int k;
  final SourceAudioStream stream;
  final AudioTrackResult result;
  final bool kept;
  final bool restored;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final vm = context.read<MainViewModel>();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dim = kept && enabled ? null : scheme.onSurface.withValues(alpha: 0.45);
    final shown = kept && enabled;
    final small = theme.textTheme.bodySmall;
    final color = switch (result.kind) {
      AudioTrackKind.copy => Colors.green.shade600,
      AudioTrackKind.convert => scheme.primary,
      AudioTrackKind.cantCopy || AudioTrackKind.restored => scheme.tertiary,
      _ => scheme.onSurfaceVariant,
    };

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Tooltip(
            message: restored ? 'Audio Restoration\u2019s track is always kept' : '',
            child: Checkbox(
              value: kept,
              onChanged: restored || !enabled ? null : (v) => vm.setAudioTrackKept(k, v ?? false),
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
                    if (stream.title != null) Text(stream.title!, style: small?.copyWith(color: dim)),
                    if (stream.isDefault) const _Chip('Default', tooltip: _defaultAudioHint),
                    if (stream.comment) const _Chip('Commentary', tooltip: _commentaryHint),
                    if (restored) const _Chip('Restored', icon: Icons.lock_outline, tooltip: _restoredHint),
                  ],
                ),
                Text(describeAudio(stream), style: small?.copyWith(color: dim ?? scheme.onSurfaceVariant)),
                if (shown)
                  Wrap(
                    spacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(result.label,
                          key: ValueKey('audio-result-$k'),
                          style: small?.copyWith(color: color, fontWeight: FontWeight.w600)),
                      if (result.changed) Text('\u00b7 changed for this video', style: small?.copyWith(color: scheme.onSurfaceVariant)),
                      if (result.canConvert)
                        _RowAction('Convert', key: ValueKey('audio-convert-$k'), onPressed: () => vm.setAudioTrackMode(k, AudioMode.convert)),
                      if (result.canCopy)
                        _RowAction('Copy', key: ValueKey('audio-copy-$k'), onPressed: () => vm.setAudioTrackMode(k, AudioMode.passthrough)),
                      if (result.changed)
                        _RowAction('Reset', key: ValueKey('audio-reset-$k'), onPressed: () => vm.setAudioTrackMode(k, null)),
                    ],
                  ),
                if (shown && result.reason != null)
                  Text(result.reason!, style: small?.copyWith(color: scheme.onSurfaceVariant, fontStyle: FontStyle.italic)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A small text button in a row.
class _RowAction extends StatelessWidget {
  const _RowAction(this.label, {super.key, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => TextButton(
        onPressed: onPressed,
        style: TextButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          minimumSize: const Size(0, 28),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        child: Text(label),
      );
}

/// A subtitle row's burn-in switch: a button at the row's end, so it can't
/// be read as the row's result. Off: "Burn in"; on: "Burning in", which
/// stops it.
class _BurnButton extends StatelessWidget {
  const _BurnButton({super.key, required this.burnt, required this.onPressed});

  final bool burnt;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final style = ButtonStyle(
      visualDensity: VisualDensity.compact,
      padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
      minimumSize: const WidgetStatePropertyAll(Size(0, 28)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    const icon = Icon(Icons.local_fire_department_outlined, size: 16);
    return Tooltip(
      message: burnt
          ? 'Burnt into this video\u2019s picture. Click to stop burning it in.'
          : 'Burn this track into this video\u2019s picture (it can\u2019t then be switched off).',
      child: burnt
          ? FilledButton.tonalIcon(onPressed: onPressed, style: style, icon: icon, label: const Text('Burning in'))
          : OutlinedButton.icon(onPressed: onPressed, style: style, icon: icon, label: const Text('Burn in')),
    );
  }
}

class _SubtitleSection extends StatelessWidget {
  const _SubtitleSection({required this.model, required this.selection, required this.settings});

  final SourceModel model;
  final TrackSelection selection;
  final EncodingSettings settings;

  @override
  Widget build(BuildContext context) {
    final vm = context.read<MainViewModel>();
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final subs = model.subtitleStreams;
    final generating = vm.processingPipeline.subtitles.enabled;
    final burnt = vm.selectedBurntInTrack;
    final kept = [for (var k = 0; k < subs.length; k++) if (selection.keepsSubtitle(k)) k];
    final total = subs.length + (generating ? 1 : 0);
    final keptCount = kept.length + (generating && !selection.dropGenerated ? 1 : 0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionHeader(
          title: 'Subtitles',
          kept: keptCount,
          total: total,
          onAll: () {
            vm.setAllSubtitleTracksKept(true);
            if (generating) vm.setGeneratedSubtitlesKept(true);
          },
          onNone: () {
            vm.setAllSubtitleTracksKept(false);
            if (generating) vm.setGeneratedSubtitlesKept(false);
          },
        ),
        if (total == 0)
          Text('This video has no subtitle tracks.', style: muted)
        else ...[
          if (settings.subtitleDelivery == SubtitleDelivery.none)
            Text('Output \u2192 Subtitles is None: only burnt-in subtitles are used.', style: muted),
          for (var k = 0; k < subs.length; k++)
            _SubtitleRow(
              key: ValueKey('subtitle-row-$k'),
              title: '${k + 1}  ${languageName(subs[k].language)}',
              subtitle: subs[k].title,
              detail: describeSubtitle(subs[k]),
              chips: [
                if (subs[k].isDefault) const _Chip('Default', tooltip: _defaultSubtitleHint),
                if (subs[k].forced) const _Chip('Forced', tooltip: forcedSubtitleHint),
                if (subs[k].hearingImpaired) const _Chip('SDH', tooltip: _sdhHint),
              ],
              kept: selection.keepsSubtitle(k),
              fate: subtitleTrackFate(subs[k], k, selection, settings),
              onKept: (v) => vm.setSubtitleTrackKept(k, v),
              burnt: burnt == 's:$k',
              canBurn: isTextSubtitle(subs[k].codec),
              onBurn: (on) => vm.setBurnInTrack(on ? 's:$k' : 'none'),
              burnKey: ValueKey('subtitle-burn-$k'),
            ),
          if (generating)
            _SubtitleRow(
              key: const ValueKey('subtitle-row-generated'),
              title: 'Generated',
              subtitle: null,
              detail: 'Subtitle generation \u00b7 text',
              chips: const [_Chip('Generated', icon: Icons.auto_awesome, tooltip: _generatedHint)],
              kept: !selection.dropGenerated,
              fate: generatedSubtitleFate(selection, settings),
              onKept: vm.setGeneratedSubtitlesKept,
              burnt: burnt == 'generated',
              canBurn: true,
              onBurn: (on) => vm.setBurnInTrack(on ? 'generated' : 'none'),
              burnKey: const ValueKey('subtitle-burn-generated'),
            ),
          if (burnt == 'file')
            Text('A subtitle file is burnt in (Output \u2192 Subtitles).', style: muted),
          if (selection.burnInTrack != null)
            Align(
              alignment: Alignment.centerLeft,
              child: _RowAction('Burn in as Output \u2192 Subtitles says',
                  key: const ValueKey('burn-in-reset'), onPressed: () => vm.setBurnInTrack(null)),
            ),
        ],
      ],
    );
  }
}

class _SubtitleRow extends StatelessWidget {
  const _SubtitleRow({
    super.key,
    required this.title,
    required this.subtitle,
    required this.detail,
    required this.chips,
    required this.kept,
    required this.fate,
    required this.onKept,
    required this.burnt,
    required this.canBurn,
    required this.onBurn,
    this.burnKey,
  });

  final Key? burnKey;
  final String title;
  final String? subtitle;
  final String detail;
  final List<Widget> chips;
  final bool kept;
  final String fate;
  final ValueChanged<bool> onKept;
  final bool burnt;
  final bool canBurn;
  final ValueChanged<bool> onBurn;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final small = theme.textTheme.bodySmall;
    final dim = kept ? null : scheme.onSurface.withValues(alpha: 0.45);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Checkbox(value: kept, onChanged: (v) => onKept(v ?? false), visualDensity: VisualDensity.compact),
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
                    Text(title, style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500, color: dim)),
                    if (subtitle != null) Text(subtitle!, style: small?.copyWith(color: dim)),
                    ...chips,
                  ],
                ),
                Text(detail, style: small?.copyWith(color: dim ?? scheme.onSurfaceVariant)),
                Wrap(
                  spacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Icon(Icons.arrow_forward, size: 12, color: kept ? scheme.primary : scheme.onSurfaceVariant),
                    Text(fate, style: small?.copyWith(color: kept ? scheme.primary : scheme.onSurfaceVariant)),
                    if (burnt)
                      Text('\u00b7 burnt into the picture',
                          style: small?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600)),
                  ],
                ),
              ],
            ),
          ),
          if (canBurn) ...[
            const SizedBox(width: 4),
            _BurnButton(key: burnKey, burnt: burnt, onPressed: () => onBurn(!burnt)),
          ],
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
const _generatedHint =
    'Made by Subtitle generation from the speech. Leave it out here to only '
    'burn it in.';
const _restoredHint =
    'Audio Restoration renders this track, so it is always kept: the restored '
    'sound replaces it in the output, encoded with Output \u2192 Audio\u2019s '
    'codec for converted tracks.';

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
