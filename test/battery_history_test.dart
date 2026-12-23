import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/batteries.dart';
import 'package:spaceman/battery_history.dart';
import 'package:spaceman/widgets/battery_chart.dart';
import 'package:spaceman/widgets/sidebar.dart';

void main() {
  const laptop = Battery('MacBook', BatteryKind.laptop, 99);
  const mouse = Battery('Mouse', BatteryKind.mouse, 60);
  final now = DateTime(2026, 12, 22, 12);

  test(
    'forecast uses a continuous recent trend and stops at direction changes',
    () {
      final points = [
        for (var i = 0; i <= 10; i++) (minute: i, percent: 65 - i ~/ 2),
      ];
      expect(batteryForecast(mouse, points), (minutes: 120, target: 0));
      expect(batteryForecast(mouse, points.sublist(6)), isNull);
      expect(
        batteryForecast(mouse, [...points, (minute: 12, percent: 59)]),
        isNull,
      );
      expect(
        batteryForecast(mouse, [...points, (minute: 11, percent: 61)]),
        isNull,
      );
      expect(
        batteryForecast(
          const Battery(
            'Mac',
            BatteryKind.laptop,
            60,
            state: ChargeState.charging,
          ),
          points,
        ),
        isNull,
      );
      expect(
        batteryForecast(mouse, [
          for (var i = 0; i <= 10; i++) (minute: i, percent: 50 + i),
        ]),
        (minutes: 40, target: 100),
      );
    },
  );

  testWidgets('shows now and the macOS estimate across midnight on a phone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final history = BatteryHistory();
    final time = DateTime(2026, 12, 22, 23, 12);
    final battery = parseBatteries(
      '-InternalBattery-0 58%; discharging; 1:49 remaining',
      '',
      '',
    ).single;
    await history.record([battery], time);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  showBatteryHistory(context, history, battery.name),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Now'), findsOneWidget);
    expect(find.text('23:12'), findsOneWidget);
    expect(
      find.text(
        'Estimated empty at 01:01 · 1\u00a0h\u00a049\u00a0min\u00a0left',
      ),
      findsOneWidget,
    );
    expect(
      tester.getCenter(find.text('Now')).dx,
      closeTo(tester.getCenter(find.text('23:12')).dx, 1),
    );
    await history.record(
      parseBatteries(
        '-InternalBattery-0 58%; charging; 0:20 remaining',
        '',
        '',
      ),
      time.add(const Duration(minutes: 1)),
    );
    await tester.pump();
    expect(
      find.text('Estimated full at 23:33 · 20\u00a0min\u00a0left'),
      findsOneWidget,
    );
    await history.record([], time.add(const Duration(minutes: 2)));
    await tester.pump();
    expect(find.text('No current reading'), findsOneWidget);
    expect(find.textContaining('Estimated'), findsNothing);
  });

  test(
    'restores separate timelines and prunes the cache when retention changes',
    () async {
      final directory = await Directory.systemTemp.createTemp();
      addTearDown(() => directory.delete(recursive: true));
      final cache = File('${directory.path}/history.json');
      final first = BatteryHistory();
      await first.restore(cache, now);
      await first.record([mouse, laptop], now);
      await first.record([laptop], now.add(const Duration(minutes: 1)));
      final later = now.add(const Duration(hours: 2));
      final restored = BatteryHistory();
      await restored.restore(cache, later);
      expect(restored.points('Mouse').single.percent, 60);
      expect(restored.points('MacBook'), hasLength(2));
      restored.retention = const Duration(hours: 1);
      await restored.record([laptop], later);
      final after = BatteryHistory();
      await after.restore(cache, later);
      expect(after.points('Mouse'), isEmpty);
      expect(after.points('MacBook').single.minute, after.end);
    },
  );

  testWidgets('opens the full chart from the sidebar and updates it live', (
    tester,
  ) async {
    final history = BatteryHistory();
    await history.record([mouse], now);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: Center(
            child: SizedBox(
              width: Sidebar.width - 20,
              child: BatterySection(levels: history.levels, history: history),
            ),
          ),
        ),
      ),
    );
    expect(find.byType(BatteryChart), findsOneWidget);
    await tester.tap(find.text('Mouse'));
    await tester.pumpAndSettle();
    expect(find.text('Battery level · Last 15 min'), findsOneWidget);
    await history.record([mouse], now.add(const Duration(minutes: 1)));
    await tester.pump();
    expect(find.text('12:01'), findsOneWidget);
    await history.record([mouse], now.add(const Duration(hours: 13)));
    await tester.pump();
    expect(find.text('Battery level · Last 24 h'), findsOneWidget);
    final ticks = find.textContaining(RegExp(r'^\d{2}:\d{2}$'));
    expect(ticks.evaluate().length, greaterThanOrEqualTo(4));
    expect(find.text('12:00'), findsOneWidget);
    expect(find.text('01:00'), findsNWidgets(2));
    for (var i = 1; i < ticks.evaluate().length; i++) {
      final previous = tester.getRect(ticks.at(i - 1));
      expect(tester.getRect(ticks.at(i)).left, greaterThan(previous.right));
    }
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(BatteryChart), findsOneWidget);
  });
}
