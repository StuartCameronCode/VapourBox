import 'package:flutter/material.dart';

import '../services/coreml_cache_service.dart';

/// The main window's one-time notice that the Core ML model cache's limit is
/// too small for the models in use (task #173): a SnackBar, never a dialog,
/// with a Settings action that opens Settings → Add-ons.
///
/// Shown once per machine ([CoreMlCacheService.takeLimitNotice] saves it),
/// again only after the user lowers the limit, and never while a job runs
/// ([isProcessing]): it waits until the queue is idle. Advisory only: it
/// blocks nothing and changes no setting.
class CoreMlCacheLimitNotice extends StatefulWidget {
  final Widget child;

  /// Whether a job is running now; the notice waits while it is.
  final bool isProcessing;

  /// Opens Settings at its Add-ons tab.
  final VoidCallback openAddonsSettings;
  final CoreMlCacheService? service;

  const CoreMlCacheLimitNotice({
    super.key,
    required this.child,
    required this.isProcessing,
    required this.openAddonsSettings,
    this.service,
  });

  /// The notice's text.
  static const text = 'The Core ML model cache is too small for the models you are using, so one is '
      'prepared again each time (about a minute). Raise its limit in Settings → Add-ons.';

  @override
  State<CoreMlCacheLimitNotice> createState() => _CoreMlCacheLimitNoticeState();
}

class _CoreMlCacheLimitNoticeState extends State<CoreMlCacheLimitNotice> {
  CoreMlCacheService get _service => widget.service ?? CoreMlCacheService.instance;

  @override
  void initState() {
    super.initState();
    _service.addListener(_check);
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  @override
  void didUpdateWidget(CoreMlCacheLimitNotice old) {
    super.didUpdateWidget(old);
    if (old.service != widget.service) {
      (old.service ?? CoreMlCacheService.instance).removeListener(_check);
      _service.addListener(_check);
    }
    if (old.isProcessing && !widget.isProcessing) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _check());
    }
  }

  @override
  void dispose() {
    _service.removeListener(_check);
    super.dispose();
  }

  void _check() {
    if (!mounted || widget.isProcessing || !_service.limitTooSmall) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null || !_service.takeLimitNotice()) return;
    messenger.showSnackBar(SnackBar(
      key: const ValueKey('coreml-cache-limit-notice'),
      content: const Text(CoreMlCacheLimitNotice.text),
      duration: const Duration(seconds: 12),
      action: SnackBarAction(label: 'Settings', onPressed: widget.openAddonsSettings),
    ));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
