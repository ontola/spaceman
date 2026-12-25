import 'package:flutter_rust_bridge/flutter_rust_bridge.dart'
    show AnyhowException;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/screens/startup.dart';
import 'package:spaceman/src/rust/core/startup.dart';
import 'package:spaceman/startup_impact.dart';

StartupItem item(
  String name, {
  bool enabled = true,
  int memory = 0,
  int running = 0,
  StartupTrigger trigger = StartupTrigger.login,
  List<StartupFlag> flags = const [],
  bool canToggle = true,
  String? publisher,
}) => StartupItem(
  id: 'id-$name',
  name: name,
  command: '"/opt/$name" --background',
  program: '/opt/$name',
  location: '/autostart/$name.desktop',
  kind: StartupKind.registry,
  scope: StartupScope.currentUser,
  trigger: trigger,
  publisher: publisher,
  enabled: enabled,
  canToggle: canToggle,
  needsAdmin: false,
  flags: flags,
  running: running,
  memoryBytes: BigInt.from(memory),
  cpuPercent: running > 0 ? 2.4 : 0,
  cpuMs: BigInt.from(running > 0 ? 41000 : 0),
  ioBytes: BigInt.from(running > 0 ? 120 * 1000 * 1000 : 0),
);

void main() {
  late List<StartupItem> items;
  late List<(String, bool)> switched;
  Object? failure;

  StartupImpacts? impacts;

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StartupScreen(
            impacts: impacts,
            load: () async => List.of(items),
            setEnabled: (id, on) async {
              if (failure != null) throw failure!;
              switched.add((id, on));
              items = [
                for (final i in items)
                  i.id == id
                      ? item(
                          i.name,
                          enabled: on,
                          memory: i.memoryBytes.toInt(),
                          running: i.running,
                        )
                      : i,
              ];
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  setUp(() {
    impacts = null;
    switched = [];
    failure = null;
    items = [
      item(
        'Chat',
        memory: 300 * 1000 * 1000,
        running: 2,
        publisher: 'Chat Inc.',
      ),
      item('Updater', enabled: false),
      item(
        'Leftover',
        flags: [StartupFlag.missingProgram, StartupFlag.unusualLocation],
      ),
      item('Helper', trigger: StartupTrigger.onDemand),
    ];
  });

  testWidgets('lists items with who made them and what they use', (
    tester,
  ) async {
    await pump(tester);
    expect(find.text('2 of 3 on at login · 300 MB in use'), findsOne);
    expect(find.text('Chat'), findsOne);
    expect(find.textContaining('Chat Inc.'), findsOne);
    // Wide: CPU, memory and disk in columns, without an impact column
    // until a login was measured.
    expect(find.text('Memory'), findsNWidgets(2));
    expect(find.text('Impact'), findsNothing);
    expect(find.text('300 MB'), findsOne);
    expect(find.text('2%'), findsOne);
    expect(find.text('120 MB'), findsOne);
    expect(find.text('Program is missing'), findsOne);
    expect(find.text('Runs from a temporary or downloads folder'), findsOne);
    expect(find.text('In the background'), findsOne);
  });

  testWidgets('switching an item off saves it and says when it applies', (
    tester,
  ) async {
    await pump(tester);
    final chatSwitch = find.descendant(
      of: find.byKey(const ValueKey('id-Chat')),
      matching: find.byType(Switch),
    );
    await tester.tap(chatSwitch);
    await tester.pumpAndSettle();
    expect(switched, [('id-Chat', false)]);
    expect(find.text("Won't start from the next login"), findsOne);
    expect(tester.widget<Switch>(chatSwitch).value, isFalse);
  });

  testWidgets('a refused switch is explained, a cancelled one is not', (
    tester,
  ) async {
    await pump(tester);
    final updater = find.descendant(
      of: find.byKey(const ValueKey('id-Updater')),
      matching: find.byType(Switch),
    );
    failure = AnyhowException('Access is denied');
    await tester.tap(updater);
    await tester.pumpAndSettle();
    expect(find.text('Could not switch Updater: Access is denied'), findsOne);

    ScaffoldMessenger.of(tester.element(updater)).hideCurrentSnackBar();
    await tester.pumpAndSettle();
    failure = AnyhowException('Cancelled');
    await tester.tap(updater);
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    expect(switched, isEmpty);
  });

  testWidgets('shows startup impact from measured logins', (tester) async {
    impacts = StartupImpacts()
      ..recordings = [
        ImpactRecording(
          loginAt: 2000,
          windowSecs: 120,
          items: {'id-Chat': (cpuMs: 4200, ioBytes: 50000000, startedAfter: 6)},
        ),
        ImpactRecording(loginAt: 1000, windowSecs: 130, items: {}),
      ];
    await pump(tester);
    expect(find.textContaining('the last 2 logins'), findsOne);
    expect(find.text('Impact'), findsNWidgets(2));
    expect(find.text('High'), findsOne);
  });

  testWidgets('narrow windows put the numbers under the name', (tester) async {
    await pump(tester);
    tester.view.physicalSize = const Size(700, 1000);
    await tester.pumpAndSettle();
    expect(find.text('Memory'), findsNothing);
    expect(find.text('CPU 2% · 300 MB · 120 MB disk'), findsOne);
    expect(find.text('Not running'), findsNWidgets(3));
  });
}
