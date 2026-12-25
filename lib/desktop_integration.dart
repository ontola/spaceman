import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// One graph in the menu bar: [label] is the current reading, [history]
/// runs oldest first from 0 to 100, and [icon] is a Material Icons code
/// point drawn beside it.
typedef MenuBarReading = ({
  String metric,
  String title,
  String label,
  List<double> history,
  int icon,
});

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
    ValueChanged<String>? onToggleMenuBarMetric,
  }) async {
    if (!_hasTray) return false;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'openPerformance':
          onOpenPerformance();
        case 'setMenuBarMetric' when onMenuBarMetric != null:
          onMenuBarMetric(call.arguments as String);
        case 'toggleMenuBarMetric' when onToggleMenuBarMetric != null:
          onToggleMenuBarMetric(call.arguments as String);
        case 'windowFullScreen':
          fullScreen.value = call.arguments as bool;
        case 'windowMaximized':
          maximized.value = call.arguments as bool;
        default:
          throw MissingPluginException();
      }
    });
    if (customTitleBar && Platform.isWindows) {
      unawaited(
        _window('isMaximized').then((v) => maximized.value = v == true),
      );
    }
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

  /// Shows [readings] side by side in the macOS menu bar, or only the icon
  /// when there are none. The Windows tray icon shows the first. They are
  /// checked in the icon's menu.
  Future<void> setMenuBarStatus(List<MenuBarReading> readings) async {
    if (!_hasTray) return;
    final first = readings.firstOrNull;
    try {
      await _channel.invokeMethod<void>('setStatus', {
        'metric': first?.metric ?? 'icon',
        'title': first?.title,
        'label': first?.label,
        'history': first?.history ?? const <double>[],
        'readings': [
          for (final r in readings)
            {
              'metric': r.metric,
              'title': r.title,
              'label': r.label,
              'history': r.history,
              'icon': r.icon,
            },
        ],
      });
    } on MissingPluginException {
      // Older hosts and tests have no menu bar.
    } on PlatformException {
      // The graph is decoration; never let it break monitoring.
    }
  }

  /// Whether SpaceMan draws the title bar itself, running the sidebar up to
  /// the top of the window: macOS (behind the traffic lights) and Windows
  /// (with its own caption buttons). Never in tests.
  static bool get customTitleBar =>
      debugCustomTitleBar ??
      ((Platform.isMacOS || Platform.isWindows) &&
          !Platform.environment.containsKey('FLUTTER_TEST'));

  /// Screenshots draw the title bar too.
  @visibleForTesting
  static bool? debugCustomTitleBar;

  /// macOS hides the traffic lights in full screen.
  final fullScreen = ValueNotifier(false);

  /// Windows: whether the window is maximized, for the caption buttons.
  final maximized = ValueNotifier(false);

  Future<Object?> _window(String method) async {
    if (!customTitleBar) return null;
    try {
      return await _channel.invokeMethod<Object>(method);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Moves the window with the mouse, from a press on the title bar.
  Future<void> startWindowDrag() => _window('startDrag');

  /// A double-click on the title bar.
  Future<void> toggleMaximize() => _window('toggleMaximize');

  Future<void> minimize() => _window('minimize');

  Future<void> close() => _window('close');

  /// Windows: the window menu (restore, move, size...), from a right-click
  /// on the title bar.
  Future<void> showSystemMenu() => _window('showSystemMenu');
}
