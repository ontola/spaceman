import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'src/rust/core/performance.dart';

const historyRetention = Duration(minutes: 15);

class ProcessHistoryFrame {
  const ProcessHistoryFrame({
    required this.time,
    required this.processes,
    this.cpuPercent,
    this.busiestCorePercent,
    this.corePercents = const [],
    this.memoryPercent,
    this.gpus = const [],
    this.disks = const [],
    this.receiveBytesPerSecond,
    this.sendBytesPerSecond,
    this.gapBefore = false,
    this.restored = false,
  });

  final DateTime time;
  final List<ProcessResourceLoad> processes;
  final double? cpuPercent;
  final double? busiestCorePercent;

  /// Indexed by logical processor. A missing reading keeps its position.
  final List<double?> corePercents;
  final double? memoryPercent;
  final List<GpuLoad> gpus;
  final List<DiskLoad> disks;
  final double? receiveBytesPerSecond;
  final double? sendBytesPerSecond;
  final bool gapBefore;

  /// A cached snapshot cannot confirm that any of its processes are still live.
  final bool restored;

  List<Object?> _encode() => [
    time.millisecondsSinceEpoch,
    gapBefore,
    receiveBytesPerSecond,
    sendBytesPerSecond,
    {
      'cpu': cpuPercent,
      'core': busiestCorePercent,
      if (corePercents.isNotEmpty) 'cores': corePercents,
      'memory': memoryPercent,
      'gpus': [
        for (final gpu in gpus) [gpu.name, gpu.busyPercent],
      ],
      'disks': [
        for (final disk in disks)
          [
            disk.name,
            disk.busyPercent,
            disk.readBytesPerSecond,
            disk.writeBytesPerSecond,
          ],
      ],
    },
    for (final p in processes)
      [
        p.pid,
        p.startedAt,
        p.appId,
        p.name,
        p.cpuPercent,
        p.memoryBytes,
        p.readBytesPerSecond,
        p.writeBytesPerSecond,
        p.gpuPercent,
        p.receiveBytesPerSecond,
        p.sendBytesPerSecond,
        p.networkBytesPerSecond,
        // Keep executable paths in memory only. appId is a hash.
        if (p.instanceId != null) p.instanceId,
      ],
  ];

  factory ProcessHistoryFrame._decode(List<dynamic> row) {
    double? number(dynamic n) => (n as num?)?.toDouble();
    // Older v1 records put their first process tuple directly after TX.
    final system = row.length > 4 && row[4] is Map<String, dynamic>
        ? row[4] as Map<String, dynamic>
        : null;
    return ProcessHistoryFrame(
      time: DateTime.fromMillisecondsSinceEpoch(row[0] as int),
      gapBefore: row[1] as bool,
      restored: true,
      receiveBytesPerSecond: number(row[2]),
      sendBytesPerSecond: number(row[3]),
      cpuPercent: number(system?['cpu']),
      busiestCorePercent: number(system?['core']),
      corePercents: [
        for (final value in system?['cores'] as List<dynamic>? ?? const [])
          number(value),
      ],
      memoryPercent: number(system?['memory']),
      gpus: [
        for (final gpu in system?['gpus'] as List<dynamic>? ?? const [])
          GpuLoad(name: gpu[0] as String, busyPercent: number(gpu[1])),
      ],
      disks: [
        for (final disk in system?['disks'] as List<dynamic>? ?? const [])
          DiskLoad(
            name: disk[0] as String,
            busyPercent: number(disk[1]),
            readBytesPerSecond: number(disk[2]),
            writeBytesPerSecond: number(disk[3]),
          ),
      ],
      processes: [
        for (final p in row.skip(system == null ? 4 : 5).cast<List<dynamic>>())
          ProcessResourceLoad(
            pid: p[0] as int,
            startedAt: p[1] as int,
            appId: p[2] as String,
            name: p[3] as String,
            cpuPercent: number(p[4]),
            memoryBytes: number(p[5]),
            readBytesPerSecond: number(p[6]),
            writeBytesPerSecond: number(p[7]),
            gpuPercent: number(p[8]),
            receiveBytesPerSecond: number(p[9]),
            sendBytesPerSecond: number(p[10]),
            networkBytesPerSecond: number(p[11]),
            // Older samples have no instance ID. A PID can be reused.
            instanceId: p.length > 12 ? p[12] as String? : null,
          ),
      ],
    );
  }
}

