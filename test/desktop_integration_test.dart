import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/desktop_integration.dart';
import 'package:spaceman/widgets/title_bar.dart';

void main() {
  const channel = MethodChannel('spaceman/desktop');
  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  testWidgets(
    'the existing tray instance can open Performance without changing startup',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'initialize' ? true : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final desktop = DesktopIntegration();
      var opened = false;
      final background = await desktop.initialize(
        tray: true,
        onOpenPerformance: () => opened = true,
      );
      expect(background, isTrue);
      expect(calls.single.method, 'initialize');
      expect(calls.single.arguments, isTrue);
      expect(opened, isFalse);
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('openPerformance')),
        null,
      );
      expect(opened, isTrue);

      await desktop.configure(tray: true, startWithWindows: false);
      expect(calls.last.method, 'configure');
      expect(calls.last.arguments, {'tray': true, 'startWithWindows': false});
    },
    variant: windows,
  );

  testWidgets(
    'changing the global shortcut calls only its own Windows method',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return calls.length != 1;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final desktop = DesktopIntegration();
      expect(await desktop.setMonitorShortcut(true), isFalse);
      expect(await desktop.setMonitorShortcut(true), isTrue);
      expect(await desktop.setMonitorShortcut(false), isTrue);
      expect(calls.map((c) => c.method), everyElement('setMonitorShortcut'));
      expect(calls.map((c) => c.arguments), [true, true, false]);
    },
    variant: windows,
  );

  testWidgets('a missing shell integration never launches invisibly', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw MissingPluginException(),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final desktop = DesktopIntegration();
    expect(await desktop.setMonitorShortcut(true), isFalse);
    final background = await desktop.initialize(
      tray: true,
      onOpenPerformance: () => fail('Unexpected activation'),
    );
    expect(background, isFalse);
  }, variant: windows);

  testWidgets('full screen removes and restores the title bar space', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final desktop = DesktopIntegration();
    await desktop.initialize(tray: false, onOpenPerformance: () {});
    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            TitleBar(desktop: desktop, sidebarWidth: 272),
            const Text('Content'),
          ],
        ),
      ),
    );
    final content = find.text('Content');
    expect(tester.getTopLeft(content).dy, TitleBar.height);
    for (final fullScreen in [true, false]) {
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(
          MethodCall('windowFullScreen', fullScreen),
        ),
        null,
      );
      await tester.pump();
      expect(tester.getTopLeft(content).dy, fullScreen ? 0 : TitleBar.height);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('the macOS menu bar icon uses the same channel', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'initialize' ? false : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final desktop = DesktopIntegration();
    final background = await desktop.initialize(
      tray: true,
      onOpenPerformance: () {},
    );
    expect(background, isFalse);
    expect(calls.single.arguments, isTrue);
    await desktop.configure(tray: false, startWithWindows: false);
    expect(calls.last.method, 'configure');
    expect(calls.last.arguments, {'tray': false, 'startWithWindows': false});
    // The global shortcut stays Windows only.
    expect(await desktop.setMonitorShortcut(true), isFalse);
    expect(calls, hasLength(2));
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
