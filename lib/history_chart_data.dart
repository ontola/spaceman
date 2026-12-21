import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;

import 'format.dart';
import 'process_history.dart';
import 'src/rust/core/performance.dart';

enum HistoryMetric {
  cpu('CPU', 'Share of total CPU capacity'),
  memory(
    'Memory',
    'Resident memory · shared pages may appear in several processes',
  ),
  gpu('GPU', 'Busiest GPU engine for each process'),
  gpuMemory('GPU memory', 'Video memory allocated by each process'),
  diskActive(
    'Disk active time',
    'Time each physical disk spent servicing requests',
  ),
  diskRead('Disk read', 'Read bytes per second'),
  diskWrite('Disk write', 'Write bytes per second'),
  network('Network', 'Received and sent bytes per second'),
  received('Network received', 'Received bytes per second'),
  sent('Network sent', 'Sent bytes per second');

  const HistoryMetric(this.label, this.description);
  final String label;
  final String description;

  bool get isNetwork => this == network || this == received || this == sent;

  // CPU counters use slightly different sampling intervals. When the
  // process shares exceed capacity, fit them proportionally to the measured
  // total (or 100% if unavailable). Cache once per immutable frame so picks,
  // rankings and stacked areas all use the same readings.
  static final _cpuFactors = Expando<double>();

  static double _cpuFactor(ProcessHistoryFrame frame) {
    var sum = 0.0;
    for (final p in frame.processes) {
      sum += p.cpuPercent ?? 0;
    }
    if (sum <= 100) return 1;
    return (frame.cpuPercent?.clamp(0, 100) ?? 100) / sum;
  }

  double? value(ProcessResourceLoad p, {ProcessHistoryFrame? frame}) =>
      switch (this) {
        cpu when frame != null && p.cpuPercent != null =>
          p.cpuPercent! * (_cpuFactors[frame] ??= _cpuFactor(frame)),
        cpu => p.cpuPercent,
        memory => p.memoryBytes,
        diskRead => p.readBytesPerSecond,
        diskWrite => p.writeBytesPerSecond,
        network => p.networkBytesPerSecond,
        received => p.receiveBytesPerSecond,
        sent => p.sendBytesPerSecond,
        gpu => p.gpuPercent,
        gpuMemory => p.gpuMemoryBytes,
        diskActive => null,
      };

  /// [value] for every process of [frame], without a lookup per process.
  double frameScale(ProcessHistoryFrame frame) =>
      this == cpu ? (_cpuFactors[frame] ??= _cpuFactor(frame)) : 1;

  double? scaled(ProcessResourceLoad p, double scale) => this == cpu
      ? switch (p.cpuPercent) {
          final double v => v * scale,
          null => null,
        }
      : value(p);

  double? interfaceTotal(ProcessHistoryFrame f) => switch (this) {
    network => switch ((f.receiveBytesPerSecond, f.sendBytesPerSecond)) {
      (final double rx, final double tx) => rx + tx,
      _ => null,
    },
    received => f.receiveBytesPerSecond,
    sent => f.sendBytesPerSecond,
    _ => null,
  };

  // GPU readings are peaks of individual engines and cannot be added.
  double combine(double a, double b) => this == gpu ? math.max(a, b) : a + b;

  bool isPercentage({bool system = false}) => switch (this) {
    cpu || gpu || diskActive => true,
    memory => system,
    _ => false,
  };

  String format(double? v, {bool system = false}) {
    if (v == null) return '—';
    if (this == cpu) v = v.clamp(0.0, 100.0);
    if (isPercentage(system: system)) {
      return '${v.toStringAsFixed(v % 1 == 0 ? 0 : 1)}%';
    }
    return '${formatBytes(v.round())}${isLevel ? '' : '/s'}';
  }

  /// Amounts held at a point in time, rather than rates per second.
  bool get isLevel => this == memory || this == gpuMemory;
}

enum HistoryScope {
  processes('Processes'),
  applications('Applications'),
  system('System');

  const HistoryScope(this.label);
  final String label;
}

