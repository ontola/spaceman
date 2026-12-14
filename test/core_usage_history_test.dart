import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';

ProcessResourceLoad _process(List<CoreUsage>? usage, {String? instance}) =>
    ProcessResourceLoad(
      name: 'Renderer',
      appId: 'browser',
      pid: 42,
      startedAt: 123,
      instanceId: instance,
      coreUsage: usage,
    );

void main() {
  const busy = CoreUsage(core: 23, percent: 45.75);
  const moved = CoreUsage(core: 0, percent: 60);

  test(
    'pool shares equal readings without hiding a move or a missing sample',
    () {
      final pool = HistoryProcessPool();
      final first = pool.share(_process([busy]));
      expect(pool.share(_process([busy])), same(first));
      final next = pool.share(_process([moved]));
      expect(next.coreUsage, [moved]);
      expect(first.coreUsage, [busy]);
      final idle = pool.share(_process([]));
      expect(pool.share(_process([])), same(idle));
      expect(pool.share(_process(null)).coreUsage, isNull);
    },
  );

  test(
    'restores active, measured idle and unavailable core data separately',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'spaceman_core_history',
      );
      addTearDown(() => directory.delete(recursive: true));
      final archive = ProcessHistoryArchive(directory);
      final start = DateTime.utc(2026, 12, 12, 12);
      final samples = [
        _process([busy, moved]),
        _process([], instance: 'a'),
        _process(null, instance: 'b'),
        _process(null),
      ];
      for (final (second, process) in samples.indexed) {
        await archive.append(
          ProcessHistoryFrame(
            time: start.add(Duration(seconds: second)),
            processes: [process],
            coreTraceDenied: second == 2,
          ),
        );
      }
      final frames = await archive.restore(
        start.add(const Duration(seconds: 4)),
      );
      expect(frames.map((f) => f.coreTraceDenied), [false, false, true, false]);
      final restored = frames.map((f) => f.processes.single).toList();
      expect(restored.map((p) => p.instanceId), [null, 'a', 'b', null]);
      expect(restored[0].coreUsage, [busy, moved]);
      expect(restored[1].coreUsage, isEmpty);
      expect(restored[2].coreUsage, isNull);
      expect(restored[3].coreUsage, isNull);
    },
  );

  test('older readings count migrations and PID reuse without inventing activity', () {
    final start = DateTime.utc(2026, 12, 12, 12);
    final readings = [
      _process([busy], instance: 'first'),
      _process([moved], instance: 'first'),
      _process([], instance: 'first'),
      _process(null, instance: 'first'),
      _process([busy], instance: 'next'),
    ];
    final frames = [
      for (final (second, process) in readings.indexed)
        ProcessHistoryFrame(
          time: start.add(Duration(seconds: second)),
          processes: [process],
        ),
    ];
    compactHistory(
      frames,
      start.add(const Duration(hours: 1)),
      historyRetention,
    );
    final processes = frames.single.processes;
    expect(processes.map((p) => p.instanceId), ['first', 'next']);
    // The unavailable reading is excluded. The other lifetime contributes zero.
    expect(processes.first.coreUsage, const [
      CoreUsage(core: 0, percent: 60 / 4),
      CoreUsage(core: 23, percent: 45.75 / 4),
    ]);
    expect(processes.last.coreUsage, const [
      CoreUsage(core: 23, percent: 45.75 / 5),
    ]);
  });
}
