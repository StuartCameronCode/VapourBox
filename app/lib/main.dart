import 'dart:convert';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:rhttp/rhttp.dart';
import 'package:window_manager/window_manager.dart';

import 'models/filter_registry.dart';
import 'services/advanced_mode_service.dart';
import 'services/addon_service.dart';
import 'services/coreml_cache_service.dart';
import 'services/dependency_manager.dart';
import 'services/encoding_settings_store.dart';
import 'services/hardware_encoder_detector.dart';
import 'services/overwrite_behavior_service.dart';
import 'services/stall_timeout_service.dart';
import 'services/preset_service.dart';
import 'services/temp_directory_service.dart';
import 'services/theme_service.dart';
import 'services/tool_locator.dart';
import 'services/update_checker.dart';
import 'services/whats_new_service.dart';
import 'viewmodels/main_viewmodel.dart';
import 'views/dependency_download_dialog.dart';
import 'views/main_window.dart';
import 'views/timed_preview/timed_preview_app.dart';
import 'views/timed_preview/timed_preview_player_model.dart';
import 'services/timed_preview/timed_preview_protocol.dart';
import 'views/update_available_dialog.dart';

Future<void> main() => runVapourBox();

/// The app's main, with [onPlayerWindow] for a development check of the
/// timed preview's player window (tool/timed_preview_check.dart).
Future<void> runVapourBox({
  void Function(TimedPreviewPlayerModel model)? onPlayerWindow,
}) async {
  WidgetsFlutterBinding.ensureInitialized();

  // The timed preview's player window (task #169) is a second engine running
  // this same main(); it has a window of its own and none of what follows.
  final windowArgs = await windowArguments();
  if (windowArgs['kind'] == timedPreviewWindowKind) {
    await runTimedPreviewWindow(windowArgs, onModel: onPlayerWindow);
    return;
  }

  // Initialize rhttp (required for Rust FFI on Windows)
  await Rhttp.init();

  // Load the temp directory override before anything writes a scratch file
  // (the dependency download on first run is the earliest of them).
  await TempDirectoryService.instance.initialize();
  await CoreMlCacheService.instance.initialize();

  // Read the add-ons before the first preview or job asks the worker for
  // one: loading also adopts files a moved add-on already has on disk
  // (task #176, RestoreFormer++), which the worker would otherwise refuse.
  try {
    await AddonService.instance.load();
  } catch (e) {
    debugPrint('Add-ons could not be read at startup: $e');
  }

  // Load the advanced-mode choice before the first panel builds, so the filter
  // settings don't flash from simple to advanced on startup.
  await AdvancedModeService.instance.initialize();

  // Load the saved theme before the first frame, so it doesn't flash from the
  // default to the user's choice.
  await ThemeService.instance.initialize();

  // Records the previously-installed version (before overwriting it with the
  // current one) so "NEW" badges on filters/parameters can compare against
  // it. Must happen before the first pass list or settings panel builds.
  await WhatsNewService.instance.initialize();

  // Load the saved default for existing output files (issue #85) before the
  // first job can be started.
  await OverwriteBehaviorService.instance.initialize();

  // Load the stall limit (issue #314) before the first job can be started.
  await StallTimeoutService.instance.initialize();

  // Load the output and encoding settings the last session saved (issue
  // #264) before the view model is created, so it starts from them.
  await EncodingSettingsStore.instance.initialize();

  // Initialize window manager for desktop
  await windowManager.ensureInitialized();

  // No backgroundColor: a transparent one makes window_manager set the native
  // window non-opaque, and since the Flutter view only covers the content area
  // that leaves the macOS title bar see-through — a floating title and traffic
  // lights over the desktop. The platform default follows light/dark mode.
  const windowOptions = WindowOptions(
    size: Size(900, 700),
    minimumSize: Size(700, 550),
    center: true,
    skipTaskbar: false,
    titleBarStyle: TitleBarStyle.normal,
    title: 'VapourBox',
  );

  await windowManager.waitUntilReadyToShow(windowOptions, () async {
    await windowManager.show();
    await windowManager.focus();
  });

  runApp(const VapourBoxApp());
}

