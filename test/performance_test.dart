import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/screens/performance.dart';
import 'package:spaceman/widgets/process_history_chart.dart';
import 'package:spaceman/performance_recorder.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/api/performance.dart';
import 'package:spaceman/src/rust/core/performance.dart';

class _Monitor extends Fake implements PerformanceMonitor {
  _Monitor(this.read);
  final Future<PerformanceSnapshot> Function() read;
  int calls = 0;
  bool disposed = false;

  @override
  Future<PerformanceSnapshot> sample({required bool trackCores}) {
    if (disposed) throw StateError('Sampled a disposed monitor');
    calls++;
    return read();
  }

  @override
  void dispose() => disposed = true;
}

PerformanceSnapshot _snapshot({
  double? cpu,
  double? core,
  double? gpu,
  double? busy,
}) => PerformanceSnapshot(
  cpuPercent: cpu,
  busiestCorePercent: core,
  corePercents: [0, null, core],
  memoryPercent: 45,
  receiveBytesPerSecond: 10000,
  sendBytesPerSecond: 2500,
  processes: const [],
  gpus: gpu == null ? [] : [GpuLoad(name: 'Display adapter', busyPercent: gpu)],
  disks: [
    DiskLoad(
      name: 'SSD',
      busyPercent: busy,
      readBytesPerSecond: 1000000000,
      writeBytesPerSecond: 0,
    ),
  ],
);

Future<void> _show(
  WidgetTester tester,
  Future<PerformanceMonitor> Function() open,
) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  final recorder = PerformanceRecorder(
    openMonitor: open,
    openArchive: null,
    recordWhenHidden: false,
  );
  addTearDown(recorder.dispose);
  recorder.start();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: PerformanceScreen(recorder: recorder)),
    ),
  );
  await tester.pump();
}

Future<void> _tick(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 2));
  await tester.pump();
}

const _metrics = [
  HistoryMetric.cpu,
  HistoryMetric.memory,
  HistoryMetric.gpu,
  HistoryMetric.diskActive,
  HistoryMetric.diskRead,
  HistoryMetric.diskWrite,
  HistoryMetric.network,
  HistoryMetric.received,
  HistoryMetric.sent,
];

Finder _panel(HistoryMetric metric) =>
    find.byKey(ValueKey('history-panel-${metric.name}'), skipOffstage: false);

