import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Keeps the computer from going to sleep on its own while VapourBox works
/// unattended (issue #322): a queue run, a cancel finishing its partial file,
/// the shutdown countdown, a DVD import. `MainViewModel` decides when.
///
/// **System sleep only, never the display.** An overnight encode needs the
/// machine awake, not the screen lit, so this is not `wakelock_plus` (which
/// media_kit brings in for the player window): every one of its
/// implementations keeps the display on. Closing a laptop's lid or choosing
/// Sleep still sleeps it.
///
/// A failure never stops a job: [setHeld] returns the reason, and the caller
/// logs it.
abstract class SleepGuard {
  /// Hold (true) or release (false) the idle-sleep inhibitor. Idempotent:
  /// called on every view-model change, it acts only when [held] differs from
  /// the last request. Returns null when the OS took the request (or there
  /// was nothing to do), else a sentence saying why not.
  Future<String?> setHeld(bool held, {required String reason});
}

/// Starts `systemd-inhibit` (Linux). Injectable so tests can assert the
/// arguments without running it.
typedef InhibitorStarter = Future<Process> Function(
    String executable, List<String> arguments);

/// The method channel the macOS and Windows runners register on the main
/// engine only (`SleepGuardChannel.swift`, `sleep_guard_channel.cpp`).
const sleepGuardChannelName = 'vapourbox/sleep_guard';

class PlatformSleepGuard implements SleepGuard {
  PlatformSleepGuard({
    String? operatingSystem,
    MethodChannel? channel,
    InhibitorStarter? startInhibitor,
  })  : _os = operatingSystem ?? Platform.operatingSystem,
        _channel = channel ?? const MethodChannel(sleepGuardChannelName),
        _start = startInhibitor ?? Process.start;

  final String _os;
  final MethodChannel _channel;
  final InhibitorStarter _start;

  /// The last state asked for; null before the first request.
  bool? _wanted;

  /// Requests run one after another, so a quick hold → release → hold can't
  /// reach the OS out of order.
  Future<String?> _last = Future.value(null);

  /// Linux: the running `systemd-inhibit`, whose lock lasts as long as it.
  Process? _inhibitor;

  /// Linux: how long `systemd-inhibit` must keep running before its lock
  /// counts as taken.
  static const linuxStartupCheck = Duration(milliseconds: 500);

  @override
  Future<String?> setHeld(bool held, {required String reason}) {
    if (_wanted == held || (_wanted == null && !held)) {
      _wanted = held;
      return Future.value(null);
    }
    _wanted = held;
    final next = _last.then((_) => held ? _hold(reason) : _release());
    _last = next.catchError((_) => null);
    return next;
  }

  Future<String?> _hold(String reason) async {
    switch (_os) {
      case 'macos':
      case 'windows':
        return _invoke('hold', {'reason': reason});
      case 'linux':
        return _holdLinux(reason);
      default:
        return 'Keeping the computer awake is not supported on this platform.';
    }
  }

  Future<String?> _release() async {
    switch (_os) {
      case 'macos':
      case 'windows':
        return _invoke('release', null);
      case 'linux':
        await _releaseLinux();
        return null;
      default:
        return null;
    }
  }

  Future<String?> _invoke(String method, Object? arguments) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
      return null;
    } on MissingPluginException {
      return 'this build has no sleep guard ($method)';
    } on PlatformException catch (e) {
      return e.message ?? e.code;
    }
  }

  /// logind's inhibitor lock lasts while `systemd-inhibit` runs, and it runs
  /// while `cat` does: `cat` reads our stdin, so closing it releases the lock,
  /// and so does the app dying (the pipe closes), leaving nothing behind.
  /// A system tool, so the inherited environment, not the worker's (whose
  /// LD_LIBRARY_PATH points into the deps bundle).
  Future<String?> _holdLinux(String reason) async {
    await _releaseLinux();
    try {
      final process = await _start('systemd-inhibit', [
        '--what=idle:sleep',
        '--who=VapourBox',
        '--why=$reason',
        '--mode=block',
        'cat',
      ]);
      // Drain its output so it never blocks on a full pipe; keep stderr's
      // start, which says why when it can't take the lock.
      process.stdout.drain<void>().ignore();
      final errors = StringBuffer();
      process.stderr
          .transform(const SystemEncoding().decoder)
          .listen((text) {
        if (errors.length < 500) errors.write(text);
      }, onError: (Object _) {});
      // Without logind (or when it refuses) it exits at once; a lock that
      // was never taken must not read as held.
      final early = await process.exitCode
          .then<int?>((code) => code)
          .timeout(linuxStartupCheck, onTimeout: () => null);
      if (early != null) {
        final why = errors.toString().trim();
        return 'systemd-inhibit exited with $early'
            '${why.isEmpty ? '' : ': $why'}';
      }
      _inhibitor = process;
      unawaited(process.exitCode.then((_) {
        if (identical(_inhibitor, process)) _inhibitor = null;
      }));
      return null;
    } on ProcessException catch (e) {
      return 'could not run systemd-inhibit: ${e.message}';
    }
  }

  Future<void> _releaseLinux() async {
    final process = _inhibitor;
    if (process == null) return;
    _inhibitor = null;
    try {
      await process.stdin.close();
    } catch (_) {
      // Already gone.
    }
    final exited = await process.exitCode
        .then((_) => true)
        .timeout(const Duration(seconds: 2), onTimeout: () => false);
    if (!exited) process.kill();
  }
}