/// The arguments desktop_multi_window created this engine's window with;
/// empty for the main window.
Future<Map<String, dynamic>> windowArguments() async {
  try {
    final window = await WindowController.fromCurrentEngine();
    if (window.arguments.isEmpty) return const {};
    final decoded = jsonDecode(window.arguments);
    return decoded is Map<String, dynamic> ? decoded : const {};
  } catch (_) {
    return const {};
  }
}

class VapourBoxApp extends StatefulWidget {
  const VapourBoxApp({super.key});

  @override
  State<VapourBoxApp> createState() => _VapourBoxAppState();
}

class _VapourBoxAppState extends State<VapourBoxApp>
    with WidgetsBindingObserver {
  /// The title bar brightness last pushed to the native window, or null while
  /// it is still the platform default.
  Brightness? _windowBrightness;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ThemeService.instance.addListener(_syncWindowBrightness);
    _syncWindowBrightness();
  }

  @override
  void dispose() {
    ThemeService.instance.removeListener(_syncWindowBrightness);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() => _syncWindowBrightness();

  /// The native title bar follows the OS, not Flutter, so a Dark or Monokai
  /// theme on a light system would sit under a light title bar. Push the
  /// theme's brightness to the window — and, once it has been overridden, keep
  /// pushing the system's own when a theme that follows it is chosen, since
  /// the override doesn't undo itself.
  void _syncWindowBrightness() {
    final platform =
        WidgetsBinding.instance.platformDispatcher.platformBrightness;
    final Brightness wanted;
    switch (ThemeService.instance.theme.themeMode) {
      case ThemeMode.light:
        wanted = Brightness.light;
      case ThemeMode.dark:
        wanted = Brightness.dark;
      case ThemeMode.system:
        if (_windowBrightness == null) return;
        wanted = platform;
    }
    if (wanted == _windowBrightness) return;
    _windowBrightness = wanted;
    windowManager.setBrightness(wanted).catchError((_) {
      // Cosmetic only; a platform without it keeps its own title bar.
    });
  }

  @override
  Widget build(BuildContext context) {
    // Above the MaterialApp on purpose, not inside `home`. `showDialog` pushes
    // onto the MaterialApp's Navigator, so a provider placed below it is out of
    // scope for every dialog route — which is how the Settings dialog's
    // advanced-mode switch first came out as a "Could not find the correct
    // Provider" error box. It's a dependency-free singleton, so there is no
    // reason to scope it any lower; anything scoped to the main window (i.e.
    // MainViewModel) still has to be re-provided per dialog, as
    // MainWindow._showSettings does. ThemeService is above it for the same
    // reason, and because MaterialApp itself rebuilds from it.
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<AdvancedModeService>.value(
          value: AdvancedModeService.instance,
        ),
        ChangeNotifierProvider<ThemeService>.value(
          value: ThemeService.instance,
        ),
      ],
      child: Consumer<ThemeService>(
        builder: (context, themeService, _) => _buildApp(themeService.theme),
      ),
    );
  }

  Widget _buildApp(AppTheme appTheme) {
    return MaterialApp(
      title: 'VapourBox',
      debugShowCheckedModeBanner: false,
      theme: appTheme.lightTheme,
      darkTheme: appTheme.darkTheme,
      themeMode: appTheme.themeMode,
      home: const AppStartupWrapper(),
    );
  }
}

/// Wrapper widget that handles dependency checking before showing the main app.
class AppStartupWrapper extends StatefulWidget {
  const AppStartupWrapper({super.key});

  @override
  State<AppStartupWrapper> createState() => _AppStartupWrapperState();
}

