import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:spaceman/app_model.dart';
import 'package:spaceman/app_preferences.dart';
import 'package:spaceman/app_updates.dart';
import 'package:spaceman/desktop_integration.dart';
import 'package:spaceman/history_chart_data.dart';
import 'package:spaceman/main.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';
import 'package:spaceman/widgets/welcome.dart';

import 'support/fake_core.dart';

class _Desktop implements DesktopIntegration {
  VoidCallback? openPerformance;
  ValueChanged<String>? menuBarMetric;
  ValueChanged<String>? toggleMenuBarMetric;
  bool tray = false;
  bool startup = false;
  bool shortcutAvailable = true;
  bool loginItems = true;

  @override
  Future<bool> canStartAtLogin() async => loginItems;
  final shortcutChanges = <bool>[];

  @override
  final fullScreen = ValueNotifier(false);

  @override
  final maximized = ValueNotifier(false);

  @override
  Future<void> startWindowDrag() async {}

  @override
  Future<void> toggleMaximize() async {}

  @override
  Future<void> minimize() async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> showSystemMenu() async {}

  @override
  Future<bool> setMonitorShortcut(bool enabled) async {
    shortcutChanges.add(enabled);
    return !enabled || shortcutAvailable;
  }

  @override
  Future<bool> initialize({
    required bool tray,
    required VoidCallback onOpenPerformance,
    ValueChanged<String>? onMenuBarMetric,
    ValueChanged<String>? onToggleMenuBarMetric,
  }) async {
    openPerformance = onOpenPerformance;
    menuBarMetric = onMenuBarMetric;
    toggleMenuBarMetric = onToggleMenuBarMetric;
    return tray;
  }

  @override
  Future<void> configure({
    required bool tray,
    required bool startWithWindows,
  }) async {
    this.tray = tray;
    startup = startWithWindows;
  }

  final readings = <List<MenuBarReading>>[];

  /// The first reading of each status, as the Windows tray shows it.
  List<(String, String?, List<double>)> get statuses => [
    for (final r in readings)
      (
        r.firstOrNull?.metric ?? 'icon',
        r.firstOrNull?.label,
        r.firstOrNull?.history ?? const <double>[],
      ),
  ];

  @override
  Future<void> setMenuBarStatus(List<MenuBarReading> readings) async =>
      this.readings.add(readings);
}

