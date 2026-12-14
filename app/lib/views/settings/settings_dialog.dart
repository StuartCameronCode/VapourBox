import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../about_dialog.dart' as about;
import '../../models/encoding_settings.dart';
import '../../models/video_job.dart';
import '../../services/advanced_mode_service.dart';
import '../../services/dependency_manager.dart';
import '../../services/file_reveal.dart';
import '../../services/hardware_encoder_detector.dart';
import '../../services/overwrite_behavior_service.dart';
import '../../services/stall_timeout_service.dart';
import '../../services/temp_directory_service.dart';
import '../../services/theme_service.dart';
import '../../services/update_checker.dart';
import '../../services/whats_new_service.dart';
import '../../utils/pixel_format.dart';
import '../../viewmodels/main_viewmodel.dart';
import '../../widgets/new_badge.dart';
import '../../widgets/release_notes_text.dart';
import '../../widgets/warning_banner.dart';
import 'addons_settings_tab.dart';
import 'stall_timeout_section.dart';

/// The output colour format explanation, shown in a scrollable dialog.
///
/// Paragraphs, not hand-wrapped lines: the dialog gives it a fixed width and
/// lets it flow, so wrapping is the layout engine's job here.
///
/// Every option's [ChromaSubsampling.label] must appear;
/// `settings_chroma_tooltip_test.dart` fails if a format is added and this text
/// is not updated with it.
const List<(String, String)> chromaFormatHelpSections = [
  (
    'How much colour is stored',
    'Video stores brightness at full resolution but colour at a lower one, '
        'because the eye reads detail mostly from brightness. It is why an '
        'analogue capture or a DVD still looks sharp while carrying a quarter of '
        'the colour information.\n\n'
        '4:2:0 keeps one colour sample per 2x2 block of pixels. 4:2:2 keeps one '
        'per horizontal pair — twice the vertical colour detail. Less colour '
        'means smaller files and wider player support; more of it survives '
        'further editing, and shows up on saturated edges, titles and chroma '
        'keys.',
  ),
  (
    'How finely each sample is graded',
    'Bit depth is the number of levels available per channel: 8-bit gives 256, '
        '10-bit gives 1024. More levels keep gradients — skies, fades, VHS luma '
        'ramps — smooth instead of breaking into visible bands.\n\n'
        'When VapourBox does reduce depth it dithers, so a converted gradient '
        'stays smooth rather than banding.',
  ),
  (
    'Which one to pick',
    'Match source — no conversion, so nothing is lost. The archival choice. '
        'Note that a 10-bit source stays 10-bit: a 10-bit 4:2:2 capture encodes '
        'as H.264 High 4:2:2, and a 10-bit 4:2:0 one as High 10. Correct, but '
        'profiles QuickTime, most browsers and phones refuse to open.\n\n'
        '4:2:0 8-bit — plays on everything. Use it for anything going to '
        "someone else's device, the web, or a TV.\n\n"
        '4:2:0 10-bit — the same universal colour layout with the finer '
        'grading. This is the one to pick for a 10-bit source on an NVIDIA '
        'or Intel GPU encoder: NVENC and QSV encode it with H.265, and none '
        'of them can encode 4:2:2 on most cards. AMF always encodes 8-bit '
        '4:2:0, whatever is chosen here.\n\n'
        '4:2:2 8-bit — keeps the extra colour detail of a 4:2:2 or '
        'analogue-captured source, at 8-bit precision.\n\n'
        '4:2:2 10-bit — keeps the colour detail and the 10-bit grading. Best '
        'when the file is going on for more work; needs a player that handles '
        '10-bit.\n\n'
        '4:4:4 10-bit — no chroma subsampling at all. ProRes 4444 and the '
        'x264/x265 software encoders can store it; AV1 and the GPU encoders '
        'cannot. '
        'Reach for it when the output is going into compositing or keying, '
        'where subsampled chroma shows up on edges. It will not recover colour '
        'a subsampled source never had — on an ordinary capture it just makes '
        'a larger file.\n\n'
        'Some codecs decide this for themselves. ProRes and uncompressed v210 '
        'store their own format (10-bit 4:2:2, or 4:4:4 for ProRes 4444) and '
        'ignore this setting; AV1 stores only 4:2:0, at 8 or 10 bits.',
  ),
];

