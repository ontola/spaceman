import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'src/rust/core/performance.dart';

const historyRetention = Duration(hours: 24);

class ProcessHistoryFrame {
  const ProcessHistoryFrame({
    required this.time,
    required this.processes,
    this.cpuPercent,
    this.busiestCorePercent,
    this.corePercents = const [],
    this.coreTraceDenied = false,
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
  final bool coreTraceDenied;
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
      if (coreTraceDenied) 'coreTraceDenied': true,
      'memory': memoryPercent,
      'gpus': [
        for (final gpu in gpus)
          [
            gpu.name,
            gpu.busyPercent,
            if (gpu.memoryBytes != null) gpu.memoryBytes,
          ],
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
        if (p.instanceId != null ||
            p.coreUsage != null ||
            p.gpuMemoryBytes != null)
          p.instanceId,
        // A trailing sparse list keeps older tuples readable. An empty
        // reading means measured idle, null or an omitted list unavailable.
        if (p.coreUsage case final usage?)
          [
            for (final c in usage) ...[c.core, c.percent],
          ]
        else if (p.gpuMemoryBytes != null)
          null,
        if (p.gpuMemoryBytes != null) p.gpuMemoryBytes,
      ],
  ];

  factory ProcessHistoryFrame._decode(
    List<dynamic> row,
    HistoryProcessPool pool,
  ) {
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
      coreTraceDenied: system?['coreTraceDenied'] == true,
      busiestCorePercent: number(system?['core']),
      corePercents: [
        for (final value in system?['cores'] as List<dynamic>? ?? const [])
          number(value),
      ],
      memoryPercent: number(system?['memory']),
      gpus: [
        for (final gpu in system?['gpus'] as List<dynamic>? ?? const [])
          GpuLoad(
            name: gpu[0] as String,
            busyPercent: number(gpu[1]),
            memoryBytes: gpu.length > 2 ? number(gpu[2]) : null,
          ),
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
          pool.share(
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
              coreUsage: p.length > 13 && p[13] != null
                  ? _decodeUsage(p[13] as List<dynamic>)
                  : null,
              gpuMemoryBytes: p.length > 14 ? number(p[14]) : null,
            ),
          ),
      ],
    );
  }
}

List<CoreUsage> _decodeUsage(List<dynamic> pairs) => [
  for (var i = 0; i < pairs.length; i += 2)
    CoreUsage(core: pairs[i] as int, percent: (pairs[i + 1] as num).toDouble()),
];

/// Inactive processes often have identical readings for hours. Share those
/// records and repeated paths instead of retaining a new copy each time.
class HistoryProcessPool {
  final _last = <int, ProcessResourceLoad>{};
  final _pool = <String, String>{};

  String _share(String value) {
    if (_pool.length >= 16384) _pool.clear();
    return _pool.putIfAbsent(value, () => value);
  }

  String? _optional(String? value) => value == null ? null : _share(value);

  ProcessResourceLoad share(ProcessResourceLoad p) {
    final prior = _last[p.pid];
    // Full equality includes instance ID, start time, path and all counters.
    if (prior != null && prior == p) return prior;
    if (_last.length >= 4096) _last.clear();
    final shared = ProcessResourceLoad(
      name: _share(p.name),
      appId: _share(p.appId),
      instanceId: _optional(p.instanceId),
      executablePath: _optional(p.executablePath),
      pid: p.pid,
      startedAt: p.startedAt,
      cpuPercent: p.cpuPercent,
      // The generated process equality compares lists by identity. Reuse
      // identical sparse samples, especially empty readings from idle apps.
      coreUsage: listEquals(prior?.coreUsage, p.coreUsage)
          ? prior?.coreUsage
          : p.coreUsage,
      memoryBytes: p.memoryBytes,
      gpuPercent: p.gpuPercent,
      gpuMemoryBytes: p.gpuMemoryBytes,
      readBytesPerSecond: p.readBytesPerSecond,
      writeBytesPerSecond: p.writeBytesPerSecond,
      networkBytesPerSecond: p.networkBytesPerSecond,
      receiveBytesPerSecond: p.receiveBytesPerSecond,
      sendBytesPerSecond: p.sendBytesPerSecond,
    );
    return _last[p.pid] = prior != null && prior == shared ? prior : shared;
  }
}

