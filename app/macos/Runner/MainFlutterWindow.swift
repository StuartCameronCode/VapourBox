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
final class PreviewWindowCloser: NSObject, NSWindowDelegate {
  let channel: FlutterMethodChannel

  init(channel: FlutterMethodChannel) {
    self.channel = channel
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    sender.orderOut(nil)
    channel.invokeMethod("closeRequested", arguments: nil)
    return false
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
        result(nil)
      case "close":
        // Hidden, never closed: see PreviewWindowCloser.
        window.orderOut(nil)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