/// The help affordance beside the output colour format dropdown: click the icon,
/// get the explanation.
///
/// **Deliberately no hover tooltip.** The explanation runs to several paragraphs
/// and a [Tooltip] can neither scroll nor stay on screen at that size, so it went
/// in a dialog; a hover summary on top of that was just a second thing to read
/// past. The icon still carries a `semanticLabel`, so a screen reader announces
/// it without a popup appearing for pointer users. If you are tempted to add a
/// tooltip back: it is the one surface where the obvious styling is wrong —
/// Material's tooltip is *inverted*, light in dark mode, so styling its text with
/// the page's text colour (or a fixed white) gives light-on-light. Use
/// `onInverseSurface` on `inverseSurface`.
///
/// A separate widget so the dialog can be opened and asserted in a test without
/// standing up the whole settings tree.
class ChromaFormatHelpIcon extends StatelessWidget {
  const ChromaFormatHelpIcon({super.key});

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: const Icon(
        Icons.info_outline,
        size: 20,
        semanticLabel: 'About output colour formats',
      ),
      color: Theme.of(context).colorScheme.primary,
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.only(left: 8),
      constraints: const BoxConstraints(),
      onPressed: () => showChromaFormatHelp(context),
    );
  }
}

/// Open the colour format explanation. Scrollable and height-capped, so it fits
/// whatever window the app is in.
Future<void> showChromaFormatHelp(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      return AlertDialog(
        title: const Text('Output colour format'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Two things decide how much colour information the output '
                  'keeps.',
                  style: theme.textTheme.bodyMedium,
                ),
                for (final (heading, body) in chromaFormatHelpSections) ...[
                  const SizedBox(height: 20),
                  Text(
                    heading,
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 6),
                  Text(body,
                      style: theme.textTheme.bodyMedium?.copyWith(height: 1.4)),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      );
    },
  );
}

/// How the colour of a frame is carried from the source file to the output —
/// the mechanics behind the dropdown above, for anyone who wants to know why
/// their file came out the way it did.
///
/// Everything here is a real property of the pipeline, not a simplification.
/// If any of it changes, this text is wrong and
/// `settings_colour_pipeline_help_test.dart` cannot tell — it only checks the
/// sections are present and well-formed.
const List<(String, String)> colourPipelineHelpSections = [
  (
    'Reading the source',
    'VapourBox does not open your file with a VapourSynth source filter. FFmpeg '
        'decodes it and pipes raw planar frames in, which is what makes seeking '
        'frame-accurate.\n\n'
        'The pipe can carry most planar YUV formats directly, so a 10-bit 4:2:2 '
        'ProRes or CineForm arrives at full precision. A format it cannot carry '
        '(RGB, semi-planar, alpha, 4:1:1) is converted on the way in — always '
        'upward, never to less chroma resolution or fewer bits, so reading a '
        'file can never be the thing that degrades it.',
  ),
  (
    'Processing',
    'Filters run in whatever format the frame arrived in. Where a plugin cannot '
        'handle the depth — a couple are 8-bit only, two cap at 10 — the pipeline '
        'converts down for that pass alone and restores the format immediately '
        'after, rather than dropping the whole clip to 8-bit.\n\n'
        'Every threshold, level and offset in the interface is expressed in '
        '8-bit terms (0–255), because that is the vocabulary the filters were '
        'documented in. Those values are rescaled to the actual depth inside the '
        'script, so a brightness or levels adjustment does the same thing to a '
        '10-bit source as to an 8-bit one.',
  ),
  (
    'Converting for output',
    'The colour format you choose above is applied last, after every filter, so '
        'the whole graph runs at the source precision even when the output is '
        '8-bit.\n\n'
        'Reducing depth dithers rather than rounds. Plain rounding turns a '
        'shallow gradient — a sky, a fade, a VHS luma ramp — into visible bands; '
        'error diffusion keeps it smooth.',
  ),
  (
    'What the pipe loses, and what puts it back',
    'The Y4M pipe between VapourSynth and the encoder carries pixels and '
        'nothing else. It strips the pixel aspect ratio and every colour tag — '
        'matrix, primaries, transfer, range — so anything VapourSynth knew about '
        'them is gone by the time the encoder sees the frames.\n\n'
        'They are therefore re-declared on the encoder from the values read out '
        'of your source. Without that the output would be untagged, and an '
        'untagged file is read as BT.601 limited by every player: a BT.709 or '
        'full-range source would come out subtly wrong in colour with nothing to '
        'indicate why. Tags are carried through, never invented — a source that '
        'declares nothing stays undeclared.',
  ),
  (
    'The encoder has the last word',
    'A hardware encoder advertises the formats its driver was built to support, '
        'not the ones the card in your machine actually has. NVENC lists 4:2:2 '
        'because the newest NVIDIA cards can do it; every earlier card rejects '
        'it when the encode starts.\n\n'
        'So the format is chosen for hardware encoders rather than negotiated: '
        'anything they cannot take is converted to 4:2:0 first, keeping 10-bit '
        'precision where the codec allows it (H.265 does, H.264 has no 10-bit '
        'mode at all). AMF is the exception: it always gets 8-bit 4:2:0, because '
        'a card without a 10-bit mode crashes the driver rather than failing. '
        'The job log names the substitution whenever one happens. '
        'A later -pix_fmt in Custom FFmpeg Arguments overrides it, which is the '
        'way to use a mode your card really does have.',
  ),
];

