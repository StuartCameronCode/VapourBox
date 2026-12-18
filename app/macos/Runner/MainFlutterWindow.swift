import Cocoa
import FlutterMacOS
import desktop_multi_window
import media_kit_libs_macos_video
import media_kit_video
import wakelock_plus

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    // Keeps the Mac out of idle sleep while a queue runs (issue #322). The
    // main engine only: the player window has nothing to hold awake.
    SleepGuardChannel.register(flutterViewController)

    // The timed preview's player window (task #169) runs its own engine.
    // It gets only the plugins it uses: window_manager acts on the main
    // window from any engine, and the rest have no use there.
    FlutterMultiWindowPlugin.setOnWindowCreatedCallback { controller in
      FlutterMultiWindowPlugin.register(
        with: controller.registrar(forPlugin: "FlutterMultiWindowPlugin"))
      MediaKitLibsMacosVideoPlugin.register(
        with: controller.registrar(forPlugin: "MediaKitLibsMacosVideoPlugin"))
      MediaKitVideoPlugin.register(
        with: controller.registrar(forPlugin: "MediaKitVideoPlugin"))
      WakelockPlusMacosPlugin.register(
        with: controller.registrar(forPlugin: "WakelockPlusMacosPlugin"))
      PreviewWindowChannel.register(controller)
    }

    // Closing the main window quits, as it did before there was a second
    // window: AppKit only quits after the *last* window closes, and an open
    // player window would otherwise keep the app running without its main
    // window.
    NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: self, queue: .main
    ) { _ in
      NSApp.terminate(nil)
    }

    super.awakeFromNib()
  }
}

/// Hides the player window instead of closing it (task #169). Closing would
/// destroy its engine while libmpv's threads still call into it: a freed
/// callback, and the whole app crashed (SIGBUS in mpv's `send_event`). The
/// Dart side is told (`closeRequested`), stops the player and tells the main
/// window, which shows the same window for the next preview.
///
/// A full-screen player window leaves full screen before it is hidden:
/// ordered out in full screen, it left its own Space behind, black, until
/// the user switched away and back. Hidden, it hands the focus back to the
/// main window, which brings back the main window's Space (its own full
/// screen included).
final class PreviewWindowCloser: NSObject, NSWindowDelegate {
  let channel: FlutterMethodChannel
  private var hideAfterFullScreen = false

  init(channel: FlutterMethodChannel) {
    self.channel = channel
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    hide(sender)
    channel.invokeMethod("closeRequested", arguments: nil)
    return false
  }

  func hide(_ window: NSWindow) {
    if window.styleMask.contains(.fullScreen) {
      // Finished in windowDidExitFullScreen, after the animation: ordering
      // a window out while it leaves full screen strands the Space too.
      hideAfterFullScreen = true
      window.toggleFullScreen(nil)
      return
    }
    window.orderOut(nil)
    if let main = NSApp.windows.first(where: { $0 is MainFlutterWindow }) {
      main.makeKeyAndOrderFront(nil)
    }
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    guard hideAfterFullScreen, let window = notification.object as? NSWindow else {
      return
    }
    hideAfterFullScreen = false
    hide(window)
  }

  /// Entered full screen again before the exit finished: nothing to hide.
  func windowWillEnterFullScreen(_ notification: Notification) {
    hideAfterFullScreen = false
  }
}

/// The player window's own controls (task #169): desktop_multi_window shows
/// and hides a window, nothing more. Method names match
/// `PreviewWindowControls` (Dart) and the Windows and Linux runners.
enum PreviewWindowChannel {
  /// Kept for the process's life, like the window (NSWindow.delegate is weak).
  private static var closers: [PreviewWindowCloser] = []

  static func register(_ controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "vapourbox/preview_window",
      binaryMessenger: controller.engine.binaryMessenger)
    let closer = PreviewWindowCloser(channel: channel)
    closers.append(closer)
    channel.setMethodCallHandler { [weak controller] call, result in
      guard let window = controller?.view.window else {
        result(FlutterError(code: "no_window", message: nil, details: nil))
        return
      }
      // The window exists once the view is in it; Dart's first call (setSize,
      // after the first frame) installs the close interceptor.
      // Nothing else sets this window's delegate (desktop_multi_window
      // observes notifications instead).
      if window.delegate !== closer {
        window.delegate = closer
        // Over a full-screen main window it opens in that Space, beside it,
        // not on the desktop's; it can still go full screen on its own.
        window.collectionBehavior.insert([.fullScreenAuxiliary, .fullScreenPrimary])
      }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "setTitle":
        window.title = args["title"] as? String ?? ""
        result(nil)
      case "setSize":
        let width = args["width"] as? Double ?? 960
        let height = args["height"] as? Double ?? 640
        window.setContentSize(NSSize(width: width, height: height))
        window.contentMinSize = NSSize(width: 480, height: 360)
        if let main = NSApp.windows.first(where: { $0 is MainFlutterWindow }) {
          let f = main.frame
          window.setFrameOrigin(NSPoint(
            x: f.midX - window.frame.width / 2,
            y: f.midY - window.frame.height / 2))
        } else {
          window.center()
        }
        // desktop_multi_window shows a new window with orderFront, so the
        // main window kept the keyboard: Space started another preview
        // instead of pausing this one. Later shows (window_show) make it key.
        window.makeKeyAndOrderFront(nil)
        result(nil)
      case "close":
        // Hidden, never closed: see PreviewWindowCloser.
        closer.hide(window)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// Keeps the Mac from going to sleep on its own while VapourBox works
/// unattended (issue #322); `SleepGuard` (Dart) decides when.
///
/// `.userInitiated` already contains `.idleSystemSleepDisabled` (stated anyway,
/// as it is the point) and also keeps App Nap off the app while it is held, so
/// a hidden window's timers and the worker's progress are not throttled. It
/// never holds the display awake, and a lid close or Apple menu → Sleep still
/// sleeps the Mac. `pmset -g assertions` lists it as
/// PreventUserIdleSystemSleep, named by the reason.
enum SleepGuardChannel {
  private static var activity: NSObjectProtocol?

  static func register(_ controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "vapourbox/sleep_guard",
      binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "hold":
        let args = call.arguments as? [String: Any] ?? [:]
        let reason = args["reason"] as? String ?? "VapourBox is processing video"
        release()
        activity = ProcessInfo.processInfo.beginActivity(
          options: [.userInitiated, .idleSystemSleepDisabled], reason: reason)
        result(nil)
      case "release":
        release()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func release() {
    if let held = activity {
      ProcessInfo.processInfo.endActivity(held)
      activity = nil
    }
  }
}
