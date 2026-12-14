import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/history_chart_data.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';
import 'package:spaceman/widgets/history_chart_painter.dart';

ProcessResourceLoad _process(int pid, String name, double? cpu) =>
    ProcessResourceLoad(
      appId: name,
      name: name,
      pid: pid,
      startedAt: 1,
      cpuPercent: cpu,
      receiveBytesPerSecond: cpu,
    );

void main() {
  test(
    'a small CPU overrun keeps the axis at 100 and scales just that sample',
    () {
      final frames = [
        for (final (second, load) in [(0, 40.1), (1, 25.0)])
          ProcessHistoryFrame(
            time: DateTime(2026, 1, 1, 0, 0, second),
            processes: [_process(1, 'A', 60), _process(2, 'B', load)],
          ),
      ];
      final cpu = HistoryChartData.processes(
        frames,
        HistoryMetric.cpu,
        groupApps: false,
      );
      expect(cpu.ceiling, 100);
      expect(cpu.rows.first[0], closeTo(60 * 100 / 100.1, 1e-8));
      expect(
        cpu.rows.first.nonNulls.reduce((a, b) => a + b),
        closeTo(100, 1e-8),
      );
      expect(cpu.rows.last, [60, 25]);
      expect(cpu.summary(1), '85%');
      expect(frames.first.processes.first.cpuPercent, 60);

      final rx = HistoryChartData.processes(
        frames,
        HistoryMetric.received,
        groupApps: false,
      );
      expect(rx.ceiling, 200);
      expect(rx.rows.first, [60, 40.1]);
    },
  );

  test('stack, picker and hover agree when CPU shares exceed capacity', () {
    final frame = ProcessHistoryFrame(
      time: DateTime(2026),
      cpuPercent: 90,
      processes: [
        _process(1, 'A', 60),
        _process(2, 'A', 20),
        _process(3, 'B', 40),
        _process(4, 'C', null),
      ],
    );
    final apps = HistoryChartData.processes(
      [frame],
      HistoryMetric.cpu,
      groupApps: true,
    );
    expect(apps.ceiling, 100);
    expect(apps.rows.single, [60, 30]);
    expect(apps.summary(0), '90%');
    expect(apps.candidates(0).map((c) => c.value), [60, 30, null]);
    final ms = frame.time.millisecondsSinceEpoch;
    expect(apps.bandAt(0, ms, .45, 0), 0);
    expect(apps.bandAt(0, ms, .30, 0), 1);
    expect(apps.bandAt(0, ms, .05, 0), isNull);

    final cpu = HistoryChartData.processes(
      [frame],
      HistoryMetric.cpu,
      groupApps: false,
    );
    expect(cpu.rows.single, [45, 15, 30]);
    expect(cpu.legendOrder, [0, 2, 1]);
  });

  test('system CPU does not stack overall and busiest core readings', () {
    final system = HistoryChartData.system([
      ProcessHistoryFrame(
        time: DateTime(2026),
        cpuPercent: 91,
        busiestCorePercent: 100,
        processes: const [],
      ),
    ], HistoryMetric.cpu);
    expect(system.ceiling, 100);
    expect(system.rows.single, [100, 91]);
    expect(system.summary(0), '91%');
  });
}