/// The second help affordance beside the colour format dropdown: the same
/// click-to-open dialog pattern as [ChromaFormatHelpIcon], but answering a
/// different question. That one explains what the formats *are* and which to
/// choose; this one explains what the application *does* with them.
///
/// A distinct icon rather than a second `info_outline`, so two adjacent buttons
/// don't look like the same thing twice.
class ColourPipelineHelpIcon extends StatelessWidget {
  const ColourPipelineHelpIcon({super.key});

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: const Icon(
        Icons.schema_outlined,
        size: 20,
        semanticLabel: 'How VapourBox handles colour',
      ),
      color: Theme.of(context).colorScheme.primary,
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.only(left: 4),
      constraints: const BoxConstraints(),
      onPressed: () => showColourPipelineHelp(context),
    );
  }
}

/// Open the colour pipeline explanation. Same shape as [showChromaFormatHelp] —
/// fixed width, scrollable, height-capped by the dialog itself.
Future<void> showColourPipelineHelp(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      return AlertDialog(
        title: const Text('How VapourBox handles colour'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'What happens to a frame between your source file and the '
                  'finished output.',
                  style: theme.textTheme.bodyMedium,
                ),
                for (final (heading, body) in colourPipelineHelpSections) ...[
                  const SizedBox(height: 20),
                  Text(
                    heading,
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 6),
                  Text(body,
                      style: theme.textTheme.bodyMedium?.copyWith(height: 1.4)),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      );
    },
  );
}

/// The Convert codecs the Codec dropdown lists (task #39): those the
/// container can hold, plus the current codec if it can't (a preset saved
/// before the list was filtered), so the dropdown never loses its selected
/// value. That one is shown with [EncodingSettings.audioContainerProblem]
/// as the field's error, and the job is stopped before it starts.
List<AudioCodec> audioCodecChoices(EncodingSettings settings) =>
    AudioCodec.values
        .where((c) =>
            c.supportsContainer(settings.container) || c == settings.audioCodec)
        .toList();

class SettingsDialog extends StatefulWidget {
  /// The tab shown first ([addonsTab], …); 0 is General.
  final int initialTab;
  const SettingsDialog({super.key, this.initialTab = 0});

  /// The Add-ons tab's index, for [initialTab].
  static const addonsTab = 3;

  /// Whether Settings → Output holds something new since the last update: a
  /// codec stamped with [VideoCodec.sinceAppVersion]. Badges the Video Codec
  /// heading and the Output tab. Anything else new in the Output tab must be
  /// added here, so the tab and the Settings button lead to it.
  static bool get isOutputTabNew =>
      VideoCodec.values.any((c) => WhatsNewService.instance.isNew(c.sinceAppVersion));

  /// Whether any Settings tab carries a NEW badge: the toolbar's Settings
  /// button marks itself while this is true.
  static bool get hasNew =>
      isOutputTabNew ||
      isGeneralTabNew ||
      AddonsSettingsTab.isNew;

