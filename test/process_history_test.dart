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
      final archive = ProcessHistoryArchive(directory)
        ..retention = const Duration(minutes: 15);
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
      // GPU memory follows the optional instance and core fields.
      const game = ProcessResourceLoad(
        appId: 'app-b',
        name: 'Game',
        pid: 41,
        startedAt: 124,
        gpuMemoryBytes: 2147483648,
      );
      final recent = ProcessHistoryFrame(
        time: now,
        gapBefore: true,
        processes: const [process, game],
        cpuPercent: 0,
        busiestCorePercent: 41.5,
        corePercents: const [0, null, 41.5, 12.25],
        memoryPercent: 65,
        gpus: const [
          GpuLoad(name: 'Discrete', busyPercent: 16, memoryBytes: 3e9),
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
      expect(restored.single.processes, [process, game]);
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

  test(
    'averages older counters per process lifetime and never joins a gap',
    () {
      final now = DateTime.utc(2026, 12, 12, 12);
      final start = now.subtract(const Duration(minutes: 20));
      ProcessHistoryFrame reading(
        int second,
        double value, {
        String instance = 'a',
        bool gap = false,
      }) {
        return ProcessHistoryFrame(
          time: start.add(Duration(seconds: second)),
          gapBefore: gap,
          processes: [
            ProcessResourceLoad(
              appId: 'app',
              pid: 40,
              startedAt: 123,
              instanceId: instance,
              name: 'Renderer',
              cpuPercent: value,
              readBytesPerSecond: value == 10 ? null : value,
              sendBytesPerSecond: 0,
            ),
          ],
          cpuPercent: value,
          corePercents: [value, null],
          gpus: [GpuLoad(name: 'Display', busyPercent: value)],
          disks: [DiskLoad(name: 'SSD', writeBytesPerSecond: value)],
          receiveBytesPerSecond: value,
        );
      }

      final frames = [
        reading(2, 10),
        reading(4, 30),
        reading(6, 50, instance: 'b'),
        reading(40, 90, gap: true),
        reading(42, 30),
      ];
      compactHistory(frames, now, historyRetention);
      expect(frames, hasLength(2));
      final first = frames.first;
      expect(first.time, start.add(const Duration(seconds: 4)));
      expect(first.cpuPercent, 30);
      expect(first.corePercents, [30, null]);
      expect(first.gpus.single.busyPercent, 30);
      expect(first.disks.single.writeBytesPerSecond, 30);
      expect(first.receiveBytesPerSecond, 30);
      expect(first.processes.map((p) => p.instanceId), ['a', 'b']);
      expect(first.processes.first.cpuPercent, closeTo(40 / 3, 1e-8));
      expect(first.processes.last.cpuPercent, closeTo(50 / 3, 1e-8));
      expect(first.processes.first.readBytesPerSecond, 15);
      expect(first.processes.first.sendBytesPerSecond, 0);
      expect(first.processes.first.receiveBytesPerSecond, isNull);
      expect(frames.last.gapBefore, isTrue);
      expect(frames.last.cpuPercent, 60);
    },
  );

  test('a day of readings stays bounded without losing recent samples', () {
    final now = DateTime.utc(2026, 12, 12, 12);
    final frames = [
      for (var second = 86402; second >= 0; second -= 2)
        ProcessHistoryFrame(
          time: now.subtract(Duration(seconds: second)),
          processes: const [],
          cpuPercent: second.isEven ? 50 : null,
        ),
    ];
    final latest = frames.last;
    compactHistory(frames, now, historyRetention);
    // 18 hours of five-minute summaries, 345 minute summaries, 451 live.
    expect(frames, hasLength(216 + 345 + 451));
    expect(frames.first.time.isBefore(now.subtract(historyRetention)), isFalse);
    expect(frames.last, same(latest));
    final compact = List.of(frames);
    compactHistory(frames, now, historyRetention);
    expect(frames, orderedEquals(compact));
    compactHistory(frames, now, const Duration(minutes: 15));
    expect(frames, hasLength(451));
    expect(frames.first.time, now.subtract(const Duration(minutes: 15)));
  });

  test('compacts closed minute files, restores older history and prunes on request', () async {
    final directory = await Directory.systemTemp.createTemp(
      'spaceman_compact_test',
    );
    addTearDown(() => directory.delete(recursive: true));
    final archive = ProcessHistoryArchive(directory);
    final start = DateTime.utc(2026, 12, 12, 10);
    final now = start.add(const Duration(minutes: 30));
    for (final second in [0, 2, 60, 62]) {
      await archive.append(
        ProcessHistoryFrame(
          time: start.add(Duration(seconds: second)),
          cpuPercent: second.toDouble(),
          processes: const [
            ProcessResourceLoad(
              appId: 'app',
              pid: 4,
              name: 'Editor',
              startedAt: 10,
              executablePath: '/private-folder/Editor',
            ),
          ],
        ),
      );
    }
    await archive.append(
      ProcessHistoryFrame(time: now, gapBefore: true, processes: const []),
    );
    final reopened = ProcessHistoryArchive(directory);
    final halfHour = await reopened.restore(now);
    expect(halfHour.map((f) => f.cpuPercent), [1, 61, null]);
    expect(halfHour.first.processes.single.executablePath, isNull);
    expect(halfHour.first.restored, isTrue);
    expect(halfHour.last.gapBefore, isTrue);
    expect(
      directory.listSync().where((file) => file.path.endsWith('-1m.bin')),
      hasLength(2),
    );

    final later = now.add(const Duration(hours: 8));
    final byFive = await reopened.restore(later);
    expect(byFive.map((f) => f.cpuPercent), [31, null]);
    expect(
      directory.listSync().where((file) => file.path.endsWith('-5m.bin')),
      hasLength(2),
    );
    expect((await reopened.restore(later)).first.cpuPercent, 31);
    reopened.retention = const Duration(hours: 6);
    await reopened.prune(later);
    expect(directory.listSync(), isEmpty);
  });
}
