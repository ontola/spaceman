import 'dart:async';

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
  Future<PerformanceSnapshot> sample() {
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
  memoryPercent: 45,
  receiveBytesPerSecond: 10000,
  sendBytesPerSecond: 2500,
  processes: const [],
  topCpuProcesses: const [
    CpuProcessLoad(name: 'Compiler', pid: 321, cpuPercent: 18.3),
  ],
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
  await tester.ensureVisible(menu);
  await tester.tap(menu);
  await tester.pumpAndSettle();
  await tester.tap(find.text(value).last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'distinguishes sustained device load from a spike or a fast transfer',
    (tester) async {
      var sample = _snapshot(cpu: 99, gpu: 95);
      final monitor = _Monitor(() async => sample);
      await _show(tester, () async => monitor);
      expect(find.text('Checking for sustained load'), findsOneWidget);
      sample = _snapshot(cpu: 15, gpu: 95);
      await _tick(tester);
      await _tick(tester);
      expect(find.text('Possible bottleneck'), findsOneWidget);
      expect(
        find.textContaining('Display adapter reached at least 90%'),
        findsOneWidget,
      );
      expect(find.textContaining('Overall CPU use was'), findsNothing);
      expect(find.text('Unavailable', skipOffstage: false), findsWidgets);
      expect(find.text('Read 1.0 GB/s', skipOffstage: false), findsOneWidget);
      sample = _snapshot(cpu: 10, core: 99, busy: 96);
      await _tick(tester);
      expect(find.text('No sustained high load detected'), findsOneWidget);
      await _tick(tester);
      await _tick(tester);
      expect(find.text('Possible bottlenecks'), findsOneWidget);
      expect(
        find.textContaining('A CPU core was at least 95%'),
        findsOneWidget,
      );
      expect(
        find.textContaining('SSD was active at least 90%'),
        findsOneWidget,
      );
      await tester.scrollUntilVisible(find.text('Top CPU processes'), 120);
      expect(find.text('Compiler'), findsOneWidget);
      expect(find.text('321'), findsOneWidget);
      expect(find.text('18.3%'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      expect(monitor.disposed, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(monitor.disposed, isTrue);
    },
  );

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
    recorder.recent.add(_snapshot(cpu: 20, core: 60, gpu: 15, busy: 20));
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
    'resource cards scroll to their system graph and keep the chosen range',
    (tester) async {
      final monitor = _Monitor(
        () async => _snapshot(cpu: 52, core: 80, gpu: 15, busy: 20),
      );
      await _show(tester, () async => monitor);
      await _select(tester, 'history-range', 'Last 1 min');
      for (final (label, metric, series) in [
        ('Overall utilization', HistoryMetric.cpu, 'Overall CPU'),
        ('Peak core utilization', HistoryMetric.cpu, 'Busiest core'),
        ('Physical memory used', HistoryMetric.memory, 'Physical memory'),
        ('GPU · Display adapter', HistoryMetric.gpu, 'Display adapter'),
        ('Disk · SSD', HistoryMetric.diskActive, 'SSD'),
        ('Read 1.0 GB/s', HistoryMetric.diskRead, 'SSD'),
        ('Write 0 B/s', HistoryMetric.diskWrite, 'SSD'),
        ('Total traffic', HistoryMetric.network, null),
        ('Total traffic', HistoryMetric.network, null),
      ]) {
        final card = find.text(label, skipOffstage: false).last;
        await tester.scrollUntilVisible(
          card.hitTestable(),
          260,
          maxScrolls: 60,
        );
        await tester.pumpAndSettle();
        await tester.tap(card);
        await tester.pumpAndSettle();
        final root = _panel(metric);
        final heading = find.descendant(
          of: root,
          matching: find.text(metric.label),
        );
        expect(heading.hitTestable(), findsOneWidget);
        if (series != null) {
          expect(
            find.descendant(
              of: root,
              matching: find.widgetWithText(InputChip, series),
            ),
            findsOneWidget,
          );
        }
        expect(
          tester
              .widgetList<ProcessHistoryChart>(find.byType(ProcessHistoryChart))
              .every((c) => c.scope == HistoryScope.system),
          isTrue,
        );
        expect(find.text('Last 1 min'), findsOneWidget);
      }
      expect(
        find.text('Received 10.0 KB/s', skipOffstage: false),
        findsOneWidget,
      );
      expect(find.text('Sent 2.5 KB/s', skipOffstage: false), findsOneWidget);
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
      expect(find.text('Checking for sustained load'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await _tick(tester);
      expect(second.disposed, isTrue);
      expect(opened, 2);
      expect(second.calls, 1);
    },
  );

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
    expect(recorder.recent, hasLength(1));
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
        topCpuProcesses: [],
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
    expect(find.text('Utilization unavailable'), findsOneWidget);
    expect(find.text('0%'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