  /// Whether Settings → General holds something new since the last update:
  /// the Stalled Jobs section (issue #314). Anything else new in the General
  /// tab must be added here.
  static bool get isGeneralTabNew =>
      WhatsNewService.instance.isNew(StallTimeoutService.sinceAppVersion);

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 5, vsync: this, initialIndex: widget.initialTab.clamp(0, 4));
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: 600,
          maxHeight: 700,
        ),
        child: Column(
          children: [
            // Header
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(
                    color:
                        Theme.of(context).colorScheme.outline.withValues(alpha: 0.2),
                  ),
                ),
              ),
              child: Row(
                children: [
                  Text(
                    'Settings',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),

            // Tab bar
            TabBar(
              controller: _tabController,
              tabs: [
                const Tab(child: GeneralTabLabel()),
                const Tab(child: OutputTabLabel()),
                const Tab(text: 'Input'),
                const Tab(child: AddonsTabLabel()),
                const Tab(text: 'Changes'),
              ],
            ),

            // Tab content
            Expanded(
              child: TabBarView(
                controller: _tabController,
                children: const [
                  _GeneralSettingsTab(),
                  _OutputSettingsTab(),
                  _InputSettingsTab(),
                  AddonsSettingsTab(),
                  _ChangesSettingsTab(),
                ],
              ),
            ),

            // Footer
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(
                    color:
                        Theme.of(context).colorScheme.outline.withValues(alpha: 0.2),
                  ),
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Close'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InputSettingsTab extends StatelessWidget {
  const _InputSettingsTab();

  @override
  Widget build(BuildContext context) {
    return Consumer<MainViewModel>(
      builder: (context, viewModel, child) {
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // Field Order
            _buildSection(
              context,
              title: 'Field Order',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    title: const Text('Auto-detect field order'),
                    subtitle: const Text('Use detected field order from video'),
                    value: viewModel.autoFieldOrder,
                    onChanged: (value) {
                      viewModel.setAutoFieldOrder(value);
                    },
                  ),
                  if (!viewModel.autoFieldOrder) ...[
                    const SizedBox(height: 8),
                    SegmentedButton<FieldOrder>(
                      segments: const [
                        ButtonSegment(
                          value: FieldOrder.topFieldFirst,
                          label: Text('TFF (Top Field First)'),
                        ),
                        ButtonSegment(
                          value: FieldOrder.bottomFieldFirst,
                          label: Text('BFF (Bottom Field First)'),
                        ),
                      ],
                      selected: {viewModel.manualFieldOrder},
                      onSelectionChanged: (value) {
                        viewModel.setManualFieldOrder(value.first);
                      },
                    ),
                  ],
                  if (viewModel.videoInfo?.fieldOrder != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Detected: ${viewModel.videoInfo!.fieldOrderDescription}',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: Theme.of(context).colorScheme.primary,
                          ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildSection(
    BuildContext context, {
    required String title,
    required Widget child,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
        ),
        const SizedBox(height: 12),
        child,
      ],
    );
  }
}

/// The app's release history, browsable by version — a vertical list of
/// versions on the left (the "sub-tabs"), the selected one's notes on the
/// right. Only the version list is fetched up front; each release's notes
/// are pulled lazily the first time it's actually selected, and cached in
/// memory afterward so re-selecting is instant.
class _ChangesSettingsTab extends StatefulWidget {
  const _ChangesSettingsTab();

  @override
  State<_ChangesSettingsTab> createState() => _ChangesSettingsTabState();
}

class _ChangesSettingsTabState extends State<_ChangesSettingsTab> {
  List<AppRelease>? _releases;
  bool _loadingList = true;

  String? _selectedTag;
  final Map<String, String?> _notesCache = {};
  bool _loadingNotes = false;

  @override
  void initState() {
    super.initState();
    _loadReleases();
  }

  Future<void> _loadReleases() async {
    final releases = await UpdateChecker.instance.listReleases();
    if (!mounted) return;
    setState(() {
      _releases = releases;
      _loadingList = false;
    });
    if (releases != null && releases.isNotEmpty) {
      _selectRelease(releases.first.tagName);
    }
  }

  Future<void> _selectRelease(String tagName) async {
    setState(() => _selectedTag = tagName);
    if (_notesCache.containsKey(tagName)) return;

    setState(() => _loadingNotes = true);
    final notes = await UpdateChecker.instance.fetchReleaseNotes(tagName);
    if (!mounted) return;
    setState(() {
      _notesCache[tagName] = notes;
      _loadingNotes = false;
    });
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  String _formatDate(DateTime date) {
    return '${date.year.toString().padLeft(4, '0')}-'
        '${date.month.toString().padLeft(2, '0')}-'
        '${date.day.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    if (_loadingList) {
      return const Center(child: CircularProgressIndicator());
    }

    final releases = _releases;
    if (releases == null || releases.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            releases == null
                ? "Couldn't load release history. Check your connection and "
                    'reopen Settings to try again.'
                : 'No release history found.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color:
                      Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
                ),
          ),
        ),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          width: 140,
          child: Container(
            decoration: BoxDecoration(
              border: Border(
                right: BorderSide(
                  color: Theme.of(context).colorScheme.outline.withValues(alpha: 0.2),
                ),
              ),
            ),
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: releases.length,
              itemBuilder: (context, index) =>
                  _buildVersionRow(context, releases[index]),
            ),
          ),
        ),
        Expanded(child: _buildDetail(context)),
      ],
    );
  }

  Widget _buildVersionRow(BuildContext context, AppRelease release) {
    final selected = release.tagName == _selectedTag;
    final isNew = WhatsNewService.instance.isNew(release.version);
    final colorScheme = Theme.of(context).colorScheme;

    return InkWell(
      onTap: () => _selectRelease(release.tagName),
      child: Container(
        color: selected
            ? colorScheme.primaryContainer.withValues(alpha: 0.4)
            : null,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Expanded(
              child: Text(
                'v${release.version}',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                    ),
              ),
            ),
            if (isNew) ...[
              const SizedBox(width: 6),
              const NewBadge(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDetail(BuildContext context) {
    final selectedTag = _selectedTag;
    if (selectedTag == null) return const SizedBox.shrink();

    final release = _releases!.firstWhere((r) => r.tagName == selectedTag);
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  (release.name?.trim().isNotEmpty ?? false)
                      ? release.name!
                      : 'v${release.version}',
                  style: theme.textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.bold),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.open_in_new, size: 18),
                tooltip: 'View on GitHub',
                onPressed: () => _openUrl(release.htmlUrl),
              ),
            ],
          ),
          if (release.publishedAt != null)
            Padding(
              padding: const EdgeInsets.only(top: 2, bottom: 12),
              child: Text(
                _formatDate(release.publishedAt!),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
            ),
          Expanded(
            child: _loadingNotes
                ? const Center(child: CircularProgressIndicator())
                : SingleChildScrollView(
                    child: _notesCache[selectedTag] != null
                        ? ReleaseNotesText(markdown: _notesCache[selectedTag]!)
                        : Text(
                            'No release notes for this version.',
                            style: theme.textTheme.bodyMedium
                                ?.copyWith(height: 1.4),
                          ),
                  ),
          ),
        ],
      ),
    );
  }
}

