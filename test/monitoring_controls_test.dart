import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/app_preferences.dart';
import 'package:spaceman/history_chart_data.dart';
import 'package:spaceman/performance_recorder.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/process_usage.dart';
import 'package:spaceman/screens/performance.dart';
import 'package:spaceman/src/rust/core/performance.dart';

final _epoch = DateTime(2026, 12, 12, 10);
ProcessResourceLoad _load(double? cpu, {String instance = 'a'}) =>
    ProcessResourceLoad(
      appId: 'editor',
      name: 'Editor',
      pid: 134,
      startedAt: 1,
      instanceId: instance,
      cpuPercent: cpu,
      readBytesPerSecond: cpu == null ? null : cpu * 100,
      memoryBytes: 256,
    );

ProcessHistoryFrame _frame(
  int seconds,
  ProcessResourceLoad process, {
  bool gap = false,
}) => ProcessHistoryFrame(
  time: _epoch.add(Duration(seconds: seconds)),
  gapBefore: gap,
  processes: [
    process,
    for (int i = 1; i < 9; i++)
      ProcessResourceLoad(
        appId: 'job$i',
        pid: i,
        name: 'Job $i',
        startedAt: 1,
        cpuPercent: 1,
        memoryBytes: 10000.0 * i,
      ),
  ],
);

Finder _in(String metric, Finder item) => find.descendant(
  of: find.byKey(ValueKey('history-panel-$metric')),
  matching: item,
);

