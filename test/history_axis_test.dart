import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/history_axis.dart';
import 'package:spaceman/process_history.dart';

ProcessHistoryFrame _at(int ms) => ProcessHistoryFrame(
  time: DateTime.fromMillisecondsSinceEpoch(ms),
  processes: const [],
);

void main() {
  testWidgets('glides to each sample at the speed of the clock', (
    tester,
  ) async {
    final axis = HistoryAxis()..durationMs = 10000;
    addTearDown(axis.dispose);
    final frames = [for (var s = 0; s <= 30; s += 2) _at(s * 1000)];
    axis.follow(28000);
    expect(axis.spanOf(frames), (startMs: 18000.0, spanMs: 10000.0));
    axis.follow(30000);
    // The newest sample enters from the right edge over the next interval.
    expect(axis.spanOf(frames)!.startMs, 18000);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(axis.spanOf(frames)!.startMs, closeTo(18500, 1));
    await tester.pump(const Duration(seconds: 2));
    expect(axis.spanOf(frames)!.startMs, 20000);
    expect(SchedulerBinding.instance.transientCallbackCount, 0);
  });

  testWidgets('jumps after a gap and fits a short recording', (tester) async {
    final axis = HistoryAxis()..durationMs = 60000;
    addTearDown(axis.dispose);
    axis.follow(2000);
    axis.follow(20000);
    final frames = [_at(0), _at(2000), _at(20000)];
    expect(axis.spanOf(frames), (startMs: 0.0, spanMs: 20000.0));
  });

  testWidgets('stops gliding at once in the background', (tester) async {
    final axis = HistoryAxis()..durationMs = 10000;
    addTearDown(axis.dispose);
    final frames = [for (var s = 0; s <= 32; s += 2) _at(s * 1000)];
    axis.follow(28000);
    axis.follow(30000);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(SchedulerBinding.instance.transientCallbackCount, 1);
    axis.animate = false;
    expect(axis.spanOf(frames)!.startMs, 20000);
    expect(SchedulerBinding.instance.transientCallbackCount, 0);
    // Later samples jump without asking for frames in between.
    axis.follow(32000);
    expect(axis.spanOf(frames)!.startMs, 22000);
    expect(SchedulerBinding.instance.transientCallbackCount, 0);
  });

  testWidgets('asks for a frame only when the axis moved a step', (
    tester,
  ) async {
    final axis = HistoryAxis()
      ..durationMs = 10000
      ..minStepMs = 100;
    addTearDown(axis.dispose);
    final frames = [for (var s = 0; s <= 30; s += 2) _at(s * 1000)];
    var repaints = 0;
    axis.addListener(() => repaints++);
    axis.follow(28000);
    repaints = 0;
    axis.follow(30000);
    var waiting = 0;
    // A 144 Hz display over the two-second glide. A step's timer asks for
    // its frame during the pump, so a frame request left waiting between
    // pumps would mean the axis asks for every frame.
    for (var i = 0; i < 300; i++) {
      if (tester.binding.transientCallbackCount > 0) waiting++;
      await tester.pump(const Duration(microseconds: 6944));
    }
    expect(axis.spanOf(frames)!.startMs, 20000);
    expect(axis.gliding, isFalse);
    expect(waiting, lessThan(3));
    // One repaint per 100 ms step.
    expect(repaints, inInclusiveRange(18, 22));
  });
}
