#include "sleep_guard_channel.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <memory>

namespace {

using SleepChannel = flutter::MethodChannel<flutter::EncodableValue>;

// Kept for the process's life, like the engine it is registered on.
std::unique_ptr<SleepChannel>& Channel() {
  static std::unique_ptr<SleepChannel> channel;
  return channel;
}

}  // namespace

void RegisterSleepGuardChannel(flutter::FlutterEngine* engine) {
  auto& channel = Channel();
  channel = std::make_unique<SleepChannel>(
      engine->messenger(), "vapourbox/sleep_guard",
      &flutter::StandardMethodCodec::GetInstance());
  // The execution state belongs to the thread that sets it. Channel handlers
  // always run on the platform thread, so hold and release use the same one.
  // System sleep only: never ES_DISPLAY_REQUIRED (the screen may turn off)
  // nor ES_AWAYMODE_REQUIRED.
  channel->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        if (call.method_name() == "hold") {
          if (SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED) ==
              0) {
            result->Error("failed", "SetThreadExecutionState failed");
            return;
          }
          result->Success();
        } else if (call.method_name() == "release") {
          SetThreadExecutionState(ES_CONTINUOUS);
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
}