Map<String, double?> _systemReadings(
  ProcessHistoryFrame f,
  HistoryMetric r,
) => switch (r) {
  HistoryMetric.cpu => {
    'Overall CPU': f.cpuPercent,
    'Busiest core': f.busiestCorePercent,
  },
  HistoryMetric.memory => {'Physical memory': f.memoryPercent},
  HistoryMetric.gpu => {for (final g in f.gpus) g.name: g.busyPercent},
  HistoryMetric.gpuMemory => {for (final g in f.gpus) g.name: g.memoryBytes},
  HistoryMetric.diskActive => {for (final d in f.disks) d.name: d.busyPercent},
  HistoryMetric.diskRead => {
    for (final d in f.disks) d.name: d.readBytesPerSecond,
  },
  HistoryMetric.diskWrite => {
    for (final d in f.disks) d.name: d.writeBytesPerSecond,
  },
  HistoryMetric.network || HistoryMetric.received || HistoryMetric.sent => {
    if (r != HistoryMetric.sent) 'Received': f.receiveBytesPerSecond,
    if (r != HistoryMetric.received) 'Sent': f.sendBytesPerSecond,
  },
};

typedef HistorySeriesKey = ({
  String app,
  int pid,
  int started,
  String? instance,
});

HistorySeriesKey _systemSeries(String name) =>
    (app: name, pid: -2, started: 0, instance: null);

HistorySeriesKey processKey(ProcessResourceLoad p) =>
    (app: p.appId, pid: p.pid, started: p.startedAt, instance: p.instanceId);

/// Every process of one executable or app bundle.
HistorySeriesKey _appKey(String app) =>
    (app: app, pid: -1, started: 0, instance: null);

HistorySeriesKey _identity(ProcessResourceLoad p, bool groupApps) =>
    groupApps ? _appKey(p.appId) : processKey(p);

/// Small integer ids for series keys. Rankings add up readings of hundreds
/// of processes in every sample, and an integer key is much cheaper to hash
/// than a record.
abstract final class _SeriesIds {
  static final _ids = <HistorySeriesKey, int>{};
  static final keys = <HistorySeriesKey>[];

  static int idOf(HistorySeriesKey key) =>
      _ids[key] ??= (keys..add(key)).length - 1;

  static int? find(HistorySeriesKey? key) => key == null ? null : _ids[key];
}

/// The ids of each process in a sample: its own, and its app's.
typedef _FrameIds = ({Int32List process, Int32List app});

final _frameIds = Expando<_FrameIds>();

/// Computed once per immutable sample and shared by every chart and range.
_FrameIds _idsOf(ProcessHistoryFrame frame) =>
    _frameIds[frame] ??= _computeIds(frame);

_FrameIds _computeIds(ProcessHistoryFrame frame) {
  final n = frame.processes.length;
  final process = Int32List(n), app = Int32List(n);
  for (var i = 0; i < n; i++) {
    final p = frame.processes[i];
    process[i] = _SeriesIds.idOf(processKey(p));
    app[i] = _SeriesIds.idOf(_appKey(p.appId));
  }
  return (process: process, app: app);
}

/// [count] is the number of processes a cluster holds, otherwise 1.
typedef HistoryCandidate = ({
  HistorySeriesKey key,
  String name,
  double? value,
  int count,
});

/// A common time axis for every graph and the clock above them.
extension HistoryTimeAxis on List<ProcessHistoryFrame> {
  int timeMs(int index) => this[index].time.millisecondsSinceEpoch;
  int get spanMs => isEmpty ? 0 : timeMs(length - 1) - timeMs(0);

  int nearestSample(int target) {
    var lo = 0;
    var hi = length - 1;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (timeMs(mid) < target) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo == 0 || target - timeMs(lo - 1) > timeMs(lo) - target) return lo;
    return lo - 1;
  }

  int? sampleAt(int target, [double toleranceMs = 0]) {
    if (isEmpty) return null;
    final i = nearestSample(target);
    if ((target - timeMs(i)).abs() <= toleranceMs) return i;
    final next = target < timeMs(i) ? i : i + 1;
    return next > 0 && next < length && !this[next].gapBefore ? i : null;
  }
}

