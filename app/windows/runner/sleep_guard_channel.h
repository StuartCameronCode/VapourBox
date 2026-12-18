#ifndef RUNNER_SLEEP_GUARD_CHANNEL_H_
#define RUNNER_SLEEP_GUARD_CHANNEL_H_

#include <flutter/flutter_engine.h>

// Keeps Windows from going to sleep on its own while VapourBox works
// unattended (issue #322): the "vapourbox/sleep_guard" channel, "hold" and
// "release", called by SleepGuard (Dart). The main engine only.
void RegisterSleepGuardChannel(flutter::FlutterEngine* engine);

#endif  // RUNNER_SLEEP_GUARD_CHANNEL_H_
