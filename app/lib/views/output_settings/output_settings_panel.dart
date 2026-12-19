import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../models/encoding_settings.dart';
import '../../models/output_part.dart';
import '../../models/track_selection.dart';
import '../../models/video_job.dart';
import '../../services/advanced_mode_service.dart';
import '../../services/dependency_manager.dart';
import '../../services/file_reveal.dart';
import '../../services/hardware_encoder_detector.dart';
import '../../services/whats_new_service.dart';
import '../../utils/pixel_format.dart';
import '../../viewmodels/main_viewmodel.dart';
import '../../widgets/new_badge.dart';
import '../../widgets/warning_banner.dart';
import '../settings/settings_dialog.dart' show ChromaFormatHelpIcon, ColourPipelineHelpIcon, audioCodecChoices;

/// Why [codec] can't be chosen in [container], and which containers take it.
String unsupportedContainerReason(VideoCodec codec, ContainerFormat container) {
  final takes = ContainerFormat.values.where(codec.supportsContainer).map((c) => c.name.toUpperCase()).toList();
  final here = 'Not supported in ${container.name.toUpperCase()}';
  if (takes.isEmpty) return here;
  final list = takes.length == 1
      ? takes.single
      : '${takes.sublist(0, takes.length - 1).join(', ')} or ${takes.last}';
  return '$here: save as $list';
}

/// One row of the pass list's Output stage (task #185, was task #186): the
/// part of what Settings → Output used to hold. Every control, wording and
/// warning is as it was there; only the grouping is new.
class OutputSettingsPanel extends StatefulWidget {
  /// Which row's controls to show.
  final OutputPart part;

  const OutputSettingsPanel({super.key, required this.part});

  @override
  State<OutputSettingsPanel> createState() => _OutputSettingsPanelState();
}

class _OutputSettingsPanelState extends State<OutputSettingsPanel> {
  late TextEditingController _filenamePatternController;
  late TextEditingController _customFfmpegArgsController;
  late TextEditingController _customVapoursynthController;
  final TextEditingController _maxCacheSizeController = TextEditingController();

  /// What the cache override starts at when first ticked, in MB.
  static const int _kDefaultMaxCacheSizeMb = 4096;

  // Intel-Mac VideoToolbox uses a native target-bitrate control (no -q:v mode).
  final TextEditingController _vtBitrateController = TextEditingController();
  final FocusNode _vtBitrateFocus = FocusNode();
  late final bool _isIntelMac;

  /// Default target bitrate (kbps) applied when an Intel-VT codec is selected.
  static const int _kDefaultVtBitrateKbps = 20000;

  /// `prores_ks` declares `bits_per_mb` with this maximum; above it ffmpeg
  /// rejects the option outright. Mirrors `PRORES_MAX_BITS_PER_MB` in
  /// `worker/src/pipeline_executor.rs`, which clamps rather than trusting this.
  static const int _kMaxProresBitsPerMb = 8192;

  /// What the override starts at when first ticked — the value the guide this
  /// came from recommends, and the one the +3.6 dB measurement was taken at.
  static const int _kDefaultProresBitsPerMb = 8000;

  /// Bitrate preset shortcuts (label -> Mb/s) for Intel VideoToolbox.
  static const Map<String, int> _kVtBitratePresetsMbps = {
    'Low': 5,
    'Medium': 10,
    'High': 20,
    'Very High': 40,
  };

  @override
  void initState() {
    super.initState();
    _filenamePatternController = TextEditingController();
    _customFfmpegArgsController = TextEditingController();
    _customVapoursynthController = TextEditingController();
    _isIntelMac = Platform.isMacOS &&
        DependencyManager.instance.platformId == 'macos-x64';
    // Kick off (idempotent) encoder detection and rebuild as probes resolve so
    // the codec list can show/clear a busy indicator per encoder live.
    HardwareEncoderDetector.instance.addListener(_onEncoderDetectionChanged);
    HardwareEncoderDetector.instance.initialize();
  }

  void _onEncoderDetectionChanged() {
    if (mounted) setState(() {});
  }

  /// Whether the codec is a VideoToolbox (macOS hardware) encoder.
  bool _isVideotoolbox(VideoCodec codec) =>
      codec == VideoCodec.h264Videotoolbox ||
      codec == VideoCodec.h265Videotoolbox;