Future<AppPreferences> _display(
  WidgetTester tester, {
  bool expanded = false,
  int sampleStep = 2,
  int minutes = 5,
}) async {
  tester.view.physicalSize = const Size(1250, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final prefs = AppPreferences()..minutes = minutes;
  if (expanded) prefs.expanded.add(HistoryMetric.cpu);
  final recorder = PerformanceRecorder(openArchive: null);
  addTearDown(recorder.dispose);
  recorder.frames.addAll([
    for (var s = 0; s <= minutes * 60; s += sampleStep) _frame(s, _load(24)),
  ]);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: PerformanceScreen(recorder: recorder, preferences: prefs),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return prefs;
}

Future<void> _wheel(
  WidgetTester tester,
  Offset point,
  double dy, {
  bool ctrl = false,
}) async {
  if (ctrl) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendEventToBinding(
    PointerScrollEvent(position: point, scrollDelta: Offset(0, dy)),
  );
  if (ctrl) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

void main() {
  for (final expanded in [false, true]) {
    testWidgets(
      'scroll moves the list and Ctrl+scroll zooms (expanded: $expanded)',
      (tester) async {
        final prefs = await _display(tester, expanded: expanded);
        tester.view.physicalSize = const Size(1250, 480);
        await tester.pumpAndSettle();
        final plot = _in(
          'cpu',
          find.byKey(const ValueKey('process-history-plot')),
        );
        final position = Scrollable.of(tester.element(plot)).position;

        await _wheel(tester, tester.getCenter(plot), 16);
        expect(position.pixels, greaterThan(0));
        expect(prefs.minutes, 5);
        final offset = position.pixels;
        await _wheel(tester, tester.getCenter(plot), -120, ctrl: true);
        expect(prefs.minutes, 1);
        expect(position.pixels, offset);

        // A further wheel tick at the zoom limit must not move the list.
        await _wheel(tester, tester.getCenter(plot), -120, ctrl: true);
        expect(prefs.minutes, 1);
        expect(position.pixels, offset);
        await _wheel(tester, tester.getCenter(plot), -120);
        expect(position.pixels, 0);
        expect(prefs.minutes, 1);
      },
    );
  }

  testWidgets('a sparse interval cannot zoom to an empty graph', (
    tester,
  ) async {
    final prefs = await _display(
      tester,
      expanded: true,
      minutes: 15,
      sampleStep: 300,
    );
    final plot = _in('cpu', find.byKey(const ValueKey('process-history-plot')));
    final rect = tester.getRect(plot);
    await _wheel(
      tester,
      Offset(rect.left + rect.width * .25, rect.center.dy),
      -120,
      ctrl: true,
    );
    expect(prefs.minutes, 15);
    expect(plot, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test(
    'usage covers the chosen lifetime and skips holes and missing samples',
    () {
      final frames = [
        _frame(0, _load(10)),
        _frame(2, _load(30)),
        _frame(8, _load(50)),
        _frame(20, _load(40), gap: true),
        _frame(21, _load(null)),
        _frame(25, _load(99, instance: 'b')),
      ];
      final stats = processUsage(frames, processKey(_load(10)));
      final cpu = stats[HistoryMetric.cpu]!;
      expect(cpu.peak, 50);
      expect(cpu.average, 35);
      expect(cpu.integral, 280);
      expect(stats[HistoryMetric.diskRead]!.integral, 28000);
      expect(stats.containsKey(HistoryMetric.gpu), isFalse);
    },
  );

  testWidgets(
    'follow promotes the chosen process outside the top six across charts',
    (tester) async {
      final prefs = await _display(tester);
      final editor = find.text('Editor · 134');
      expect(_in('memory', editor), findsNothing);
      await tester.tap(_in('cpu', editor));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Follow'));
      await tester.pumpAndSettle();
      expect(prefs.following?.key, processKey(_load(24)));
      expect(_in('memory', editor), findsOneWidget);
      expect(_in('diskRead', editor), findsOneWidget);
      await tester.tap(_in('memory', editor));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Stop following'));
      await tester.pumpAndSettle();
      expect(prefs.following, isNull);
      expect(_in('memory', editor), findsNothing);
    },
  );

  testWidgets('process details show the selected period and estimated totals', (
    tester,
  ) async {
    final prefs = await _display(tester);
    await tester.tap(_in('cpu', find.text('Editor · 134')));
    await tester.pumpAndSettle();
    expect(find.text('Editor · PID 134'), findsOneWidget);
    expect(find.textContaining('72.0 s'), findsOneWidget);
    expect(find.textContaining('720 KB'), findsOneWidget);
    expect(find.textContaining('10:05:00'), findsWidgets);
    // CPU uses its full scale, and the period follows the charts' setting.
    expect(find.text('100%'), findsWidgets);
    final ranges = find.byKey(const ValueKey('process-details-range'));
    expect(tester.widget<SegmentedButton<int>>(ranges).selected, {
      prefs.minutes,
    });
    await tester.tap(find.descendant(of: ranges, matching: find.text('1 min')));
    await tester.pumpAndSettle();
    expect(prefs.minutes, 1);
    expect(tester.widget<SegmentedButton<int>>(ranges).selected, {1});
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Ctrl+scroll keeps its time anchor across panels and returns to live',
    (tester) async {
      final prefs = await _display(tester, expanded: true);
      final plot = _in(
        'cpu',
        find.byKey(const ValueKey('process-history-plot')),
      );
      final point = tester.getCenter(plot);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(point);
      await tester.pump();
      expect(find.text('10:02:30'), findsWidgets);
      await _wheel(tester, point, -120, ctrl: true);
      expect(prefs.minutes, 1);
      expect(find.text('10:02:00'), findsOneWidget);
      expect(find.text('10:03:00'), findsOneWidget);
      expect(find.text('10:02:30'), findsWidgets);
      await mouse.removePointer();
      await tester.tap(find.byKey(const ValueKey('history-resume')));
      await tester.pumpAndSettle();
      expect(find.text('10:05:00'), findsWidgets);
      expect(find.byKey(const ValueKey('history-resume')), findsNothing);
      final ranges = find.byKey(const ValueKey('history-range'));
      for (final m in ['1 h', '6 h', '24 h']) {
        expect(find.descendant(of: ranges, matching: find.text(m)), findsOne);
      }
      // One click selects a range.
      await tester.tap(
        find.descendant(of: ranges, matching: find.text('24 h')),
      );
      await tester.pumpAndSettle();
      expect(prefs.minutes, 1440);
    },
  );
}
