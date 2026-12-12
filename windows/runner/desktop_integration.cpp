#include "desktop_integration.h"

#include <windowsx.h>

#include <algorithm>
#include <string>

#include "resource.h"

namespace {
constexpr wchar_t kSettings[] = L"Software\\Ontola\\SpaceMan";
constexpr wchar_t kWindowPlacement[] = L"WindowPlacement";
constexpr wchar_t kTrayWindow[] = L"Ontola.SpaceMan.Tray";
constexpr wchar_t kAppWindow[] = L"Ontola.SpaceMan.Window";
constexpr int kMonitorShortcut = 1;
constexpr wchar_t kRunKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr UINT kTrayCallback = WM_APP + 1;
constexpr UINT kShowWindow = WM_APP + 2;
const UINT kTaskbarCreated = RegisterWindowMessageW(L"TaskbarCreated");

struct WindowBounds {
  RECT normal;
  BOOL maximized;
};

bool SetStartup(bool enabled, bool tray) {
  if (!enabled) {
    const auto status =
        RegDeleteKeyValueW(HKEY_CURRENT_USER, kRunKey, L"SpaceMan");
    return status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND;
  }
  wchar_t path[MAX_PATH];
  const DWORD length = GetModuleFileNameW(nullptr, path, MAX_PATH);
  if (!length || length >= MAX_PATH) return false;

  std::wstring command = L"\"" + std::wstring(path) + L"\"";
  if (tray) command += L" --background";
  // A Windows Run command is limited to 260 characters.
  if (command.size() > 260) return false;
  return RegSetKeyValueW(
             HKEY_CURRENT_USER, kRunKey, L"SpaceMan", REG_SZ, command.c_str(),
             static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t))) ==
         ERROR_SUCCESS;
}
}  // namespace

// A direct Performance launch reuses any running monitor. Ordinary launches
// still allow multiple windows unless one is running in the tray.
bool DesktopIntegration::ActivateExisting(bool background, bool performance) {
  struct Lookup {
    const wchar_t* property;
    HWND window;
  } lookup{performance ? kAppWindow : kTrayWindow, nullptr};
  EnumWindows(
      [](HWND window, LPARAM data) -> BOOL {
        auto& match = *reinterpret_cast<Lookup*>(data);
        if (!GetPropW(window, match.property)) return TRUE;
        match.window = window;
        return FALSE;
      },
      reinterpret_cast<LPARAM>(&lookup));
  const HWND existing = lookup.window;
  if (!existing || background) return existing != nullptr;
  DWORD pid = 0;
  GetWindowThreadProcessId(existing, &pid);
  if (pid) AllowSetForegroundWindow(pid);
  return PostMessageW(existing, kShowWindow, performance, 0) != FALSE;
}

DesktopIntegration::DesktopIntegration(HWND window, bool background)
    : window_(window), background_(background) {
  RestoreBounds();
}

DesktopIntegration::~DesktopIntegration() {
  RemovePropW(window_, kAppWindow);
  SetMonitorShortcut(false);
  if (channel_) channel_->SetMethodCallHandler(nullptr);
  RemoveTrayIcon();
}

void DesktopIntegration::RestoreBounds() {
  WindowBounds saved{};
  DWORD bytes = sizeof(saved);
  GetWindowRect(window_, &bounds_);
  if (RegGetValueW(HKEY_CURRENT_USER, kSettings, kWindowPlacement,
                   RRF_RT_REG_BINARY, nullptr, &saved, &bytes) == ERROR_SUCCESS &&
      bytes == sizeof(saved) && !IsRectEmpty(&saved.normal)) {
    bounds_ = saved.normal;
    maximized_ = saved.maximized != FALSE;
  }

  // Window rectangles are in physical screen coordinates, including negative
  // origins on secondary monitors. Fit the window to the remaining work area
  // after a display disconnect or resolution change.
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!GetMonitorInfoW(MonitorFromRect(&bounds_, MONITOR_DEFAULTTONEAREST),
                       &info)) {
    return;
  }
  const auto& work = info.rcWork;
  auto fit = [](LONG& start, LONG& end, LONG low, LONG high) {
    const auto length = std::min<LONGLONG>(
        static_cast<LONGLONG>(end) - start, high - low);
    start = std::clamp(start, low, high - static_cast<LONG>(length));
    end = start + static_cast<LONG>(length);
  };
  fit(bounds_.left, bounds_.right, work.left, work.right);
  fit(bounds_.top, bounds_.bottom, work.top, work.bottom);
  SetWindowPos(window_, nullptr, bounds_.left, bounds_.top,
               bounds_.right - bounds_.left, bounds_.bottom - bounds_.top,
               SWP_NOZORDER | SWP_NOACTIVATE);
}

void DesktopIntegration::SaveBounds() {
  if (!IsWindowVisible(window_)) return;
  const WindowBounds saved{bounds_, maximized_ ? TRUE : FALSE};
  RegSetKeyValueW(HKEY_CURRENT_USER, kSettings, kWindowPlacement, REG_BINARY,
                  &saved, sizeof(saved));
}

