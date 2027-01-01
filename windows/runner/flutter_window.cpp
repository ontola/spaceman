#include "flutter_window.h"

#include <commctrl.h>
#include <windowsx.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"

namespace {

// The edge where the window can be resized, as thick as the native frame.
int ResizeBorder(HWND window) {
  const UINT dpi = GetDpiForWindow(window);
  return GetSystemMetricsForDpi(SM_CYFRAME, dpi) +
         GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}

// SpaceMan draws its own title bar, so the Flutter view covers the whole
// window. Its top edge is left to the window, for resizing.
LRESULT CALLBACK ViewProc(HWND view, UINT message, WPARAM wparam, LPARAM lparam,
                          UINT_PTR, DWORD_PTR) {
  if (message == WM_NCHITTEST) {
    const HWND window = GetAncestor(view, GA_ROOT);
    POINT point{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
    ScreenToClient(window, &point);
    if (!IsZoomed(window) && point.y < ResizeBorder(window)) {
      return HTTRANSPARENT;
    }
  }
  return DefSubclassProc(view, message, wparam, lparam);
}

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
  const HWND view = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(view);
  SetWindowSubclass(view, ViewProc, 1, 0);
  // Recalculate the frame without the native title bar (see WM_NCCALCSIZE).
  SetWindowPos(GetHandle(), nullptr, 0, 0, 0, 0,
               SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                   SWP_NOACTIVATE);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    desktop_->OnFirstFrame();
    // Started in the tray: the window was never shown, nor hidden.
    if (!IsWindowVisible(GetHandle())) FitView(false);
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::FitView(bool visible) {
  // Flutter's view only learns that it is hidden from a zero size, as when
  // minimised. Hiding in the tray hides just this window, and the framework
  // would keep drawing every frame. A zero-sized view makes it stop until
  // the window is shown again.
  if (!flutter_controller_ || !flutter_controller_->view()) return;
  RECT rect{};
  if (visible) GetClientRect(GetHandle(), &rect);
  MoveWindow(flutter_controller_->view()->GetNativeWindow(), rect.left,
             rect.top, rect.right - rect.left, rect.bottom - rect.top,
             visible);
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_ && flutter_controller_->view()) {
    RemoveWindowSubclass(flutter_controller_->view()->GetNativeWindow(),
                         ViewProc, 1);
  }
  desktop_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Hiding in the tray must not trigger the framework's application exit.
  if (desktop_ && desktop_->HandleMessage(message, wparam, lparam)) {
    return 0;
  }
  switch (message) {
    case WM_SHOWWINDOW:
      FitView(wparam != 0);
      break;
    case WM_NCCALCSIZE: {
      if (!wparam) break;
      // Keep the native borders and shadow, but not the title bar: SpaceMan
      // draws its own, with the caption buttons.
      auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
      const LONG top = params->rgrc[0].top;
      DefWindowProc(hwnd, message, wparam, lparam);
      params->rgrc[0].top = top;
      // A maximized window hangs over the screen edge by its frame.
      if (IsZoomed(hwnd)) params->rgrc[0].top += ResizeBorder(hwnd);
      return 0;
    }
    case WM_NCHITTEST: {
      const LRESULT hit = DefWindowProc(hwnd, message, wparam, lparam);
      if (hit != HTCLIENT || IsZoomed(hwnd)) return hit;
      POINT point{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      ScreenToClient(hwnd, &point);
      const int border = ResizeBorder(hwnd);
      if (point.y >= border) return hit;
      RECT client;
      GetClientRect(hwnd, &client);
      if (point.x < border * 2) return HTTOPLEFT;
      if (point.x >= client.right - border * 2) return HTTOPRIGHT;
      return HTTOP;
    }
  }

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
