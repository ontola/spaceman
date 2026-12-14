import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RendererBinding;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';
import 'package:spaceman/widgets/core_readings.dart';
import 'package:spaceman/widgets/process_history_chart.dart';

final plot = find.byKey(const ValueKey('process-history-plot'));
final toggle = find.byKey(const ValueKey('cpu-by-core'));

ProcessHistoryFrame frame(
  int second, {
  bool measured = true,
  bool denied = false,
}) {
  ProcessResourceLoad process(String name, int pid, int cpu, double share) =>
      ProcessResourceLoad(
        name: name,
        pid: pid,
        startedAt: 123,
        appId: name,
        cpuPercent: 6,
        coreUsage: measured ? [CoreUsage(core: cpu, percent: share)] : null,
      );
  return ProcessHistoryFrame(
    time: DateTime(2026, 12, 14, 11, 0, second),
    cpuPercent: 15,
    coreTraceDenied: denied,
    corePercents: [for (var i = 0; i < 24; i++) i == 23 ? 75 : 12],
    processes: [
      process('Editor', 101, 23, 45),
      process('Editor', 102, 23, 18),
      process('Mail', 104, 0, 9),
      process('Player', 103, 23, 12),
    ],
  );
}

Future<void> showCpu(
  WidgetTester tester, {
  bool byCore = true,
  bool compact = false,
  bool measured = true,
  bool denied = false,
  double width = 1150,
  HistoryScope scope = HistoryScope.processes,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 940);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProcessHistoryChart.panel(
            frames: [
              frame(0, measured: measured, denied: denied),
              frame(1, measured: measured, denied: denied),
            ],
            metric: HistoryMetric.cpu,
            scope: scope,
            byCore: byCore,
            compact: compact,
            onToggleCores: () {},
            onToggleSize: () {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'the header has a link cursor and By core is beside process search',
    (tester) async {
      await showCpu(tester, byCore: false);
      final search = find.byTooltip('Find a process');
      expect(
        tester.getRect(toggle).left,
        greaterThanOrEqualTo(tester.getRect(search).right),
      );
      expect(tester.getRect(toggle).right, closeTo(1150 - 16, 1));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(tester.getCenter(find.text('CPU')));
      await tester.pump();
      expect(
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(
          1, // TestPointer's default mouse device.
        ),
        SystemMouseCursors.click,
      );
      await mouse.removePointer();
    },
  );

  testWidgets(
    'all 24 logical CPUs have a percentage even outside the old top eight',
    (tester) async {
      for (final compact in [true, false]) {
        await showCpu(tester, compact: compact);
        expect(find.text('24 logical CPUs'), findsOneWidget);
        for (var c = 0; c < 24; c++) {
          final row = find.byKey(ValueKey('core-reading-$c'));
          expect(
            find.descendant(
              of: row,
              matching: find.text(c == 23 ? '75%' : '12%'),
            ),
            findsOneWidget,
          );
        }
        expect(tester.getRect(toggle).right, closeTo(1134, 1));
      }
    },
  );

  testWidgets(
    'a CPU hover shows the right process shares, click opens details and process actions',
    (tester) async {
      await showCpu(tester);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      final rect = tester.getRect(plot);
      final point = rect.bottomLeft + Offset(5, -rect.height / 48);
      await mouse.moveTo(point);
      await tester.pump();
      expect(find.text('CPU 23  75%'), findsOneWidget);
      expect(find.text('Editor · 101'), findsOneWidget);
      expect(find.text('45%'), findsOneWidget);
      expect(find.text('Mail · 104'), findsNothing);
      await tester.tapAt(point);
      await tester.pumpAndSettle();
      expect(find.text('CPU 23 · 75%'), findsOneWidget);
      expect(find.widgetWithText(ListTile, 'Editor · 101'), findsOneWidget);
      expect(find.widgetWithText(ListTile, 'Editor · 102'), findsOneWidget);
      expect(find.widgetWithText(ListTile, 'Player · 103'), findsOneWidget);
      await tester.tap(find.widgetWithText(ListTile, 'Editor · 101'));
      await tester.pumpAndSettle();
      expect(find.text('Copy PID'), findsOneWidget);
      await mouse.removePointer();
    },
  );

  testWidgets('grouped applications combine work only on the inspected CPU', (
    tester,
  ) async {
    await showCpu(tester, scope: HistoryScope.applications);
    await tester.tap(find.byKey(const ValueKey('core-reading-23')));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, 'Editor'), findsOneWidget);
    expect(find.text('63%'), findsOneWidget);
    expect(find.text('Mail'), findsNothing);
  });

  testWidgets(
    'older samples keep utilization without fabricating process shares',
    (tester) async {
      await showCpu(tester, measured: false);
      await tester.tap(find.byKey(const ValueKey('core-reading-23')));
      await tester.pumpAndSettle();
      expect(find.text('CPU 23 · 75%'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('No per-process data for this reading.'),
        ),
        findsOneWidget,
      );
      expect(find.byType(ListTile), findsNothing);
    },
  );

  testWidgets(
    'denied access shows clearly labelled whole-machine totals only',
    (tester) async {
      await showCpu(tester, measured: false, denied: true);
      await tester.tap(find.byKey(const ValueKey('core-reading-23')));
      await tester.pumpAndSettle();
      expect(find.text('CPU 23 · 75%'), findsOneWidget);
      expect(
        find.text('Windows denied access to per-core process data.'),
        findsOneWidget,
      );
      expect(find.text('All CPUs · 11:00:01'), findsOneWidget);
      expect(find.widgetWithText(ListTile, '6%'), findsNWidgets(4));
      expect(find.text('45%'), findsNothing);
    },
  );

  testWidgets('the toggle and core percentages fit narrow windows', (
    tester,
  ) async {
    for (final byCore in [false, true]) {
      for (final compact in [false, true]) {
        await showCpu(tester, width: 340, compact: compact, byCore: byCore);
        expect(tester.getRect(toggle).right, closeTo(324, 1));
        expect(tester.takeException(), isNull);
      }
    }
  });

  test('an available idle CPU is different from an unmeasured one', () {
    final idle = CoreBreakdown(frame(0), 2, groupApps: false);
    final unknown = CoreBreakdown(
      frame(0, measured: false),
      2,
      groupApps: false,
    );
    expect(idle.measured, isTrue);
    expect(unknown.measured, isFalse);
    expect(idle.contributors, isEmpty);
    expect(unknown.contributors, isEmpty);
  });
}
