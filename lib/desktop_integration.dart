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
  }) async {
    if (!_hasTray) return false;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'openPerformance') throw MissingPluginException();
      onOpenPerformance();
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

  /// Only a user action should change the startup registration. macOS has
  /// no startup option and ignores [startWithWindows].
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
}