class _Score {
  _Score(this.name);
  final String name;
  int present = 0;
  int measured = 0;
  double sum = 0;
  double area = 0;
  int intervals = 0;

  /// For a cluster: the samples each member process appears in, by id.
  final members = <int, int>{};

  void addInterval(double left, double right, double seconds, int direction) {
    intervals += direction;
    area = intervals == 0
        ? 0
        : area + direction * (left + right) * .5 * seconds;
  }

  /// Descending usage over measured time. Isolated observations can still be
  /// ranked when neither series has a positive measured area.
  int compareUsage(_Score other) {
    final byArea = other.area.compareTo(area);
    if (byArea != 0) return byArea;
    if (area == 0) {
      final byReading = other.sum.compareTo(sum);
      if (byReading != 0) return byReading;
    }
    return (other.measured > 0 ? 1 : 0).compareTo(measured > 0 ? 1 : 0);
  }
}

/// Grouped readings, rankings and labels for one metric in a time window.
class HistoryChartData {
  HistoryChartData.processes(
    this.frames,
    this.metric, {
    required this.groupApps,
    HistorySeriesKey? pin,
    HistorySeriesKey? followed,
    HistoryChartData? previous,
  }) : system = false {
    final prior =
        previous != null &&
            !previous.system &&
            previous.metric == metric &&
            previous.groupApps == groupApps
        ? previous
        : null;
    // On a live update, revisit only the samples entering or leaving the
    // window. A 15-minute window can contain hundreds of thousands of rows.
    _scores = prior?._scores ?? {};
    for (final f in frames) {
      if (!(prior?._rowsByFrame.containsKey(f) ?? false)) _score(f, 1);
    }
    final current = frames.toSet();
    for (var i = 1; i < frames.length; i++) {
      if (!frames[i].gapBefore && frames[i].time.isAfter(frames[i - 1].time)) {
        _predecessors[frames[i]] = frames[i - 1];
      }
    }
    if (prior != null) {
      _scoreIntervals(prior._predecessors, _predecessors, -1);
      for (final f in prior.frames) {
        if (!current.contains(f)) _score(f, -1);
      }
    }
    _scoreIntervals(_predecessors, prior?._predecessors ?? const {}, 1);
    final measured = <HistorySeriesKey>[];
    for (final e in _scores.entries) {
      final key = _SeriesIds.keys[e.key];
      names[key] = e.value.name;
      if (e.value.measured > 0) measured.add(key);
    }
    bool single(HistorySeriesKey k) => !_clusters || !_isCluster(k);
    final ranked = measured.where((k) => single(k) || _eligible(k)).toList()
      ..sort(_compareUsage);
    hasSeriesData = ranked.isNotEmpty;
    // Retain a local search pin alongside the shared process selection.
    final selected = <HistorySeriesKey>{
      if (pin != null && names.containsKey(pin)) pin,
      if (followed != null && (_scoreOf(followed)?.measured ?? 0) > 0) followed,
    };
    final visible = [...selected];
    final clustered = {
      for (final k in selected)
        if (!single(k)) k.app,
    };
    final separate = <String>{};
    for (final key in ranked) {
      if (visible.length >= 6) break;
      if (selected.contains(key)) continue;
      if (single(key)) {
        // Its cluster already holds this process.
        if (_clusters && clustered.contains(key.app)) continue;
        separate.add(key.app);
      } else {
        // A larger process of this executable was shown on its own first.
        if (separate.contains(key.app)) continue;
        clustered.add(key.app);
      }
      visible.add(key);
    }
    // A band keeps its vertical order when processes change rank.
    visible.sort(_compareProcesses);
    bands.addAll(visible);
    final indices = {for (final (i, p) in visible.indexed) p: i};
    if (measured.where(single).any((k) => _bandOf(k, indices) == null)) {
      bands.add(null);
    }

    final reuseRows = prior != null && listEquals(prior.bands, bands);
    final bandIds = {
      for (final MapEntry(:key, :value) in indices.entries)
        _SeriesIds.idOf(key): value,
    };
    var peak = 0.0;
    for (final f in frames) {
      final values =
          (reuseRows ? prior._rowsByFrame[f] : null) ?? _reduce(f, bandIds);
      _rowsByFrame[f] = values;
      final total = metric.interfaceTotal(f);
      totals.add(total);
      rows.add(values);
      final combined = values.whereType<double>().fold<double>(
        0,
        metric.combine,
      );
      peak = math.max(peak, math.max(combined, total ?? 0));
    }
    legendOrder = _rankBands();
    ceiling = _scale(peak);
  }

