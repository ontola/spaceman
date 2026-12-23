import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';
import 'package:spaceman/widgets/process_history_chart.dart';

final _epoch = DateTime(2026, 12, 11, 12);
ProcessResourceLoad process(
  String name,
  int pid, {
  int started = 100,
  double? cpu,
  double? gpu,
  double? rx,
}) => ProcessResourceLoad(
  appId: '/apps/$name',
  name: name,
  pid: pid,
  startedAt: started,
  cpuPercent: cpu,
  gpuPercent: gpu,
  receiveBytesPerSecond: rx,
);

ProcessHistoryFrame frame(
  int s,
  List<ProcessResourceLoad> processes, {
  bool gap = false,
  double? rx,
}) => ProcessHistoryFrame(
  time: _epoch.add(Duration(seconds: s)),
  processes: processes,
  receiveBytesPerSecond: rx,
  gapBefore: gap,
);

Future<void> showChart(
  WidgetTester tester,
  List<ProcessHistoryFrame> frames, {
  HistoryMetric metric = HistoryMetric.cpu,
  HistoryScope scope = HistoryScope.processes,
  double width = 1150,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 850);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProcessHistoryChart.panel(
            key: ValueKey(metric),
            frames: frames,
            metric: metric,
            scope: scope,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

final plot = find.byKey(const ValueKey('process-history-plot'));

Future<void> _holdFirstReading(WidgetTester tester) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer();
  await mouse.moveTo(tester.getRect(plot).centerLeft + const Offset(2, 0));
  await tester.pump();
  await tester.sendKeyEvent(LogicalKeyboardKey.space);
  await mouse.removePointer();
  await tester.pump();
}

// The summary in the header can repeat a reading from the legend.
void expectLegendReading(String label, String value) {
  final row = find.widgetWithText(Row, label).first;
  expect(find.descendant(of: row, matching: find.text(value)), findsOneWidget);
}

Future<void> pinProcess(WidgetTester tester, String name) async {
  await tester.tap(find.byTooltip('Find a process'));
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(TextField), name);
  await tester.pump();
  await tester.tap(find.widgetWithText(ListTile, name));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('side legend fits more processes as the compact chart grows', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final frames = [
      frame(0, [
        for (var i = 1; i <= 8; i++) process('Worker $i', i, cpu: i.toDouble()),
      ]),
    ];
    Future<void> resize(double height) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProcessHistoryChart.panel(
                metric: HistoryMetric.cpu,
                scope: HistoryScope.processes,
                frames: frames,
                compact: true,
                rowHeight: height,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(plot).height, height - 12);
      expect(tester.getSize(find.byType(ProcessHistoryChart)).height, height);
    }

    final workers = find.textContaining('Worker ');
    await resize(60);
    expect(workers, findsNWidgets(2));
    await resize(102);
    expect(workers.evaluate().length, inInclusiveRange(3, 5));
    await resize(160);
    expect(workers, findsNWidgets(6));
    expect(find.text('Other processes'), findsOneWidget);
    expect(find.text('Worker 8 · 8'), findsOneWidget);
    await resize(60);
    expect(workers, findsNWidgets(2));
  });

  _rangeSwitchTests();
  testWidgets(
    'hover and keyboard inspect historical values and recorded gaps',
    (tester) async {
      await showChart(tester, [
        frame(0, [process('Editor', 3, cpu: 11), process('Build', 4, cpu: 20)]),
        frame(2, [process('Editor', 3, cpu: 22), process('Build', 4, cpu: 10)]),
        frame(12, [
          process('Editor', 3, cpu: 33),
          process('Build', 4, cpu: 0),
        ], gap: true),
      ]);
      expect(find.text('Latest · 12:00:12'), findsOneWidget);
      final rect = tester.getRect(plot);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(rect.bottomLeft + const Offset(2, -4));
      await tester.pump();
      expect(find.text('11%'), findsOneWidget);
      expect(find.text('20%'), findsOneWidget);
      expect(find.text('Build · 4  20%'), findsOneWidget);
      await mouse.moveTo(rect.center);
      await tester.pump();
      expect(find.text('No sample in this gap.'), findsOneWidget);
      await mouse.moveTo(rect.centerLeft + const Offset(2, 0));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await mouse.moveTo(rect.center);
      await tester.pump();
      expect(find.text('11%'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(find.text('22%'), findsOneWidget);
      await mouse.moveTo(Offset.zero);
      await tester.pump();
      expect(find.text('22%'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.text('Latest · 12:00:12'), findsOneWidget);
      await mouse.removePointer();
    },
  );

  testWidgets('a blank click or a mouse drag never holds the timeline', (
    tester,
  ) async {
    await showChart(tester, [
      frame(0, [process('Editor', 3, cpu: 11)]),
      frame(2, [process('Editor', 3, cpu: 22)]),
    ]);
    final rect = tester.getRect(plot);
    final start = rect.centerLeft + const Offset(2, 0);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    for (final drag in [false, true]) {
      await mouse.moveTo(start);
      await tester.pump();
      expectLegendReading('Editor · 3', '11%');
      await mouse.down(start);
      if (drag) {
        await mouse.moveTo(rect.center);
        await mouse.moveTo(rect.centerRight - const Offset(2, 0));
      }
      await mouse.up();
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(find.text('Latest · 12:00:02'), findsOneWidget);
      expectLegendReading('Editor · 3', '22%');
    }
    await mouse.removePointer();
  });

  testWidgets(
    'network retains interface totals when process attribution is unavailable',
    (tester) async {
      await showChart(
        tester,
        [
          frame(0, [process('Browser', 8, cpu: 4, rx: 100)], rx: 300),
          frame(2, [process('Browser', 8, cpu: 4)], rx: 400),
        ],
        metric: HistoryMetric.received,
        width: 360,
      );
      expect(find.text('Interface total'), findsOneWidget);
      expectLegendReading('Interface total', '400 B/s');
      expect(find.text('Browser · 8'), findsOneWidget);
      expectLegendReading('Browser · 8', '—');
      await _holdFirstReading(tester);
      expectLegendReading('Browser · 8', '100 B/s');
      expectLegendReading('Interface total', '300 B/s');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'pinning a small contributor breaks it out of the remaining band',
    (tester) async {
      final processes = [
        for (var i = 1; i <= 8; i++)
          process('Worker $i', i, cpu: i.toDouble(), gpu: i.toDouble()),
      ];
      final frames = [frame(0, processes), frame(2, processes)];
      await showChart(tester, frames);
      expect(find.text('Other processes'), findsOneWidget);
      expect(find.text('Worker 1 · 1'), findsNothing);
      await pinProcess(tester, 'Worker 1');
      expect(find.text('Worker 1 · 1'), findsNWidgets(2)); // Pin and legend.
      expect(find.text('1%'), findsOneWidget);
      await showChart(tester, frames, metric: HistoryMetric.gpu);
      await pinProcess(tester, 'Worker 1');
      expect(find.text('Other processes (peak)'), findsOneWidget);
      // Workers 2 and 3 remain. Their busiest engines overlap in time.
      expectLegendReading('Other processes (peak)', '3%');
    },
  );
  testWidgets(
    'grouped application rates sum sibling processes at the inspected time',
    (tester) async {
      ProcessResourceLoad sample(int pid, double traffic) =>
          ProcessResourceLoad(
            appId: '/browser',
            name: 'Browser',
            pid: pid,
            startedAt: 100,
            networkBytesPerSecond: traffic,
          );
      final frames = [
        for (final (s, a, b) in [(0, 40.0, 80.0), (2, 60.0, 90.0)])
          ProcessHistoryFrame(
            time: _epoch.add(Duration(seconds: s)),
            receiveBytesPerSecond: 100,
            sendBytesPerSecond: 120,
            processes: [sample(5, a), sample(6, b)],
          ),
      ];
      await showChart(tester, frames, metric: HistoryMetric.network);
      expect(find.text('60 B/s'), findsOneWidget);
      expect(find.text('90 B/s'), findsOneWidget);
      await showChart(
        tester,
        frames,
        metric: HistoryMetric.network,
        scope: HistoryScope.applications,
      );
      expect(find.text('Browser'), findsOneWidget);
      expect(find.text('150 B/s'), findsOneWidget);
      expectLegendReading('Interface total', '220 B/s');
      await _holdFirstReading(tester);
      expect(find.text('120 B/s'), findsOneWidget);
    },
  );

  testWidgets(
    'a sliding window removes departed processes and corrects the remainder',
    (tester) async {
      final a = frame(0, [process('Departed', 1, cpu: 80)]);
      final b = frame(2, [
        for (var i = 1; i <= 8; i++)
          process('Worker $i', i, started: 200, cpu: i.toDouble()),
      ]);
      final c = frame(4, [
        for (var i = 1; i <= 8; i++)
          process('Worker $i', i, started: 200, cpu: 2.0 * i),
      ]);
      await showChart(tester, [a, b]);
      expect(find.text('Departed · 1'), findsOneWidget);
      await showChart(tester, [b, c]);
      expect(find.text('Departed · 1'), findsNothing);
      expect(find.text('Worker 8 · 8'), findsOneWidget);
      expect(find.text('Other processes'), findsOneWidget);
      expect(
        find.text('6%'),
        findsNWidgets(2),
      ); // Worker 3, plus Workers 1 & 2.
      await _holdFirstReading(tester);
      expect(find.text('3%'), findsNWidgets(2));
    },
  );
  testWidgets('hold an old reading and drill into its Other band', (
    tester,
  ) async {
    final frames = [
      for (final n in [0, 1, 2])
        frame(n * 2, [
          for (var p = 1; p <= 8; p++)
            process('Tool $p', p, cpu: p.toDouble() * (n + 1)),
        ]),
    ];
    await showChart(tester, frames);
    await _holdFirstReading(tester);
    await tester.tap(find.text('Other processes'));
    await tester.pumpAndSettle();
    expect(find.text('CPU · 12:00:00'), findsOneWidget);
    expect(find.widgetWithText(ListTile, '2%'), findsOneWidget);
    expect(find.widgetWithText(ListTile, '1%'), findsOneWidget);
    await tester.tap(find.widgetWithText(ListTile, 'Tool 2'));
    await tester.pumpAndSettle();
    expect(find.text('Tool 2 · 2'), findsNWidgets(2));
    await tester.tap(find.text('Live'));
    await tester.pumpAndSettle();
    expect(find.text('Latest · 12:00:04'), findsOneWidget);
    // The sample totals 108% across processes, so the pinned 6% scales to 5.6%.
    expect(find.text('5.6%'), findsOneWidget);
  });
}

void _rangeSwitchTests() {
  testWidgets(
    'switching back to a longer range reuses its chart and matches a fresh one',
    (tester) async {
      // Enough processes that a day of samples is built in several steps.
      List<ProcessHistoryFrame> day(int last) => [
        for (var m = 0; m <= last; m++)
          frame(m * 60, [
            for (var p = 0; p < 300; p++)
              process('P$p', p + 1, cpu: ((p * 7 + m) % 13) / (p + 1)),
          ]),
      ];
      final long = day(600);
      final short = long.sublist(long.length - 5);
      String legend() => [
        for (final t in tester.widgetList<Text>(find.byType(Text)))
          t.data ?? '',
      ].join('|');
      await showChart(tester, long);
      await showChart(tester, short);
      final extended = [...long, ...day(602).sublist(601)];
      await showChart(tester, extended);
      final reused = legend();
      await tester.pumpWidget(const SizedBox());
      await showChart(tester, extended);
      expect(reused, legend());
      // Applications were prepared in the background meanwhile.
      await showChart(tester, extended, scope: HistoryScope.applications);
      final prepared = legend();
      await tester.pumpWidget(const SizedBox());
      await showChart(tester, extended, scope: HistoryScope.applications);
      expect(prepared, legend());
    },
  );
}
