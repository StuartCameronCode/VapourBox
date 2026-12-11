import 'dart:async';

import 'package:vapourbox/services/timed_preview/preview_window_host.dart';
import 'package:vapourbox/services/timed_preview/timed_preview_protocol.dart';

/// A player window that records what it is sent (task #169).
class FakePreviewWindowHost implements PreviewWindowHost {
  final sent = <(String, Map<String, Object?>)>[];
  final _closed = StreamController<void>.broadcast();
  final _requests = StreamController<(String, Map<String, Object?>)>.broadcast();
  bool isShown = false;
  int opens = 0;
  int closes = 0;

  @override
  bool get isOpen => isShown;
  @override
  bool get isReady => isShown;
  @override
  Stream<void> get closed => _closed.stream;
  @override
  Stream<(String, Map<String, Object?>)> get requests => _requests.stream;

  /// The window asks for [method] (select, rename).
  Future<void> windowAsks(String method, Map<String, Object?> args) async {
    _requests.add((method, args));
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  @override
  Future<void> open({required String theme}) async {
    isShown = true;
    opens++;
  }

  @override
  Future<void> send(String method, Map<String, Object?> args) async =>
      sent.add((method, args));

  @override
  Future<void> close() async {
    closes++;
    isShown = false;
  }

  /// The user closes the window.
  Future<void> userCloses() async {
    isShown = false;
    _closed.add(null);
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  List<TimedPreviewStatus> get statuses => [
        for (final (m, a) in sent)
          if (m == TimedPreviewMessages.status) TimedPreviewStatus.fromMap(a),
      ];
  /// The last clip list sent.
  List<TimedPreviewClipInfo> get clips {
    for (final (m, a) in sent.reversed) {
      if (m == TimedPreviewMessages.clips) return TimedPreviewClipInfo.listFromMap(a);
    }
    return const [];
  }

  List<TimedPreviewLoad> get loads => [
        for (final (m, a) in sent)
          if (m == TimedPreviewMessages.load) TimedPreviewLoad.fromMap(a),
      ];
}
