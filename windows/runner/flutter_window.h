#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "desktop_integration.h"
#include "win32_window.h"

// Hosts the Flutter view and Windows shell integration.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  FlutterWindow(const flutter::DartProject& project, bool background);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // Resizes the Flutter view to the window and asks for a new frame, after
  // the window was shown again or the display changed while it was hidden.
  void RefreshView();

  // Schedules RefreshView for messages that can leave the view stale.
  void ObserveVisibility(HWND hwnd, UINT message, WPARAM wparam);

  // The project to run.
  flutter::DartProject project_;
  const bool background_;
  bool minimized_ = false;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<DesktopIntegration> desktop_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
