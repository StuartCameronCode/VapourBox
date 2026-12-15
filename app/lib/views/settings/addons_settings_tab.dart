import 'package:flutter/material.dart';

import '../../services/addon_service.dart';
import '../../services/coreml_cache_service.dart';
import '../../services/whats_new_service.dart';
import '../../widgets/new_badge.dart';
import '../addon_dialogs.dart';

/// Settings → Add-ons: every optional download, grouped by the feature that
/// uses it, with its size, licence and source, installed or not, to install
/// or remove. Installing here and from a feature's prompt is the same
/// [AddonService] call, so both show the same state.
class AddonsSettingsTab extends StatefulWidget {
  final AddonService? service;
  final CoreMlCacheService? cacheService;
  const AddonsSettingsTab({super.key, this.service, this.cacheService});

  /// The app version this tab shipped in, for its "NEW" badge.
  static const sinceAppVersion = '1.5.0';

  /// Whether the tab holds something new since the last update: the tab
  /// itself, or the Core ML model cache section where it is shown.
  static bool get isNew =>
      WhatsNewService.instance.isNew(sinceAppVersion) ||
      (CoreMlCacheService.instance.applies &&
          WhatsNewService.instance.isNew(CoreMlCacheSection.sinceAppVersion));

  @override
  State<AddonsSettingsTab> createState() => _AddonsSettingsTabState();
}

class _AddonsSettingsTabState extends State<AddonsSettingsTab> {
  AddonService get _service => widget.service ?? AddonService.instance;
  String? _error;

  @override
  void initState() {
    super.initState();
    _service.load().then((_) => _service.refresh());
  }

  Future<void> _install(AddonInfo info) async {
    setState(() => _error = null);
    try {
      await _service.install(info.id);
    } catch (e) {
      if (mounted) setState(() => _error = '${info.name}: $e');
    }
  }

  Future<void> _remove(AddonInfo info) async {
    final also = _service.dependants(info.id).map((id) => _service.info(id)!.name).toList();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove ${info.name}?'),
        content: Text([
          'Features that use it will ask to download it again.',
          if (also.isNotEmpty) 'This also removes: ${also.join(', ')}.',
        ].join('\n\n')),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Remove')),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await _service.remove(info.id);
    } catch (e) {
      if (mounted) setState(() => _error = '${info.name}: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: _service,
      builder: (context, _) {
        final byFeature = <String, List<AddonInfo>>{};
        for (final info in _service.catalog) {
          byFeature.putIfAbsent(info.feature, () => []).add(info);
        }
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              'Optional downloads from third parties, for features that need '
              'them. Each is fetched from its own source when you install it '
              'here or first use the feature.',
              style: theme.textTheme.bodySmall,
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
            ],
            for (final MapEntry(key: feature, value: infos) in byFeature.entries) ...[
              const SizedBox(height: 16),
              Text(feature, style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
              for (final info in infos) _row(context, info),
            ],
            if (widget.cacheService?.applies ?? CoreMlCacheService.instance.applies) ...[
              const SizedBox(height: 24),
              CoreMlCacheSection(service: widget.cacheService),
            ],
          ],
        );
      },
    );
  }

  Widget _row(BuildContext context, AddonInfo info) {
    final theme = Theme.of(context);
    final installed = _service.isInstalled(info.id);
    final installing = _service.installingId == info.id;
    final busy = _service.installingId != null;
    final Widget action;
    if (installing) {
      action = TextButton(onPressed: _service.cancel, child: const Text('Cancel'));
    } else if (installed) {
      action = OutlinedButton(
        key: ValueKey('remove-${info.id}'),
        onPressed: busy ? null : () => _remove(info),
        child: const Text('Remove'),
      );
    } else {
      action = FilledButton.tonal(
        key: ValueKey('install-${info.id}'),
        onPressed: busy || info.unavailableReason != null ? null : () => _install(info),
        child: const Text('Install'),
      );
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(child: Text(info.name, style: theme.textTheme.titleSmall)),
                      const SizedBox(width: 8),
                      Text(
                        installed ? 'Installed' : formatAddonSize(info.downloadBytes),
                        style: theme.textTheme.bodySmall?.copyWith(
                            color: installed ? theme.colorScheme.primary : null),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(info.description, style: theme.textTheme.bodySmall),
                  const SizedBox(height: 4),
                  AddonTerms(info: info),
                  if (info.unavailableReason != null)
                    Text(info.unavailableReason!, style: theme.textTheme.bodySmall),
                  if (installing) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(value: _service.progress),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            action,
          ],
        ),
      ),
    );
  }
}

/// The tab's label, with its NEW badge overlaid on the corner rather than set
/// beside it: the tabs share the dialog's width equally, and a pill beside
/// "Add-ons" overflowed its tab by 14 px at the dialog's 600 px.
class AddonsTabLabel extends StatelessWidget {
  const AddonsTabLabel({super.key});

  @override
  Widget build(BuildContext context) {
    return NewCornerBadge(
      visible: AddonsSettingsTab.isNew,
      child: const Text('Add-ons'),
    );
  }
}