  HistoryChartData.system(this.frames, this.metric)
    : groupApps = false,
      system = true {
    final readings = [
      for (final frame in frames) _systemReadings(frame, metric),
    ];
    final labels = {for (final row in readings) ...row.keys}.toList()..sort();
    for (final label in labels) {
      final id = _systemSeries(label);
      bands.add(id);
      names[id] = label;
    }
    var peak = 0.0;
    var measured = false;
    for (final row in readings) {
      final values = [for (final label in labels) row[label]];
      for (final v in values.whereType<double>()) {
        measured = true;
        peak = math.max(peak, v);
      }
      rows.add(values);
      totals.add(null);
    }
    hasSeriesData = measured;
    ceiling = _scale(peak);
    legendOrder = _rankBands();
  }

  HistoryChartData.cores(this.frames)
    : metric = HistoryMetric.cpu,
      groupApps = false,
      system = true {
    final count = frames.fold<int>(
      0,
      (n, frame) => math.max(n, frame.corePercents.length),
    );
    for (var i = 0; i < count; i++) {
      final label = 'CPU $i';
      final key = _systemSeries(label);
      bands.add(key);
      names[key] = label;
    }
    for (final frame in frames) {
      final values = frame.corePercents;
      rows.add(
        values.length == count
            ? values
            : [...values, ...List<double?>.filled(count - values.length, null)],
      );
    }
    hasSeriesData = rows.any((row) => row.nonNulls.isNotEmpty);
    ceiling = 100;
    legendOrder = _rankBands();
  }

  double _scale(double peak) {
    if (metric == HistoryMetric.cpu) return 100;
    final base = metric.isPercentage(system: system) ? 100.0 : 1.0;
    if (peak <= base) {
      return base;
    } else {
      final power = math
          .pow(10, (math.log(peak) / math.ln10).floor())
          .toDouble();
      return [
            1,
            2,
            5,
            10,
          ].firstWhere((n) => n * power >= peak, orElse: () => 10) *
          power;
    }
  }

  late final Map<int, _Score> _scores;

  _Score? _scoreOf(HistorySeriesKey key) {
    final id = _SeriesIds.find(key);
    return id == null ? null : _scores[id];
  }

  final _predecessors = <ProcessHistoryFrame, ProcessHistoryFrame>{};
  late final List<int> legendOrder;
  final _rowsByFrame = <ProcessHistoryFrame, List<double?>>{};

  void _score(ProcessHistoryFrame f, int direction) {
    final peaks = <int, double>{};
    final clusters = <int, double?>{};
    final scale = metric.frameScale(f);
    final ids = _idsOf(f);
    final own = groupApps ? ids.app : ids.process;
    final processes = f.processes;
    for (var i = 0; i < processes.length; i++) {
      final p = processes[i];
      final key = own[i];
      var score = _scores[key];
      if (score == null) {
        _scores[key] = score = _Score(
          p.name.isEmpty ? 'Process ${p.pid}' : p.name,
        );
      }
      score.present += direction;
      final v = metric.scaled(p, scale);
      if (_clusters) {
        final cluster = ids.app[i];
        final members = (_scores[cluster] ??= _Score(score.name)).members;
        final n = (members[key] ?? 0) + direction;
        if (n == 0) {
          members.remove(key);
        } else {
          members[key] = n;
        }
        clusters[cluster] = v == null
            ? clusters[cluster]
            : metric.combine(clusters[cluster] ?? 0, v);
      }
      if (v != null) {
        score.measured += direction;
        if (groupApps && metric == HistoryMetric.gpu) {
          peaks[key] = math.max(peaks[key] ?? 0, v);
        } else {
          score.sum += direction * v;
        }
      }
      if (score.present == 0) _scores.remove(key);
    }
    for (final e in peaks.entries) {
      _scores[e.key]?.sum += direction * e.value;
    }
    for (final MapEntry(:key, :value) in clusters.entries) {
      final score = _scores[key]!;
      score.present += direction;
      if (value != null) {
        score.measured += direction;
        score.sum += direction * value;
      }
      if (score.present == 0) _scores.remove(key);
    }
  }

