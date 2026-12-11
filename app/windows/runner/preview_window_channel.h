#ifndef RUNNER_PREVIEW_WINDOW_CHANNEL_H_
#define RUNNER_PREVIEW_WINDOW_CHANNEL_H_

#include <windows.h>

// The timed preview's player window (task #169): registers only the plugins
// it uses on its engine, and the "vapourbox/preview_window" channel (title,
// size, close), which desktop_multi_window does not offer. Method names
// match PreviewWindowControls (Dart) and the macOS and Linux runners.
void RegisterPreviewWindowCallback(HWND main_window);

#endif  // RUNNER_PREVIEW_WINDOW_CHANNEL_H_
