import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/screens/performance.dart';
import 'package:spaceman/widgets/process_history_chart.dart';
import 'package:spaceman/performance_recorder.dart';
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
      expect(find.text('Unavailable'), findsWidgets);
      expect(find.text('Read 1.0 GB/s'), findsOneWidget);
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

  testWidgets(
    'resource cards open the matching system timeline and keep its time range',
    (tester) async {
      final monitor = _Monitor(
        () async => _snapshot(cpu: 52, core: 80, gpu: 15, busy: 20),
      );
      await _show(tester, () async => monitor);
      await tester.tap(find.text('Last 5 min'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Last 1 min').last);
      await tester.pumpAndSettle();
      final chart = find.byType(ProcessHistoryChart);
      Key? previousKey = tester.widget<ProcessHistoryChart>(chart).key;
      for (final (label, metric, series) in [
        ('Overall utilization', SystemHistoryMetric.cpu, 'Overall CPU'),
        ('Peak core utilization', SystemHistoryMetric.cpu, 'Busiest core'),
        ('Memory', SystemHistoryMetric.memory, 'Physical memory'),
        ('GPU · Display adapter', SystemHistoryMetric.gpu, 'Display adapter'),
        ('Disk · SSD', SystemHistoryMetric.diskActive, 'SSD'),
        ('Read 1.0 GB/s', SystemHistoryMetric.diskRead, 'SSD'),
        ('Write 0 B/s', SystemHistoryMetric.diskWrite, 'SSD'),
        ('Total traffic', SystemHistoryMetric.network, null),
        ('Total traffic', SystemHistoryMetric.network, null),
      ]) {
        final card = find.text(label).last;
        await tester.ensureVisible(card);
        await tester.tap(card);
        await tester.pumpAndSettle();
        final selected = tester.widget<ProcessHistoryChart>(chart);
        expect(selected.initialSystemMetric, metric);
        expect(selected.initialSeries, series);
        expect(selected.key, isNot(previousKey));
        previousKey = selected.key;
        expect(find.text('System history').hitTestable(), findsOneWidget);
        expect(find.text('Last 1 min').hitTestable(), findsOneWidget);
      }
      expect(find.text('Received 10.0 KB/s'), findsOneWidget);
      expect(find.text('Sent 2.5 KB/s'), findsOneWidget);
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
