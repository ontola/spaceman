import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/history_chart_data.dart';
import 'package:spaceman/process_history.dart';

import 'process_history_chart_test.dart' show frame, process, showChart;

/// Short-lived compiler jobs: a new set of PIDs in every sample.
List<ProcessHistoryFrame> _build({
  required double job,
  double app = 3,
  int jobs = 4,
}) => [
  for (var s = 0; s < 4; s++)
    frame(s, [
      for (var a = 1; a <= 6; a++) process('App $a', a, cpu: app),
      for (var j = 0; j < jobs; j++)
        process('rustc', 100 + s * jobs + j, cpu: job),
    ]),
];

void main() {
  test('many processes of one executable become a single band', () {
    final chart = HistoryChartData.processes(
      _build(job: 2),
      HistoryMetric.cpu,
      groupApps: false,
    );
    final labels = [
      for (var b = 0; b < chart.bands.length; b++) chart.label(b),
    ];
    expect(labels, contains('rustc · 16 processes'));
    expect(labels.where((l) => l.startsWith('rustc · 1')), hasLength(1));
    expect(labels.last, 'Other processes');
    final band = labels.indexOf('rustc · 16 processes');
    expect(chart.rows.last[band], 8);
    // The menu offers each process of the cluster at the inspected time.
    expect(
      chart.processesFor(chart.bands[band]!, 3).map((p) => p.pid),
      unorderedEquals([112, 113, 114, 115]),
    );
  });

  test('a process that dominates its executable keeps its own band', () {
    final frames = [
      for (var s = 0; s < 3; s++)
        frame(s, [
          process('rustc', 1, cpu: 40),
          process('rustc', 10 + s * 2, cpu: 1),
          process('rustc', 11 + s * 2, cpu: 1),
        ]),
    ];
    final chart = HistoryChartData.processes(
      frames,
      HistoryMetric.cpu,
      groupApps: false,
    );
    expect(chart.label(0), 'rustc · 1');
    expect([
      for (var b = 0; b < chart.bands.length; b++) chart.label(b),
    ], isNot(contains(startsWith('rustc · 3'))));
  });

  test('the Applications view is unchanged', () {
    final chart = HistoryChartData.processes(
      _build(job: 2),
      HistoryMetric.cpu,
      groupApps: true,
    );
    expect(chart.label(chart.bands.indexWhere((k) => k != null)), isNotEmpty);
    expect([
      for (var b = 0; b < chart.bands.length; b++) chart.label(b),
    ], contains('rustc'));
  });

  testWidgets('Other lists the remaining processes of one executable once', (
    tester,
  ) async {
    await showChart(tester, _build(job: .5, app: 15));
    await tester.tap(find.text('Other processes'));
    await tester.pumpAndSettle();
    final row = find.ancestor(
      of: find.text('4 processes'),
      matching: find.byType(ListTile),
    );
    expect(row, findsOneWidget);
    expect(find.descendant(of: row, matching: find.text('rustc')), findsOne);
    expect(
      find.descendant(
        of: row,
        matching: find.text(HistoryMetric.cpu.format(2)),
      ),
      findsOne,
    );
    expect(find.textContaining('PID 1'), findsNothing);

    await tester.tap(row);
    await tester.pumpAndSettle();
    // Pinned, the cluster gets a band of its own.
    expect(find.text('rustc · 16 processes'), findsWidgets);
  });
}
