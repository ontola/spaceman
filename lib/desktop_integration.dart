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
    VoidCallback? onNextMenuBarMetric,
  }) async {
    if (!_hasTray) return false;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'openPerformance':
          onOpenPerformance();
        case 'nextMenuBarMetric' when onNextMenuBarMetric != null:
          onNextMenuBarMetric();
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

  /// Shows [percent] and a graph of [history] (oldest first, 0 to 100)
  /// next to the macOS menu bar icon, or only the icon when [percent] is
  /// null.
  Future<void> setMenuBarStatus({
    String? title,
    double? percent,
    List<double> history = const [],
  }) async {
    if (defaultTargetPlatform != TargetPlatform.macOS) return;
    try {
      await _channel.invokeMethod<void>(
        'setStatus',
        percent == null
            ? null
            : {'title': title, 'percent': percent, 'history': history},
      );
    } on MissingPluginException {
      // Older hosts and tests have no menu bar.
    } on PlatformException {
      // The graph is decoration; never let it break monitoring.
    }
  }
}
