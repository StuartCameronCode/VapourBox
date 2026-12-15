import 'dart:async';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../services/theme_service.dart';
import '../../services/timed_preview/timed_preview_protocol.dart';
import 'preview_player.dart';
import 'timed_preview_player_model.dart';
import 'timed_preview_window.dart';

/// The native controls of this window (title, size, close), registered by
/// each runner for the player window's engine only (task #169).
class PreviewWindowControls {
  PreviewWindowControls._();
  static const _channel = MethodChannel('vapourbox/preview_window');

  static Future<void> setTitle(String title) =>
      _call('setTitle', {'title': title});

  static Future<void> setSize(double width, double height) =>
      _call('setSize', {'width': width, 'height': height});

  /// Hides the window. It is never destroyed: destroying it would take
  /// this engine down while libmpv's threads still call into it (they called
  /// a freed callback and crashed the app). The main window shows it again.
  static Future<void> close() => _call('close');

  /// [onRequested] runs when the user closes the window (its close button,
  /// Cmd+W, Alt+F4); the runner has already hidden it.
  static void onCloseRequested(Future<void> Function() onRequested) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'closeRequested') await onRequested();
      return null;
    });
  }

  /// Cosmetic calls: a failure is logged and otherwise ignored.
  static Future<void> _call(String method, [Object? args]) async {
    try {
      await _channel.invokeMethod(method, args);
    } catch (e) {
      debugPrint('preview window: $method failed: $e');
    }
  }
}

/// The player window's `main` (task #169). It registers no plugin but the
/// ones its runner gave it: no window_manager, no shared_preferences, so the
/// theme comes from the main window in [args].
///
/// [onModel] lets a development check watch the window's state.
Future<void> runTimedPreviewWindow(
  Map<String, dynamic> args, {
  void Function(TimedPreviewPlayerModel model)? onModel,
}) async {
  MediaKit.ensureInitialized();
  final theme = AppTheme.fromName(args['theme'] as String?);
  final model = TimedPreviewPlayerModel(MediaKitPreviewPlayer());
  onModel?.call(model);
  runApp(TimedPreviewApp(model: model, theme: theme));
}

class TimedPreviewApp extends StatefulWidget {
  const TimedPreviewApp({super.key, required this.model, required this.theme});

  final TimedPreviewPlayerModel model;
  final AppTheme theme;

  @override
  State<TimedPreviewApp> createState() => _TimedPreviewAppState();
}

class _TimedPreviewAppState extends State<TimedPreviewApp> {
  final _channel = const WindowMethodChannel(timedPreviewChannel);
  bool _closing = false;
  String _title = 'Preview';

  @override
  void initState() {
    super.initState();
    _connect();
  }

  Future<void> _connect() async {
    // The native window holds the view only once it has drawn a frame.
    await WidgetsBinding.instance.endOfFrame;
    PreviewWindowControls.onCloseRequested(_close);
    await PreviewWindowControls.setSize(1180, 640);
    await PreviewWindowControls.setTitle(_title);
    await _channel.setMethodCallHandler((call) async {
      final args = call.arguments is Map ? call.arguments as Map : const {};
      switch (call.method) {
        case TimedPreviewMessages.load:
          _closing = false;
          final clip = TimedPreviewLoad.fromMap(args);
          _title = 'Preview — ${clip.title}';
          // The clip first: a status handled while setTitle is awaited then
          // finds it (task #179).
          await widget.model.load(clip);
          await PreviewWindowControls.setTitle(_title);
        case TimedPreviewMessages.status:
          await widget.model.updateStatus(TimedPreviewStatus.fromMap(args));
        case TimedPreviewMessages.clips:
          widget.model.setClips(TimedPreviewClipInfo.listFromMap(args));
        case TimedPreviewMessages.close:
          await _close(notify: false);
      }
      return null;
    });
    try {
      await _channel.invokeMethod(TimedPreviewMessages.ready);
    } catch (_) {
      // The main window replays on its next message anyway.
    }
  }

  /// Hides the window and lets go of the clip; the engine and its player
  /// stay for the next preview.
  Future<void> _close({bool notify = true}) async {
    if (_closing) return;
    _closing = true;
    await PreviewWindowControls.close();
    await widget.model.unload().catchError((_) {});
    if (notify) {
      try {
        await _channel.invokeMethod(TimedPreviewMessages.closed);
      } catch (_) {}
    }
  }

  Future<void> _ask(String method, Map<String, Object?> args) async {
    try {
      await _channel.invokeMethod(method, args);
    } catch (e) {
      debugPrint('preview window: $method not delivered: $e');
    }
  }

  @override
  void dispose() {
    widget.model.player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Preview',
      debugShowCheckedModeBanner: false,
      theme: widget.theme.lightTheme,
      darkTheme: widget.theme.darkTheme,
      themeMode: widget.theme.themeMode,
      home: TimedPreviewWindow(
        model: widget.model,
        onClose: _close,
        onSelectClip: (id) => _ask(TimedPreviewMessages.select, {'clipId': id}),
        onRenameClip: (id, name) =>
            _ask(TimedPreviewMessages.rename, {'clipId': id, 'name': name}),
      ),
    );
  }
}
