import 'dart:async';
import 'dart:convert';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'timed_preview_protocol.dart';

/// The main window's side of the player window (task #169), behind an
/// interface so the controller is tested without a second engine.
abstract interface class PreviewWindowHost {
  /// Opens the window, or brings the open one forward. [theme] is the
  /// `AppTheme` name the window draws with.
  Future<void> open({required String theme});

  /// Sends [method] with [args]; the last load and status are replayed when
  /// the window says it is ready, so nothing sent before that is lost.
  Future<void> send(String method, Map<String, Object?> args);

  /// Closes the window, if open.
  Future<void> close();

  /// Fires when the user closes the window.
  Stream<void> get closed;

  bool get isOpen;

  /// The open window has said it is listening.
  bool get isReady;
}

/// [PreviewWindowHost] on desktop_multi_window.
class MultiWindowPreviewHost implements PreviewWindowHost {
  final _channel = const WindowMethodChannel(timedPreviewChannel);
  final _closed = StreamController<void>.broadcast();
  WindowController? _window;
  bool _ready = false;
  bool _handlerSet = false;
  StreamSubscription<void>? _windowsChanged;
  final Map<String, Map<String, Object?>> _latest = {};

  @override
  bool get isOpen => _window != null;

  @override
  bool get isReady => _window != null && _ready;

  @override
  Stream<void> get closed => _closed.stream;

  @override
  Future<void> open({required String theme}) async {
    if (!_handlerSet) {
      _handlerSet = true;
      await _channel.setMethodCallHandler(_onCall);
      _windowsChanged = onWindowsChanged.listen((_) => _checkStillOpen());
    }
    final window = _window;
    if (window != null) {
      await window.show();
      return;
    }
    _ready = false;
    _window = await WindowController.create(WindowConfiguration(
      hiddenAtLaunch: false,
      arguments: jsonEncode({'kind': timedPreviewWindowKind, 'theme': theme}),
    ));
  }

  Future<void> _checkStillOpen() async {
    final window = _window;
    if (window == null) return;
    final all = await WindowController.getAll();
    if (!all.any((w) => w.windowId == window.windowId)) _forget();
  }

  void _forget() {
    if (_window == null) return;
    _window = null;
    _ready = false;
    _closed.add(null);
  }

  Future<dynamic> _onCall(MethodCall call) async {
    switch (call.method) {
      case TimedPreviewMessages.ready:
        _ready = true;
        for (final method in [TimedPreviewMessages.load, TimedPreviewMessages.status]) {
          final args = _latest[method];
          if (args != null) await _invoke(method, args);
        }
      case TimedPreviewMessages.closed:
        _forget();
    }
    return null;
  }

  @override
  Future<void> send(String method, Map<String, Object?> args) async {
    if (method == TimedPreviewMessages.load) _latest.remove(TimedPreviewMessages.status);
    _latest[method] = args;
    if (_window != null && _ready) await _invoke(method, args);
  }

  Future<void> _invoke(String method, Map<String, Object?> args) async {
    try {
      await _channel.invokeMethod(method, args);
    } catch (e) {
      // The window is closing, or not listening yet; it asks again (ready).
      debugPrint('timed preview: $method not delivered: $e');
    }
  }

  @override
  Future<void> close() async {
    if (_window == null) return;
    await _invoke(TimedPreviewMessages.close, const {});
    _forget();
  }

  void dispose() {
    _windowsChanged?.cancel();
    _closed.close();
  }
}