/// Keep detail where it helps with diagnosis and progressively average old
/// readings. Align to full wall-clock buckets so that an already summarized
/// minute never needs to be averaged again as the time window slides.
const _minuteMs = Duration.millisecondsPerMinute;
const _frameLimit =
    1200; // ~1045 when recording continuously, plus interruptions.

int _resolution(int minute, int currentMinute) {
  if (minute ~/ 5 < (currentMinute - 360) ~/ 5) return 5;
  if (minute < currentMinute - 15) return 1;
  return 0;
}

/// Operates on chronologically ordered readings, retaining object identity for
/// unchanged samples so the charts can keep their incremental rankings.
void compactHistory(
  List<ProcessHistoryFrame> frames,
  DateTime now,
  Duration retention,
) {
  final cutoff = now.subtract(retention);
  final currentMinute = now.millisecondsSinceEpoch ~/ _minuteMs;
  final result = <ProcessHistoryFrame>[];
  final group = <ProcessHistoryFrame>[];
  int? start;
  void flush() {
    if (group.isEmpty) return;
    result.add(group.length == 1 ? group.single : _average(group));
    group.clear();
  }

  for (final frame in frames) {
    if (frame.time.isBefore(cutoff) || frame.time.isAfter(now)) continue;
    final minute = frame.time.millisecondsSinceEpoch ~/ _minuteMs;
    final step = _resolution(minute, currentMinute);
    if (step == 0) {
      flush();
      result.add(frame);
      continue;
    }
    final bucket = minute - minute % step;
    if (start != bucket || frame.gapBefore) flush();
    start = bucket;
    group.add(frame);
  }
  flush();
  frames
    ..clear()
    ..addAll(
      result.skip(
        result.length > _frameLimit ? result.length - _frameLimit : 0,
      ),
    );
}

double? _mean<T>(List<T> rows, double? Function(T) read, {int absent = 0}) {
  var count = 0, total = 0.0;
  for (final row in rows) {
    final value = read(row);
    if (value == null) continue;
    count++;
    total += value;
  }
  return count == 0 ? null : total / (count + absent);
}

/// Each sparse reading covers every core. If a process moved from one core
/// to another, the time on the first core still averages in its idle samples.
List<CoreUsage>? _meanCoreUsage(
  List<ProcessResourceLoad> group,
  int frameCount,
) {
  final totals = <int, double>{};
  var measured = 0;
  for (final p in group) {
    final usage = p.coreUsage;
    if (usage == null) continue;
    measured++;
    for (final c in usage) {
      totals[c.core] = (totals[c.core] ?? 0) + c.percent;
    }
  }
  if (measured == 0) return null;
  if (totals.isEmpty) return const [];
  final count = measured + (frameCount - group.length);
  return [
    for (final core in totals.keys.toList()..sort())
      CoreUsage(core: core, percent: totals[core]! / count),
  ];
}

