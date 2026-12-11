import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';

void main() {
  test(
    'restores recent process history, including gaps and missing counters',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'spaceman_history_test',
      );
      addTearDown(() => directory.delete(recursive: true));
      final archive = ProcessHistoryArchive(directory);
      final now = DateTime(2026, 12, 11, 12);
      final old = ProcessHistoryFrame(
        time: now.subtract(const Duration(minutes: 17)),
        processes: const [],
      );
      const process = ProcessResourceLoad(
        appId: 'app-a',
        name: 'Renderer',
        pid: 40,
        startedAt: 123,
        cpuPercent: 12.5,
        memoryBytes: 120000,
        readBytesPerSecond: 0,
        networkBytesPerSecond: 10000,
      );
      final recent = ProcessHistoryFrame(
        time: now,
        gapBefore: true,
        processes: const [process],
        receiveBytesPerSecond: 0,
        sendBytesPerSecond: 2000,
      );
      final unrelated = File('${directory.path}/unrelated.txt');
      await unrelated.writeAsString('keep');
      await archive.append(old);
      await archive.append(recent);
      final file = directory.listSync().whereType<File>().singleWhere(
        (f) => f.path.endsWith('.bin'),
      );
      // Simulate exit partway through appending a record.
      await file.writeAsBytes([0, 0, 0, 100, 1, 2], mode: FileMode.append);
      final restored = await ProcessHistoryArchive(directory).restore(now);
      expect(restored, hasLength(1));
      expect(restored.single.processes.single, process);
      expect(restored.single.time, now);
      expect(restored.single.receiveBytesPerSecond, 0);
      expect(restored.single.sendBytesPerSecond, 2000);
      expect(restored.single.gapBefore, isTrue);
      expect(await unrelated.exists(), isTrue);
    },
  );
}