void DesktopIntegration::Connect(flutter::BinaryMessenger* messenger) {
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  channel_ = std::make_unique<flutter::MethodChannel<>>(
      messenger, "spaceman/desktop",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    const auto* args = call.arguments();
    if (call.method_name() == "initialize") {
      const auto* tray = std::get_if<bool>(args);
      const bool available = tray && *tray && AddTrayIcon();
      background_ = background_ && available;
      SetPropW(window_, kAppWindow, window_);
      result->Success(EncodableValue(background_));
      return;
    }
    if (call.method_name() == "setMonitorShortcut") {
      const auto* enabled = std::get_if<bool>(args);
      result->Success(EncodableValue(enabled && SetMonitorShortcut(*enabled)));
      return;
    }
    if (call.method_name() == "configure") {
      const auto* settings = std::get_if<EncodableMap>(args);
      if (!settings || settings->count(EncodableValue("tray")) == 0 ||
          settings->count(EncodableValue("startWithWindows")) == 0) {
        result->Error("settings", "Missing Windows settings.");
        return;
      }
      const bool tray = std::get<bool>(settings->at(EncodableValue("tray")));
      const bool startup = std::get<bool>(
          settings->at(EncodableValue("startWithWindows")));
      const bool had_icon = icon_.hWnd != nullptr;
      if (tray && !AddTrayIcon()) {
        result->Error("tray", "Could not create a system tray icon.");
        return;
      }
      if (!SetStartup(startup, tray)) {
        if (!had_icon) RemoveTrayIcon();
        result->Error("startup", "Could not change startup settings.");
        return;
      }
      if (!tray) {
        if (!IsWindowVisible(window_)) Open(false);
        RemoveTrayIcon();
      }
      result->Success();
      return;
    }
    result->NotImplemented();
  });
}

void DesktopIntegration::OnFirstFrame() {
  if (!background_ || !icon_.hWnd) {
    ShowWindow(window_, maximized_ ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
  }
}

bool DesktopIntegration::SetMonitorShortcut(bool enabled) {
  if (enabled == monitor_shortcut_) return true;
  if (enabled) {
    if (!RegisterHotKey(window_, kMonitorShortcut,
                        MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, 'M')) {
      return false;
    }
  } else if (!UnregisterHotKey(window_, kMonitorShortcut)) {
    return false;
  }
  monitor_shortcut_ = enabled;
  return true;
}

bool DesktopIntegration::AddTrayIcon() {
  if (icon_.hWnd) return true;
  icon_.cbSize = sizeof(icon_);
  icon_.hWnd = window_;
  icon_.uID = 1;
  icon_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
  icon_.uCallbackMessage = kTrayCallback;
  icon_.hIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  wcscpy_s(icon_.szTip, L"SpaceMan");
  icon_.uVersion = NOTIFYICON_VERSION_4;
  if (!Shell_NotifyIconW(NIM_ADD, &icon_) ||
      !Shell_NotifyIconW(NIM_SETVERSION, &icon_)) {
    RemoveTrayIcon();
    return false;
  }
  SetPropW(window_, kTrayWindow, window_);
  return true;
}

void DesktopIntegration::RemoveTrayIcon() {
  if (!icon_.hWnd) return;
  RemovePropW(window_, kTrayWindow);
  Shell_NotifyIconW(NIM_DELETE, &icon_);
  icon_.hWnd = nullptr;
}

void DesktopIntegration::Open(bool performance) {
  if (performance) channel_->InvokeMethod("openPerformance", nullptr);
  ShowWindow(window_, IsIconic(window_) ? SW_RESTORE
                                         : maximized_ ? SW_SHOWMAXIMIZED : SW_SHOW);
  SetForegroundWindow(window_);
}

void DesktopIntegration::ShowMenu(POINT point) {
  HMENU menu = CreatePopupMenu();
  if (!menu) return;
  enum { kOpen = 1, kPerformance, kExit };
  AppendMenuW(menu, MF_STRING, kOpen, L"&Open SpaceMan");
  AppendMenuW(menu, MF_STRING, kPerformance,
              monitor_shortcut_ ? L"Open &Performance\tCtrl+Alt+M"
                                : L"Open &Performance");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kExit, L"E&xit");
  SetMenuDefaultItem(menu, kPerformance, FALSE);
  SetForegroundWindow(window_);
  const auto item = TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, point.x, point.y, 0, window_, nullptr);
  DestroyMenu(menu);
  PostMessageW(window_, WM_NULL, 0, 0);
  if (item == kExit) {
    // Let Flutter finish outstanding samples and any update on exit.
    exiting_ = true;
    PostMessageW(window_, WM_CLOSE, 0, 0);
  } else if (item == kOpen || item == kPerformance) {
    Open(item == kPerformance);
  }
}

bool DesktopIntegration::HandleMessage(UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == kTaskbarCreated && icon_.hWnd) {
    // Explorer can restart while the window is hidden.
    RemoveTrayIcon();
    if (!AddTrayIcon() && !IsWindowVisible(window_)) Open(false);
    return true;
  }
  switch (message) {
    case WM_HOTKEY:
      if (!monitor_shortcut_ || wparam != kMonitorShortcut) return false;
      Open(true);
      return true;
    case kShowWindow:
      Open(wparam != 0);
      return true;
    case kTrayCallback:
      if (!icon_.hWnd) return false;
      switch (LOWORD(lparam)) {
        case WM_LBUTTONUP:
        case NIN_SELECT:
        case NIN_KEYSELECT:
          Open(true);
          break;
        case WM_CONTEXTMENU:
          ShowMenu({GET_X_LPARAM(wparam), GET_Y_LPARAM(wparam)});
          break;
      }
      return true;
    case WM_WINDOWPOSCHANGED:
      if (IsWindowVisible(window_) && !IsIconic(window_)) {
        maximized_ = IsZoomed(window_) != FALSE;
        if (!maximized_) GetWindowRect(window_, &bounds_);
      }
      break;
    case WM_CLOSE:
    case WM_SYSCOMMAND:
      if (message == WM_SYSCOMMAND && (wparam & 0xFFF0) != SC_MINIMIZE) break;
      SaveBounds();
      if (icon_.hWnd && !exiting_) {
        ShowWindow(window_, SW_HIDE);
        return true;
      }
      break;
    case WM_EXITSIZEMOVE:
    case WM_QUERYENDSESSION:
      SaveBounds();
      break;
  }
  return false;
}