  /// In the Processes view, short-lived processes of one executable, such as
  /// the compiler jobs of a build, can also be shown as a single cluster.
  bool get _clusters => !groupApps && !system;

  static bool _isCluster(HistorySeriesKey key) => key.pid == -1;
  static const _clusterMinimum = 3;

  /// A cluster is offered when it has at least three processes and none of
  /// them accounts for half of its usage. A dominant process stays on its own.
  bool _eligible(HistorySeriesKey key) {
    final score = _scoreOf(key);
    if (score == null ||
        score.members.length < _clusterMinimum ||
        score.measured == 0) {
      return false;
    }
    double weight(_Score s) => score.area > 0 ? s.area : s.sum;
    final total = weight(score);
    return total > 0 &&
        score.members.keys.every(
          (m) => weight(_scores[m] ?? _Score('')) < total * .5,
        );
  }

  Map<int, double> _measuredValues(
    ProcessHistoryFrame frame, {
    bool clusters = false,
  }) {
    final values = <int, double>{};
    void add(int key, double value) {
      final prior = values[key];
      values[key] = prior == null ? value : metric.combine(prior, value);
    }

    final scale = metric.frameScale(frame);
    final ids = _idsOf(frame);
    final own = groupApps ? ids.app : ids.process;
    final processes = frame.processes;
    for (var i = 0; i < processes.length; i++) {
      final value = metric.scaled(processes[i], scale);
      if (value == null) continue;
      add(own[i], value);
      if (clusters && _clusters) add(ids.app[i], value);
    }
    return values;
  }

  /// [_measuredValues] by series key, for a single sample.
  Map<HistorySeriesKey, double> _measuredByKey(ProcessHistoryFrame frame) => {
    for (final MapEntry(:key, :value) in _measuredValues(frame).entries)
      _SeriesIds.keys[key]: value,
  };

  void _scoreIntervals(
    Map<ProcessHistoryFrame, ProcessHistoryFrame> intervals,
    Map<ProcessHistoryFrame, ProcessHistoryFrame> retained,
    int direction,
  ) {
    ProcessHistoryFrame? previousRight;
    Map<int, double>? previousValues;
    for (final entry in intervals.entries) {
      final left = entry.value, right = entry.key;
      if (identical(retained[right], left)) continue;
      final leftValues = identical(left, previousRight)
          ? previousValues!
          : _measuredValues(left, clusters: true);
      final rightValues = _measuredValues(right, clusters: true);
      final seconds = right.time.difference(left.time).inMicroseconds / 1e6;
      for (final e in rightValues.entries) {
        final before = leftValues[e.key];
        if (before != null) {
          _scores[e.key]!.addInterval(before, e.value, seconds, direction);
        }
      }
      previousRight = right;
      previousValues = rightValues;
    }
  }

