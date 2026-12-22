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
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(BatteryChart), findsOneWidget);
  });
}