/// The General tab's label, with its NEW badge overlaid on the corner (as
/// [AddonsTabLabel]).
class GeneralTabLabel extends StatelessWidget {
  const GeneralTabLabel({super.key});

  @override
  Widget build(BuildContext context) => NewCornerBadge(
        visible: SettingsDialog.isGeneralTabNew,
        child: const Text('General'),
      );
}

/// The Output tab's label, with its NEW badge overlaid on the corner (as
/// [AddonsTabLabel]: the tabs share the dialog's width equally).
class OutputTabLabel extends StatelessWidget {
  const OutputTabLabel({super.key});

  @override
  Widget build(BuildContext context) => NewCornerBadge(
        visible: SettingsDialog.isOutputTabNew,
        child: const Text('Output'),
      );
}

class _OutputSettingsTab extends StatefulWidget {
  const _OutputSettingsTab();

  @override
  State<_OutputSettingsTab> createState() => _OutputSettingsTabState();
}

class _OutputSettingsTabState extends State<_OutputSettingsTab> {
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

        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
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

            const SizedBox(height: 24),

            // Video Codec (grouped by family, filtered by container and availability)
            _buildSection(
              context,
              title: 'Video Codec',
              isNew: SettingsDialog.isOutputTabNew,
              child: _buildCodecList(context, viewModel, settings),
            ),