  List<int> _rankBands() {
    // Rank the displayed aggregates themselves. In particular, Other can be
    // the largest band and its GPU value is the busiest remaining process.
    final scores = List.generate(bands.length, (_) => _Score(''));
    for (var i = 0; i < rows.length; i++) {
      final seconds = i == 0 || frames[i].gapBefore
          ? 0.0
          : frames[i].time.difference(frames[i - 1].time).inMicroseconds / 1e6;
      for (var b = 0; b < scores.length; b++) {
        final value = rows[i][b];
        if (value == null) continue;
        final score = scores[b];
        score.measured++;
        score.sum += value;
        if (seconds > 0) {
          final left = rows[i - 1][b];
          if (left != null) score.addInterval(left, value, seconds, 1);
        }
      }
    }
    return List.generate(bands.length, (b) => b)..sort((a, b) {
      final byUsage = scores[a].compareUsage(scores[b]);
      return byUsage == 0 ? a.compareTo(b) : byUsage;
    });
  }

  List<double?> _reduce(ProcessHistoryFrame f, Map<int, int> indices) {
    final values = List<double?>.filled(bands.length, null);
    final scale = metric.frameScale(f);
    final ids = _idsOf(f);
    final own = groupApps ? ids.app : ids.process;
    final processes = f.processes;
    final other = bands.length - 1;
    for (var i = 0; i < processes.length; i++) {
      final v = metric.scaled(processes[i], scale);
      if (v == null) continue;
      // A process shown on its own wins over its cluster. Any measured
      // process outside the leading bands belongs to Other.
      final b =
          indices[own[i]] ?? (_clusters ? indices[ids.app[i]] : null) ?? other;
      final prior = values[b];
      values[b] = prior == null ? v : metric.combine(prior, v);
    }
    return values;
  }

  /// A process shown on its own wins over its cluster.
  int? _bandOf(HistorySeriesKey key, Map<HistorySeriesKey, int> indices) =>
      indices[key] ?? (_clusters ? indices[_appKey(key.app)] : null);

  /// Processes in a cluster within the current window.
  int clusterSize(HistorySeriesKey key) => _scoreOf(key)?.members.length ?? 0;

  final List<ProcessHistoryFrame> frames;
  final HistoryMetric metric;
  final bool groupApps;
  final bool system;
  bool get showInterfaceTotal => !system && metric.isNetwork;
  late final bool hasInterfaceData =
      showInterfaceTotal && totals.any((v) => v != null);
  final names = <HistorySeriesKey, String>{};
  final bands =
      <HistorySeriesKey?>[]; // null represents the remaining processes.
  final rows = <List<double?>>[];
  final totals = <double?>[];
  late final bool hasSeriesData;
  late final double ceiling;

  int _compareUsage(HistorySeriesKey a, HistorySeriesKey b) {
    final byUsage = _scoreOf(a)!.compareUsage(_scoreOf(b)!);
    return byUsage == 0 ? _compareProcesses(a, b) : byUsage;
  }

  int _compareProcesses(HistorySeriesKey a, HistorySeriesKey b) {
    final byName = names[a]!.compareTo(names[b]!);
    if (byName != 0) return byName;
    final byPid = a.pid.compareTo(b.pid);
    if (byPid != 0) return byPid;
    final byStart = a.started.compareTo(b.started);
    if (byStart != 0) return byStart;
    final byApp = a.app.compareTo(b.app);
    return byApp != 0 ? byApp : (a.instance ?? '').compareTo(b.instance ?? '');
  }

  String label(int band) {
    final p = bands[band];
    if (p == null) {
      final rest = groupApps ? 'Other applications' : 'Other processes';
      return metric == HistoryMetric.gpu ? '$rest (peak)' : rest;
    }
    return seriesName(p);
  }

  String seriesName(HistorySeriesKey p) {
    if (groupApps || system) return names[p]!;
    if (_isCluster(p)) return '${names[p]} · ${clusterSize(p)} processes';
    return '${names[p]} · ${p.pid}';
  }