/// What Settings says when the Core ML cache's limit is too small for the
/// models in use (task #173).
String coreMlLimitTooSmallText(CoreMlCacheService service) {
  final need = service.neededBytes / (1024 * 1024 * 1024);
  final limit = service.maxMb / 1024;
  String gb(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
  return 'The models you are using need about ${gb(need)} GB; with a limit of ${gb(limit)} GB '
      'one of them is prepared again each time. Choose a larger limit to keep them all.';
}

/// Settings → Add-ons → Core ML model cache (task #171), on Apple Silicon
/// only: keep the models Core ML compiles for the graphics card on disk, up
/// to a size shared by every model, so a job or preview does not compile them
/// again (CodeFormer: 40–45 s on an M1, then under a second; DDColor per
/// render size, task #173). Says when the limit is too small for the models
/// in use ([CoreMlCacheService.limitTooSmall]); advisory only.
class CoreMlCacheSection extends StatefulWidget {
  final CoreMlCacheService? service;
  const CoreMlCacheSection({super.key, this.service});

  /// The app version this section shipped in, for its "NEW" badge.
  static const sinceAppVersion = '1.10.0';

  @override
  State<CoreMlCacheSection> createState() => _CoreMlCacheSectionState();
}

class _CoreMlCacheSectionState extends State<CoreMlCacheSection> {
  CoreMlCacheService get _service => widget.service ?? CoreMlCacheService.instance;
  int? _usage;

  @override
  void initState() {
    super.initState();
    _refreshUsage();
  }

  Future<void> _refreshUsage() async {
    final bytes = await _service.usageBytes();
    if (mounted) setState(() => _usage = bytes);
  }

  static String _size(int mb) => mb % 1024 == 0 ? '${mb ~/ 1024} GB' : '$mb MB';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: _service,
      builder: (context, _) {
        final usage = _usage;
        return Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Flexible(
                              child: Text('Core ML model cache', style: theme.textTheme.titleSmall)),
                          if (WhatsNewService.instance.isNew(CoreMlCacheSection.sinceAppVersion)) ...[
                            const SizedBox(width: 8),
                            const NewBadge(),
                          ],
                        ],
                      ),
                    ),
                    Switch(
                      key: const ValueKey('coreml-cache-enabled'),
                      value: _service.enabled,
                      onChanged: (v) => _service.setEnabled(v),
                    ),
                  ],
                ),
                Text(
                  'On this Mac, AI models run on the graphics card once Core ML has '
                  'prepared them for it. Some take a long time to prepare (CodeFormer '
                  'and DDColor: about a minute) and would be prepared again for every '
                  'preview and job. The cache keeps them prepared on disk (about 1 GB '
                  'each; DDColor once per render size), and they are prepared in the '
                  'background as soon as you choose them.',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Text('Size limit', style: theme.textTheme.bodyMedium),
                    const SizedBox(width: 12),
                    DropdownButton<int>(
                      key: const ValueKey('coreml-cache-limit'),
                      value: CoreMlCacheService.sizeChoicesMb.contains(_service.maxMb)
                          ? _service.maxMb
                          : null,
                      hint: Text(_size(_service.maxMb)),
                      items: [
                        for (final mb in CoreMlCacheService.sizeChoicesMb)
                          DropdownMenuItem(value: mb, child: Text(_size(mb))),
                      ],
                      onChanged: _service.enabled
                          ? (mb) {
                              if (mb != null) _service.setMaxMb(mb);
                            }
                          : null,
                    ),
                    const Spacer(),
                    Text(
                      usage == null ? '' : '${formatAddonSize(usage)} used',
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      key: const ValueKey('coreml-cache-clear'),
                      onPressed: usage == null || usage == 0
                          ? null
                          : () async {
                              await _service.clear();
                              await _refreshUsage();
                            },
                      child: const Text('Clear'),
                    ),
                  ],
                ),
                Text(
                  'Shared by every model; the least recently used is removed first '
                  'when a new one would not fit. A model is removed with its add-on.',
                  style: theme.textTheme.bodySmall,
                ),
                if (_service.lacksSpace) ...[
                  const SizedBox(height: 8),
                  Row(
                    key: const ValueKey('coreml-cache-no-space'),
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.info_outline, size: 16, color: theme.colorScheme.tertiary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Not enough free disk space to keep prepared models: the cache '
                          'needs $coreMlCacheMinFreeGb GB free to store one, so each preview '
                          'prepares it again.',
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    ],
                  ),
                ],
                if (_service.limitTooSmall) ...[
                  const SizedBox(height: 8),
                  Row(
                    key: const ValueKey('coreml-cache-too-small'),
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.info_outline, size: 16, color: theme.colorScheme.tertiary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          coreMlLimitTooSmallText(_service),
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                      if (_service.suggestedMaxMb case final mb?)
                        TextButton(
                          key: const ValueKey('coreml-cache-raise'),
                          onPressed: _service.enabled ? () => _service.setMaxMb(mb) : null,
                          child: Text('Use ${_size(mb)}'),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
