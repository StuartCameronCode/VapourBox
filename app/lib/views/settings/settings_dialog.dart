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
import '../../services/overwrite_behavior_service.dart';
import '../../services/stall_timeout_service.dart';
import '../../services/temp_directory_service.dart';
import '../../services/theme_service.dart';
import '../../services/update_checker.dart';
import '../../services/whats_new_service.dart';
import '../../viewmodels/main_viewmodel.dart';
import '../../widgets/new_badge.dart';
import '../../widgets/release_notes_text.dart';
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
  static const addonsTab = 2;

  /// Whether any Settings tab carries a NEW badge: the toolbar's Settings
  /// button marks itself while this is true.
  static bool get hasNew =>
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
    _tabController = TabController(length: 4, vsync: this, initialIndex: widget.initialTab.clamp(0, 3));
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