            const SizedBox(height: 24),

            // Encoder Speed (for codecs that support presets)
            if (settings.codec.availablePresets != null)
              _buildSection(
                context,
                title: 'Encoder Speed',
                child: DropdownButtonFormField<String>(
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

            const SizedBox(height: 24),

            // Audio
            _buildSection(
              context,
              title: 'Audio',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Audio Mode Selector
                  SegmentedButton<AudioMode>(
                    segments: AudioMode.values.map((mode) {
                      return ButtonSegment(
                        value: mode,
                        label: Text(mode.displayName),
                      );
                    }).toList(),
                    selected: {settings.audioMode},
                    onSelectionChanged: (value) {
                      viewModel.updateEncodingSettings(
                        settings.copyWith(audioMode: value.first),
                      );
                    },
                  ),
                  // Task #162: a sound that starts after its picture, which
                  // this output will play early (advisory only).
                  if (viewModel.lateSoundWarningText case final warning?) ...[
                    const SizedBox(height: 12),
                    WarningBanner(message: warning),
                  ],

                  // Show codec and quality options when Convert is selected
                  if (settings.audioMode == AudioMode.convert) ...[
                    const SizedBox(height: 16),

                    // Audio Codec Dropdown
                    DropdownButtonFormField<AudioCodec>(
                      value: settings.audioCodec,
                      decoration: InputDecoration(
                        labelText: 'Codec',
                        border: const OutlineInputBorder(),
                        errorText: settings.audioContainerProblem,
                        errorMaxLines: 3,
                      ),
                      items: audioCodecChoices(settings).map((codec) {
                        return DropdownMenuItem(
                          value: codec,
                          child: Text(codec.displayName),
                        );
                      }).toList(),
                      onChanged: (value) {
                        if (value != null) {
                          viewModel.updateEncodingSettings(
                            settings.copyWith(audioCodec: value),
                          );
                        }
                      },
                    ),

                    // Quality preset (only for lossy codecs)
                    if (!settings.audioCodec.isLossless) ...[
                      const SizedBox(height: 16),
                      DropdownButtonFormField<AudioQuality>(
                        value: settings.audioQuality,
                        decoration: const InputDecoration(
                          labelText: 'Quality',
                          border: OutlineInputBorder(),
                        ),
                        items: AudioQuality.values.map((quality) {
                          return DropdownMenuItem(
                            value: quality,
                            child: Text(quality.displayName),
                          );
                        }).toList(),
                        onChanged: (value) {
                          if (value != null) {
                            viewModel.updateEncodingSettings(
                              settings.copyWith(audioQuality: value),
                            );
                          }
                        },
                      ),
                    ],

                    // Lossless indicator
                    if (settings.audioCodec.isLossless) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.3),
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
                            Text(
                              'Lossless codec - no quality loss',
                              style: Theme.of(context).textTheme.bodyMedium,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ],
              ),
            ),

            const SizedBox(height: 24),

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
                    value: settings.chromaSubsampling,
                    decoration: const InputDecoration(
                      labelText: 'Chroma Subsampling',
                      border: OutlineInputBorder(),
                    ),
                    items: ChromaSubsampling.values.map((format) {
                      return DropdownMenuItem(
                        value: format,
                        child: Text(format.displayName),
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

            const SizedBox(height: 24),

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
        );
      },
    );
  }

  /// The frame cache override: off by default, because VapourSynth sizes its
  /// own cache from the machine's memory.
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

    // Editing intermediates: ProRes, then uncompressed v210.
    final supportedIntermediates = [...proresCodecs, ...uncompressedCodecs]
        .where((c) => c.supportsContainer(settings.container))
        .toList();
    if (supportedIntermediates.isNotEmpty) {
      children.add(const SizedBox(height: 8));
      children.add(_buildCodecGroupLabel(context, 'Editing Intermediates'));
      for (final codec in supportedIntermediates) {
        children.add(_buildCodecRadio(context, viewModel, settings, codec));
      }
    }