class _AppStartupWrapperState extends State<AppStartupWrapper> {
  bool _isReady = false;
  String? _errorMessage;
  /// Set when the installed deps are newer than this build expects. Shown
  /// once, after startup, without blocking the app.
  String? _depsWarning;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  Future<void> _initialize() async {
    try {
      // Check dependencies first
      final status = await DependencyManager.instance.checkDependencies();

      // Installed but unusable: re-downloading would reproduce the same
      // unusable install, so surface the fix instead of looping on a download
      // (issue #50).
      if (status == DependencyStatus.blocked) {
        final problem = await DependencyManager.instance.executabilityProblem();
        setState(() {
          _errorMessage = problem ??
              'The processing dependencies are installed but cannot be run.';
        });
        return;
      }

      // Newer than expected: usable, but never tested against this app build.
      // Warn once and carry on — downloading would be a silent downgrade, and
      // the install routine wipes and replaces, so it would also be destructive.
      if (status == DependencyStatus.newerThanExpected) {
        final installed =
            await DependencyManager.instance.getInstalledVersion();
        final expected = await DependencyManager.instance.getExpectedVersion();
        if (mounted) {
          setState(() {
            _depsWarning =
                'Installed processing dependencies (${installed?.version}) are '
                'newer than the version this build of VapourBox was tested with '
                '(${expected.versionFor(DependencyManager.instance.platformId)}). '
                'They have been kept, but this combination is unverified — if '
                'jobs fail unexpectedly, this is worth mentioning in a report.';
          });
        }
      } else if (status != DependencyStatus.installed) {
        // Dependencies need to be downloaded
        if (mounted) {
          final success = await DependencyDownloadDialog.show(context, status);
          if (!success) {
            // User cancelled, exit app
            setState(() {
              _errorMessage = 'Dependencies are required to run VapourBox.';
            });
            return;
          }
        }
      }

      // Initialize centralized tool locator (must come before services that use it)
      await ToolLocator.instance.initialize();

      // Initialize other services
      await HardwareEncoderDetector.instance.initialize();
      await FilterRegistry.instance.initialize();
      await PresetService.instance.initialize();

      setState(() {
        _isReady = true;
      });

      // Check for updates asynchronously (non-blocking)
      _checkForUpdatesAsync();
    } catch (e) {
      setState(() {
        _errorMessage = e.toString();
      });
    }
  }

  /// Check for updates in the background without blocking startup.
  Future<void> _showDepsWarningAsync() async {
    final message = _depsWarning;
    if (message == null) return;
    _depsWarning = null; // once only
    await Future.delayed(const Duration(milliseconds: 500));
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Unverified dependency version'),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<void> _checkForUpdatesAsync() async {
    // Wait for the next frame to ensure UI is fully built
    await Future.delayed(const Duration(milliseconds: 500));

    // Check if updates are enabled
    final enabled = await UpdateChecker.instance.isEnabled();
    if (!enabled) return;

    // Check for updates
    final updateInfo = await UpdateChecker.instance.checkForUpdates();
    if (updateInfo != null && mounted) {
      // Show update dialog
      UpdateAvailableDialog.show(context, updateInfo);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_errorMessage != null) {
      return _buildErrorScreen();
    }

    if (!_isReady) {
      return _buildLoadingScreen();
    }

    if (_depsWarning != null) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _showDepsWarningAsync());
    }

    // AdvancedModeService is provided above the MaterialApp, so it is in scope
    // here and in every dialog route without being repeated.
    return ChangeNotifierProvider(
      // The Preview button's saved length and a sweep of clips an earlier
      // session left behind (task #169).
      create: (_) => MainViewModel()..timedPreview.initialize(),
      child: const MainWindow(),
    );
  }

  Widget _buildLoadingScreen() {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.video_settings,
              size: 64,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(height: 24),
            Text(
              'VapourBox',
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: 48),
            const SizedBox(
              width: 200,
              child: LinearProgressIndicator(),
            ),
            const SizedBox(height: 16),
            Text(
              'Starting up...',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorScreen() {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.error_outline,
              size: 64,
              color: Colors.red[400],
            ),
            const SizedBox(height: 24),
            Text(
              'Failed to Start',
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: 400,
              child: Text(
                _errorMessage!,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
            const SizedBox(height: 32),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                OutlinedButton(
                  onPressed: () {
                    // Exit app
                    windowManager.close();
                  },
                  child: const Text('Exit'),
                ),
                const SizedBox(width: 16),
                ElevatedButton(
                  onPressed: () {
                    setState(() {
                      _errorMessage = null;
                    });
                    _initialize();
                  },
                  child: const Text('Retry'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
