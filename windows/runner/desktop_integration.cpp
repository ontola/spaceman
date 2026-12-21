#include "desktop_integration.h"

#include <windowsx.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <iterator>
#include <string>
#include <utility>
#include <vector>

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

// The metrics the tray icon can show, as named in Dart's MenuBarMetric.
constexpr std::pair<const char*, const wchar_t*> kMetrics[] = {
    {"cpu", L"&CPU"},         {"gpu", L"&GPU"},         {"memory", L"&Memory"},
    {"disk", L"&Disk"},       {"network", L"&Network"}, {"icon", L"&Icon only"},
};
constexpr UINT kMetricCommand = 100;

// Whether the taskbar is light, so the tray icon is drawn dark.
bool LightTaskbar() {
  DWORD light = 0;
  DWORD size = sizeof(light);
  return RegGetValueW(
             HKEY_CURRENT_USER,
             L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
             L"SystemUsesLightTheme", RRF_RT_REG_DWORD, nullptr, &light,
             &size) == ERROR_SUCCESS &&
         light != 0;
}

std::wstring Widen(const std::string& text) {
  if (text.empty()) return {};
  const int length = MultiByteToWideChar(CP_UTF8, 0, text.data(),
                                         static_cast<int>(text.size()), nullptr, 0);
  std::wstring wide(length, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                      wide.data(), length);
  return wide;
}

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
    // SpaceMan's own title bar.
    if (call.method_name() == "isMaximized") {
      result->Success(EncodableValue(IsZoomed(window_) != FALSE));
      return;
    }
    if (call.method_name() == "startDrag") {
      result->Success();
      ReleaseCapture();
      SendMessageW(window_, WM_SYSCOMMAND, SC_MOVE | HTCAPTION, 0);
      return;
    }
    if (call.method_name() == "toggleMaximize") {
      PostMessageW(window_, WM_SYSCOMMAND,
                   IsZoomed(window_) ? SC_RESTORE : SC_MAXIMIZE, 0);
      result->Success();
      return;
    }
    if (call.method_name() == "minimize") {
      PostMessageW(window_, WM_SYSCOMMAND, SC_MINIMIZE, 0);
      result->Success();
      return;
    }
    if (call.method_name() == "close") {
      PostMessageW(window_, WM_CLOSE, 0, 0);
      result->Success();
      return;
    }
    if (call.method_name() == "showSystemMenu") {
      result->Success();
      POINT point;
      GetCursorPos(&point);
      const HMENU menu = GetSystemMenu(window_, FALSE);
      const BOOL zoomed = IsZoomed(window_);
      EnableMenuItem(menu, SC_RESTORE, zoomed ? MF_ENABLED : MF_GRAYED);
      EnableMenuItem(menu, SC_MAXIMIZE, zoomed ? MF_GRAYED : MF_ENABLED);
      EnableMenuItem(menu, SC_MOVE, zoomed ? MF_GRAYED : MF_ENABLED);
      EnableMenuItem(menu, SC_SIZE, zoomed ? MF_GRAYED : MF_ENABLED);
      const auto command = TrackPopupMenu(
          menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, point.x, point.y, 0, window_,
          nullptr);
      if (command) PostMessageW(window_, WM_SYSCOMMAND, command, 0);
      return;
    }
    if (call.method_name() == "setStatus") {
      const auto* status = std::get_if<EncodableMap>(args);
      auto text = [&](const char* key) {
        if (!status) return std::string();
        const auto found = status->find(EncodableValue(key));
        if (found == status->end()) return std::string();
        const auto* value = std::get_if<std::string>(&found->second);
        return value ? *value : std::string();
      };
      if (const auto metric = text("metric"); !metric.empty()) metric_ = metric;
      std::vector<double> history;
      if (status) {
        const auto found = status->find(EncodableValue("history"));
        if (found != status->end()) {
          if (const auto* list = std::get_if<flutter::EncodableList>(&found->second)) {
            for (const auto& v : *list) {
              if (const auto* d = std::get_if<double>(&v)) {
                history.push_back(*d);
              } else if (const auto* i = std::get_if<int32_t>(&v)) {
                history.push_back(static_cast<double>(*i));
              }
            }
          }
        }
      }
      const auto title = Widen(text("title"));
      const auto label = Widen(text("label"));
      ShowStatus(label.empty() ? L"SpaceMan" : L"SpaceMan \u00b7 " + title + L" " + label,
                 label, history);
      result->Success();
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
  if (status_icon_) DestroyIcon(status_icon_);
  status_icon_ = nullptr;
}

void DesktopIntegration::ShowStatus(const std::wstring& tip,
                                    const std::wstring& label,
                                    const std::vector<double>& history) {
  if (!icon_.hWnd) return;
  HICON previous = status_icon_;
  status_icon_ = label.empty() ? nullptr : StatusIcon(label, history);
  icon_.hIcon = status_icon_ ? status_icon_
                             : LoadIconW(GetModuleHandleW(nullptr),
                                         MAKEINTRESOURCEW(IDI_APP_ICON));
  wcsncpy_s(icon_.szTip, tip.c_str(), _TRUNCATE);
  icon_.uFlags = NIF_ICON | NIF_TIP | NIF_SHOWTIP | NIF_MESSAGE;
  Shell_NotifyIconW(NIM_MODIFY, &icon_);
  if (previous) DestroyIcon(previous);
}