    // Lossless section
    final supportedLossless = losslessCodecs
        .where((c) => c.supportsContainer(settings.container))
        .toList();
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
        ? 'Not supported in ${settings.container.name.toUpperCase()}'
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

class _GeneralSettingsTab extends StatefulWidget {
  const _GeneralSettingsTab();

  @override
  State<_GeneralSettingsTab> createState() => _GeneralSettingsTabState();
}

class _GeneralSettingsTabState extends State<_GeneralSettingsTab> {
  bool _checkForUpdates = true;
  bool _isLoading = true;

  /// Temp directory override, or null when using the system default. Mirrors
  /// [TempDirectoryService] so the row repaints as soon as it's changed.
  String? _tempOverride;

  /// Mirrors [OverwriteBehaviorService] so the row repaints as soon as it's
  /// changed.
  OverwriteBehavior _overwriteBehavior = OverwriteBehavior.ask;

  @override
  void initState() {
    super.initState();
    _tempOverride = TempDirectoryService.instance.override;
    _overwriteBehavior = OverwriteBehaviorService.instance.behavior;
    _loadSettings();
  }

  Future<void> _setOverwriteBehavior(OverwriteBehavior? value) async {
    if (value == null) return;
    await OverwriteBehaviorService.instance.setBehavior(value);
    if (mounted) {
      setState(() => _overwriteBehavior = value);
    }
  }

  /// Pick a directory for scratch files.
  Future<void> _selectTempDirectory() async {
    final result = await FilePicker.platform.getDirectoryPath(
      dialogTitle: 'Select Temporary Files Directory',
      initialDirectory: _tempOverride,
    );
    if (result != null) {
      await _setTempDirectory(result);
    }
  }