void main() {
  final core = setUpFakes();
  late Directory tmp;
  late Directory support;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('spaceman_settings');
    support = Directory('${tmp.path}/support')..createSync();
    PathProviderPlatform.instance = FakePathProvider(tmp.path);
    core.reset(root: '${tmp.path}/home');
    Directory(core.root).createSync();
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('restores panels and retention; forgetting a view keeps general preferences', () async {
    final prefs = AppPreferences();
    await prefs.load(support);
    prefs
      ..tab = AppModel.performanceTab
      ..byCore = true
      ..scope = HistoryScope.applications
      ..tray = true
      ..welcomed = true
      ..globalMonitorShortcut = true
      ..retentionMinutes = 360
      ..minutes = 60;
    prefs.expanded.addAll([HistoryMetric.cpu, HistoryMetric.gpu]);
    unawaited(prefs.save());
    prefs.minutes = 360;
    await prefs.save();

    final restored = AppPreferences();
    await restored.load(support);
    expect(restored.tab, AppModel.performanceTab);
    expect(restored.byCore, isTrue);
    expect(restored.scope, HistoryScope.applications);
    expect(restored.minutes, 360);
    expect(restored.expanded, {HistoryMetric.cpu, HistoryMetric.gpu});

    restored.rememberView = false;
    await restored.save();
    final reset = AppPreferences();
    await reset.load(support);
    expect(reset.tab, 0);
    expect(reset.byCore, isFalse);
    expect(reset.scope, HistoryScope.processes);
    expect(reset.minutes, 5);
    expect(reset.expanded, isEmpty);
    expect(reset.tray, isTrue);
    expect(reset.welcomed, isTrue);
    expect(reset.globalMonitorShortcut, isTrue);
    expect(reset.retentionMinutes, 360);
  });

  test('the menu bar shows the chosen metric from live readings only', () {
    final desktop = _Desktop();
    final model = AppModel(desktop: desktop);
    final start = DateTime(2026, 12, 17, 12);
    model.performance.frames.addAll([
      ProcessHistoryFrame(
        time: start,
        processes: const [],
        cpuPercent: 90,
        restored: true,
      ),
      for (var i = 1; i <= 40; i++)
        ProcessHistoryFrame(
          time: start.add(Duration(seconds: 2 * i)),
          processes: const [],
          cpuPercent: i.toDouble(),
          memoryPercent: 50,
          receiveBytesPerSecond: i * 100000,
          sendBytesPerSecond: 0,
          gpus: [
            GpuLoad(name: 'a', busyPercent: 10),
            GpuLoad(name: 'b', busyPercent: 30),
          ],
        ),
    ]);
    model.updateMenuBar();
    expect(desktop.statuses.single, ('icon', null, const <double>[]));

    model.preferences.tray = true;
    model.setMenuBarMetric(MenuBarMetric.cpu);
    final (metric, label, history) = desktop.statuses.last;
    expect(metric, 'cpu');
    expect(label, '40%');
    expect(history, hasLength(AppModel.menuBarSamples));
    expect(history.first, 11);
    expect(history.last, 40);

    // Nothing new to show: no message to the host.
    model.updateMenuBar();
    expect(desktop.statuses, hasLength(2));
    model.setMenuBarMetric(MenuBarMetric.memory);
    expect(desktop.statuses.last.$2, '50%');
    model.setMenuBarMetric(MenuBarMetric.gpu);
    expect(desktop.statuses.last.$2, '30%');
    model.setMenuBarMetric(MenuBarMetric.network);
    expect(desktop.statuses.last.$2, '4.0 MB/s');
    expect(desktop.statuses.last.$3.last, 100);
    expect(desktop.statuses.last.$3.first, closeTo(27.5, 0.01));
  });

  test('an update waiting since the last start installs at this start', () async {
    const setup = 'SpaceMan-Windows-Setup.exe';
    final relaunches = <bool>[];
    var exits = 0;
    AppModel start(String? waiting, int starts) {
      final updates = AppUpdates(
        macOS: false,
        latest: () async => {
          'tag_name': 'v9.0.0',
          'draft': false,
          'prerelease': false,
          'assets': [
            {
              'name': setup,
              'browser_download_url':
                  'https://github.com/ontola/spaceman/releases/download/v9.0.0/$setup',
              'size': 1,
              'digest': 'sha256:${'a' * 64}',
            },
          ],
        },
        prepare: (_) async => (
          install: ({bool relaunch = false}) async => relaunches.add(relaunch),
          discard: () async {},
        ),
      );
      final model = AppModel(updates: updates, desktop: _Desktop())
        ..exitApp = () => exits++;
      model.preferences
        ..readyUpdate = waiting
        ..readyStarts = starts;
      return model;
    }

    Future<void> settle() => Future<void>.delayed(Duration.zero)
        .then((_) => Future<void>.delayed(const Duration(milliseconds: 50)));

    // First start: downloads and remembers it, nothing installs yet.
    final first = start(null, 0);
    await first.startDesktop();
    await settle();
    expect(first.updates.ready, isTrue);
    expect(first.preferences.readyUpdate, '9.0.0');
    expect(relaunches, isEmpty);
    first.dispose();

    // Next start: installs right away and reopens SpaceMan.
    final second = start('9.0.0', 0);
    await second.startDesktop();
    await settle();
    expect(relaunches, [true]);
    expect(exits, 1);
    expect(second.preferences.readyStarts, 1);
    second.dispose();

    // After two failed tries, the banner takes over.
    final third = start('9.0.0', 2);
    await third.startDesktop();
    await settle();
    expect(relaunches, [true]);
    expect(third.updates.ready, isTrue);
    third.dispose();
  });

  test('an installed update is forgotten', () async {
    final model = AppModel(
      updates: AppUpdates(
        latest: () async => {
          'tag_name': 'v0.0.1',
          'draft': false,
          'prerelease': false,
        },
      ),
      desktop: _Desktop(),
    );
    addTearDown(model.dispose);
    model.preferences
      ..readyUpdate = model.updates.version
      ..readyStarts = 1;
    await model.startDesktop();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(model.preferences.readyUpdate, isNull);
    expect(model.preferences.readyStarts, 0);
  });

  test(
    'CPU and memory are the default graphs and the menu bar menu picks another',
    () async {
      final desktop = _Desktop();
      final model = AppModel(desktop: desktop);
      expect(model.preferences.menuBarMetrics, [
        MenuBarMetric.cpu,
        MenuBarMetric.memory,
      ]);
      model.preferences.tray = true;
      await model.startDesktop();
      desktop.menuBarMetric!('disk');
      expect(model.preferences.menuBarMetric, MenuBarMetric.disk);
      expect(desktop.statuses.last.$1, 'disk');
      desktop.menuBarMetric!('unknown');
      expect(model.preferences.menuBarMetric, MenuBarMetric.disk);
    },
  );

  test('the macOS menu bar shows several graphs, each with its icon', () async {
    final desktop = _Desktop();
    final model = AppModel(desktop: desktop);
    model.preferences.tray = true;
    await model.startDesktop();
    desktop.toggleMenuBarMetric!('network');
    expect(model.preferences.menuBarMetrics, [
      MenuBarMetric.cpu,
      MenuBarMetric.memory,
      MenuBarMetric.network,
    ]);
    final shown = desktop.readings.last;
    expect([for (final r in shown) r.metric], ['cpu', 'memory', 'network']);
    expect(shown[1].icon, MenuBarMetric.memory.symbol.codePoint);
    expect(shown[2].title, 'Network');

    desktop.toggleMenuBarMetric!('cpu');
    expect(model.preferences.menuBarMetrics, [
      MenuBarMetric.memory,
      MenuBarMetric.network,
    ]);
    // A single choice, like the Windows tray menu, replaces them all.
    desktop.menuBarMetric!('icon');
    expect(model.preferences.menuBarMetrics, isEmpty);
    expect(desktop.readings.last, isEmpty);
  });

  test(
    'menu bar graphs survive a restart, also from one saved graph',
    () async {
      final file = File('${support.path}/preferences.json');
      final prefs = AppPreferences();
      await prefs.load(support);
      prefs.menuBarMetrics = [MenuBarMetric.gpu, MenuBarMetric.disk];
      await prefs.save();
      final saved = AppPreferences();
      await saved.load(support);
      expect(saved.menuBarMetrics, [MenuBarMetric.gpu, MenuBarMetric.disk]);

      // Saved before the menu bar could show several graphs.
      await file.writeAsString('{"menuBarMetric": "memory"}');
      final old = AppPreferences();
      await old.load(support);
      expect(old.menuBarMetrics, [MenuBarMetric.memory]);
      // Saved before there was a menu bar: the default.
      await file.writeAsString('{"tray": true}');
      final fresh = AppPreferences();
      await fresh.load(support);
      expect(fresh.menuBarMetrics, [MenuBarMetric.cpu, MenuBarMetric.memory]);
      await file.writeAsString('{"menuBarMetric": "icon"}');
      final none = AppPreferences();
      await none.load(support);
      expect(none.menuBarMetrics, isEmpty);
    },
  );

  test('damaged or obsolete settings do not prevent launch', () async {
    final file = File('${support.path}/preferences.json');
    for (final contents in ['{', '[]', 'null']) {
      await file.writeAsString(contents);
      final prefs = AppPreferences();
      await prefs.load(support);
      expect(prefs.minutes, 5);
      expect(prefs.autoUpdates, isTrue);
    }
    await file.writeAsString('''{
      "tab": 999, "retentionMinutes": 60, "minutes": 360,
      "scope": "unknown", "byCore": "yes", "lastCheck": "invalid",
      "expanded": ["cpu", null, 9, "future", "cpu"]
    }''');
    final model = AppModel();
    addTearDown(model.dispose);
    await model.prepare();
    expect(model.tab, 0);
    expect(model.performance.retention, const Duration(hours: 1));
    expect(model.preferences.minutes, 5);
    expect(model.preferences.byCore, isFalse);
    expect(model.preferences.scope, HistoryScope.processes);
    expect(model.preferences.expanded, {HistoryMetric.cpu});
    expect(model.preferences.lastCheck, isNull);
  });

  for (final background in [false, true]) {
    test(
      'opening Performance defers the first scan until Explore (tray: $background)',
      () async {
        final prefs = AppPreferences();
        await prefs.load(support);
        prefs.tab = background ? 0 : AppModel.performanceTab;
        prefs.tray = background;
        await prefs.save();
        final desktop = _Desktop();
        final model = AppModel(desktop: desktop);
        addTearDown(model.dispose);
        await model.prepare();
        expect(await model.startDesktop(), background);
        expect(desktop.shortcutChanges, isEmpty);
        await model.init();
        expect(model.tab, AppModel.performanceTab);
        expect(core.lastScan, isNull);
        final started = Completer<void>();
        model.addListener(() {
          if (model.scanning && !started.isCompleted) started.complete();
        });
        model.showTab(0);
        await started.future.timeout(const Duration(seconds: 5));
        expect(core.lastScan?.root, core.root);
        final scan = core.scan;
        desktop.openPerformance!();
        expect(model.tab, AppModel.performanceTab);
        model.showTab(0);
        await model.preferences.pending;
        expect(core.scan, same(scan));
      },
    );
  }

  test(
    'a busy global shortcut does not block a direct Performance launch',
    () async {
      final desktop = _Desktop()..shortcutAvailable = false;
      final model = AppModel(desktop: desktop);
      addTearDown(model.dispose);
      await model.prepare();
      model.preferences.globalMonitorShortcut = true;
      expect(await model.startDesktop(openPerformance: true), isFalse);
      await model.init();
      expect(desktop.shortcutChanges, [true]);
      expect(model.tab, AppModel.performanceTab);
      expect(core.lastScan, isNull);
    },
  );

  testWidgets(
    'Ctrl+Alt+M opens Performance locally without system-wide registration',
    (tester) async {
      final model = AppModel()
        ..root = core.root
        ..rootNode = core.node(core.root)
        ..treemap = false;
      addTearDown(model.dispose);
      await tester.pumpWidget(SpaceManApp(model: model));
      await tester.pumpAndSettle();
      expect(model.preferences.globalMonitorShortcut, isFalse);
      Future<void> shortcut() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
      }

      await shortcut();
      expect(model.tab, AppModel.performanceTab);
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('Settings'), findsOneWidget);
      await shortcut();
      expect(find.text('Settings'), findsNothing);
      expect(model.tab, AppModel.performanceTab);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('the first-launch welcome applies its choices once', (
    tester,
  ) async {
    final desktop = _Desktop();
    final model = AppModel(desktop: desktop)
      ..root = core.root
      ..rootNode = core.node(core.root)
      ..treemap = false;
    addTearDown(model.dispose);
    await tester.runAsync(model.prepare);
    model
      ..canStartAtLogin = true
      ..welcome = !model.preferences.welcomed;
    await tester.pumpWidget(SpaceManApp(model: model));
    await tester.pumpAndSettle();
    expect(find.text('Welcome to SpaceMan'), findsOneWidget);
    expect(find.text('Start with Windows'), findsOneWidget);
    // Nothing changes before a button is pressed.
    expect(desktop.tray, isFalse);

    await tester.tap(find.text('Send reports and continue'));
    await tester.pumpAndSettle();
    expect(find.text('Welcome to SpaceMan'), findsNothing);
    expect(desktop.tray, isTrue);
    expect(desktop.startup, isTrue);
    expect(model.preferences.crashReports, isTrue);
    expect(model.preferences.welcomed, isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'the welcome can be declined, and hides login items macOS lacks',
    (tester) async {
      final desktop = _Desktop();
      final model = AppModel(desktop: desktop)
        ..root = core.root
        ..rootNode = core.node(core.root)
        ..treemap = false;
      addTearDown(model.dispose);
      await tester.runAsync(model.prepare);
      model.welcome = true;
      await tester.pumpWidget(
        MaterialApp(navigatorKey: model.navigatorKey, home: const Scaffold()),
      );
      unawaited(showWelcome(model));
      await tester.pumpAndSettle();
      expect(find.text('Show in menu bar'), findsOneWidget);
      expect(find.text('Open at login'), findsNothing);
      await tester.tap(find.byType(Switch));
      await tester.pump();
      await tester.tap(find.text('Continue without reports'));
      await tester.pumpAndSettle();
      expect(find.text('Welcome to SpaceMan'), findsNothing);
      expect(model.welcome, isFalse);
      expect(desktop.tray, isFalse);
      expect(model.preferences.tray, isFalse);
      expect(model.preferences.crashReports, isFalse);
      expect(model.preferences.welcomed, isTrue);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('Ctrl+, opens Settings once', (tester) async {
    final model = AppModel()
      ..root = core.root
      ..rootNode = core.node(core.root)
      ..treemap = false;
    addTearDown(model.dispose);
    await tester.pumpWidget(SpaceManApp(model: model));
    await tester.pumpAndSettle();
    Future<void> shortcut() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.comma);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    await shortcut();
    expect(find.text('Settings'), findsOneWidget);
    // Again while open: still one dialog.
    await shortcut();
    expect(find.text('Settings'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  for (final width in [390.0, 1200.0]) {
    testWidgets(
      'settings and update choices from Performance at width $width',
      (tester) async {
        tester.view.physicalSize = Size(width, 850);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        var checks = 0;
        final updates = AppUpdates(
          latest: () async {
            checks++;
            return {'tag_name': 'v0.0.1', 'draft': false, 'prerelease': false};
          },
        );
        final desktop = _Desktop();
        final model = AppModel(updates: updates, desktop: desktop);
        addTearDown(model.dispose);
        model.tab = AppModel.performanceTab;
        model.preferences.minutes = 360;
        model.performance.frames.add(
          ProcessHistoryFrame(
            time: DateTime.now(),
            cpuPercent: 23,
            processes: const [],
          ),
        );
        await tester.pumpWidget(SpaceManApp(model: model));
        await tester.pumpAndSettle();

        Future<void> tap(Finder finder) async {
          await tester.ensureVisible(finder);
          await tester.pumpAndSettle();
          await tester.tap(finder);
          await tester.pumpAndSettle();
        }

        await tap(find.byTooltip('Settings'));
        expect(find.text('Settings'), findsOneWidget);
        await tap(find.text('Remember my view'));
        expect(model.preferences.rememberView, isFalse);
        if (Platform.isWindows) {
          final shortcut = find.text('Use Ctrl+Alt+M system-wide');
          final unavailable = find.textContaining('Ctrl+Alt+M is unavailable');
          desktop.shortcutAvailable = false;
          await tap(shortcut);
          expect(unavailable, findsOneWidget);
          expect(model.preferences.globalMonitorShortcut, isFalse);
          desktop.shortcutAvailable = true;
          await tap(shortcut);
          expect(unavailable, findsNothing);
          expect(model.preferences.globalMonitorShortcut, isTrue);
          await tap(shortcut);
          expect(desktop.shortcutChanges, [true, true, false]);
          expect(model.preferences.globalMonitorShortcut, isFalse);
          expect(desktop.tray, isFalse);
          expect(desktop.startup, isFalse);
          await tap(find.text('Keep running in the system tray'));
          expect(desktop.tray, isTrue);
          expect(desktop.startup, isFalse);
          await tap(find.text('Start with Windows'));
          expect(desktop.startup, isTrue);
        }
        final retention = find.byKey(const ValueKey('history-retention'));
        await tap(retention);
        await tap(find.text('1 h').last);
        await tap(find.text('Cancel'));
        expect(model.preferences.retentionMinutes, 1440);
        expect(model.preferences.minutes, 360);
        await tap(retention);
        await tap(find.text('1 h').last);
        await tap(find.text('Shorten history'));
        expect(model.performance.retention, const Duration(hours: 1));
        expect(model.preferences.minutes, 60);

        expect(checks, 0);
        await tap(find.text('Check for updates'));
        expect(checks, 1);
        expect(find.text('SpaceMan is up to date.'), findsOneWidget);
        expect(model.preferences.autoUpdates, isTrue);
        await tap(find.text('Check automatically'));
        expect(model.preferences.autoUpdates, isFalse);
        await tap(find.text('Check automatically'));
        expect(model.preferences.autoUpdates, isTrue);
        expect(checks, 2);
        await tap(find.byTooltip('Close'));
        expect(find.text('Settings'), findsNothing);
        final range = tester.widget(
          find.byKey(const ValueKey('history-range')),
        );
        expect(
          range is SegmentedButton<int>
              ? range.selected.single
              : (range as DropdownButton<int>).value,
          60,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}
