import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/widgets/process_history_chart.dart';

import 'process_history_chart_test.dart'
    show frame, pinProcess, plot, process, showChart;

void expectLegendOrder(WidgetTester tester, List<String> labels) {
  final heights = [
    for (final label in labels) tester.getCenter(find.text(label).last).dy,
  ];
  for (var i = 1; i < heights.length; i++) {
    expect(heights[i], greaterThan(heights[i - 1]), reason: labels.join(', '));
  }
}

void main() {
  testWidgets('usage rank follows elapsed time and stays fixed on hover', (
    tester,
  ) async {
    final frames = [
      for (final (second, burst, steady) in [
        (0, 90.0, 5.0),
        (1, 70.0, 5.0),
        (2, 0.0, 20.0),
        (12, 0.0, 20.0),
      ])
        frame(second, [
          process('Burst', 1, cpu: burst),
          process('Steady', 2, cpu: steady),
        ]),
    ];
    await showChart(tester, frames);
    expectLegendOrder(tester, ['Steady · 2', 'Burst · 1']);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    await mouse.moveTo(tester.getRect(plot).topLeft + const Offset(1, 5));
    await tester.pump();
    expect(find.text('90%'), findsOneWidget);
    expectLegendOrder(tester, ['Steady · 2', 'Burst · 1']);
    await mouse.removePointer();

    await showChart(tester, frames.take(2).toList());
    expectLegendOrder(tester, ['Burst · 1', 'Steady · 2']);
    await showChart(tester, frames.skip(1).toList());
    expectLegendOrder(tester, ['Steady · 2', 'Burst · 1']);
  });

  testWidgets('sustained usage wins a named band as the window rolls', (
    tester,
  ) async {
    final frames = [
      for (final (second, burst, steady) in [
        (0, 9.0, .5),
        (1, 7.0, .5),
        (2, 0.0, 2.0),
        (12, 0.0, 2.0),
      ])
        frame(second, [
          for (var i = 0; i < 5; i++) process('Worker $i', i + 10, cpu: 12),
          process('Burst', 1, cpu: burst),
          process('Steady', 2, cpu: steady),
        ]),
    ];
    await showChart(tester, frames.take(2).toList());
    expect(find.text('Burst · 1'), findsOneWidget);
    expect(find.text('Steady · 2'), findsNothing);
    await showChart(tester, frames);
    expect(find.text('Steady · 2'), findsOneWidget);
    expect(find.text('Burst · 1'), findsNothing);
    expect(find.text('Other processes'), findsOneWidget);
  });

  testWidgets('a gap and a missing endpoint contribute no measured time', (
    tester,
  ) async {
    await showChart(tester, [
      for (final (s, a, b, isolated) in [
        (0, 60.0, 0.0, null),
        (2, 60.0, 0.0, 100.0),
        (102, 0.0, 100.0, null),
        (103, 0.0, 100.0, 100.0),
      ])
        frame(s, [
          process('Early', 1, cpu: a),
          process('Late', 2, cpu: b),
          process('Isolated', 3, cpu: isolated),
        ], gap: s == 102),
    ]);
    expectLegendOrder(tester, ['Early · 1', 'Late · 2', 'Isolated · 3']);
  });

  testWidgets('Other ranks by its combined usage and GPU peak after pinning', (
    tester,
  ) async {
    final workers = [
      for (var i = 1; i <= 10; i++)
        process('Job $i', i, cpu: i.toDouble(), gpu: i.toDouble()),
    ];
    final frames = [frame(0, workers)];
    await showChart(tester, frames);
    // The remaining 1+2+3+4 ties Job 10, which is listed first.
    expectLegendOrder(tester, ['Job 10 · 10', 'Other processes', 'Job 9 · 9']);

    await pinProcess(tester, 'Job 1');
    // Pinning Job 1 moves Job 5 into Other: 2+3+4+5.
    expectLegendOrder(tester, ['Other processes', 'Job 10 · 10', 'Job 9 · 9']);
    await showChart(tester, frames, metric: HistoryMetric.gpu);
    await pinProcess(tester, 'Job 1');
    expectLegendOrder(tester, [
      'Job 10 · 10',
      'Job 6 · 6',
      'Other processes (peak)',
      'Job 1 · 1',
    ]);
  });

  testWidgets('application rankings use grouped values for each metric', (
    tester,
  ) async {
    final apps = [
      process('Editor', 1, cpu: 45, gpu: 45),
      process('Editor', 2, cpu: 35, gpu: 35),
      process('Browser', 3, cpu: 50, gpu: 50),
    ];
    final frames = [frame(0, apps), frame(2, apps)];
    await showChart(tester, frames, scope: HistoryScope.applications);
    expectLegendOrder(tester, ['Editor', 'Browser']);
    await showChart(
      tester,
      frames,
      metric: HistoryMetric.gpu,
      scope: HistoryScope.applications,
    );
    expectLegendOrder(tester, ['Browser', 'Editor']);
  });
}