HICON DesktopIntegration::StatusIcon(const std::wstring& label,
                                     const std::vector<double>& history) {
  const UINT dpi = GetDpiForWindow(window_);
  const int size = GetSystemMetricsForDpi(SM_CXSMICON, dpi);
  const bool light = LightTaskbar();
  const BYTE ink = light ? 0x1A : 0xFF;

  BITMAPINFO info{};
  info.bmiHeader.biSize = sizeof(info.bmiHeader);
  info.bmiHeader.biWidth = size;
  info.bmiHeader.biHeight = -size;  // Top-down rows.
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;
  HDC screen = GetDC(nullptr);
  HDC dc = CreateCompatibleDC(screen);
  ReleaseDC(nullptr, screen);

  // The number, drawn white on black: its brightness is its coverage.
  void* text_bits = nullptr;
  HBITMAP text = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &text_bits, nullptr, 0);
  // The icon itself, with straight (not premultiplied) alpha.
  void* icon_bits = nullptr;
  HBITMAP color = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &icon_bits, nullptr, 0);
  HBITMAP mask = CreateBitmap(size, size, 1, 1, nullptr);
  if (!text || !color || !mask) {
    if (text) DeleteObject(text);
    if (color) DeleteObject(color);
    if (mask) DeleteObject(mask);
    DeleteDC(dc);
    return nullptr;
  }
  auto* glyphs = static_cast<DWORD*>(text_bits);
  auto* pixels = static_cast<DWORD*>(icon_bits);
  std::fill(glyphs, glyphs + size * size, 0);
  std::fill(pixels, pixels + size * size, 0);

  // Only the number for percentages; network speed has no room.
  std::wstring number = label;
  if (!number.empty() && number.back() == L'%') {
    number.pop_back();
  } else {
    number.clear();
  }
  if (!number.empty()) {
    HGDIOBJ old_bitmap = SelectObject(dc, text);
    const int height = -MulDiv(size, number.size() > 2 ? 9 : 12, 16);
    HFONT font = CreateFontW(height, 0, 0, 0, FW_BOLD, FALSE, FALSE, FALSE,
                             DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                             CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY,
                             DEFAULT_PITCH, L"Segoe UI");
    HGDIOBJ old_font = SelectObject(dc, font);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(255, 255, 255));
    RECT box{0, -1, size, size - 1};
    DrawTextW(dc, number.c_str(), static_cast<int>(number.size()), &box,
              DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOCLIP);
    GdiFlush();
    SelectObject(dc, old_font);
    DeleteObject(font);
    SelectObject(dc, old_bitmap);
  }

  // The graph: columns from the bottom, faint behind the number.
  const BYTE graph_alpha = number.empty() ? 0xE0 : 0x60;
  for (int x = 0; x < size; ++x) {
    if (history.empty()) break;
    // Fewer readings than pixels: the newest at the right edge.
    const auto count = static_cast<int>(history.size());
    const int at = count <= size ? x - (size - count) : x * count / size;
    if (at < 0) continue;
    const double value = std::clamp(history[static_cast<size_t>(at)], 0.0, 100.0);
    const int bar = static_cast<int>(std::lround(value / 100.0 * size));
    for (int y = size - bar; y < size; ++y) {
      pixels[y * size + x] = (static_cast<DWORD>(graph_alpha) << 24) |
                             (ink << 16) | (ink << 8) | ink;
    }
  }
  for (int i = 0; i < size * size; ++i) {
    const BYTE coverage = static_cast<BYTE>(glyphs[i] & 0xFF);
    const BYTE alpha = std::max(static_cast<BYTE>(pixels[i] >> 24), coverage);
    pixels[i] = (static_cast<DWORD>(alpha) << 24) | (ink << 16) | (ink << 8) | ink;
  }

  ICONINFO icon{};
  icon.fIcon = TRUE;
  icon.hbmColor = color;
  icon.hbmMask = mask;
  HICON result = CreateIconIndirect(&icon);
  DeleteObject(text);
  DeleteObject(color);
  DeleteObject(mask);
  DeleteDC(dc);
  return result;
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
  HMENU shows = CreatePopupMenu();
  UINT checked = 0;
  for (UINT i = 0; i < std::size(kMetrics); ++i) {
    AppendMenuW(shows, MF_STRING, kMetricCommand + i, kMetrics[i].second);
    if (metric_ == kMetrics[i].first) checked = kMetricCommand + i;
  }
  if (checked) {
    CheckMenuRadioItem(shows, kMetricCommand,
                       kMetricCommand + static_cast<UINT>(std::size(kMetrics)) - 1,
                       checked, MF_BYCOMMAND);
  }
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(shows), L"&Tray shows");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kExit, L"E&xit");
  SetMenuDefaultItem(menu, kPerformance, FALSE);
  SetForegroundWindow(window_);
  const auto item = TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, point.x, point.y, 0, window_, nullptr);
  DestroyMenu(menu);
  PostMessageW(window_, WM_NULL, 0, 0);
  const auto command = static_cast<UINT>(item);
  if (command >= kMetricCommand &&
      command < kMetricCommand + static_cast<UINT>(std::size(kMetrics))) {
    metric_ = kMetrics[command - kMetricCommand].first;
    if (channel_) {
      channel_->InvokeMethod(
          "setMenuBarMetric",
          std::make_unique<flutter::EncodableValue>(metric_));
    }
  } else if (item == kExit) {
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
        const bool was_maximized = maximized_;
        maximized_ = IsZoomed(window_) != FALSE;
        if (!maximized_) GetWindowRect(window_, &bounds_);
        // The title bar swaps maximize and restore.
        if (channel_ && maximized_ != was_maximized) {
          channel_->InvokeMethod(
              "windowMaximized",
              std::make_unique<flutter::EncodableValue>(maximized_));
        }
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