  @override
  void dispose() {
    HardwareEncoderDetector.instance.removeListener(_onEncoderDetectionChanged);
    _filenamePatternController.dispose();
    _customFfmpegArgsController.dispose();
    _customVapoursynthController.dispose();
    _maxCacheSizeController.dispose();
    _vtBitrateController.dispose();
    _vtBitrateFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<MainViewModel>(
      builder: (context, viewModel, child) {
        final settings = viewModel.encodingSettings;

        // Update controllers if values changed externally
        if (_filenamePatternController.text != settings.filenamePattern) {
          _filenamePatternController.text = settings.filenamePattern;
        }
        if (_customFfmpegArgsController.text != settings.customFfmpegArgs) {
          _customFfmpegArgsController.text = settings.customFfmpegArgs;
        }
        if (_customVapoursynthController.text != settings.customVapoursynth) {
          _customVapoursynthController.text = settings.customVapoursynth;
        }
        // Compared by value, not text: an empty field mid-edit keeps the last
        // valid size and must not be refilled under the cursor.
        if (settings.maxCacheSizeMb != null &&
            int.tryParse(_maxCacheSizeController.text) !=
                settings.maxCacheSizeMb) {
          _maxCacheSizeController.text = '${settings.maxCacheSizeMb}';
        }

        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
            if (widget.part == OutputPart.file) ...[
            // Container Format
            _buildSection(
              context,
              title: 'Container Format',
              child: SegmentedButton<ContainerFormat>(
                segments: ContainerFormat.values.map((format) {
                  return ButtonSegment(
                    value: format,
                    label: Text(format.name.toUpperCase()),
                  );
                }).toList(),
                selected: {settings.container},
                onSelectionChanged: (value) {
                  viewModel.updateEncodingSettings(
                      settings.withContainer(value.first));
                },
              ),
            ),

            const SizedBox(height: 24),

            // Output Directory
            _buildSection(
              context,
              title: 'Output Directory',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            settings.outputDirectory ?? 'Same as input file',
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(
                                  fontFamily: 'monospace',
                                  fontStyle: settings.outputDirectory == null
                                      ? FontStyle.italic
                                      : FontStyle.normal,
                                ),
                          ),
                        ),
                        if (settings.outputDirectory != null)
                          IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              viewModel.updateEncodingSettings(
                                settings.copyWith(clearOutputDirectory: true),
                              );
                            },
                            tooltip: 'Use same directory as input',
                          ),
                        IconButton(
                          icon: const Icon(Icons.folder_open),
                          onPressed: () => _selectOutputDirectory(viewModel, settings),
                          tooltip: 'Choose directory',
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 24),

            // Filename Pattern
            _buildSection(
              context,
              title: 'Output Filename Pattern',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: _filenamePatternController,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      hintText: '{input_filename}_processed',
                    ),
                    onChanged: (value) {
                      if (value.isNotEmpty) {
                        viewModel.updateEncodingSettings(
                          settings.copyWith(filenamePattern: value),
                        );
                      }
                    },
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Available placeholders:',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '{input_filename} - Original filename\n'
                    '{date} - Current date (YYYY-MM-DD)\n'
                    '{time} - Current time (HH-MM-SS)',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.6),
                        ),
                  ),
                  if (viewModel.inputPath != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.3),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.preview,
                            size: 16,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Preview: ${viewModel.outputPath ?? ""}',
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                    fontFamily: 'monospace',
                                  ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),

            const SizedBox(height: 24),

            // Output path
            _buildSection(
              context,
              title: 'Output File',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (viewModel.outputPath != null) ...[
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              viewModel.outputPath!,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(fontFamily: 'monospace'),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.folder_open),
                            onPressed: () => FileReveal.instance.reveal(viewModel.outputPath!),
                            tooltip: FileReveal.instance.label,
                          ),
                        ],
                      ),
                    ),
                  ] else ...[
                    Text(
                      'Output path will be set when you select an input file',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurface
                                .withValues(alpha: 0.6),
                          ),
                    ),
                  ],
                ],
              ),
            ),
            ],
            if (widget.part == OutputPart.videoCodec) ...[
            // Video Codec (grouped by family, filtered by container and availability)
            _buildSection(
              context,
              title: 'Video Codec',
              isNew: OutputPart.isCodecNew,
              child: _buildCodecList(context, viewModel, settings),
            ),

            const SizedBox(height: 24),

            // Encoder Speed (for codecs that support presets)
            if (settings.codec.availablePresets != null)
              _buildSection(
                context,
                title: 'Encoder Speed',
                child: DropdownButtonFormField<String>(
                  isExpanded: true,
                  value: settings.codec.availablePresets!.contains(settings.encoderPreset)
                      ? settings.encoderPreset
                      : settings.codec.defaultPreset,
                  decoration: const InputDecoration(
                    labelText: 'Preset',
                    border: OutlineInputBorder(),
                  ),
                  items: settings.codec.availablePresets!.map((preset) {
                    return DropdownMenuItem(
                      value: preset,
                      child: Text(settings.codec.presetLabel(preset)),
                    );
                  }).toList(),
                  onChanged: (value) {
                    if (value != null) {
                      viewModel.updateEncodingSettings(
                        settings.copyWith(encoderPreset: value),
                      );
                    }
                  },
                ),
              ),

            if (settings.codec.availablePresets != null)
              const SizedBox(height: 24),

            // Quality. Three cases, because two codec families read nothing
            // from `quality` (see VideoCodec.hasQualityControl) and must not be
            // shown a slider that does nothing. Intel VideoToolbox has no
            // constant-quality mode, so it gets a native target-bitrate control
            // instead of the CRF slider.
            if (settings.codec.hasQualityControl)
              _buildSection(
                context,
                title: 'Quality',
                child: (_isIntelMac && _isVideotoolbox(settings.codec))
                    ? _buildVideotoolboxBitrate(context, viewModel, settings)
                    : _buildCrfQuality(context, viewModel, settings),
              ),

            // Note for codecs whose quality is not ours to set.
            if (!settings.codec.hasQualityControl)
              _buildSection(
                context,
                title: 'Quality',
                child: _buildFixedQualityNote(
                  context,
                  settings.codec.isProRes
                      ? '${settings.codec.displayName} encodes at a fixed quality '
                          'set by the profile. There is no quality setting — pick a '
                          'different profile for a different data rate.'
                      : settings.codec.isUncompressed
                          ? _v210QualityNote(viewModel)
                          : 'This is a lossless codec. No quality setting is needed.',
                ),
              ),

            // ProRes-only encoder options, behind advanced mode. They are
            // narrow enough that showing them to everyone would cost more in
            // clutter than they return — two of the three do nothing at all on
            // the profiles most people pick.
            if (settings.codec.isProRes &&
                context.watch<AdvancedModeService>().enabled) ...[
              const SizedBox(height: 24),
              _buildSection(
                context,
                title: 'ProRes Options',
                child: _buildProresOptions(context, viewModel, settings),
              ),
            ],
            ],
            if (widget.part == OutputPart.audio) ...[
            _buildSection(
              context,
              title: 'Audio tracks',
              child: _buildAudio(context, viewModel, settings),
            ),
            ],
            if (widget.part == OutputPart.subtitles) ...[
            _buildSection(
              context,
              title: 'Subtitle tracks',
              child: _buildSubtitles(context, viewModel, settings),
            ),
            ],
            if (widget.part == OutputPart.colourFormat) ...[
            // Color Format (Chroma Subsampling)
            _buildSection(
              context,
              title: 'Color Format',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: DropdownButtonFormField<ChromaSubsampling>(
                    isExpanded: true,
                    value: settings.chromaSubsampling,
                    decoration: const InputDecoration(
                      labelText: 'Chroma Subsampling',
                      border: OutlineInputBorder(),
                    ),
                    items: ChromaSubsampling.values.map((format) {
                      return DropdownMenuItem(
                        value: format,
                        child: Text(format.displayName, overflow: TextOverflow.ellipsis),
                      );
                    }).toList(),
                          onChanged: (value) {
                            if (value != null) {
                              viewModel.updateEncodingSettings(
                                settings.copyWith(chromaSubsampling: value),
                              );
                            }
                          },
                        ),
                      ),
                      // Hover help: what subsampling and bit depth actually are,
                      // and which option to reach for. The short line below the
                      // dropdown is the summary; this is the explanation.
                      const ChromaFormatHelpIcon(),
                      // A second dialog answering the other question people
                      // ask here: not "which do I pick" but "what is the app
                      // actually doing to my colour".
                      const ColourPipelineHelpIcon(),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Match source keeps the input format — for a 10-bit source '
                    'that means a 10-bit file, which some players and browsers '
                    'will not open. 4:2:0 8-bit plays everywhere. 4:2:2 keeps '
                    'more colour detail; its 10-bit form keeps a 10-bit '
                    "source's precision. ProRes, v210 and AV1 store a format "
                    'of their own.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.6),
                        ),
                  ),
                  ..._buildChromaBitDepthWarning(viewModel, settings),
                  ..._buildChromaEncoderWarning(viewModel, settings),
                  ..._buildIntermediateChromaWarning(viewModel, settings),
                ],
              ),
            ),
            ],
            if (widget.part == OutputPart.advanced) ...[
            // Custom FFmpeg Arguments
            _buildSection(
              context,
              title: 'Custom FFmpeg Arguments',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: _customFfmpegArgsController,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      hintText: 'e.g. -level 4.1 -refs 6',
                    ),
                    onChanged: (value) {
                      viewModel.updateEncodingSettings(
                        settings.copyWith(customFfmpegArgs: value),
                      );
                    },
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Additional FFmpeg arguments appended to the encoding command. '
                    'These are added after all other settings and can override them.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.6),
                        ),
                  ),
                ],
              ),
            ),

            // Custom VapourSynth — the escape hatch for anyone who needs
            // something the pass list does not offer. Same footing as the
            // FFmpeg arguments above.
            _buildSection(
              context,
              title: 'Custom VapourSynth',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: _customVapoursynthController,
                    maxLines: 4,
                    minLines: 2,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      hintText: 'clip = core.std.Crop(clip, left=2)',
                    ),
                    onChanged: (value) {
                      viewModel.updateEncodingSettings(
                        settings.copyWith(customVapoursynth: value),
                      );
                    },
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Runs after every filter, with your result assigned back to '
                    '"clip". It cannot change the number of frames — that would '
                    'make the progress bar and the preview disagree with the '
                    'output, so it is refused rather than allowed to fail '
                    'quietly. Use the trim controls instead.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.6),
                        ),
                  ),
                ],
              ),
            ),

            _buildSection(
              context,
              title: 'VapourSynth Cache',
              child: _buildMaxCacheSize(context, viewModel, settings),
            ),
            ],
            ],
          ),
        );
      },
    );
  }

  /// The frame cache override: off by default, because VapourSynth sizes its
  /// own cache from the machine's memory.
  /// Output → Audio (task #185): how every kept audio track is written.
  /// Copy when possible copies what the container holds and converts the
  /// rest; the codec for converted tracks is also the restored track's.
  Widget _buildAudio(BuildContext context, MainViewModel viewModel, EncodingSettings settings) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final model = viewModel.selectedItem?.sourceModel;
    final copyable = anyAudioCopyable(model, viewModel.trackSelection, settings,
        restoredStream: viewModel.restoredAudioStream);
    final restoring = viewModel.restoredAudioStream != null;
    final auto = settings.audioCodecAuto;
    final lossy = auto ? settings.convertedCodecName().contains('kb/s') : !settings.audioCodec.isLossless;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SegmentedButton<AudioMode>(
          showSelectedIcon: false,
          segments: [
            for (final mode in AudioMode.values)
              ButtonSegment(
                value: mode,
                label: Text(mode.displayName),
                enabled: mode != AudioMode.passthrough || copyable || settings.audioMode == mode,
                tooltip: mode == AudioMode.passthrough && !copyable
                    ? 'Nothing this video keeps can be copied: Audio Restoration re-encodes it, '
                        'or ${settings.container.shortName} can\u2019t hold it.'
                    : null,
              ),
          ],
          selected: {settings.audioMode},
          onSelectionChanged: (value) =>
              viewModel.updateEncodingSettings(settings.copyWith(audioMode: value.first)),
        ),
        const SizedBox(height: 8),
        Text(
          switch (settings.audioMode) {
            AudioMode.passthrough => copyable
                ? 'Each track ${settings.container.shortName} can hold is copied as it is; any other is converted.'
                : 'Nothing this video keeps can be copied, so every track is converted.',
            AudioMode.convert => 'Every track is converted. A track can still be copied in Track selection.',
            AudioMode.none => 'The output has no sound.',
          },
          style: muted,
        ),
        if (viewModel.lateSoundWarningText case final warning?) ...[
          const SizedBox(height: 12),
          WarningBanner(message: warning),
        ],
        if (settings.audioMode != AudioMode.none) ...[
          const SizedBox(height: 16),
          DropdownButtonFormField<AudioCodec?>(
            key: const ValueKey('converted-codec'),
            isExpanded: true,
            value: auto ? null : settings.audioCodec,
            decoration: InputDecoration(
              labelText: restoring ? 'Codec for converted and restored tracks' : 'Codec for converted tracks',
              border: const OutlineInputBorder(),
              errorText: auto ? null : settings.audioCodec.containerProblem(settings.container),
              errorMaxLines: 3,
            ),
            items: [
              DropdownMenuItem<AudioCodec?>(
                value: null,
                child: Text('Automatic (${settings.convertedCodecName(restored: restoring)})'),
              ),
              for (final codec in audioCodecChoices(settings))
                DropdownMenuItem<AudioCodec?>(value: codec, child: Text(codec.displayName)),
            ],
            onChanged: (value) => viewModel.updateEncodingSettings(value == null
                ? settings.copyWith(audioCodecAuto: true)
                : settings.copyWith(audioCodecAuto: false, audioCodec: value)),
          ),
          if (auto) ...[
            const SizedBox(height: 6),
            Text(
              'Lossless where the container holds it: FLAC in MKV, PCM in AVI and beside '
              'ProRes or v210; AAC in MP4 and MOV.',
              style: muted,
            ),
          ],
          if (lossy) ...[
            const SizedBox(height: 16),
            DropdownButtonFormField<AudioQuality>(
              isExpanded: true,
              value: settings.audioQuality,
              decoration: const InputDecoration(labelText: 'Quality', border: OutlineInputBorder()),
              items: [
                for (final quality in AudioQuality.values)
                  DropdownMenuItem(value: quality, child: Text(quality.displayName)),
              ],
              onChanged: (value) {
                if (value != null) viewModel.updateEncodingSettings(settings.copyWith(audioQuality: value));
              },
            ),
          ],
        ],
      ],
    );
  }

  /// Output → Subtitles (task #185): where every kept subtitle track goes,
  /// source and generated alike, and what is burnt into the picture.
  Widget _buildSubtitles(BuildContext context, MainViewModel viewModel, EncodingSettings settings) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final noTracks = settings.container.subtitleForm == 'none';
    final generating = viewModel.processingPipeline.subtitles.enabled;
    final languages = <String>{
      for (final sub in viewModel.selectedItem?.sourceModel?.subtitleStreams ?? const [])
        if (isTextSubtitle(sub.codec) && sub.language != null && sub.language != 'und') sub.language!,
      ...const ['eng', 'fre', 'ger', 'spa', 'ita', 'jpn'],
      if (settings.burnInLanguage != null) settings.burnInLanguage!,
    }.toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SegmentedButton<SubtitleDelivery>(
          showSelectedIcon: false,
          segments: [
            for (final d in SubtitleDelivery.values) ButtonSegment(value: d, label: Text(d.displayName)),
          ],
          selected: {settings.subtitleDelivery},
          onSelectionChanged: (v) => viewModel.updateEncodingSettings(settings.copyWith(subtitleDelivery: v.first)),
        ),
        const SizedBox(height: 8),
        Text(
          'Every kept subtitle track: the source\u2019s (Track selection) and the generated one '
          '(Subtitle generation). .srt files are named after the output and the track\u2019s '
          'language (Film.eng.srt); image tracks (PGS, DVD) can\u2019t become .srt files.'
          '${noTracks ? ' ${settings.container.shortName} holds no subtitle tracks: "In the video" writes .srt files.' : ''}'
          '${settings.container.subtitleForm == 'movText' ? ' ${settings.container.shortName} holds text tracks only.' : ''}',
          style: muted,
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<BurnInChoice>(
          key: const ValueKey('burn-in'),
          isExpanded: true,
          value: settings.burnIn,
          decoration: const InputDecoration(labelText: 'Burn into the picture', border: OutlineInputBorder()),
          items: [
            for (final b in BurnInChoice.values)
              DropdownMenuItem(
                value: b,
                child: Text(b == BurnInChoice.generated && !generating
                    ? '${b.displayName} (Subtitle generation is off)'
                    : b.displayName),
              ),
          ],
          onChanged: (v) {
            if (v != null) viewModel.updateEncodingSettings(settings.copyWith(burnIn: v));
          },
        ),
        if (settings.burnIn == BurnInChoice.sourceLanguage) ...[
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            key: const ValueKey('burn-in-language'),
            isExpanded: true,
            value: settings.burnInLanguage,
            hint: const Text('Choose a language'),
            decoration: const InputDecoration(labelText: 'Language', border: OutlineInputBorder()),
            items: [
              for (final l in languages) DropdownMenuItem(value: l, child: Text('${languageName(l)} ($l)')),
            ],
            onChanged: (v) => viewModel.updateEncodingSettings(settings.copyWith(burnInLanguage: v)),
          ),
          const SizedBox(height: 6),
          Text('Each video\u2019s forced track in that language, else its first text track in it.', style: muted),
        ],
        if (settings.burnIn == BurnInChoice.file) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(settings.burnInFile ?? 'No file chosen',
                    overflow: TextOverflow.ellipsis, style: theme.textTheme.bodyMedium),
              ),
              TextButton(
                onPressed: () async {
                  final picked = await FilePicker.platform.pickFiles(
                    type: FileType.custom,
                    allowedExtensions: const ['srt', 'ass', 'ssa', 'vtt'],
                  );
                  final path = picked?.files.single.path;
                  if (path != null) viewModel.updateEncodingSettings(settings.copyWith(burnInFile: path));
                },
                child: const Text('Choose\u2026'),
              ),
            ],
          ),
        ],
        if (settings.burnIn != BurnInChoice.off) ...[
          const SizedBox(height: 6),
          Text('Burnt-in subtitles are drawn into the picture and can\u2019t be switched off. '
              'Track selection can burn in another track for one video.', style: muted),
        ],
      ],
    );
  }

  Widget _buildMaxCacheSize(
      BuildContext context, MainViewModel viewModel, EncodingSettings settings) {
    final hint = Theme.of(context).textTheme.bodySmall?.copyWith(
          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: settings.maxCacheSizeMb != null,
          title: const Text('Override max cache size'),
          subtitle: Text(
            'VapourSynth chooses how much memory to use for cached frames '
            'based on this computer. Set a limit yourself only to hold memory '
            'use down, or to raise it if the log reports "memory usage still '
            'over the limit". Too low a limit makes processing much slower.',
            style: hint,
          ),
          onChanged: (value) => viewModel.updateEncodingSettings(
            (value ?? false)
                ? settings.copyWith(maxCacheSizeMb: _kDefaultMaxCacheSizeMb)
                : settings.copyWith(clearMaxCacheSizeMb: true),
          ),
        ),
        if (settings.maxCacheSizeMb != null)
          Padding(
            padding: const EdgeInsets.only(left: 32, top: 4),
            child: SizedBox(
              width: 160,
              child: TextField(
                controller: _maxCacheSizeController,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  isDense: true,
                  suffixText: 'MB',
                ),
                onChanged: (value) {
                  final mb = int.tryParse(value);
                  if (mb != null && mb > 0) {
                    viewModel.updateEncodingSettings(
                      settings.copyWith(maxCacheSizeMb: mb),
                    );
                  }
                },
              ),
            ),
          ),
      ],
    );
  }

  /// Warning shown when the chosen output colour format would reduce a
  /// higher-bit-depth source's precision — the 8-bit formats always do, 4:2:2
  /// 10-bit only for a source deeper than 10, and "Match source" never. Returns
  /// an empty list when nothing needs saying.
  List<Widget> _buildChromaBitDepthWarning(
    MainViewModel viewModel,
    EncodingSettings settings,
  ) {
    final message = chromaConversionBitDepthWarning(
      // The format the worker really converts to (v210 and ProRes override
      // the choice; ProRes is silent, see the function).
      targetBitDepth: settings.effectiveChromaSubsampling.outputBitDepth,
      pixelFormat: viewModel.videoInfo?.pixelFormat,
      codec: settings.codec,
    );
    if (message == null) return const [];
    return [const SizedBox(height: 12), WarningBanner(message: message)];
  }

  /// Issue #74: warn when the selected colour format is one the selected
  /// hardware encoder cannot take, so the substitution the worker performs is
  /// visible before the job runs rather than only in its log.
  List<Widget> _buildChromaEncoderWarning(
    MainViewModel viewModel,
    EncodingSettings settings,
  ) {
    final message = hardwareEncoderChromaWarning(
          codec: settings.codec,
          chromaSubsampling: settings.chromaSubsampling,
          pixelFormat: viewModel.videoInfo?.pixelFormat,
        ) ??
        // Task #40: AV1 stores 4:2:0 at 8 or 10 bits only.
        av1ChromaWarning(
          codec: settings.codec,
          chromaSubsampling: settings.chromaSubsampling,
          pixelFormat: viewModel.videoInfo?.pixelFormat,
        );
    if (message == null) return const [];
    return [const SizedBox(height: 12), WarningBanner(message: message)];
  }

  /// Issue #81: a ProRes profile stores a chroma layout of its own, and v210
  /// stores 10-bit 4:2:2; the worker converts to it whatever is selected — so
  /// say when that ignores the selected colour format, loses the source's
  /// chroma, or pads it up.
  List<Widget> _buildIntermediateChromaWarning(
    MainViewModel viewModel,
    EncodingSettings settings,
  ) {
    final message = proresChromaPinWarning(
          codec: settings.codec,
          chromaSubsampling: settings.chromaSubsampling,
          pixelFormat: viewModel.videoInfo?.pixelFormat,
        ) ??
        v210ChromaPinWarning(
          codec: settings.codec,
          chromaSubsampling: settings.chromaSubsampling,
          pixelFormat: viewModel.videoInfo?.pixelFormat,
        );
    if (message == null) return const [];
    return [const SizedBox(height: 12), WarningBanner(message: message)];
  }

  /// v210's fixed data rate, for the loaded video when its size is known.
  String _v210QualityNote(MainViewModel viewModel) {
    const base = 'Uncompressed: every frame is stored as it is, so there is no '
        'quality setting.';
    final info = viewModel.videoInfo;
    final w = info?.width, h = info?.height, fps = info?.frameRate;
    if (w == null || h == null || fps == null || w <= 0 || h <= 0 || fps <= 0) {
      return '$base About 221 Mbit/s at 720x576 25p, 1.1 Gbit/s at 1080p25.';
    }
    final mbit = v210BitsPerSecond(w, h, fps) / 1e6;
    final rate = mbit >= 1000
        ? '${(mbit / 1000).toStringAsFixed(2)} Gbit/s'
        : '${mbit.round()} Mbit/s';
    final gbPerMin = v210BitsPerSecond(w, h, fps) * 60 / 8 / 1e9;
    return '$base At the source frame size that is about $rate '
        '(${gbPerMin.toStringAsFixed(1)} GB a minute) before audio.';
  }

  /// Whether a hardware encoder is relevant to the current platform's GPU APIs:
  /// VideoToolbox is macOS-only; QSV/NVENC/AMF apply to Windows and Linux.
  /// (Software/ProRes/lossless codecs are platform-agnostic.)
  bool _isHwCodecForPlatform(VideoCodec codec) {
    const videotoolbox = {
      VideoCodec.h264Videotoolbox,
      VideoCodec.h265Videotoolbox,
    };
    const qsvNvencAmf = {
      VideoCodec.h264Qsv, VideoCodec.h265Qsv,
      VideoCodec.h264Nvenc, VideoCodec.h265Nvenc,
      VideoCodec.h264Amf, VideoCodec.h265Amf,
    };
    if (videotoolbox.contains(codec)) return Platform.isMacOS;
    if (qsvNvencAmf.contains(codec)) {
      return Platform.isWindows || Platform.isLinux;
    }
    return true;
  }

  Widget _buildCodecList(BuildContext context, MainViewModel viewModel, EncodingSettings settings) {
    // Group codecs by family
    // Listed even where the container can't take them, shown disabled with
    // the reason (AV1 in MOV/AVI), as H.264/H.265 always were.
    final softwareCodecs = <VideoCodec>[VideoCodec.h264, VideoCodec.h265, VideoCodec.av1];
    final hardwareCodecs = <VideoCodec>[
      VideoCodec.h264Nvenc, VideoCodec.h265Nvenc,
      VideoCodec.h264Qsv, VideoCodec.h265Qsv,
      VideoCodec.h264Videotoolbox, VideoCodec.h265Videotoolbox,
      VideoCodec.h264Amf, VideoCodec.h265Amf,
    ];
    // Every ProRes codec, derived rather than hand-listed: this was the one
    // place the group was enumerated, so a profile missing from it existed in
    // the model and was unreachable in the UI, with no error. Order follows the
    // enum, which runs Proxy -> 4444 XQ by ascending data rate.
    final proresCodecs =
        VideoCodec.values.where((c) => c.isProRes).toList(growable: false);
    // v210 sits with ProRes: both are editing intermediates.
    final uncompressedCodecs =
        VideoCodec.values.where((c) => c.isUncompressed).toList(growable: false);
    final losslessCodecs = <VideoCodec>[
      VideoCodec.ffv1, VideoCodec.huffyuv, VideoCodec.ffvhuff,
    ];

    // Show only hardware encoders relevant to this platform (and supported by
    // the container). Whether each is actually usable on the machine is then
    // reflected by the per-encoder detection in _buildCodecRadio.
    final supportedHardware = hardwareCodecs
        .where((c) =>
            c.supportsContainer(settings.container) && _isHwCodecForPlatform(c))
        .toList();

    final children = <Widget>[];

    // Software section
    children.add(_buildCodecGroupLabel(context, 'Software'));
    for (final codec in softwareCodecs) {
      children.add(_buildCodecRadio(context, viewModel, settings, codec));
    }

    // Hardware section
    if (supportedHardware.isNotEmpty) {
      children.add(const SizedBox(height: 8));
      children.add(_buildCodecGroupLabel(context, 'Hardware Accelerated'));
      for (final codec in supportedHardware) {
        children.add(_buildCodecRadio(context, viewModel, settings, codec));
      }
    }

    // Editing intermediates: ProRes, then uncompressed v210. Listed in every
    // container, as the software codecs are: one the container can't take
    // says which can (ProRes in MKV vanished, and read as advanced-only).
    final supportedIntermediates = [...proresCodecs, ...uncompressedCodecs];
    if (supportedIntermediates.isNotEmpty) {
      children.add(const SizedBox(height: 8));
      children.add(_buildCodecGroupLabel(context, 'Editing Intermediates'));
      for (final codec in supportedIntermediates) {
        children.add(_buildCodecRadio(context, viewModel, settings, codec));
      }
    }

    // Lossless section
    final supportedLossless = losslessCodecs;
    if (supportedLossless.isNotEmpty) {
      children.add(const SizedBox(height: 8));
      children.add(_buildCodecGroupLabel(context, 'Lossless'));
      for (final codec in supportedLossless) {
        children.add(_buildCodecRadio(context, viewModel, settings, codec));
      }
    }

    return Column(children: children);
  }

  Widget _buildCodecGroupLabel(BuildContext context, String label) {
    return Padding(
      padding: const EdgeInsets.only(left: 16, top: 4, bottom: 4),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
              fontWeight: FontWeight.bold,
              letterSpacing: 0.5,
            ),
      ),
    );
  }

  /// The three ProRes encoder options, with the measurements that justify
  /// them. Two of the three do nothing on 422 and HQ, and the copy says so —
  /// presenting them as general quality controls would repeat the overstatement
  /// in the guide these came from (issue #81).
  Widget _buildProresOptions(
      BuildContext context, MainViewModel viewModel, EncodingSettings settings) {
    final hint = Theme.of(context).textTheme.bodySmall?.copyWith(
          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: settings.proresVendorApl0,
          title: const Text('Write the Apple vendor tag (apl0)'),
          subtitle: Text(
            'Identifies the file as Apple-encoded rather than FFmpeg-encoded. '
            'Some Avid and Apple tooling checks this field. It does not change '
            'the picture — the frames are identical either way.',
            style: hint,
          ),
          onChanged: (value) => viewModel.updateEncodingSettings(
            settings.copyWith(proresVendorApl0: value ?? false),
          ),
        ),
        const SizedBox(height: 16),

        // Bits per macroblock: an override, so it needs an explicit off state.
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: settings.proresBitsPerMb != null,
          title: const Text('Raise the bits-per-macroblock ceiling'),
          subtitle: Text(
            'Lets the encoder spend more on each macroblock. Worth about '
            '3.6 dB for 3% more size on Proxy and LT; on 422 and 422 HQ the '
            'encoder is already below the ceiling and this changes nothing.',
            style: hint,
          ),
          onChanged: (value) => viewModel.updateEncodingSettings(
            (value ?? false)
                ? settings.copyWith(proresBitsPerMb: _kDefaultProresBitsPerMb)
                : settings.copyWith(clearProresBitsPerMb: true),
          ),
        ),
        if (settings.proresBitsPerMb != null)
          Padding(
            padding: const EdgeInsets.only(left: 32, top: 4),
            child: Row(
              children: [
                Expanded(
                  child: Slider(
                    value: settings.proresBitsPerMb!
                        .clamp(1, _kMaxProresBitsPerMb)
                        .toDouble(),
                    min: 1,
                    max: _kMaxProresBitsPerMb.toDouble(),
                    divisions: 32,
                    label: '${settings.proresBitsPerMb}',
                    onChanged: (value) => viewModel.updateEncodingSettings(
                      settings.copyWith(proresBitsPerMb: value.round()),
                    ),
                  ),
                ),
                SizedBox(
                  width: 56,
                  child: Text(
                    '${settings.proresBitsPerMb}',
                    style: Theme.of(context).textTheme.bodyMedium,
                    textAlign: TextAlign.end,
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 16),

        DropdownButtonFormField<ProResQuantMat?>(
          isExpanded: true,
          value: settings.proresQuantMat,
          decoration: const InputDecoration(
            labelText: 'Quantisation matrix',
            border: OutlineInputBorder(),
          ),
          items: [
            const DropdownMenuItem<ProResQuantMat?>(
              value: null,
              child: Text('Auto (match profile)'),
            ),
            // `auto` is offered explicitly as well as by omission, because the
            // two are the same thing to ffmpeg and hiding one would make the
            // dropdown disagree with a preset that saved it.
            ...ProResQuantMat.values.map(
              (m) => DropdownMenuItem<ProResQuantMat?>(
                value: m,
                child: Text(m.label),
              ),
            ),
          ],
          onChanged: (value) => viewModel.updateEncodingSettings(
            value == null
                ? settings.copyWith(clearProresQuantMat: true)
                : settings.copyWith(proresQuantMat: value),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Auto picks the matrix that matches the profile. Choosing HQ on a '
          'Proxy or LT encode spends about 19% more size for roughly 5.5 dB; '
          'on 422 and 422 HQ it is already the matrix in use.',
          style: hint,
        ),
      ],
    );
  }

  /// The panel shown in place of the quality slider for codecs whose quality
  /// the worker does not set — lossless and ProRes. One helper for both so the
  /// two cannot drift into looking like different kinds of message.
  Widget _buildFixedQualityNote(BuildContext context, String message) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(
            Icons.info_outline,
            size: 20,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
        ],
      ),
    );
  }

  /// The standard CRF/quality slider (software, NVENC, QSV, AMF, Apple-Silicon VT).
  Widget _buildCrfQuality(
      BuildContext context, MainViewModel viewModel, EncodingSettings settings) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Slider(
          // AV1's CRF runs 0-63, the others 0-51 (VideoCodec.maxQuality).
          value: settings.quality
              .clamp(0, settings.codec.maxQuality)
              .toDouble(),
          min: 0,
          max: settings.codec.maxQuality.toDouble(),
          divisions: settings.codec.maxQuality,
          label: settings.qualityDescription,
          onChanged: (value) {
            viewModel.updateEncodingSettings(
                settings.copyWith(quality: value.round()));
          },
        ),
        Text(
          settings.qualityDescription,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        Text(
          'Lower values = higher quality, larger file',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color:
                    Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
              ),
        ),
      ],
    );
  }

  /// Native Intel-VideoToolbox control: target average bitrate (preset chips +
  /// an editable Mb/s field). Intel VT has no constant-quality (-q:v) mode.
  Widget _buildVideotoolboxBitrate(
      BuildContext context, MainViewModel viewModel, EncodingSettings settings) {
    final currentKbps = settings.videoBitrateKbps ?? _kDefaultVtBitrateKbps;
    // Sync the field when the value changes via a preset chip or codec switch,
    // but never clobber what the user is actively typing.
    final mbpsText =
        (currentKbps / 1000).toString().replaceAll(RegExp(r'\.0$'), '');
    if (!_vtBitrateFocus.hasFocus && _vtBitrateController.text != mbpsText) {
      _vtBitrateController.text = mbpsText;
    }

    void setKbps(int kbps) {
      viewModel
          .updateEncodingSettings(settings.copyWith(videoBitrateKbps: kbps));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: _kVtBitratePresetsMbps.entries.map((e) {
            final kbps = e.value * 1000;
            return ChoiceChip(
              label: Text('${e.key} (${e.value} Mb/s)'),
              selected: currentKbps == kbps,
              onSelected: (_) => setKbps(kbps),
            );
          }).toList(),
        ),
        const SizedBox(height: 12),
        SizedBox(
          width: 220,
          child: TextField(
            controller: _vtBitrateController,
            focusNode: _vtBitrateFocus,
            keyboardType:
                const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              labelText: 'Target bitrate',
              suffixText: 'Mb/s',
              border: OutlineInputBorder(),
            ),
            onChanged: (value) {
              final mbps = double.tryParse(value.trim());
              if (mbps != null && mbps > 0) {
                setKbps((mbps * 1000).round());
              }
            },
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'VideoToolbox on Intel Macs encodes to a target average bitrate '
          '(no constant-quality mode). Higher = better quality, larger file.',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color:
                    Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
              ),
        ),
      ],
    );
  }

  Widget _buildCodecRadio(BuildContext context, MainViewModel viewModel,
      EncodingSettings settings, VideoCodec codec) {
    final detector = HardwareEncoderDetector.instance;
    final isSupported = codec.supportsContainer(settings.container);
    final isHw = codec.isHardwareEncoder;
    // Hardware encoders, and AV1 (in every bundled FFmpeg since deps
    // 1.17.0-rc2, but not in every FFmpeg build).
    final checked = codec.needsAvailabilityCheck;
    final compiledIn = detector.isCompiledIn(codec);
    // Still querying whether this (compiled-in) hardware encoder works here.
    final probing = isSupported && checked && compiledIn && detector.isProbing(codec);
    // The functional probe failed, but ffmpeg DID return the encoder. We keep it
    // selectable and surface the captured error as a warning rather than blocking
    // it — the synthetic probe can fail for encoders that still work in practice
    // (see issue #28-adjacent reports of h264_videotoolbox being hidden).
    final probeFailed = isSupported &&
        checked &&
        compiledIn &&
        !probing &&
        !detector.isAvailable(codec);
    final probeError = detector.probeError(codec);

    // Any encoder ffmpeg returns (compiled-in) and the container supports is
    // selectable. Only a missing build or an incompatible container blocks it.
    final String? blockedReason = !isSupported
        ? unsupportedContainerReason(codec, settings.container)
        : (checked && !compiledIn)
            ? (isHw
                ? 'Not available in this build'
                : 'Not in this FFmpeg build')
            : null;
    final clickable = blockedReason == null;

    final disabledStyle = TextStyle(
      color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.38),
    );

    // Trailing affordance: spinner while probing; warning + info button when the
    // probe failed (still selectable); block icon only when genuinely blocked.
    Widget? indicator;
    if (probing) {
      indicator = const Tooltip(
        message: 'Checking availability…',
        child: SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    } else if (probeFailed) {
      indicator = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Tooltip(
            message: 'Availability check failed — this encoder may not work on '
                'this system. Tap the info icon for details.',
            child: Icon(Icons.warning_amber_rounded,
                size: 16, color: Colors.orange[700]),
          ),
          IconButton(
            icon: const Icon(Icons.info_outline, size: 16),
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.only(left: 6),
            constraints: const BoxConstraints(),
            tooltip: 'Show availability check error',
            onPressed: () => _showCodecProbeError(context, codec, probeError),
          ),
        ],
      );
    } else if (!clickable && checked) {
      indicator = Tooltip(
        message: blockedReason,
        child: Icon(Icons.block, size: 16, color: Colors.orange[700]),
      );
    }

    final String subtitleText;
    if (!clickable) {
      subtitleText = blockedReason;
    } else if (probeFailed) {
      subtitleText =
          'Availability check failed — selectable, but may not encode on this system.';
    } else {
      subtitleText = codec.description;
    }

    return RadioListTile<VideoCodec>(
      title: Row(
        children: [
          Flexible(
            child: Text(
              codec.displayName,
              style: clickable ? null : disabledStyle,
            ),
          ),
          // Badged whether or not it can be chosen here: a disabled AV1 in
          // MOV is still where the user learns it exists, beside the reason.
          if (WhatsNewService.instance.isNew(codec.sinceAppVersion)) ...[
            const SizedBox(width: 6),
            const NewBadge(),
          ],
          if (indicator != null) ...[
            const SizedBox(width: 8),
            indicator,
          ],
        ],
      ),
      subtitle: Text(
        subtitleText,
        style: clickable ? null : disabledStyle,
      ),
      value: codec,
      groupValue: settings.codec,
      onChanged: clickable
          ? (value) {
              if (value != null) {
                // Seed a default target bitrate when switching to an Intel-VT
                // codec so the worker uses it instead of the low fallback estimate.
                final vtBitrate = (_isIntelMac &&
                        _isVideotoolbox(value) &&
                        settings.videoBitrateKbps == null)
                    ? _kDefaultVtBitrateKbps
                    : settings.videoBitrateKbps;
                // Switching family resets the preset, and switching quality
                // scale (AV1) the quality (EncodingSettings.withCodec).
                viewModel.updateEncodingSettings(
                  settings
                      .withCodec(value)
                      .copyWith(videoBitrateKbps: vtBitrate),
                );
              }
            }
          : null,
    );
  }

  /// Show the captured ffmpeg error from a failed encoder availability probe.
  Future<void> _showCodecProbeError(
      BuildContext context, VideoCodec codec, String? error) async {
    final text = (error == null || error.isEmpty)
        ? 'No error output was captured for this encoder.'
        : error;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${codec.displayName} — availability check'),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: SelectableText(
              text,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
        ),
        actions: [
          TextButton.icon(
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('Copy'),
            onPressed: () => Clipboard.setData(ClipboardData(text: text)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _selectOutputDirectory(MainViewModel viewModel, EncodingSettings settings) async {
    final result = await FilePicker.platform.getDirectoryPath(
      dialogTitle: 'Select Output Directory',
      initialDirectory: settings.outputDirectory,
    );

    if (result != null) {
      viewModel.updateEncodingSettings(
        settings.copyWith(outputDirectory: result),
      );
    }
  }


  Widget _buildSection(
    BuildContext context, {
    required String title,
    required Widget child,
    bool isNew = false,
  }) {
    final heading = Text(
      title,
      style: Theme.of(context).textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.bold,
          ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (isNew)
          Row(children: [
            Flexible(child: heading),
            const SizedBox(width: 6),
            const NewBadge(),
          ])
        else
          heading,
        const SizedBox(height: 12),
        child,
      ],
    );
  }
}