  /// Apply a temp directory choice; null resets to the system default. The
  /// service verifies the directory is writable, so report a failure rather
  /// than storing a path that would break the next job.
  Future<void> _setTempDirectory(String? directory) async {
    try {
      await TempDirectoryService.instance.setOverride(directory);
      if (mounted) {
        setState(() => _tempOverride = TempDirectoryService.instance.override);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Cannot use that directory: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _loadSettings() async {
    final enabled = await UpdateChecker.instance.isEnabled();
    if (mounted) {
      setState(() {
        _checkForUpdates = enabled;
        _isLoading = false;
      });
    }
  }

  Future<void> _setCheckForUpdates(bool value) async {
    setState(() {
      _checkForUpdates = value;
    });
    await UpdateChecker.instance.setEnabled(value);
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _buildSection(
          context,
          title: 'Appearance',
          child: _buildThemePicker(context),
        ),

        const SizedBox(height: 24),

        _buildSection(
          context,
          title: 'Filter Options',
          child: SwitchListTile(
            title: const Text('Show advanced options'),
            subtitle: const Text(
              'Reveal every filter method and parameter. Leave off for a '
              'shorter, curated set of choices.',
            ),
            value: context.watch<AdvancedModeService>().enabled,
            onChanged: (value) =>
                AdvancedModeService.instance.setEnabled(value),
          ),
        ),

        const SizedBox(height: 24),

        _buildSection(
          context,
          title: 'Updates',
          child: SwitchListTile(
            title: const Text('Check for updates on startup'),
            subtitle: const Text('Notify when a new version is available'),
            value: _checkForUpdates,
            onChanged: _setCheckForUpdates,
          ),
        ),

        const SizedBox(height: 24),

        _buildSection(
          context,
          title: 'Temporary Files',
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
                        _tempOverride ??
                            'System default (${TempDirectoryService.instance.systemDefault})',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              fontFamily: 'monospace',
                              fontStyle: _tempOverride == null
                                  ? FontStyle.italic
                                  : FontStyle.normal,
                            ),
                      ),
                    ),
                    if (_tempOverride != null)
                      IconButton(
                        icon: const Icon(Icons.clear),
                        onPressed: () => _setTempDirectory(null),
                        tooltip: 'Reset to system default',
                      ),
                    IconButton(
                      icon: const Icon(Icons.folder_open),
                      onPressed: _selectTempDirectory,
                      tooltip: 'Choose directory',
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'Generated VapourSynth scripts, preview frames, job files, '
                'extracted DVD titles, and the joined copy of a .vob, .mpg or '
                '.ts whose timestamps restart (about the size of the file) are '
                'written here. Point it at a fast drive with room to spare — '
                'DVD extraction alone can need several GB. Takes effect for the '
                'next job.',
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

        const SizedBox(height: 24),

        _buildSection(
          context,
          title: 'Existing Output Files',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final behavior in OverwriteBehavior.values)
                RadioListTile<OverwriteBehavior>(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(behavior.label),
                  subtitle: Text(behavior.description),
                  value: behavior,
                  groupValue: _overwriteBehavior,
                  onChanged: _setOverwriteBehavior,
                ),
              const SizedBox(height: 4),
              Text(
                'What to do when a job\'s output file already exists on disk.',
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

        const SizedBox(height: 24),

        _buildSection(
          context,
          title: 'Stalled Jobs',
          isNew: SettingsDialog.isGeneralTabNew,
          child: const StallTimeoutSection(),
        ),

        const SizedBox(height: 24),

        _buildSection(
          context,
          title: 'About & Feedback',
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.bug_report_outlined),
                title: const Text('Report a bug or give feedback'),
                subtitle: const Text('Opens the issue tracker on GitHub'),
                trailing: const Icon(Icons.open_in_new, size: 18),
                onTap: () => _openIssues(context),
              ),
              ListTile(
                leading: const Icon(Icons.info_outline),
                title: const Text('About VapourBox'),
                subtitle: const Text('Version, licenses and credits'),
                onTap: () => showDialog(
                  context: context,
                  builder: (context) => const about.AboutDialog(),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// One chip per [AppTheme], each with a swatch of its own colours, and the
  /// selected theme's description underneath. Applies immediately.
  Widget _buildThemePicker(BuildContext context) {
    final theme = Theme.of(context);
    final selected = context.watch<ThemeService>().theme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final option in AppTheme.values)
              ChoiceChip(
                avatar: _ThemeSwatch(theme: option),
                label: Text(option.label),
                selected: option == selected,
                showCheckmark: false,
                onSelected: (_) => ThemeService.instance.setTheme(option),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          selected.description,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
      ],
    );
  }

  /// Opens the project's GitHub issues page in the browser, for bug reports and
  /// feedback. The repo comes from `deps-version.json` (the same source the
  /// About dialog uses) so a fork points at its own tracker.
  Future<void> _openIssues(BuildContext context) async {
    var repo = 'StuartCameronCode/VapourBox';
    try {
      final depsInfo = await DependencyManager.instance.getExpectedVersion();
      if (depsInfo.githubRepo.isNotEmpty) repo = depsInfo.githubRepo;
    } catch (_) {
      // Fall back to the default repo — a missing/unreadable pointer file
      // shouldn't stop someone filing a bug.
    }

    final url = 'https://github.com/$repo/issues';
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    } else if (context.mounted) {
      // No handler for https (rare on desktop) — show the URL so it can be
      // copied rather than failing silently.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Could not open a browser. Visit $url'),
          action: SnackBarAction(
            label: 'Copy',
            onPressed: () => Clipboard.setData(ClipboardData(text: url)),
          ),
        ),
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

/// A small circle previewing an [AppTheme]: its surface with its primary
/// colour, or the rainbow for themes that draw one.
class _ThemeSwatch extends StatelessWidget {
  final AppTheme theme;

  const _ThemeSwatch({required this.theme});

  @override
  Widget build(BuildContext context) {
    final brightness = theme.themeMode == ThemeMode.system
        ? MediaQuery.platformBrightnessOf(context)
        : (theme.themeMode == ThemeMode.dark
            ? Brightness.dark
            : Brightness.light);
    final data = brightness == Brightness.dark
        ? theme.darkTheme
        : theme.lightTheme;
    final stripe = data.extension<AppDecorations>()?.accentStripe;

    return Container(
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: data.colorScheme.outline, width: 1),
        gradient: stripe != null
            ? SweepGradient(colors: [...stripe, stripe.first])
            : LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                stops: const [0.5, 0.5],
                colors: [data.colorScheme.surface, data.colorScheme.primary],
              ),
      ),
    );
  }
}
