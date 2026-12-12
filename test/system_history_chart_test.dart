import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';
import 'package:spaceman/widgets/process_history_chart.dart';

import 'process_history_chart_test.dart'
    show expectLegendReading, plot, showChart;

void main() {
  testWidgets(
    'system history uses recorded device readings, units and period rankings',
    (tester) async {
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
      Future<void> system(HistoryMetric metric) =>
          showChart(tester, frames, metric: metric, scope: HistoryScope.system);

      await system(HistoryMetric.cpu);
      expect(find.text('CPU'), findsOneWidget);
      expect(find.text('Busiest core'), findsOneWidget);
      expectLegendReading('Overall CPU', '10%');
      await system(HistoryMetric.gpu);
      expect(
        tester.getTopLeft(find.text('Z GPU')).dy,
        lessThan(tester.getTopLeft(find.text('A GPU')).dy),
      );
      expectLegendReading('Z GPU', '20%');
      expectLegendReading('A GPU', '35%');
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
      expectLegendReading('Z GPU', '80%');
      expectLegendReading('A GPU', '10%');
      await tester.tap(find.text('Live'));
      await tester.pumpAndSettle();
      await system(HistoryMetric.memory);
      expect(find.text('Physical memory'), findsOneWidget);
      expectLegendReading('Physical memory', '72%');
      await system(HistoryMetric.diskActive);
      expect(find.text('NVMe'), findsOneWidget);
      expectLegendReading('NVMe', '35%');
      await system(HistoryMetric.diskRead);
      expectLegendReading('NVMe', '20.0 KB/s');
      await system(HistoryMetric.diskWrite);
      expectLegendReading('NVMe', '35.0 KB/s');
      await system(HistoryMetric.network);
      expect(find.text('Received'), findsOneWidget);
      expect(find.text('Sent'), findsOneWidget);
      expect(find.text('Interface total'), findsNothing);
      expect(
        tester.getTopLeft(find.text('Received')).dy,
        lessThan(tester.getTopLeft(find.text('Sent')).dy),
      );
      await system(HistoryMetric.sent);
      expect(find.text('Received'), findsNothing);
      expectLegendReading('Sent', '35.0 KB/s');
      await showChart(
        tester,
        frames,
        metric: HistoryMetric.sent,
        scope: HistoryScope.applications,
      );
      expect(find.byTooltip('Find an application'), findsOneWidget);
      expect(find.text('Interface total'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'older frames keep missing system counters distinct from idle readings',
    (tester) async {
      await showChart(
        tester,
        [ProcessHistoryFrame(time: DateTime(2026), processes: const [])],
        metric: HistoryMetric.memory,
        scope: HistoryScope.system,
      );
      expect(
        find.text('No memory measurements for this period.'),
        findsOneWidget,
      );
      expect(plot, findsNothing);
    },
  );
}
