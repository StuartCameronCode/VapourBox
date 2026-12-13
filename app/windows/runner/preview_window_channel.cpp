#include "preview_window_channel.h"

#include <desktop_multi_window/desktop_multi_window_plugin.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <commctrl.h>
#include <media_kit_libs_windows_video/media_kit_libs_windows_video_plugin_c_api.h>
#include <media_kit_video/media_kit_video_plugin_c_api.h>

#include <memory>
#include <string>
#include <vector>

namespace {

HWND g_main_window = nullptr;

using PreviewChannel = flutter::MethodChannel<flutter::EncodableValue>;

constexpr UINT_PTR kCloseSubclassId = 169;

// Hides the player window and gives the main window the focus back, so
// Windows does not activate whatever was behind the player (another app, or
// nothing, over a maximised main window).
void HidePreview(HWND window) {
  ShowWindow(window, SW_HIDE);
  if (g_main_window && IsWindowVisible(g_main_window)) {
    SetForegroundWindow(g_main_window);
  }
}

// Hides the player window instead of closing it (task #169). Closing would
// destroy its engine while libmpv's threads still call into it: a freed
// callback, and the whole app crashed. Dart is told (closeRequested), stops
// the player and tells the main window, which shows the same window again.
LRESULT CALLBACK HideOnClose(HWND window, UINT message, WPARAM wparam,
                             LPARAM lparam, UINT_PTR, DWORD_PTR ref) {
  if (message == WM_CLOSE) {
    HidePreview(window);
    reinterpret_cast<PreviewChannel*>(ref)->InvokeMethod("closeRequested",
                                                          nullptr);
    return 0;
  }
  return DefSubclassProc(window, message, wparam, lparam);
}

// Channels live as long as the process: a closed window's engine is gone,
// and its channel is then never called.
std::vector<std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>>&
Channels() {
  static std::vector<
      std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>>
      channels;
  return channels;
}

std::wstring Utf8ToWide(const std::string& s) {
  if (s.empty()) return std::wstring();
  int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                              nullptr, 0);
  std::wstring w(n, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                      w.data(), n);
  return w;
}

double NumberArg(const flutter::EncodableMap& args, const char* key,
                 double fallback) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return fallback;
  if (auto d = std::get_if<double>(&it->second)) return *d;
  if (auto i = std::get_if<int32_t>(&it->second)) return *i;
  if (auto l = std::get_if<int64_t>(&it->second)) return static_cast<double>(*l);
  return fallback;
}

void OnWindowCreated(void* raw_controller) {
  auto* controller = static_cast<flutter::FlutterViewController*>(raw_controller);
  auto* engine = controller->engine();
  DesktopMultiWindowPluginRegisterWithRegistrar(
      engine->GetRegistrarForPlugin("DesktopMultiWindowPlugin"));
  MediaKitLibsWindowsVideoPluginCApiRegisterWithRegistrar(
      engine->GetRegistrarForPlugin("MediaKitLibsWindowsVideoPluginCApi"));
  MediaKitVideoPluginCApiRegisterWithRegistrar(
      engine->GetRegistrarForPlugin("MediaKitVideoPluginCApi"));

  HWND view = controller->view()->GetNativeWindow();
  auto channel = std::make_unique<PreviewChannel>(
      engine->messenger(), "vapourbox/preview_window",
      &flutter::StandardMethodCodec::GetInstance());
  PreviewChannel* channel_ptr = channel.get();
  channel->SetMethodCallHandler(
      [view, channel_ptr](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        HWND window = GetAncestor(view, GA_ROOT);
        if (!window) {
          result->Error("no_window");
          return;
        }
        // Dart's first call (setSize, after the first frame) installs the
        // close interceptor; installing it again only updates its data.
        SetWindowSubclass(window, HideOnClose, kCloseSubclassId,
                          reinterpret_cast<DWORD_PTR>(channel_ptr));
        flutter::EncodableMap args;
        if (auto m = std::get_if<flutter::EncodableMap>(call.arguments())) {
          args = *m;
        }
        const std::string& method = call.method_name();
        if (method == "setTitle") {
          std::string title;
          auto it = args.find(flutter::EncodableValue("title"));
          if (it != args.end()) {
            if (auto s = std::get_if<std::string>(&it->second)) title = *s;
          }
          SetWindowTextW(window, Utf8ToWide(title).c_str());
          result->Success();
        } else if (method == "setSize") {
          const double scale = GetDpiForWindow(window) / 96.0;
          RECT rect{0, 0,
                    static_cast<LONG>(NumberArg(args, "width", 960) * scale),
                    static_cast<LONG>(NumberArg(args, "height", 640) * scale)};
          AdjustWindowRectExForDpi(&rect, GetWindowLong(window, GWL_STYLE),
                                   FALSE, GetWindowLong(window, GWL_EXSTYLE),
                                   GetDpiForWindow(window));
          const int w = rect.right - rect.left;
          const int h = rect.bottom - rect.top;
          RECT anchor{};
          if (!g_main_window || !GetWindowRect(g_main_window, &anchor)) {
            MONITORINFO info{sizeof(MONITORINFO)};
            GetMonitorInfo(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST),
                           &info);
            anchor = info.rcWork;
          }
          const int x = (anchor.left + anchor.right - w) / 2;
          const int y = (anchor.top + anchor.bottom - h) / 2;
          SetWindowPos(window, nullptr, x, y, w, h,
                       SWP_NOZORDER | SWP_NOACTIVATE);
          // The player takes the keyboard when it first opens (Space, the
          // arrows), as on macOS, where the new window did not.
          SetForegroundWindow(window);
          result->Success();
        } else if (method == "close") {
          // Hidden, never destroyed: see HideOnClose.
          HidePreview(window);
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
  Channels().push_back(std::move(channel));
}

}  // namespace

void RegisterPreviewWindowCallback(HWND main_window) {
  g_main_window = main_window;
  DesktopMultiWindowSetWindowCreatedCallback(OnWindowCreated);
}
