import 'package:flutter/material.dart';

import '../models/video_job.dart';
import '../services/audio_compatibility_service.dart';

/// User's choice when audio codec is incompatible with container.
enum AudioCompatibilityChoice {
  /// Re-encode audio to a compatible codec.
  reencode,
  /// Switch to a different container format.
  changeContainer,
  /// Convert only the tracks that can't be copied, copying the rest
  /// (Track selection, task #185).
  convertTracks,
  /// Cancel the export.
  cancel,
}

/// Result of the audio compatibility dialog.
class AudioCompatibilityDialogResult {
  final AudioCompatibilityChoice choice;
  final ContainerFormat? newContainer;

  const AudioCompatibilityDialogResult({
    required this.choice,
    this.newContainer,
  });

  static const cancelled = AudioCompatibilityDialogResult(
    choice: AudioCompatibilityChoice.cancel,
  );

  static const reencode = AudioCompatibilityDialogResult(
    choice: AudioCompatibilityChoice.reencode,
  );

  static const convertTracks = AudioCompatibilityDialogResult(
    choice: AudioCompatibilityChoice.convertTracks,
  );

  static AudioCompatibilityDialogResult switchContainer(ContainerFormat container) {
    return AudioCompatibilityDialogResult(
      choice: AudioCompatibilityChoice.changeContainer,
      newContainer: container,
    );
  }
}

/// Dialog shown when audio codec is incompatible with the selected container.
class AudioCompatibilityDialog extends StatefulWidget {
  final AudioCompatibilityResult compatibility;

  /// How many of the video's tracks can't be copied, when others that can
  /// are copied too: offers "Convert only the tracks that can't be copied"
  /// (task #185). Null hides it.
  final int? uncopyableTracks;

  const AudioCompatibilityDialog({
    super.key,
    required this.compatibility,
    this.uncopyableTracks,
  });

  /// Show the dialog and return the user's choice.
  static Future<AudioCompatibilityDialogResult?> show({
    required BuildContext context,
    required AudioCompatibilityResult compatibility,
    int? uncopyableTracks,
  }) {
    return showDialog<AudioCompatibilityDialogResult>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AudioCompatibilityDialog(
        compatibility: compatibility,
        uncopyableTracks: uncopyableTracks,
      ),
    );
  }

  @override
  State<AudioCompatibilityDialog> createState() => _AudioCompatibilityDialogState();
}

class _AudioCompatibilityDialogState extends State<AudioCompatibilityDialog> {
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final audioInfo = widget.compatibility.audioInfo;
    final currentContainer = widget.compatibility.container;

    return AlertDialog(
      icon: Icon(
        Icons.warning_amber_rounded,
        color: theme.colorScheme.error,
        size: 48,
      ),
      title: const Text('Audio Codec Incompatible'),
      content: SizedBox(
        width: 450,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Explanation
            Text(
              widget.compatibility.incompatibilityReason ??
                  'The audio codec is not compatible with the selected container.',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 16),

            // Audio info card
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.audiotrack,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Input Audio',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        Text(
                          audioInfo.description,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    Icons.arrow_forward,
                    color: theme.colorScheme.error,
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      currentContainer.displayName,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onErrorContainer,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),

            // Options header
            Text(
              'Choose how to proceed:',
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 12),

            // Option 0: convert only what can't be copied (task #185)
            if (widget.uncopyableTracks case final n?) ...[
              _buildOption(
                context,
                icon: Icons.call_split,
                title: 'Convert only the tracks that can\u2019t be copied',
                subtitle: 'Convert ${n == 1 ? 'that track' : 'those $n tracks'} with '
                    'Output \u2192 Audio\u2019s codec; copy the others as they are',
                onTap: () => Navigator.of(context).pop(
                  AudioCompatibilityDialogResult.convertTracks,
                ),
              ),
              const SizedBox(height: 8),
            ],

            // Option 1: Re-encode
            _buildOption(
              context,
              icon: Icons.transform,
              title: widget.uncopyableTracks == null ? 'Re-encode audio' : 'Re-encode all audio',
              subtitle: 'Convert to ${widget.compatibility.suggestedCodec.toUpperCase()} '
                  '(compatible with ${currentContainer.displayName})',
              onTap: () => Navigator.of(context).pop(
                AudioCompatibilityDialogResult.reencode,
              ),
            ),
            const SizedBox(height: 8),

            // Option 2: Change container (if compatible containers exist)
            if (widget.compatibility.compatibleContainers.isNotEmpty) ...[
              _buildContainerOption(context),
              const SizedBox(height: 8),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(
            AudioCompatibilityDialogResult.cancelled,
          ),
          child: const Text('Cancel'),
        ),
      ],
    );
  }

  Widget _buildOption(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            border: Border.all(
              color: theme.colorScheme.outline.withValues(alpha: 0.3),
            ),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  icon,
                  color: theme.colorScheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.titleSmall,
                    ),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildContainerOption(BuildContext context) {
    final theme = Theme.of(context);
    final containers = widget.compatibility.compatibleContainers;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        border: Border.all(
          color: theme.colorScheme.outline.withValues(alpha: 0.3),
        ),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: theme.colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  Icons.folder_open,
                  color: theme.colorScheme.onSecondaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Change container format',
                      style: theme.textTheme.titleSmall,
                    ),
                    Text(
                      'Keep the original audio and video codec, in a container that holds both',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            // Each chip is the choice itself, so none starts selected: a
            // selected ChoiceChip reports a tap as onSelected(false), and the
            // pre-selected first container could never be picked (task #132).
            children: containers.map((container) {
              return ChoiceChip(
                label: Text(container.displayName),
                selected: false,
                onSelected: (_) => Navigator.of(context).pop(
                  AudioCompatibilityDialogResult.switchContainer(container),
                ),
              );
            }).toList(),
          ),
        ],
      ),
    );
  }
}
