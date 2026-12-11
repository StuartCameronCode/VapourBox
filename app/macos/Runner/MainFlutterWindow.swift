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

/// The player window's own controls (task #169): desktop_multi_window shows
/// and hides a window, nothing more. Method names match
/// `PreviewWindowControls` (Dart) and the Windows and Linux runners.
enum PreviewWindowChannel {
  static func register(_ controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "vapourbox/preview_window",
      binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak controller] call, result in
      guard let window = controller?.view.window else {
        result(FlutterError(code: "no_window", message: nil, details: nil))
        return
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
        window.performClose(nil)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