Future<void> _select(WidgetTester tester, String key, String value) async {
  final menu = find.byKey(ValueKey(key));
  if (menu.hitTestable().evaluate().isEmpty) await tester.ensureVisible(menu);
  if (tester.widget(menu) is SegmentedButton) {
    // Wide windows show every option as a segment.
    final label = value.replaceFirst('Last ', '');
    await tester.tap(find.descendant(of: menu, matching: find.text(label)));
  } else {
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text(value).last);
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'starts with the history controls even during sustained high load',
    (tester) async {
      var sample = _snapshot(cpu: 15);
      final monitor = _Monitor(() async => sample);
      await _show(tester, () async => monitor);
      final screen = tester.widget<PerformanceScreen>(
        find.byType(PerformanceScreen),
      );
      expect(screen.recorder.frames.last.corePercents, [0, null, null]);
      expect(find.text('Checking for sustained load'), findsNothing);
      expect(find.text('No readings', skipOffstage: false), findsWidgets);
      await _select(tester, 'history-grouping', 'System');
      final title = find.text('Performance');
      final titleTop = tester.getTopLeft(title).dy;
      expect(titleTop, lessThan(24));
      sample = _snapshot(cpu: 98, core: 99, gpu: 95, busy: 96);
      await _tick(tester);
      await _tick(tester);
      await _tick(tester);
      expect(tester.getTopLeft(title).dy, titleTop);
      expect(find.textContaining('Possible bottleneck'), findsNothing);
      expect(screen.recorder.frames.last.corePercents, [0, null, 99]);
      for (final (metric, value) in [
        (HistoryMetric.cpu, '98%'),
        (HistoryMetric.gpu, '95%'),
        (HistoryMetric.diskActive, '96%'),
      ]) {
        expect(
          find.descendant(of: _panel(metric), matching: find.text(value)),
          findsWidgets,
        );
      }
      expect(find.text('Top CPU processes', skipOffstage: false), findsNothing);
      expect(
        find.text('Recent utilization', skipOffstage: false),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
      expect(monitor.disposed, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(monitor.disposed, isTrue);
    },
  );

  testWidgets(
    'compact plots fill a tall viewport and shrink back to their minimum',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1440);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final recorder = PerformanceRecorder(openArchive: null);
      addTearDown(recorder.dispose);
      recorder.frames.add(
        ProcessHistoryFrame(
          time: DateTime(2026, 12, 12, 12),
          processes: const [],
          cpuPercent: 23,
          memoryPercent: 45,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PerformanceScreen(
              recorder: recorder,
              batterySection: const SizedBox(height: 74),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _select(tester, 'history-grouping', 'System');
      final cpu = _panel(HistoryMetric.cpu);
      final plot = find.descendant(
        of: cpu,
        matching: find.byKey(const ValueKey('process-history-plot')),
      );
      final tall = tester.getSize(cpu).height;
      expect(tall, greaterThan(110));
      expect(tester.getSize(plot).height, closeTo(tall - 12, .1));
      for (final metric in HistoryMetric.values) {
        expect(tester.getSize(_panel(metric)).height, closeTo(tall, .1));
      }
      expect(
        tester.getBottomLeft(_panel(HistoryMetric.sent)).dy,
        closeTo(1440 - 16, .1),
      );
      await tester.tap(find.byTooltip('Expand CPU'));
      await tester.pumpAndSettle();
      expect(tester.getSize(cpu).height, greaterThan(tall));
      await tester.tap(find.byTooltip('Minimize CPU'));
      await tester.pumpAndSettle();
      expect(tester.getSize(cpu).height, closeTo(tall, .1));
      tester.view.physicalSize = const Size(1400, 500);
      await tester.pumpAndSettle();
      expect(tester.getSize(plot).height, 48);
      expect(
        tester.getBottomLeft(_panel(HistoryMetric.sent)).dy,
        greaterThan(500),
      );
    },
  );

  testWidgets(
    'compact rows expand independently and compare recorded logical CPUs',
    (tester) async {
      tester.view.physicalSize = const Size(1180, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final recorder = PerformanceRecorder(openArchive: null);
      addTearDown(recorder.dispose);
      final start = DateTime(2026, 12, 12, 12);
      for (final (second, load) in [(0, 90.0), (2, 20.0)]) {
        recorder.frames.add(
          ProcessHistoryFrame(
            time: start.add(Duration(seconds: second)),
            cpuPercent: 23,
            busiestCorePercent: load,
            corePercents: [0, null, load, 6],
            memoryPercent: second == 0 ? 32 : 49,
            processes: [
              ProcessResourceLoad(
                appId: 'app',
                pid: 3,
                startedAt: 1,
                name: 'Editor',
                cpuPercent: 20,
                memoryBytes: 12000,
              ),
            ],
          ),
        );
      }
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: PerformanceScreen(recorder: recorder)),
        ),
      );
      await tester.pumpAndSettle();
      final cpu = _panel(HistoryMetric.cpu);
      final memory = _panel(HistoryMetric.memory);
      final plot = find.descendant(
        of: cpu,
        matching: find.byKey(const ValueKey('process-history-plot')),
      );
      final toggle = find.byKey(const ValueKey('cpu-by-core'));
      expect(tester.getSize(cpu).height, lessThan(80));
      expect(tester.getSize(memory).height, lessThan(80));
      expect(
        tester.getRect(_panel(HistoryMetric.sent)).bottom,
        lessThanOrEqualTo(800),
      );
      expect(find.text('Editor · 3'), findsNWidgets(2));
      expect(find.byKey(const ValueKey('history-density')), findsNothing);
      expect(
        find.byKey(const ValueKey('toggle-chart-visibility')),
        findsNothing,
      );
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.text('4 logical CPUs'), findsOneWidget);
      expect(recorder.trackCores, isTrue);
      expect(find.text('CPU 2'), findsOneWidget);
      expect(find.byTooltip('Expand CPU'), findsOneWidget);
      final rect = tester.getRect(plot);
      final compactCoreHeight = tester.getSize(cpu).height;
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(rect.topLeft + Offset(2, rect.height * .625));
      await tester.pump();
      expect(find.text('CPU 2  90%'), findsOneWidget);
      expect(find.text('12:00:00'), findsOneWidget);
      expect(
        find.descendant(of: memory, matching: find.text('32%')),
        findsOneWidget,
      );
      // Holding a compact chart holds all rows. Moving across the heatmap
      // does not change the reading until Space is pressed again.
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await mouse.moveTo(rect.centerRight - const Offset(4, 0));
      await tester.pumpAndSettle();
      expect(find.text('12:00:00'), findsOneWidget);
      expect(
        find.descendant(of: memory, matching: find.text('32%')),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await mouse.moveTo(rect.centerRight - const Offset(2, 0));
      await tester.pumpAndSettle();
      expect(find.text('12:00:02'), findsOneWidget);
      expect(
        find.descendant(of: memory, matching: find.text('49%')),
        findsOneWidget,
      );
      expect(tester.getSize(cpu).height, compactCoreHeight);
      await mouse.moveTo(rect.topLeft + Offset(2, rect.height * .375));
      await tester.pump();
      expect(find.text('CPU 1  —'), findsOneWidget);
      // A click directly on the heatmap opens the detailed graph.
      await mouse.down(rect.center);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(tester.getSize(cpu).height, greaterThan(200));
      final memoryPlot = find.descendant(
        of: memory,
        matching: find.byKey(const ValueKey('process-history-plot')),
      );
      expect(tester.getRect(plot).left, tester.getRect(memoryPlot).left);
      expect(tester.getRect(plot).right, tester.getRect(memoryPlot).right);
      expect(tester.getSize(memory).height, lessThan(80));
      expect(find.text('4 logical CPUs'), findsOneWidget);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.text('4 logical CPUs'), findsNothing);
      expect(recorder.trackCores, isFalse);
      expect(find.byTooltip('Find a process'), findsOneWidget);
      // The same shortcut works on an expanded graph after a mode change.
      await mouse.moveTo(tester.getRect(plot).centerLeft + const Offset(2, 0));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await mouse.removePointer();
      await tester.pumpAndSettle();
      expect(tester.getSize(cpu).height, greaterThan(200));
      expect(
        find.descendant(of: memory, matching: find.text('32%')),
        findsOneWidget,
      );
      await tester.tap(find.text('Live').hitTestable());
      await tester.pumpAndSettle();

      // Empty space in a compact row can open a second graph.
      await tester.tapAt(
        tester.getRect(memory).centerLeft + const Offset(3, 0),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(memory).height, greaterThan(200));
      expect(tester.getSize(cpu).height, greaterThan(200));

      await tester.tap(find.descendant(of: cpu, matching: find.text('CPU')));
      await tester.pumpAndSettle();
      expect(tester.getSize(cpu).height, lessThan(80));
      expect(plot, findsOneWidget);
      expect(tester.getSize(memory).height, greaterThan(200));
      await tester.tap(find.byTooltip('Minimize Memory'));
      await tester.pumpAndSettle();
      expect(tester.getSize(memory).height, lessThan(80));
      expect(memoryPlot, findsOneWidget);

      // Opening the panel keeps its title and full-width hover target in place.
      final heading = find.descendant(of: cpu, matching: find.text('CPU'));
      final titleBounds = tester.getRect(heading);
      final closed = tester.getRect(cpu);
      final edge = closed.topCenter + const Offset(0, 2);
      await tester.tapAt(edge);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final openingHeight = tester.getSize(cpu).height;
      expect(openingHeight, greaterThan(closed.height));
      await tester.pumpAndSettle();
      expect(tester.getSize(cpu).height, greaterThan(openingHeight));
      expect(find.byTooltip('Minimize CPU'), findsOneWidget);
      expect(tester.getRect(heading), titleBounds);
      final target = find.ancestor(of: heading, matching: find.byType(InkWell));
      expect(tester.getRect(target), closed);
      await tester.tapAt(edge);
      await tester.pumpAndSettle();
      expect(plot.hitTestable(), findsOneWidget);
      expect(memoryPlot.hitTestable(), findsOneWidget);

      // At the bottom, wait for the full height before revealing the details.
      tester.view.physicalSize = const Size(1180, 640);
      await tester.pumpAndSettle();
      final last = _panel(HistoryMetric.sent);
      await tester.ensureVisible(last);
      await tester.pumpAndSettle();
      await tester.tap(last);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Minimize Network sent'), findsOneWidget);
      expect(tester.getRect(last).bottom, lessThanOrEqualTo(640));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('per-core mode distinguishes old frames from an idle processor', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(375, 750);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final recorder = PerformanceRecorder(openArchive: null);
    addTearDown(recorder.dispose);
    recorder.frames.add(
      ProcessHistoryFrame(
        time: DateTime(2026),
        processes: const [],
        cpuPercent: 40,
        busiestCorePercent: 84,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PerformanceScreen(recorder: recorder)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cpu-by-core')));
    await tester.pumpAndSettle();
    expect(find.text('No per-core readings for this period.'), findsOneWidget);
    expect(find.text('CPU 0'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('all metrics share their scope, time range and vertical layout', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1180, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final latest = DateTime(2026, 12, 11, 12, 15);
    final recorder = PerformanceRecorder(openArchive: null);
    addTearDown(recorder.dispose);
    final times = [
      for (final ago in [10, 4, 0]) latest.subtract(Duration(minutes: ago)),
    ];
    recorder.frames.addAll([
      for (final time in times)
        ProcessHistoryFrame(
          time: time,
          cpuPercent: 20,
          busiestCorePercent: 60,
          memoryPercent: 50,
          gpus: const [GpuLoad(name: 'Display adapter', busyPercent: 15)],
          disks: const [
            DiskLoad(
              name: 'SSD',
              busyPercent: 20,
              readBytesPerSecond: 100,
              writeBytesPerSecond: 30,
            ),
          ],
          receiveBytesPerSecond: 70,
          sendBytesPerSecond: 25,
          processes: const [
            ProcessResourceLoad(
              appId: '/editor',
              name: 'Editor',
              pid: 7,
              startedAt: 1,
              cpuPercent: 20,
              gpuPercent: 15,
              memoryBytes: 64000,
              readBytesPerSecond: 100,
              writeBytesPerSecond: 30,
              networkBytesPerSecond: 95,
              receiveBytesPerSecond: 70,
              sendBytesPerSecond: 25,
            ),
          ],
        ),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PerformanceScreen(recorder: recorder)),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> checkLayout(
      HistoryScope scope,
      List<DateTime> expectedTimes,
    ) async {
      final first = tester.getRect(_panel(_metrics.first));
      Finder? previous;
      for (final metric in _metrics) {
        final root = _panel(metric);
        expect(root, findsOneWidget);
        await tester.ensureVisible(root);
        await tester.pumpAndSettle();
        final chart = tester.widget<ProcessHistoryChart>(
          find.descendant(of: root, matching: find.byType(ProcessHistoryChart)),
        );
        expect(chart.metric, metric);
        if (metric == HistoryMetric.diskActive) {
          expect(chart.scope, HistoryScope.system);
          expect(
            find.descendant(of: root, matching: find.text('SSD')),
            findsOneWidget,
          );
        } else {
          expect(chart.scope, scope);
        }
        expect(chart.frames.map((f) => f.time), orderedEquals(expectedTimes));
        expect(
          find.descendant(
            of: root,
            matching: find.byKey(const ValueKey('process-history-plot')),
          ),
          findsOneWidget,
        );
        final rect = tester.getRect(root);
        expect(rect.left, first.left);
        expect(rect.right, first.right);
        if (previous != null) {
          expect(
            rect.top,
            greaterThanOrEqualTo(tester.getRect(previous).bottom),
          );
        }
        previous = root;
      }
      await tester.ensureVisible(_panel(HistoryMetric.cpu));
      await tester.pumpAndSettle();
    }

    expect(find.byKey(const ValueKey('history-grouping')), findsOneWidget);
    expect(find.byKey(const ValueKey('history-range')), findsOneWidget);
    expect(find.byKey(const ValueKey('history-resource')), findsNothing);
    await checkLayout(HistoryScope.processes, times.sublist(1));
    expect(
      find.descendant(
        of: _panel(HistoryMetric.cpu),
        matching: find.text('Editor · 7'),
      ),
      findsOneWidget,
    );
    await _select(tester, 'history-range', 'Last 1 min');
    await _select(tester, 'history-grouping', 'Applications');
    await checkLayout(HistoryScope.applications, times.sublist(2));
    expect(
      find.descendant(
        of: _panel(HistoryMetric.cpu),
        matching: find.text('Editor'),
      ),
      findsOneWidget,
    );
    await _select(tester, 'history-range', 'Last 15 min');
    await _select(tester, 'history-grouping', 'System');
    tester.view.physicalSize = const Size(390, 780);
    await tester.pumpAndSettle();
    await checkLayout(HistoryScope.system, times);
    expect(
      find.descendant(
        of: _panel(HistoryMetric.cpu),
        matching: find.text('Overall CPU'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'tapping a compact label expands a live chart across scope and range changes',
    (tester) async {
      var sample = _snapshot(cpu: 52, core: 80, gpu: 15, busy: 20);
      final monitor = _Monitor(() async => sample);
      await _show(tester, () async => monitor);
      final cpu = _panel(HistoryMetric.cpu);
      await tester.tap(find.byKey(const ValueKey('cpu-by-core')));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: cpu, matching: find.text('CPU')));
      await tester.pumpAndSettle();
      sample = _snapshot(cpu: 19, core: 41, gpu: 10, busy: 14);
      await _tick(tester);
      await _select(tester, 'history-range', 'Last 1 min');
      await _select(tester, 'history-grouping', 'System');
      expect(find.byTooltip('Minimize CPU'), findsOneWidget);
      expect(find.text('3 logical CPUs'), findsOneWidget);
      expect(
        find.descendant(of: cpu, matching: find.text('41%')),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Minimize CPU'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: cpu, matching: find.text('19%')),
        findsOneWidget,
      );
      expect(find.byTooltip('Expand CPU'), findsOneWidget);
      expect(find.text('3 logical CPUs'), findsOneWidget);
      final range = tester.widget(find.byKey(const ValueKey('history-range')));
      expect(
        range is SegmentedButton<int>
            ? range.selected.single
            : (range as DropdownButton<int>).value,
        1,
      );
      await tester.tap(find.byKey(const ValueKey('cpu-by-core')));
      await tester.pumpAndSettle();
      expect(find.text('Busiest core'), findsOneWidget);
      expect(
        find.descendant(of: cpu, matching: find.text('41%')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'waits for the pending sample, then restarts with a fresh baseline on resume',
    (tester) async {
      final pending = Completer<PerformanceSnapshot>();
      final first = _Monitor(() => pending.future);
      final second = _Monitor(() async => _snapshot(cpu: 95));
      var opened = 0;
      await _show(tester, () async => ++opened == 1 ? first : second);
      await _tick(tester);
      expect(first.calls, 1);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      pending.complete(_snapshot(cpu: 95));
      await _tick(tester);
      expect(first.disposed, isTrue);
      expect(first.calls, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump();
      expect(opened, 2);
      expect(second.calls, 1);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.byKey(const ValueKey('history-grouping')), findsOneWidget);
      expect(_panel(HistoryMetric.cpu), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await _tick(tester);
      expect(second.disposed, isTrue);
      expect(opened, 2);
      expect(second.calls, 1);
    },
  );

  testWidgets('draws only new samples while the window is in the background', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final recorder = PerformanceRecorder(
      openMonitor: () async => _Monitor(() async => _snapshot(cpu: 40)),
      openArchive: null,
      recordWhenHidden: false,
      // Samples two seconds apart, as on the test clock.
      now: () => tester.binding.clock.now(),
    );
    addTearDown(recorder.dispose);
    recorder.start();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PerformanceScreen(recorder: recorder)),
      ),
    );
    await tester.pump();
    // Longer than the range, so the chart no longer stretches.
    for (var i = 0; i < 160; i++) {
      await _tick(tester);
    }
    await tester.pump(const Duration(milliseconds: 500));
    // The focused window glides towards each sample, moving an image of the
    // bands instead of filling them again each frame.
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    final plot = find
        .byKey(const ValueKey('process-history-plot'), skipOffstage: false)
        .first;
    expect(plot, paints..something((method, _) => method == #drawImage));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    // At rest it draws the outlines themselves.
    expect(plot, isNot(paints..something((method, _) => method == #drawImage)));
    expect(plot, paints..path());
    // Samples keep arriving behind another window, one repaint each.
    await _tick(tester);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.binding.transientCallbackCount, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _tick(tester);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
  });

  testWidgets('records a hidden desktop and breaks the timeline after sleep', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final first = _Monitor(() async => _snapshot(cpu: 70));
    final next = _Monitor(() async => _snapshot());
    var opened = 0;
    var time = DateTime(2026, 12, 11, 12);
    final recorder = PerformanceRecorder(
      openMonitor: () async => ++opened == 1 ? first : next,
      openArchive: null,
      recordWhenHidden: true,
      now: () => time,
    );
    recorder.start();
    await tester.pump();
    expect(recorder.frames, hasLength(1));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    time = time.add(const Duration(seconds: 2));
    await _tick(tester);
    expect(recorder.frames.last.gapBefore, isFalse);
    expect(first.calls, 2);
    time = time.add(const Duration(minutes: 2));
    await _tick(tester);
    expect(first.disposed, isTrue);
    expect(recorder.frames, hasLength(3));
    expect(recorder.frames.last.gapBefore, isTrue);
    expect(next.calls, 1);
    expect(recorder.isLoading, isFalse);
    recorder.dispose();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('retries a failed monitor and reports missing measurements', (
    tester,
  ) async {
    final unavailable = _Monitor(
      () async => const PerformanceSnapshot(
        cpuPercent: null,
        busiestCorePercent: null,
        memoryPercent: null,
        processes: [],
        gpus: [],
        disks: [],
      ),
    );
    var attempts = 0;
    await _show(tester, () async {
      if (++attempts == 1) throw StateError('Counter access failed');
      return unavailable;
    });
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await _tick(tester);
    await _tick(tester);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Utilization unavailable'), findsNothing);
    expect(
      find.descendant(
        of: _panel(HistoryMetric.cpu),
        matching: find.text('No readings'),
      ),
      findsOneWidget,
    );
    expect(find.text('0%'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
