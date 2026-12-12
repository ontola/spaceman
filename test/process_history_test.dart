import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';

void main() {
  test(
    'restores system and process history, including gaps and missing counters',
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
        cpuPercent: 0,
        busiestCorePercent: 41.5,
        corePercents: const [0, null, 41.5, 12.25],
        memoryPercent: 65,
        gpus: const [
          GpuLoad(name: 'Discrete', busyPercent: 16),
          GpuLoad(name: 'Integrated'),
        ],
        disks: const [
          DiskLoad(
            name: 'SSD',
            busyPercent: 38,
            readBytesPerSecond: 128,
            writeBytesPerSecond: 0,
          ),
          DiskLoad(name: 'USB'),
        ],
        receiveBytesPerSecond: 0,
        sendBytesPerSecond: 2000,
      );
      final unrelated = File('${directory.path}/unrelated.txt');
      await unrelated.writeAsString('keep');
      await archive.append(old);
      await archive.append(recent);
      expect(recent.restored, isFalse);
      final file = directory.listSync().whereType<File>().singleWhere(
        (f) => f.path.endsWith('.bin'),
      );
      // Simulate exit partway through appending a record.
      await file.writeAsBytes([0, 0, 0, 100, 1, 2], mode: FileMode.append);
      final restored = await ProcessHistoryArchive(directory).restore(now);
      expect(restored, hasLength(1));
      expect(restored.single.processes.single, process);
      expect(restored.single.time, now);
      expect(restored.single.restored, isTrue);
      expect(restored.single.cpuPercent, 0);
      expect(restored.single.busiestCorePercent, 41.5);
      expect(restored.single.corePercents, recent.corePercents);
      expect(restored.single.memoryPercent, 65);
      expect(restored.single.gpus, recent.gpus);
      expect(restored.single.disks, recent.disks);
      expect(restored.single.receiveBytesPerSecond, 0);
      expect(restored.single.sendBytesPerSecond, 2000);
      expect(restored.single.gapBefore, isTrue);
      expect(await unrelated.exists(), isTrue);
    },
  );

  test('archives instance IDs without writing executable paths', () async {
    final directory = await Directory.systemTemp.createTemp(
      'spaceman_history_privacy_test',
    );
    addTearDown(() => directory.delete(recursive: true));
    final now = DateTime(2026, 12, 11, 12);
    const processes = [
      ProcessResourceLoad(
        appId: 'exe-abc',
        name: 'Editor',
        pid: 40,
        startedAt: 123,
        instanceId: '134050499999999997',
        executablePath: '/private-folder/Editor',
      ),
      ProcessResourceLoad(
        appId: 'exe-abc',
        name: 'Editor',
        pid: 41,
        startedAt: 123,
        executablePath: '/private-folder/Editor',
      ),
    ];
    await ProcessHistoryArchive(directory)
        .append(ProcessHistoryFrame(time: now, processes: processes));

    final file = directory.listSync().whereType<File>().single;
    final packet = await file.readAsBytes();
    final json = utf8.decode(gzip.decode(Uint8List.sublistView(packet, 4)));
    expect(json, isNot(contains('private-folder')));

    final frames = await ProcessHistoryArchive(directory).restore(now);
    final restored = frames.single.processes;
    expect(restored.map((p) => p.instanceId), [
      processes.first.instanceId,
      null,
    ]);
    expect(restored.map((p) => p.executablePath), everyElement(isNull));
  });

  test('restores legacy v1 frames alongside current frames', () async {
    final directory = await Directory.systemTemp.createTemp(
      'spaceman_history_v1_test',
    );
    addTearDown(() => directory.delete(recursive: true));
    final now = DateTime(2026, 12, 11, 12);
    final timestamp = now.millisecondsSinceEpoch;
    final legacy = File(
      '${directory.path}/${(timestamp - 2000) ~/ 60000}-1.bin',
    );
    for (final row in [
      [timestamp - 4000, true, null, null],
      [
        timestamp - 2000,
        false,
        10,
        5,
        [44, 123, 'legacy', 'Browser', 15, 128, null, 0, null, 8, 4, 12],
      ],
      [
        timestamp - 1000,
        false,
        null,
        null,
        {'cpu': 35, 'core': 80},
        [45, 124, 'exe-abc', 'Editor', 5, 64, 0, 0, null, null, null, null],
      ],
    ]) {
      final bytes = gzip.encode(utf8.encode(jsonEncode(row)));
      final header = ByteData(4)..setUint32(0, bytes.length);
      await legacy.writeAsBytes([
        ...header.buffer.asUint8List(),
        ...bytes,
      ], mode: FileMode.append);
    }

    final archive = ProcessHistoryArchive(directory);
    await archive.append(ProcessHistoryFrame(time: now, processes: const []));
    final frames = await archive.restore(now);
    expect(frames, hasLength(4));
    expect(frames.first.gapBefore, isTrue);
    expect(frames.first.processes, isEmpty);
    final process = frames[1].processes.single;
    expect(process.appId, 'legacy');
    expect(process.cpuPercent, 15);
    expect(process.networkBytesPerSecond, 12);
    expect(frames[2].processes.single.name, 'Editor');
    for (final p in frames.expand((frame) => frame.processes)) {
      expect(p.executablePath, isNull);
      expect(p.instanceId, isNull);
    }
    expect(frames[1].receiveBytesPerSecond, 10);
    expect(frames[1].sendBytesPerSecond, 5);
    expect(frames.map((f) => f.cpuPercent), [null, null, 35, null]);
    expect(frames.map((f) => f.busiestCorePercent), [null, null, 80, null]);
    for (final frame in frames) {
      expect(frame.restored, isTrue);
      expect(frame.corePercents, isEmpty);
      expect(frame.memoryPercent, isNull);
      expect(frame.gpus, isEmpty);
      expect(frame.disks, isEmpty);
    }
  });
}
