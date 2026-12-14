import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/performance_recorder.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/api/performance.dart';
import 'package:spaceman/src/rust/core/performance.dart';

class _Monitor extends Fake implements PerformanceMonitor {
  @override
  Future<PerformanceSnapshot> sample({required bool trackCores}) async =>
      const PerformanceSnapshot(
        cpuPercent: 45,
        processes: [],
        disks: [],
        gpus: [],
      );

  @override
  void dispose() {}
}

class _Archive extends Fake implements ProcessHistoryArchive {
  final restored = Completer<List<ProcessHistoryFrame>>();
  final saved = <ProcessHistoryFrame>[];
  bool pruned = false;

  @override
  Duration retention = historyRetention;

  @override
  Future<List<ProcessHistoryFrame>> restore(DateTime now) => restored.future;

  @override
  Future<void> append(ProcessHistoryFrame frame) async => saved.add(frame);

  @override
  Future<void> prune(DateTime now) async => pruned = true;
}

void main() {
  testWidgets('a background launch can measure before history has loaded', (
    tester,
  ) async {
    final archive = _Archive();
    final now = DateTime.utc(2026, 12, 12, 12);
    final recorder = PerformanceRecorder(
      openMonitor: () async => _Monitor(),
      openArchive: () async => archive,
      recordWhenHidden: true,
      now: () => now,
    );
    addTearDown(recorder.dispose);
    recorder.start(background: true);
    await tester.pump();
    final live = recorder.frames.single;
    expect(live.time, now);
    expect(live.cpuPercent, 45);

    ProcessHistoryFrame historical(Duration age) => ProcessHistoryFrame(
      time: now.subtract(age),
      cpuPercent: 10,
      processes: const [],
      restored: true,
    );
    final recent = historical(const Duration(minutes: 5));
    archive.restored.complete([
      historical(const Duration(hours: 8)),
      recent,
      historical(Duration.zero),
    ]);
    await tester.pump();
    expect(recorder.frames, hasLength(3));
    expect(recorder.frames.last, same(live));
    expect(live.gapBefore, isTrue);
    expect(archive.saved.single, same(live));

    recorder.retention = const Duration(minutes: 15);
    expect(recorder.frames, orderedEquals([recent, live]));
    expect(archive.retention, const Duration(minutes: 15));
    expect(archive.pruned, isTrue);
  });
}
