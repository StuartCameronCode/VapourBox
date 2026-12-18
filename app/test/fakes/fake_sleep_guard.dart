import 'package:vapourbox/services/sleep_guard.dart';

/// Records what the view model asks of the sleep guard (issue #322), as the
/// real guard would act on it: only a change reaches the OS.
class FakeSleepGuard implements SleepGuard {
  /// Every hold / release that would have reached the OS, in order, with the
  /// hold's reason (`hold: <reason>` or `release`).
  final List<String> calls = [];

  /// Make each hold fail with this reason.
  String? holdFails;

  bool _held = false;
  bool get held => _held;

  @override
  Future<String?> setHeld(bool held, {required String reason}) async {
    if (held == _held) return null;
    _held = held;
    calls.add(held ? 'hold: $reason' : 'release');
    return held ? holdFails : null;
  }
}
