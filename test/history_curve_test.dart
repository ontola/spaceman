import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/widgets/process_history_chart.dart';

import 'process_history_chart_test.dart' as fixture;

void main() {
  testWidgets(
    'stacked curves and hover use the same time and band boundaries',
    (tester) async {
      await fixture.showChart(tester, [
        fixture.frame(0, [
          fixture.process('A', 1, cpu: 10),
          fixture.process('B', 2, cpu: 30),
        ]),
        fixture.frame(4, [
          fixture.process('A', 1, cpu: 70),
          fixture.process('B', 2, cpu: 30),
        ]),
      ]);
      final rect = tester.getRect(fixture.plot);
      Offset point(double time, double usage) =>
          Offset(rect.width * time, rect.height * (1 - usage / 100));
      // At 1 s the lower boundary has moved from 10% to 19.375%.
      expect(
        fixture.plot,
        paints
          ..path(includes: [point(.25, 16)], excludes: [point(.25, 22)])
          ..path(includes: [point(.25, 22)], excludes: [point(.25, 16)]),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(rect.topLeft + point(.25, 16));
      await tester.pump();
      expect(find.text('A · 1  10%'), findsOneWidget);
      await mouse.moveTo(rect.topLeft + point(.25, 22));
      await tester.pump();
      expect(find.text('B · 2  30%'), findsOneWidget);
      await mouse.removePointer();
    },
  );

  testWidgets(
    'a missing counter leaves a hole and preserves isolated samples',
    (tester) async {
      await fixture.showChart(tester, [
        fixture.frame(0, [fixture.process('A', 1, cpu: 40)]),
        fixture.frame(2, [fixture.process('A', 1)]),
        fixture.frame(4, [fixture.process('A', 1, cpu: 80)]),
      ]);
      final rect = tester.getRect(fixture.plot);
      final y = rect.height * .8;
      expect(
        fixture.plot,
        paints..path(
          includes: [Offset(1, y), Offset(rect.width - 1, y)],
          excludes: [Offset(rect.width / 4, y), Offset(rect.width / 2, y)],
        ),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(rect.topLeft + Offset(1, y));
      await tester.pump();
      expect(find.text('A · 1  40%'), findsOneWidget);
      await mouse.moveTo(rect.topLeft + Offset(rect.width / 6, y));
      await tester.pump();
      expect(find.text('A · 1  40%'), findsNothing);
      await mouse.removePointer();
    },
  );

  testWidgets(
    'GPU hover tracks the curve and reports the nearest measured value',
    (tester) async {
      await fixture.showChart(tester, [
        fixture.frame(0, [fixture.process('A', 1, gpu: 10)]),
        fixture.frame(4, [fixture.process('A', 1, gpu: 90)]),
      ], metric: HistoryMetric.gpu);
      final rect = tester.getRect(fixture.plot);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(
        rect.topLeft + Offset(rect.width * .25, rect.height * .775),
      );
      await tester.pump();
      expect(find.text('A · 1  10%'), findsOneWidget);
      await mouse.moveTo(
        rect.topLeft + Offset(rect.width * .25, rect.height * .9),
      );
      await tester.pump();
      expect(find.text('A · 1  10%'), findsNothing);
      await mouse.removePointer();
    },
  );
}
