import 'package:shared_preferences/shared_preferences.dart';

/// How long an encode may make no progress before the worker gives up on it
/// (issue #314), configurable in Settings -> General -> Stalled Jobs.
///
/// The worker's watchdog used to be settable only through
/// `VAPOURBOX_STALL_TIMEOUT_SECS`, which an app started from Finder never
/// sees. The value travels on each encode job (`VideoJob.stallTimeoutSecs`),
/// per machine, never in `EncodingSettings`: a slow network drive belongs to
/// this computer, not to a preset someone shares. The environment variable
/// still overrides it in the worker.
///
/// Stored in seconds, the worker's unit; the panel shows minutes.
class StallTimeoutService {
  static final StallTimeoutService instance = StallTimeoutService._();
  StallTimeoutService._();

  /// For tests: a service with nothing loaded.
  StallTimeoutService.forTesting();

  static const String _prefsKey = 'stallTimeoutSecs';

  /// The worker's own default (`DEFAULT_STALL_TIMEOUT_SECS`), shown while
  /// nothing is saved.
  static const int defaultMinutes = 10;
  static const int minMinutes = 1;
  static const int maxMinutes = 1440;

  /// Shown as NEW until the next feature release (see `WhatsNewService`).
  static const String sinceAppVersion = '1.10.0';

  /// Seconds as saved: null when the user never changed the setting, 0 when
  /// the watchdog is off.
  int? _savedSecs;

  /// The minutes last chosen, kept while the watchdog is off so switching it
  /// back on restores them.
  int _minutes = defaultMinutes;

  bool _loaded = false;

  /// What each encode job carries: null (never set: the worker's default),
  /// 0 (never stop) or seconds.
  int? get jobValue => _savedSecs;

  /// Whether a stalled job is stopped at all.
  bool get enabled => _savedSecs != 0;

  /// The limit shown in the panel, in minutes.
  int get minutes => _minutes;

  /// Load the saved value. Safe to call again; only the first call reads
  /// storage.
  Future<void> initialize() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final secs = prefs.getInt(_prefsKey);
      _savedSecs = (secs == null || secs < 0) ? null : secs;
      final minutesKey = prefs.getInt('${_prefsKey}LastMinutes');
      if (_savedSecs != null && _savedSecs! > 0) {
        _minutes = clampMinutes((_savedSecs! / 60).round());
      } else if (minutesKey != null) {
        _minutes = clampMinutes(minutesKey);
      }
    } catch (_) {
      // Unreadable preferences shouldn't stop the app starting; the worker's
      // default is the safe fallback.
      _savedSecs = null;
      _minutes = defaultMinutes;
    }
    _loaded = true;
  }

  static int clampMinutes(int value) =>
      value.clamp(minMinutes, maxMinutes).toInt();

  /// Turn the watchdog off (0) or back on at the last chosen minutes.
  Future<void> setEnabled(bool value) =>
      _save(value ? _minutes * 60 : 0);

  /// Set the limit, clamped to [minMinutes]..[maxMinutes]; turns the
  /// watchdog on.
  Future<void> setMinutes(int value) {
    _minutes = clampMinutes(value);
    return _save(_minutes * 60);
  }

  Future<void> _save(int secs) async {
    _savedSecs = secs;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_prefsKey, secs);
      await prefs.setInt('${_prefsKey}LastMinutes', _minutes);
    } catch (_) {
      // Keep the in-memory choice for this session even if it can't be saved.
    }
  }
}