/// Group by process lifetime as well as PID. Unavailable counters
/// stay unknown. A process absent during part of the window contributes zero
/// then, so successive processes don't create a fictitious combined peak.
ProcessHistoryFrame _average(List<ProcessHistoryFrame> frames) {
  final processes = <(String, int, int, String?), List<ProcessResourceLoad>>{};
  final disks = <String, List<DiskLoad>>{};
  final gpus = <String, List<GpuLoad>>{};
  var coreCount = 0;
  for (final frame in frames) {
    for (final p in frame.processes) {
      final key = (p.appId, p.pid, p.startedAt, p.instanceId);
      (processes[key] ??= []).add(p);
    }
    for (final disk in frame.disks) {
      (disks[disk.name] ??= []).add(disk);
    }
    for (final gpu in frame.gpus) {
      (gpus[gpu.name] ??= []).add(gpu);
    }
    if (frame.corePercents.length > coreCount) {
      coreCount = frame.corePercents.length;
    }
  }

  double? processMean(
    List<ProcessResourceLoad> group,
    double? Function(ProcessResourceLoad) read,
  ) => _mean(group, read, absent: frames.length - group.length);

  return ProcessHistoryFrame(
    time: frames.first.time.add(
      frames.last.time.difference(frames.first.time) ~/ 2,
    ),
    gapBefore: frames.first.gapBefore,
    restored: frames.last.restored,
    coreTraceDenied: frames.every((f) => f.coreTraceDenied),
    cpuPercent: _mean(frames, (f) => f.cpuPercent),
    memoryPercent: _mean(frames, (f) => f.memoryPercent),
    busiestCorePercent: _mean(frames, (f) => f.busiestCorePercent),
    receiveBytesPerSecond: _mean(frames, (f) => f.receiveBytesPerSecond),
    sendBytesPerSecond: _mean(frames, (f) => f.sendBytesPerSecond),
    corePercents: [
      for (var core = 0; core < coreCount; core++)
        _mean(frames, (f) => f.corePercents.elementAtOrNull(core)),
    ],
    disks: [
      for (final disk in disks.values)
        DiskLoad(
          name: disk.first.name,
          busyPercent: _mean(disk, (d) => d.busyPercent),
          readBytesPerSecond: _mean(disk, (d) => d.readBytesPerSecond),
          writeBytesPerSecond: _mean(disk, (d) => d.writeBytesPerSecond),
        ),
    ],
    gpus: [
      for (final gpu in gpus.values)
        GpuLoad(
          name: gpu.first.name,
          busyPercent: _mean(gpu, (g) => g.busyPercent),
          memoryBytes: _mean(gpu, (g) => g.memoryBytes),
        ),
    ],
    processes: [
      for (final group in processes.values)
        if (group.length == frames.length &&
            group.every((p) => identical(p, group.first)))
          group.first
        else
          ProcessResourceLoad(
            name: group.last.name,
            appId: group.last.appId,
            pid: group.last.pid,
            startedAt: group.last.startedAt,
            instanceId: group.last.instanceId,
            executablePath: group.last.executablePath,
            cpuPercent: processMean(group, (p) => p.cpuPercent),
            coreUsage: _meanCoreUsage(group, frames.length),
            memoryBytes: processMean(group, (p) => p.memoryBytes),
            gpuPercent: processMean(group, (p) => p.gpuPercent),
            gpuMemoryBytes: processMean(group, (p) => p.gpuMemoryBytes),
            readBytesPerSecond: processMean(group, (p) => p.readBytesPerSecond),
            writeBytesPerSecond: processMean(
              group,
              (p) => p.writeBytesPerSecond,
            ),
            receiveBytesPerSecond: processMean(
              group,
              (p) => p.receiveBytesPerSecond,
            ),
            sendBytesPerSecond: processMean(group, (p) => p.sendBytesPerSecond),
            networkBytesPerSecond: processMean(
              group,
              (p) => p.networkBytesPerSecond,
            ),
          ),
    ],
  );
}

/// Append current readings to minute files. Closed minutes are replaced by
/// compact files only after the new packet has been written successfully.
class ProcessHistoryArchive {
  ProcessHistoryArchive(this.directory);

  final Directory directory;
  final _session = DateTime.now().microsecondsSinceEpoch;
  int? _lastMinute;
  Duration retention = historyRetention;

  static Future<ProcessHistoryArchive> open() async {
    final cache = await getApplicationCacheDirectory();
    return ProcessHistoryArchive(Directory('${cache.path}/process-history-v1'));
  }

  Future<List<ProcessHistoryFrame>> restore(DateTime now) =>
      compute(_restore, (directory.path, now, retention));

  Future<void> prune(DateTime now) =>
      compute(_prune, (directory.path, now, retention));

  Future<void> append(ProcessHistoryFrame frame) async {
    final minute = frame.time.millisecondsSinceEpoch ~/ _minuteMs;
    final prune = minute != _lastMinute;
    _lastMinute = minute;
    await compute(_append, (
      directory.path,
      _session,
      minute,
      prune,
      retention,
      frame,
    ));
  }
}

