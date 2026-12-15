#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

namespace {
// Posted so the refresh runs after Windows finished showing or resizing the
// window, not in the middle of it.
constexpr UINT kRefreshView = WM_APP + 0x40;
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project, bool background)
    : project_(project), background_(background) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  desktop_ = std::make_unique<DesktopIntegration>(GetHandle(), background_);
  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  desktop_->Connect(flutter_controller_->engine()->messenger());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    desktop_->OnFirstFrame();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  desktop_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::RefreshView() {
  const HWND window = GetHandle();
  if (!flutter_controller_ || !window || !IsWindowVisible(window) ||
      IsIconic(window)) {
    return;
  }
  RefreshChildContent(true);
  flutter_controller_->ForceRedraw();
}

void FlutterWindow::ObserveVisibility(HWND hwnd, UINT message,
                                      WPARAM wparam) {
  switch (message) {
    // A window hidden in the tray keeps the Flutter surface from before it was
    // hidden. Display changes while hidden (sleep, monitor off, remote desktop,
    // scale changes) can leave that surface at a stale size, so the view only
    // covers part of the window and stops updating. Rebuild it when the window
    // comes back and after display changes.
    case WM_SHOWWINDOW:
      if (wparam) PostMessage(hwnd, kRefreshView, 0, 0);
      break;
    case WM_DISPLAYCHANGE:
    case WM_DPICHANGED:
      PostMessage(hwnd, kRefreshView, 0, 0);
      break;
    case WM_POWERBROADCAST:
      if (wparam == PBT_APMRESUMEAUTOMATIC) {
        PostMessage(hwnd, kRefreshView, 0, 0);
      }
      break;
    case WM_SIZE:
      // Restoring from minimized does not send WM_SHOWWINDOW.
      if (wparam == SIZE_RESTORED || wparam == SIZE_MAXIMIZED) {
        if (minimized_) PostMessage(hwnd, kRefreshView, 0, 0);
        minimized_ = false;
      } else if (wparam == SIZE_MINIMIZED) {
        minimized_ = true;
      }
      break;
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Hiding in the tray must not trigger the framework's application exit.
  if (desktop_ && desktop_->HandleMessage(message, wparam, lparam)) {
    return 0;
  }
  if (message == kRefreshView) {
    RefreshView();
    return 0;
  }
  ObserveVisibility(hwnd, message, wparam);
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
