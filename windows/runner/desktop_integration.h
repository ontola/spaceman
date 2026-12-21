#ifndef RUNNER_DESKTOP_INTEGRATION_H_
#define RUNNER_DESKTOP_INTEGRATION_H_

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <shellapi.h>

#include <memory>
#include <string>
#include <vector>

// Owns the tray icon for precisely the lifetime of the Flutter window.
class DesktopIntegration {
 public:
  static bool ActivateExisting(bool background, bool performance);

  DesktopIntegration(HWND window, bool background);
  ~DesktopIntegration();

  void Connect(flutter::BinaryMessenger* messenger);
  void OnFirstFrame();
  bool HandleMessage(UINT message, WPARAM wparam, LPARAM lparam);

 private:
  void RestoreBounds();
  void SaveBounds();
  bool SetMonitorShortcut(bool enabled);
  bool AddTrayIcon();
  void RemoveTrayIcon();
  void Open(bool performance);
  void ShowMenu(POINT point);
  // Draws [label] over a graph of [history] (0 to 100, oldest first) as the
  // tray icon, or puts back the app icon when [label] is empty.
  void ShowStatus(const std::wstring& tip, const std::wstring& label,
                  const std::vector<double>& history);
  HICON StatusIcon(const std::wstring& label,
                   const std::vector<double>& history);

  HWND window_;
  bool background_;
  bool exiting_ = false;
  bool monitor_shortcut_ = false;
  RECT bounds_{};
  bool maximized_ = false;
  NOTIFYICONDATAW icon_{};
  // What the tray icon shows, as named in Dart's MenuBarMetric.
  std::string metric_ = "cpu";
  HICON status_icon_ = nullptr;
  std::unique_ptr<flutter::MethodChannel<>> channel_;
};

#endif  // RUNNER_DESKTOP_INTEGRATION_H_
