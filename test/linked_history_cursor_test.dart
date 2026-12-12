import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';
import 'package:spaceman/widgets/process_history_chart.dart';

final _epoch = DateTime(2026, 12, 11, 12);
ProcessHistoryFrame _frame(
  int seconds,
  double cpu,
  double disk, {
  bool gap = false,
}) => ProcessHistoryFrame(
  time: _epoch.add(Duration(seconds: seconds)),
  gapBefore: gap,
  processes: [
    ProcessResourceLoad(
      appId: '/editor',
      name: 'Editor',
      pid: 3,
      startedAt: 10,
      cpuPercent: cpu,
      readBytesPerSecond: disk,
    ),
  ],
);

Future<void> _panels(
  WidgetTester tester,
  HistoryCursorController controller,
  List<ProcessHistoryFrame> frames, {
  bool diskVisible = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: Column(
            children: [
              for (final m in [HistoryMetric.cpu, HistoryMetric.diskRead])
                ProcessHistoryChart.panel(
                  key: ValueKey(m),
                  metric: m,
                  observeCursor: m != HistoryMetric.diskRead || diskVisible,
                  scope: HistoryScope.processes,
                  frames: frames,
                  cursorController: controller,
                ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _plot(HistoryMetric metric) => find.descendant(
  of: find.byKey(ValueKey(metric)),
  matching: find.byKey(const ValueKey('process-history-plot')),
);

// These frames have one process, so the header and its legend must agree.
void _expectReading(HistoryMetric metric, String value) {
  expect(
    find.descendant(
      of: find.byKey(ValueKey(metric)),
      matching: find.text(value),
    ),
    findsNWidgets(2),
  );
}

void main() {
  testWidgets(
    'a held reading, keyboard steps and Live apply to every timeline',
    (tester) async {
      tester.view.physicalSize = const Size(1140, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final cursor = HistoryCursorController();
      final frames = [
        _frame(0, 23, 10000),
        _frame(2, 37, 30000),
        _frame(12, 51, 90000, gap: true),
      ];
      await _panels(tester, cursor, frames);
      final cpu = tester.getRect(_plot(HistoryMetric.cpu));
      final disk = tester.getRect(_plot(HistoryMetric.diskRead));
      expect(disk.left, cpu.left);
      expect(disk.right, cpu.right);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(cpu.bottomLeft + const Offset(1, -3));
      await tester.pump();
      _expectReading(HistoryMetric.cpu, '23%');
      _expectReading(HistoryMetric.diskRead, '10.0 KB/s');
      expect(find.text('Editor · 3  23%'), findsOneWidget);
      expect(find.text('Editor · 3  10.0 KB/s'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await mouse.moveTo(disk.centerRight - const Offset(1, 0));
      await tester.pump();
      expect(cursor.held, isTrue);
      _expectReading(HistoryMetric.cpu, '23%');
      _expectReading(HistoryMetric.diskRead, '10.0 KB/s');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      _expectReading(HistoryMetric.cpu, '37%');
      _expectReading(HistoryMetric.diskRead, '30.0 KB/s');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.text('Latest · 12:00:12'), findsNWidgets(2));
      await mouse.moveTo(disk.centerLeft + const Offset(1, 0));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      final cpuLive = find.descendant(
        of: find.byKey(const ValueKey(HistoryMetric.cpu)),
        matching: find.text('Live'),
      );
      await tester.tap(cpuLive);
      await tester.pump();
      expect(cursor.readingTime(frames), isNull);
      expect(find.text('Latest · 12:00:12'), findsNWidgets(2));
      await mouse.moveTo(cpu.centerLeft + const Offset(1, 0));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      await _panels(tester, cursor, frames.skip(1).toList());
      expect(cursor.readingTime(frames), isNull);
      expect(find.text('Latest · 12:00:12'), findsNWidgets(2));
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox.shrink());
      cursor.dispose();
    },
  );

  testWidgets(
    'only a held time stays fixed while new readings arrive under the pointer',
    (tester) async {
      tester.view.physicalSize = const Size(1140, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final cursor = HistoryCursorController();
      final frames = [
        _frame(0, 12, 1000),
        _frame(2, 45, 6000),
        _frame(4, 56, 9000),
        _frame(6, 32, 8000),
      ];
      await _panels(tester, cursor, frames.take(3).toList());
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(tester.getCenter(_plot(HistoryMetric.cpu)));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      final next = frames.skip(1).toList();
      await _panels(tester, cursor, next);
      expect(cursor.readingTime(next), frames[1].time);
      _expectReading(HistoryMetric.cpu, '45%');
      _expectReading(HistoryMetric.diskRead, '6.0 KB/s');

      // Resume at the same screen position without another mouse movement.
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(cursor.readingTime(next), frames[2].time);
      _expectReading(HistoryMetric.cpu, '56%');
      _expectReading(HistoryMetric.diskRead, '9.0 KB/s');
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox.shrink());
      cursor.dispose();
    },
  );

  testWidgets(
    'a passive timeline picks up the held reading when it enters view',
    (tester) async {
      tester.view.physicalSize = const Size(1140, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final cursor = HistoryCursorController();
      final frames = [_frame(0, 12, 1000), _frame(2, 45, 6000)];
      await _panels(tester, cursor, frames, diskVisible: false);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(
        tester.getRect(_plot(HistoryMetric.cpu)).centerLeft +
            const Offset(1, 0),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await mouse.removePointer();
      await tester.pump();
      _expectReading(HistoryMetric.cpu, '12%');
      _expectReading(HistoryMetric.diskRead, '6.0 KB/s');
      await _panels(tester, cursor, frames);
      expect(cursor.held, isTrue);
      _expectReading(HistoryMetric.diskRead, '1.0 KB/s');
      expect(find.text('6.0 KB/s'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      cursor.dispose();
    },
  );

  testWidgets(
    'compact panels stay aligned and stationary when hovering a gap',
    (tester) async {
      tester.view.physicalSize = const Size(400, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final cursor = HistoryCursorController();
      await _panels(tester, cursor, [
        _frame(0, 25, 1000),
        _frame(5, 65, 9000000, gap: true),
      ]);
      final before = tester.getRect(_plot(HistoryMetric.diskRead));
      final cpu = tester.getRect(_plot(HistoryMetric.cpu));
      expect(before.left, cpu.left);
      expect(before.right, cpu.right);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(before.center);
      await tester.pump();
      expect(find.text('No sample in this gap.'), findsNWidgets(2));
      expect(tester.getRect(_plot(HistoryMetric.diskRead)), before);
      expect(tester.takeException(), isNull);
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox.shrink());
      cursor.dispose();
    },
  );
}
