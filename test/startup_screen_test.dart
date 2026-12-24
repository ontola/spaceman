import 'package:flutter_rust_bridge/flutter_rust_bridge.dart'
    show AnyhowException;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/screens/startup.dart';
import 'package:spaceman/src/rust/core/startup.dart';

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
);

void main() {
  late List<StartupItem> items;
  late List<(String, bool)> switched;
  Object? failure;

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StartupScreen(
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
    expect(find.textContaining('3 programs start when you log in'), findsOne);
    expect(find.textContaining('2 are on'), findsOne);
    expect(find.text('Chat'), findsOne);
    expect(find.textContaining('Chat Inc.'), findsOne);
    expect(find.text('300 MB'), findsOne);
    expect(find.text('Not running'), findsNWidgets(3));
    expect(find.text('Program is missing'), findsOne);
    expect(find.text('Runs from a temporary or downloads folder'), findsOne);
    expect(
      find.text('IN THE BACKGROUND, ON A SCHEDULE OR WHEN NEEDED'),
      findsOne,
    );
  });

  testWidgets('switching an item off saves it and says when it applies', (
    tester,
  ) async {
    await pump(tester);
    final chatSwitch = find.descendant(
      of: find.ancestor(of: find.text('Chat'), matching: find.byType(ListTile)),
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
      of: find.ancestor(
        of: find.text('Updater'),
        matching: find.byType(ListTile),
      ),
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
}