  /// Capture the order and readings together. A live update can reuse the
  /// score objects while the picker is still open.
  List<HistoryCandidate> candidates(int? index, {bool otherOnly = false}) {
    final values = index == null
        ? <HistorySeriesKey, double>{}
        : _measuredByKey(frames[index]);
    if (otherOnly) {
      final indices = {for (final (i, k) in bands.indexed) ?k: i};
      // Cluster what remains, so that a build's many compiler processes
      // read as one entry instead of a page of small ones.
      final rest = <String, List<HistorySeriesKey>>{};
      for (final key in values.keys) {
        if (_bandOf(key, indices) == null) {
          (rest[key.app] ??= []).add(key);
        }
      }
      final entries = <HistoryCandidate>[
        for (final keys in rest.values)
          if (keys.length < _clusterMinimum || !_clusters)
            for (final key in keys)
              (key: key, name: names[key]!, value: values[key], count: 1)
          else
            (
              key: _appKey(keys.first.app),
              name: names[_appKey(keys.first.app)] ?? names[keys.first]!,
              value: keys.map((k) => values[k]!).reduce(metric.combine),
              count: keys.length,
            ),
      ];
      entries.sort((a, b) {
        final byValue = b.value!.compareTo(a.value!);
        return byValue == 0 ? _compareProcesses(a.key, b.key) : byValue;
      });
      return entries;
    }
    final keys =
        names.keys
            .where(
              (k) =>
                  !_clusters ||
                  !_isCluster(k) ||
                  clusterSize(k) >= _clusterMinimum,
            )
            .toList()
          ..sort(_compareUsage);
    return [
      for (final key in keys)
        (
          key: key,
          name: names[key]!,
          value: _clusters && _isCluster(key)
              ? _clusterValue(values, key)
              : values[key],
          count: _clusters && _isCluster(key) ? clusterSize(key) : 1,
        ),
    ];
  }

  double? _clusterValue(
    Map<HistorySeriesKey, double> values,
    HistorySeriesKey key,
  ) {
    final readings = [
      for (final e in values.entries)
        if (e.key.app == key.app) e.value,
    ];
    return readings.isEmpty ? null : readings.reduce(metric.combine);
  }

  /// A legend can include a process that has exited. Use its last recorded
  /// instance and never substitute a different process with the same PID.
  List<ProcessResourceLoad> processesFor(HistorySeriesKey key, int? index) {
    final cluster = _clusters && _isCluster(key);
    List<ProcessResourceLoad> members(ProcessHistoryFrame frame) => frame
        .processes
        .where(
          (p) => cluster ? p.appId == key.app : _identity(p, groupApps) == key,
        )
        .toList();
    var matches = index == null
        ? <ProcessResourceLoad>[]
        : members(frames[index]);
    if (matches.isEmpty) {
      for (final frame in frames.reversed) {
        matches = members(frame);
        if (matches.isNotEmpty) break;
      }
    }
    matches.sort(
      (a, b) => (metric.value(b) ?? -1).compareTo(metric.value(a) ?? -1),
    );
    return matches;
  }

  bool get overlay => system || metric == HistoryMetric.gpu;

  String format(double? v) => metric.format(v, system: system);

  String summary(int? index) {
    if (index == null) return '—';
    final frame = frames[index];
    final values = rows[index].nonNulls;
    double? sum() => values.isEmpty ? null : values.reduce((a, b) => a + b);
    double? peak(Iterable<double> readings) =>
        readings.isEmpty ? null : readings.reduce(math.max);
    return switch (metric) {
      HistoryMetric.cpu => format(frame.cpuPercent ?? (system ? null : sum())),
      HistoryMetric.memory =>
        frame.memoryPercent == null
            ? format(sum())
            : metric.format(frame.memoryPercent, system: true),
      HistoryMetric.gpu => format(
        peak(frame.gpus.map((g) => g.busyPercent).nonNulls) ?? peak(values),
      ),
      HistoryMetric.gpuMemory => format(
        _sumOrNull(frame.gpus.map((g) => g.memoryBytes).nonNulls) ?? sum(),
      ),
      HistoryMetric.diskActive => format(peak(values)),
      HistoryMetric.diskRead || HistoryMetric.diskWrite => format(sum()),
      HistoryMetric.network ||
      HistoryMetric.received ||
      HistoryMetric.sent => format(metric.interfaceTotal(frame) ?? sum()),
    };
  }
}

double? _sumOrNull(Iterable<double> values) =>
    values.isEmpty ? null : values.reduce((a, b) => a + b);
