import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';
import 'package:spaceman/widgets/process_history_chart.dart';

void main() {
  testWidgets(
    'system history uses recorded device readings, units and period rankings',
    (tester) async {
      tester.view.physicalSize = const Size(1140, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final start = DateTime(2026, 12, 11, 12);
      final frames = [
        for (final (second, fast, slow) in [
          (0, 80.0, 10.0),
          (2, 80.0, 10.0),
          (4, 20.0, 35.0),
        ])
          ProcessHistoryFrame(
            time: start.add(Duration(seconds: second)),
            processes: const [],
            cpuPercent: fast / 2,
            busiestCorePercent: fast,
            memoryPercent: 72,
            gpus: [
              GpuLoad(name: 'Z GPU', busyPercent: fast),
              GpuLoad(name: 'A GPU', busyPercent: slow),
            ],
            disks: [
              DiskLoad(
                name: 'NVMe',
                busyPercent: slow,
                readBytesPerSecond: fast * 1000,
                writeBytesPerSecond: slow * 1000,
              ),
            ],
            receiveBytesPerSecond: fast * 1000,
            sendBytesPerSecond: slow * 1000,
          ),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProcessHistoryChart(
                frames: frames,
                initialSystemMetric: HistoryMetric.cpu,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> select(String key, String label) async {
        await tester.tap(find.byKey(ValueKey(key)));
        await tester.pumpAndSettle();
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle();
      }

      expect(find.text('System history'), findsOneWidget);
      expect(find.text('Busiest core'), findsOneWidget);
      expect(find.text('10%'), findsOneWidget);
      await select('history-resource', 'GPU');
      expect(
        tester.getTopLeft(find.text('Z GPU')).dy,
        lessThan(tester.getTopLeft(find.text('A GPU')).dy),
      );
      expect(find.text('20%'), findsOneWidget);
      expect(find.text('35%'), findsOneWidget);
      final plot = find.byKey(const ValueKey('process-history-plot'));
      expect(
        tester.getTopLeft(find.text('Z GPU')).dx,
        greaterThan(tester.getRect(plot).right),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(tester.getRect(plot).centerLeft + const Offset(1, 0));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await mouse.removePointer();
      await tester.pump();
      expect(find.text('80%'), findsOneWidget);
      expect(find.text('10%'), findsOneWidget);
      await tester.tap(find.text('Live'));
      await tester.pumpAndSettle();
      await select('history-resource', 'Memory');
      expect(find.text('Physical memory'), findsOneWidget);
      expect(find.text('72%'), findsOneWidget);
      await select('history-resource', 'Disk active time');
      expect(find.text('NVMe'), findsOneWidget);
      expect(find.text('35%'), findsOneWidget);
      await select('history-resource', 'Disk read');
      expect(find.text('20.0 KB/s'), findsOneWidget);
      await select('history-resource', 'Disk write');
      expect(find.text('35.0 KB/s'), findsOneWidget);
      await select('history-resource', 'Network');
      expect(find.text('Received'), findsOneWidget);
      expect(find.text('Sent'), findsOneWidget);
      expect(find.text('Interface total'), findsNothing);
      expect(
        tester.getTopLeft(find.text('Received')).dy,
        lessThan(tester.getTopLeft(find.text('Sent')).dy),
      );
      await select('history-resource', 'Network sent');
      expect(find.text('Received'), findsNothing);
      expect(find.text('35.0 KB/s'), findsOneWidget);
      await select('history-grouping', 'Applications');
      expect(find.text('Application history'), findsOneWidget);
      expect(find.text('Interface total'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'older frames keep missing system counters distinct from idle readings',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ProcessHistoryChart(
              initialSystemMetric: HistoryMetric.memory,
              frames: [
                ProcessHistoryFrame(time: DateTime(2026), processes: const []),
              ],
            ),
          ),
        ),
      );
      expect(
        find.text('No memory measurements for this period.'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('process-history-plot')), findsNothing);
    },
  );
}