final _bucketPattern = RegExp(r'^(\d+)-(\d+)(?:-([15])m)?\.bin$');

void _remove(File file) {
  try {
    file.deleteSync();
  } on FileSystemException {
    // Another running copy may be compacting the same closed minutes.
  }
}

typedef _Window = (String, DateTime, Duration);

void _prune(_Window window) {
  _maintain(window, restore: false);
}

List<ProcessHistoryFrame> _restore(_Window window) =>
    _maintain(window, restore: true);

List<ProcessHistoryFrame> _maintain(_Window window, {required bool restore}) {
  final (path, now, retention) = window;
  final dir = Directory(path);
  if (!dir.existsSync()) return [];
  final current = now.millisecondsSinceEpoch ~/ _minuteMs;
  final oldest = now.subtract(retention).millisecondsSinceEpoch ~/ _minuteMs;
  final buckets = <String, List<File>>{};
  for (final entity in dir.listSync(followLinks: false)) {
    if (entity is! File) continue;
    final name = entity.uri.pathSegments.last;
    final match = _bucketPattern.firstMatch(name);
    if (match == null) continue;
    final minute = int.tryParse(match[1]!);
    if (minute == null || minute > current) continue;
    final width = int.parse(match[3] ?? '1');
    if (minute + width <= oldest) {
      _remove(entity);
      continue;
    }
    final step = _resolution(minute, current);
    final target = step == 0 || step == 1 && width == 5
        ? name
        : '${minute - minute % step}-${match[2]}-${step}m.bin';
    (buckets[target] ??= []).add(entity);
  }

  final result = <ProcessHistoryFrame>[];
  final pool = HistoryProcessPool();
  // A second app instance can leave overlapping sessions. Load newest first
  // so an oversized directory cannot build an unbounded in-memory result.
  final entries = buckets.entries.toList()
    ..sort((a, b) => b.key.compareTo(a.key));
  for (final entry in entries) {
    final load = restore && result.length < _frameLimit;
    final sources = entry.value;
    final target = File('$path/${entry.key}');
    if (sources.any((file) => file.uri.pathSegments.last == entry.key)) {
      if (load) result.addAll(_read(target, pool));
      continue;
    }
    final frames = [for (final file in sources) ..._read(file, pool)]
      ..sort((a, b) => a.time.compareTo(b.time));
    if (frames.isEmpty) continue;
    compactHistory(frames, now, retention);
    if (load) result.addAll(frames);
    if (frames.isEmpty) continue;
    final temp = File(
      '${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      final packets = BytesBuilder(copy: false);
      for (final frame in frames) {
        packets.add(_packet(frame));
      }
      temp.writeAsBytesSync(packets.takeBytes(), flush: true);
      temp.renameSync(target.path);
      for (final source in sources) {
        _remove(source);
      }
    } on FileSystemException {
      _remove(temp);
    }
  }
  if (restore) {
    result.sort((a, b) => a.time.compareTo(b.time));
    compactHistory(result, now, retention);
  }
  return result;
}

void _append((String, int, int, bool, Duration, ProcessHistoryFrame) request) {
  final (path, session, minute, prune, retention, frame) = request;
  Directory(path).createSync(recursive: true);
  File('$path/$minute-$session.bin')
      .writeAsBytesSync(_packet(frame), mode: FileMode.append);
  if (prune) _prune((path, frame.time, retention));
}

Uint8List _packet(ProcessHistoryFrame frame) {
  final bytes = gzip.encode(utf8.encode(jsonEncode(frame._encode())));
  final packet = Uint8List(4 + bytes.length);
  ByteData.sublistView(packet).setUint32(0, bytes.length);
  packet.setRange(4, packet.length, bytes);
  return packet;
}

Iterable<ProcessHistoryFrame> _read(File file, HistoryProcessPool pool) sync* {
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
      final row = jsonDecode(utf8.decode(gzip.decode(chunk))) as List<dynamic>;
      yield ProcessHistoryFrame._decode(row, pool);
    }
  } on Object {
    // Keep preceding complete frames and try the other minutes.
  }
}