/// One append-only file per minute and recording session. A complete record
/// can be restored even if the app quit halfway through writing the next one.
class ProcessHistoryArchive {
  ProcessHistoryArchive(this.directory);

  final Directory directory;
  final _session = DateTime.now().microsecondsSinceEpoch;
  int? _lastMinute;

  static Future<ProcessHistoryArchive> open() async {
    final cache = await getApplicationCacheDirectory();
    return ProcessHistoryArchive(Directory('${cache.path}/process-history-v1'));
  }

  Future<List<ProcessHistoryFrame>> restore(DateTime now) =>
      compute(_restore, (directory.path, now));

  Future<void> append(ProcessHistoryFrame frame) async {
    final minute = frame.time.millisecondsSinceEpoch ~/ 60000;
    final prune = minute != _lastMinute;
    _lastMinute = minute;
    await compute(_append, (directory.path, _session, minute, prune, frame));
  }
}

final _bucketPattern = RegExp(r'^(\d+)-(\d+)\.bin$');

List<File> _buckets(Directory directory, DateTime now) {
  final files = <File>[];
  final oldest = now.subtract(historyRetention).millisecondsSinceEpoch ~/ 60000;
  for (final entity in directory.listSync(followLinks: false)) {
    if (entity is! File) continue;
    final match = _bucketPattern.firstMatch(entity.uri.pathSegments.last);
    if (match == null) continue;
    if (int.parse(match[1]!) < oldest) {
      try {
        entity.deleteSync();
      } on FileSystemException {
        // Another instance may be pruning the same expired minute.
      }
    } else {
      files.add(entity);
    }
  }
  return files;
}

void _append((String, int, int, bool, ProcessHistoryFrame) request) {
  final (path, session, minute, prune, frame) = request;
  final dir = Directory(path)..createSync(recursive: true);
  if (prune) _buckets(dir, frame.time);
  final bytes = gzip.encode(utf8.encode(jsonEncode(frame._encode())));
  final packet = Uint8List(4 + bytes.length);
  ByteData.sublistView(packet).setUint32(0, bytes.length);
  packet.setRange(4, packet.length, bytes);
  File('$path/$minute-$session.bin')
      .writeAsBytesSync(packet, mode: FileMode.append);
}

List<ProcessHistoryFrame> _restore((String, DateTime) request) {
  final (path, now) = request;
  final dir = Directory(path);
  if (!dir.existsSync()) return [];
  final oldest = now.subtract(historyRetention);
  final frames = <ProcessHistoryFrame>[];
  for (final file in _buckets(dir, now)) {
    try {
      final bytes = file.readAsBytesSync();
      final header = ByteData.sublistView(bytes);
      var offset = 0;
      while (offset + 4 <= bytes.length) {
        final size = header.getUint32(offset);
        offset += 4;
        if (size == 0 || size > bytes.length - offset) break;
        final chunk = Uint8List.sublistView(bytes, offset, offset + size);
        offset += size;
        final row =
            jsonDecode(utf8.decode(gzip.decode(chunk))) as List<dynamic>;
        final frame = ProcessHistoryFrame._decode(row);
        if (!frame.time.isBefore(oldest) && !frame.time.isAfter(now)) {
          frames.add(frame);
        }
      }
    } on Object {
      // Keep preceding complete frames and try the other minutes.
    }
  }
  frames.sort((a, b) => a.time.compareTo(b.time));
  return frames;
}
