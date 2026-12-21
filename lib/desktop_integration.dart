import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Shell integration (the Windows tray, the macOS menu bar) is optional.
/// Other platforms and test runners without the host channel always launch
/// with a visible window.
class DesktopIntegration {
  static const _channel = MethodChannel('spaceman/desktop');

  static bool get _hasTray =>
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.macOS;

  Future<bool> initialize({
    required bool tray,
    required VoidCallback onOpenPerformance,
    ValueChanged<String>? onMenuBarMetric,
  }) async {
    if (!_hasTray) return false;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'openPerformance':
          onOpenPerformance();
        case 'setMenuBarMetric' when onMenuBarMetric != null:
          onMenuBarMetric(call.arguments as String);
        default:
          throw MissingPluginException();
      }
    });
    try {
      return await _channel.invokeMethod<bool>('initialize', tray) ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  // Changing the shortcut must never modify the Windows startup entry.
  Future<bool> setMonitorShortcut(bool enabled) async {
    if (defaultTargetPlatform != TargetPlatform.windows) return false;
    try {
      return await _channel.invokeMethod<bool>('setMonitorShortcut', enabled) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Whether SpaceMan can start at login: always on Windows, from macOS 13
  /// (login items through SMAppService) on a Mac.
  Future<bool> canStartAtLogin() async {
    if (defaultTargetPlatform == TargetPlatform.windows) return true;
    if (defaultTargetPlatform != TargetPlatform.macOS) return false;
    try {
      return await _channel.invokeMethod<bool>('canStartAtLogin') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Only a user action should change the startup registration.
  /// [startWithWindows] is a login item on macOS.
  Future<void> configure({
    required bool tray,
    required bool startWithWindows,
  }) async {
    if (!_hasTray) return;
    await _channel.invokeMethod<void>('configure', {
      'tray': tray,
      'startWithWindows': startWithWindows,
    });
  }

  /// Shows [label] and a graph of [history] (oldest first, 0 to 100) in
  /// the macOS menu bar, or only the icon when [label] is null. [metric]
  /// is checked in the icon's menu.
  Future<void> setMenuBarStatus({
    required String metric,
    String? title,
    String? label,
    List<double> history = const [],
  }) async {
    if (defaultTargetPlatform != TargetPlatform.macOS) return;
    try {
      await _channel.invokeMethod<void>('setStatus', {
        'metric': metric,
        'title': title,
        'label': label,
        'history': history,
      });
    } on MissingPluginException {
      // Older hosts and tests have no menu bar.
    } on PlatformException {
      // The graph is decoration; never let it break monitoring.
    }
  }
}
