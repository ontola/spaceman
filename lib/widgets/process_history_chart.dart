import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../format.dart';
import '../process_history.dart';
import '../src/rust/core/performance.dart';

enum _Resource {
  cpu('CPU', 'Share of total CPU capacity'),
  memory(
    'Memory',
    'Resident memory · shared pages may appear in several processes',
  ),
  read('Disk read', 'Read bytes per second'),
  write('Disk write', 'Write bytes per second'),
  traffic('Network', 'Received and sent bytes per second'),
  receive('Network received', 'Received bytes per second'),
  send('Network sent', 'Sent bytes per second'),
  gpu('GPU', 'Busiest GPU engine for each process'),
  memoryUsed('Memory', 'Physical memory used'),
  diskActive('Disk active time', 'Time spent servicing disk requests');

  const _Resource(this.label, this.description);
  final String label;
  final String description;
  bool get percent =>
      this == cpu || this == gpu || this == memoryUsed || this == diskActive;
  bool get network => this == traffic || this == receive || this == send;
  double? value(ProcessResourceLoad p) => switch (this) {
    cpu => p.cpuPercent,
    memory => p.memoryBytes,
    read => p.readBytesPerSecond,
    write => p.writeBytesPerSecond,
    traffic => p.networkBytesPerSecond,
    receive => p.receiveBytesPerSecond,
    send => p.sendBytesPerSecond,
    gpu => p.gpuPercent,
    memoryUsed || diskActive => null,
  };

  double? interfaceTotal(ProcessHistoryFrame f) => switch (this) {
    traffic => switch ((f.receiveBytesPerSecond, f.sendBytesPerSecond)) {
      (final double rx, final double tx) => rx + tx,
      _ => null,
    },
    receive => f.receiveBytesPerSecond,
    send => f.sendBytesPerSecond,
    _ => null,
  };

  String format(double? v) {
    if (v == null) return '—';
    if (percent) return '${v.toStringAsFixed(v % 1 == 0 ? 0 : 1)}%';
    return '${formatBytes(v.round())}${this == memory ? '' : '/s'}';
  }
}

enum SystemHistoryMetric {
  cpu(_Resource.cpu),
  memory(_Resource.memoryUsed),
  gpu(_Resource.gpu),
  diskActive(_Resource.diskActive),
  diskRead(_Resource.read),
  diskWrite(_Resource.write),
  network(_Resource.traffic);

  const SystemHistoryMetric(this._resource);
  final _Resource _resource;
}

enum _Scope {
  processes('Processes'),
  applications('Applications'),
  system('System');

  const _Scope(this.label);
  final String label;
}

Map<String, double?> _systemReadings(ProcessHistoryFrame f, _Resource r) =>
    switch (r) {
      _Resource.cpu => {
        'Overall CPU': f.cpuPercent,
        'Busiest core': f.busiestCorePercent,
      },
      _Resource.memoryUsed => {'Physical memory': f.memoryPercent},
      _Resource.gpu => {for (final g in f.gpus) g.name: g.busyPercent},
      _Resource.diskActive => {for (final d in f.disks) d.name: d.busyPercent},
      _Resource.read => {for (final d in f.disks) d.name: d.readBytesPerSecond},
      _Resource.write => {
        for (final d in f.disks) d.name: d.writeBytesPerSecond,
      },
      _Resource.traffic || _Resource.receive || _Resource.send => {
        if (r != _Resource.send) 'Received': f.receiveBytesPerSecond,
        if (r != _Resource.receive) 'Sent': f.sendBytesPerSecond,
      },
      _Resource.memory => const {},
    };

typedef _SeriesKey = ({String app, int pid, int started});

_SeriesKey _systemSeries(String name) => (app: name, pid: -2, started: 0);

_SeriesKey _identity(ProcessResourceLoad p, bool groupApps) => groupApps
    ? (app: p.appId, pid: -1, started: 0)
    : (app: p.appId, pid: p.pid, started: p.startedAt);

String _time(DateTime time) {
  final local = time.toLocal();
  String pad(int n) => n.toString().padLeft(2, '0');
  return '${pad(local.hour)}:${pad(local.minute)}:${pad(local.second)}';
}

/// Values displayed in the chart, calculated when a sample or selection changes.
/// Pointer movement reuses these rows.
class _Score {
  _Score(this.name);
  final String name;
  int present = 0;
  int measured = 0;
  double sum = 0;
  double area = 0;
  int intervals = 0;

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

class _Chart {
  _Chart(
    this.frames,
    this.resource,
    this.groupApps,
    _SeriesKey? pin, [
    _Chart? previous,
  ]) : system = false {
    final prior =
        previous?.resource == resource && previous?.groupApps == groupApps
        ? previous
        : null;
    // On a live update, revisit only the samples entering or leaving the
    // window. A 15-minute window can contain hundreds of thousands of rows.
    _scores = prior?._scores ?? {};
    for (final f in frames) {
      if (!(prior?.rowsByFrame.containsKey(f) ?? false)) _score(f, 1);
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
    for (final e in _scores.entries) {
      names[e.key] = e.value.name;
    }
    final ranked = _scores.keys.where((p) => _scores[p]!.measured > 0).toList()
      ..sort((a, b) {
        final cmp = _scores[a]!.compareUsage(_scores[b]!);
        return cmp != 0 ? cmp : _compareProcesses(a, b);
      });
    hasSeriesData = ranked.isNotEmpty;
    final visible = ranked.take(6).toList();
    if (pin != null && names.containsKey(pin) && !visible.contains(pin)) {
      if (visible.length == 6) visible.removeLast();
      visible.add(pin);
    }
    // A band keeps its vertical order when processes change rank.
    visible.sort(_compareProcesses);
    bands.addAll(visible);
    final indices = {for (final (i, p) in visible.indexed) p: i};
    if (ranked.any((k) => !indices.containsKey(k))) bands.add(null);

    final reuseRows = prior != null && listEquals(prior.bands, bands);
    var peak = 0.0;
    for (final f in frames) {
      final values =
          (reuseRows ? prior.rowsByFrame[f] : null) ?? _reduce(f, indices);
      rowsByFrame[f] = values;
      final total = resource.interfaceTotal(f);
      totals.add(total);
      rows.add(values);
      final combined = values.whereType<double>().fold<double>(
        0,
        (a, v) => resource == _Resource.gpu ? math.max(a, v) : a + v,
      );
      peak = math.max(peak, math.max(combined, total ?? 0));
    }
    legendOrder = _rankBands();
    ceiling = _scale(peak);
  }

  _Chart.system(this.frames, this.resource) : groupApps = false, system = true {
    final readings = [
      for (final frame in frames) _systemReadings(frame, resource),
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

  double _scale(double peak) {
    final base = resource.percent ? 100.0 : 1.0;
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

  late final Map<_SeriesKey, _Score> _scores;
  final _predecessors = <ProcessHistoryFrame, ProcessHistoryFrame>{};
  late final List<int> legendOrder;
  final rowsByFrame = <ProcessHistoryFrame, List<double?>>{};

  void _score(ProcessHistoryFrame f, int direction) {
    final peaks = <_SeriesKey, double>{};
    for (final p in f.processes) {
      final key = _identity(p, groupApps);
      final score = _scores[key] ??= _Score(
        p.name.isEmpty ? 'Process ${p.pid}' : p.name,
      );
      score.present += direction;
      final v = resource.value(p);
      if (v != null) {
        score.measured += direction;
        if (groupApps && resource == _Resource.gpu) {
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
  }

  Map<_SeriesKey, double> _measuredValues(ProcessHistoryFrame frame) {
    final values = <_SeriesKey, double>{};
    for (final process in frame.processes) {
      final value = resource.value(process);
      if (value == null) continue;
      final key = _identity(process, groupApps);
      final previous = values[key] ?? 0;
      values[key] = resource == _Resource.gpu
          ? math.max(previous, value)
          : previous + value;
    }
    return values;
  }

  void _scoreIntervals(
    Map<ProcessHistoryFrame, ProcessHistoryFrame> intervals,
    Map<ProcessHistoryFrame, ProcessHistoryFrame> retained,
    int direction,
  ) {
    ProcessHistoryFrame? previousRight;
    Map<_SeriesKey, double>? previousValues;
    for (final entry in intervals.entries) {
      final left = entry.value, right = entry.key;
      if (identical(retained[right], left)) continue;
      final leftValues = identical(left, previousRight)
          ? previousValues!
          : _measuredValues(left);
      final rightValues = _measuredValues(right);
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

  List<double?> _reduce(ProcessHistoryFrame f, Map<_SeriesKey, int> indices) {
    final values = List<double?>.filled(bands.length, null);
    for (final p in f.processes) {
      final v = resource.value(p);
      if (v == null) continue;
      final i = indices[_identity(p, groupApps)] ?? (bands.length - 1);
      // Any measured process outside the leading bands belongs to Other.
      final old = values[i] ?? 0;
      values[i] = resource == _Resource.gpu ? math.max(old, v) : old + v;
    }
    return values;
  }

  final List<ProcessHistoryFrame> frames;
  final _Resource resource;
  final bool groupApps;
  final bool system;
  bool get showInterfaceTotal => !system && resource.network;
  final names = <_SeriesKey, String>{};
  final bands = <_SeriesKey?>[]; // null represents the remaining processes.
  final rows = <List<double?>>[];
  final totals = <double?>[];
  late final bool hasSeriesData;
  late final double ceiling;

  int _compareProcesses(_SeriesKey a, _SeriesKey b) {
    final byName = names[a]!.compareTo(names[b]!);
    if (byName != 0) return byName;
    final byPid = a.pid.compareTo(b.pid);
    if (byPid != 0) return byPid;
    final byStart = a.started.compareTo(b.started);
    return byStart != 0 ? byStart : a.app.compareTo(b.app);
  }

  String label(int band) {
    final p = bands[band];
    if (p == null) {
      final rest = groupApps ? 'Other applications' : 'Other processes';
      return resource == _Resource.gpu ? '$rest (peak)' : rest;
    }
    return seriesName(p);
  }

  String seriesName(_SeriesKey p) {
    return groupApps || system ? names[p]! : '${names[p]} · ${p.pid}';
  }

  int ms(int i) => frames[i].time.millisecondsSinceEpoch;
  int get span => frames.isEmpty ? 0 : ms(frames.length - 1) - ms(0);
  double position(int i) => span == 0 ? .5 : (ms(i) - ms(0)) / span;
  bool get overlay => system || resource == _Resource.gpu;
  static const markerRadius = 1.5;

  double cursorPosition(int target) => span == 0 ? .5 : (target - ms(0)) / span;

  int nearest(int target) {
    var lo = 0;
    var hi = frames.length - 1;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (ms(mid) < target) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo == 0 || target - ms(lo - 1) > ms(lo) - target) return lo;
    return lo - 1;
  }

  int? at(int target, [double toleranceMs = 0]) {
    if (frames.isEmpty) return null;
    final i = nearest(target);
    if ((target - ms(i)).abs() <= toleranceMs) return i;
    final next = target < ms(i) ? i : i + 1;
    return next > 0 && next < frames.length && !frames[next].gapBefore
        ? i
        : null;
  }

  Size? _pathSize;
  List<Path> _paths = [];

  List<Path> paths(Size size) {
    if (size == _pathSize) return _paths;
    _pathSize = size;
    final n = frames.length;
    final xs = List.generate(n, (i) => position(i) * size.width);
    final bottoms = List<double>.filled(n, 0);
    double y(double value) => size.height * (1 - value / ceiling);

    Path series(double? Function(int) reading, {bool fill = false}) {
      final path = Path();
      double upper(int i) => y(reading(i)! + (fill ? bottoms[i] : 0));
      // Linear x controls and horizontal end tangents produce smoothstep in
      // time. Every stack boundary uses the same bounded interpolation.
      void curve(int a, int b, double Function(int) edge) {
        final dx = (xs[b] - xs[a]) / 3;
        path.cubicTo(xs[a] + dx, edge(a), xs[b] - dx, edge(b), xs[b], edge(b));
      }

      var i = 0;
      while (i < n) {
        if (reading(i) == null) {
          i++;
          continue;
        }
        final first = i;
        path.moveTo(xs[i], upper(i));
        while (i + 1 < n &&
            !frames[i + 1].gapBefore &&
            reading(i + 1) != null) {
          curve(i, i + 1, upper);
          i++;
        }
        if (i == first) {
          if (fill) {
            path.addRect(
              Rect.fromLTRB(
                xs[i] - markerRadius,
                upper(i),
                xs[i] + markerRadius,
                y(bottoms[i]),
              ),
            );
          } else {
            path.moveTo(xs[i] - markerRadius, upper(i));
            path.lineTo(xs[i] + markerRadius, upper(i));
          }
        } else if (fill) {
          double lower(int j) => y(bottoms[j]);
          path.lineTo(xs[i], lower(i));
          for (var j = i; j > first; j--) {
            curve(j, j - 1, lower);
          }
          path.close();
        }
        i++;
      }
      if (fill) {
        for (var j = 0; j < n; j++) {
          bottoms[j] += reading(j) ?? 0;
        }
      }
      return path;
    }

    return _paths = [
      for (var b = 0; b < bands.length; b++)
        series((i) => rows[i][b], fill: !overlay),
      if (showInterfaceTotal) series((i) => totals[i]),
    ];
  }

  bool _isolated(int i, int b) =>
      (i == 0 || frames[i].gapBefore || rows[i - 1][b] == null) &&
      (i + 1 == frames.length ||
          frames[i + 1].gapBefore ||
          rows[i + 1][b] == null);

  int? bandAt(int i, int target, double fraction, double toleranceMs) {
    final height = (1 - fraction) * ceiling;
    final delta = target - ms(i);
    final j = delta < 0 ? i - 1 : i + 1;
    final connected =
        j >= 0 && j < frames.length && !frames[math.max(i, j)].gapBefore;
    final t = connected && ms(i) != ms(j) ? delta / (ms(j) - ms(i)) : 0.0;
    final weight = t * t * (3 - 2 * t);
    var bottom = 0.0, neighborBottom = 0.0;
    var closest = .04 * ceiling;
    int? hit;
    for (final (b, value) in rows[i].indexed) {
      final neighbor = connected ? rows[j][b] : null;
      final marker =
          value != null && delta.abs() <= toleranceMs && _isolated(i, b);
      if (value != null && (delta == 0 || marker || neighbor != null)) {
        final w = marker ? 0.0 : weight;
        final v = value + ((neighbor ?? value) - value) * w;
        if (overlay) {
          final distance = (height - v).abs();
          if (distance <= closest) {
            closest = distance;
            hit = b;
          }
        } else {
          final base = bottom + (neighborBottom - bottom) * w;
          if (v > 0 && height >= base && height <= base + v) hit = b;
        }
      }
      bottom += value ?? 0;
      neighborBottom += neighbor ?? 0;
    }
    return hit;
  }
}

class ProcessHistoryChart extends StatefulWidget {
  const ProcessHistoryChart({
    super.key,
    required this.frames,
    this.timeRangeControl,
    this.initialSystemMetric,
    this.initialSeries,
  });
  final SystemHistoryMetric? initialSystemMetric;
  final String? initialSeries;
  final Widget? timeRangeControl;
  final List<ProcessHistoryFrame> frames;

  @override
  State<ProcessHistoryChart> createState() => _ProcessHistoryChartState();
}

class _ProcessHistoryChartState extends State<ProcessHistoryChart> {
  var _resource = _Resource.cpu;
  var _scope = _Scope.processes;
  bool get _groupApps => _scope == _Scope.applications;
  bool get _system => _scope == _Scope.system;
  final _focus = FocusNode();
  _SeriesKey? _pin;
  int? _cursor;
  bool _hold = false;
  double? _cursorY;
  double _cursorToleranceMs = 0;
  _Chart _chart = _Chart(const [], _Resource.cpu, false, null);
  final _hues = <_SeriesKey, double>{};

  @override
  void initState() {
    super.initState();
    if (widget.initialSystemMetric case final metric?) {
      _scope = _Scope.system;
      _resource = metric._resource;
      if (widget.initialSeries case final name?) {
        _pin = _systemSeries(name);
      }
    }
    _refresh();
  }

  @override
  void didUpdateWidget(ProcessHistoryChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.frames.isEmpty && _chart.frames.isEmpty) return;
    if (widget.frames.length == _chart.frames.length &&
        widget.frames.isNotEmpty &&
        identical(widget.frames.first, _chart.frames.first) &&
        identical(widget.frames.last, _chart.frames.last)) {
      return;
    }
    _refresh();
  }

  void _refresh() {
    _chart = _system
        ? _Chart.system(List.of(widget.frames), _resource)
        : _Chart(
            List.of(widget.frames),
            _resource,
            _groupApps,
            _pin,
            _chart.system ? null : _chart,
          );
    if (!_chart.names.containsKey(_pin)) _pin = null;
    if (_cursor != null && (_chart.frames.isEmpty || _cursor! < _chart.ms(0))) {
      _cursor = null;
      _hold = false;
    }
    _hues.removeWhere((k, _) => !_chart.names.containsKey(k));
    // Keep established process colours. Give each new band the hue furthest
    // from the visible neighbours, including after a PID is recycled.
    final inUse = <double>[for (final p in _chart.bands) ?_hues[p]];
    for (final p in _chart.bands.whereType<_SeriesKey>()) {
      if (_hues.containsKey(p)) continue;
      final seed = (p.app.hashCode + p.pid * 47 + p.started * 13) % 360;
      var best = seed.toDouble();
      var clearance = -1.0;
      for (var n = 0; n < 12; n++) {
        final hue = (seed + n * 30) % 360.0;
        var distance = 360.0;
        for (final other in inUse) {
          final d = (other - hue).abs();
          distance = math.min(distance, math.min(d, 360 - d));
        }
        if (distance > clearance) {
          best = hue;
          clearance = distance;
        }
      }
      _hues[p] = best;
      inUse.add(best);
    }
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _setCursor(int? ms, [double? y, double toleranceMs = 0]) {
    if (ms == null) _hold = false;
    if (_cursor == ms && _cursorY == y && _cursorToleranceMs == toleranceMs) {
      return;
    }
    setState(() {
      _cursor = ms;
      _cursorY = y;
      _cursorToleranceMs = toleranceMs;
    });
  }

  void _step(int delta) {
    if (_chart.frames.isEmpty) return;
    _hold = true;
    final current = _cursor == null
        ? _chart.frames.length - 1
        : _chart.nearest(_cursor!);
    _setCursor(_chart.ms((current + delta).clamp(0, _chart.frames.length - 1)));
  }

  void _setPin(_SeriesKey? key) => setState(() {
    _pin = key;
    _refresh();
  });

  Future<void> _findProcess({int? otherAt}) async {
    final index =
        otherAt ??
        (_cursor == null
            ? _chart.frames.length - 1
            : _chart.at(_cursor!, _cursorToleranceMs));
    final values = <_SeriesKey, double>{};
    final frame = index == null || index < 0 ? null : _chart.frames[index];
    if (frame != null) {
      for (final p in frame.processes) {
        final key = _identity(p, _groupApps);
        final v = _resource.value(p);
        if (v == null || (otherAt != null && _chart.bands.contains(key))) {
          continue;
        }
        final old = values[key] ?? 0;
        values[key] = _resource == _Resource.gpu ? math.max(v, old) : v + old;
      }
    }
    final picker = _ProcessPicker(
      names: otherAt == null
          ? _chart.names
          : {for (final k in values.keys) k: _chart.names[k]!},
      groupApps: _groupApps,
      scores: otherAt == null ? Map.of(_chart._scores) : null,
      values: values,
      resource: _resource,
      measured: frame?.time,
      title: otherAt != null
          ? (_groupApps ? 'Other applications' : 'Other processes')
          : (_groupApps ? 'Find an application' : 'Find a process'),
    );
    final chosen = await showDialog<_SeriesKey>(
      context: context,
      builder: (context) => picker,
    );
    if (chosen != null && mounted) _setPin(chosen);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final colors = [
      for (final p in _chart.bands)
        if (p == null)
          scheme.outline
        else
          HSLColor.fromAHSL(
            1,
            _hues[p]!,
            dark ? .60 : .68,
            dark ? .64 : .43,
          ).toColor(),
    ];
    final hasData = _chart.hasSeriesData || _chart.totals.any((v) => v != null);
    final i = _cursor == null
        ? (_chart.frames.isEmpty ? null : _chart.frames.length - 1)
        : _chart.at(_cursor!, _cursorToleranceMs);
    final band = i != null && _cursorY != null
        ? _chart.bandAt(i, _cursor!, _cursorY!, _cursorToleranceMs)
        : null;
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              children: [
                Text(switch (_scope) {
                  _Scope.system => 'System history',
                  _Scope.applications => 'Application history',
                  _Scope.processes => 'Process history',
                }, style: theme.textTheme.titleLarge),
                Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    ?widget.timeRangeControl,
                    DropdownButton<_Scope>(
                      key: const ValueKey('history-grouping'),
                      value: _scope,
                      isDense: true,
                      items: [
                        for (final scope in _Scope.values)
                          DropdownMenuItem(
                            value: scope,
                            child: Text(scope.label),
                          ),
                      ],
                      onChanged: (scope) {
                        if (scope == null) return;
                        setState(() {
                          _scope = scope;
                          _resource = switch ((_system, _resource)) {
                            (true, _Resource.memory) => _Resource.memoryUsed,
                            (false, _Resource.memoryUsed) => _Resource.memory,
                            (false, _Resource.diskActive) => _Resource.read,
                            _ => _resource,
                          };
                          _pin = null;
                          _cursorY = null;
                          _refresh();
                        });
                      },
                    ),
                    DropdownButton<_Resource>(
                      key: const ValueKey('history-resource'),
                      value: _resource,
                      isDense: true,
                      items: [
                        for (final r in _Resource.values)
                          if (_system
                              ? r != _Resource.memory
                              : r != _Resource.diskActive &&
                                    r != _Resource.memoryUsed)
                            DropdownMenuItem(value: r, child: Text(r.label)),
                      ],
                      onChanged: (r) {
                        if (r != null) {
                          setState(() {
                            _resource = r;
                            _cursorY = null;
                            _refresh();
                          });
                        }
                      },
                    ),
                    if (!_system)
                      IconButton(
                        tooltip: _groupApps
                            ? 'Find an application'
                            : 'Find a process',
                        icon: const Icon(Icons.search),
                        onPressed: _chart.names.isEmpty ? null : _findProcess,
                      ),
                  ],
                ),
              ],
            ),
            Text(switch ((_resource, _groupApps)) {
              (_Resource.cpu, _) when _system =>
                'Overall CPU and busiest core utilization',
              (_Resource.gpu, _) when _system => 'Utilization per GPU',
              (_Resource.read || _Resource.write, _) when _system =>
                'Transfer rate per disk',
              (_Resource.traffic || _Resource.receive || _Resource.send, _)
                  when _system =>
                'Transfer rate across network interfaces',
              (_Resource.memory, _) when Platform.isWindows =>
                'Private working set',
              (_Resource.gpu, true) => "Busiest process engine per application",
              _ => _resource.description,
            }, style: theme.textTheme.bodySmall),
            if (_pin case final p?)
              Align(
                alignment: Alignment.centerLeft,
                child: InputChip(
                  avatar: const Icon(Icons.push_pin, size: 15),
                  label: Text(_chart.seriesName(p)),
                  onDeleted: () => _setPin(null),
                  deleteButtonTooltipMessage: _system
                      ? 'Unpin series'
                      : 'Unpin process',
                ),
              ),
            const SizedBox(height: 12),
            if (!hasData)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 36),
                child: Text(
                  _chart.frames.isEmpty
                      ? (_system
                            ? 'Waiting for system readings…'
                            : 'Waiting for process readings…')
                      : 'No ${_resource.label.toLowerCase()} measurements for this period.',
                  textAlign: TextAlign.center,
                ),
              )
            else ...[
              LayoutBuilder(
                builder: (context, box) {
                  final plot = _plot(colors, i, band);
                  final legend = _legend(colors, i, band);
                  if (box.maxWidth < 860) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [plot, const SizedBox(height: 12), legend],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: plot),
                      const SizedBox(width: 20),
                      SizedBox(width: 238, child: legend),
                    ],
                  );
                },
              ),
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  Platform.isAndroid || Platform.isIOS
                      ? 'Tap or drag across the graph to inspect a reading.'
                      : 'Hover to inspect. Click to hold a reading.',
                  style: theme.textTheme.bodySmall,
                ),
              ),
              if (_chart.showInterfaceTotal)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_networkNote(), style: theme.textTheme.bodySmall),
                ),
            ],
          ],
        ),
      ),
    );
  }

  String _networkNote() {
    if (Platform.isWindows && _resource == _Resource.traffic) {
      return 'Process traffic estimates can undercount transfers. The line shows total interface traffic.';
    }
    if (!_chart.hasSeriesData) {
      if (Platform.isWindows) {
        return 'Per-process receive and send rates require performance trace access on Windows. Network shows combined traffic.';
      }
      return 'Only interface totals are available for this period.';
    }
    return 'The interface total includes traffic without a process reading.';
  }

  Widget _plot(List<Color> colors, int? selected, int? band) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final frames = _chart.frames;
    final first = frames.first.time;
    final last = frames.last.time;
    final plotHeight = MediaQuery.sizeOf(context).width >= 720 ? 340.0 : 240.0;
    final textStyle = theme.textTheme.labelSmall;
    void inspect(Offset p, Size size) {
      final frac = (p.dx / size.width).clamp(0.0, 1.0);
      final t = _chart.ms(0) + (_chart.span * frac).round();
      final tolerance = _Chart.markerRadius * _chart.span / size.width;
      final y =
          _chart.span == 0 &&
              (frac - .5).abs() * size.width > _Chart.markerRadius
          ? null
          : (p.dy / size.height).clamp(0.0, 1.0);
      _setCursor(t, y, tolerance);
    }

    return Column(
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: plotHeight,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (final fraction in [1.0, .5, 0.0])
                    Text(
                      _resource.format(fraction * _chart.ceiling),
                      style: textStyle,
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                children: [
                  LayoutBuilder(
                    builder: (context, box) {
                      final size = Size(box.maxWidth, plotHeight);
                      return Semantics(
                        label:
                            '${_resource.label} history. Left and right arrows inspect readings.',
                        onIncrease: () => _step(1),
                        onDecrease: () => _step(-1),
                        child: Focus(
                          focusNode: _focus,
                          onKeyEvent: (_, event) {
                            if (event is KeyUpEvent) {
                              return KeyEventResult.ignored;
                            }
                            if (event.logicalKey ==
                                    LogicalKeyboardKey.arrowLeft ||
                                event.logicalKey ==
                                    LogicalKeyboardKey.arrowRight) {
                              _step(
                                event.logicalKey == LogicalKeyboardKey.arrowLeft
                                    ? -1
                                    : 1,
                              );
                            } else if (event.logicalKey ==
                                LogicalKeyboardKey.escape) {
                              _setCursor(null);
                            } else {
                              return KeyEventResult.ignored;
                            }
                            return KeyEventResult.handled;
                          },
                          child: MouseRegion(
                            cursor: SystemMouseCursors.precise,
                            onHover: (event) {
                              if (!_hold) inspect(event.localPosition, size);
                            },
                            onExit: (_) {
                              if (!_hold) _setCursor(null);
                            },
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTapDown: (details) {
                                _hold = true;
                                _focus.requestFocus();
                                inspect(details.localPosition, size);
                              },
                              onHorizontalDragUpdate: (details) {
                                _hold = true;
                                inspect(details.localPosition, size);
                              },
                              child: Stack(
                                children: [
                                  CustomPaint(
                                    key: const ValueKey('process-history-plot'),
                                    size: size,
                                    painter: _TimelinePainter(
                                      _chart,
                                      colors,
                                      scheme.outlineVariant,
                                      scheme.onSurface,
                                      _cursor,
                                      band,
                                      _pin,
                                    ),
                                  ),
                                  if (band != null && selected != null)
                                    _hoverLabel(size, selected, band),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                  const SizedBox(height: 3),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(_time(first), style: textStyle),
                      if (first != last) Text(_time(last), style: textStyle),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _hoverLabel(Size size, int sample, int band) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final width = math.min(200.0, size.width);
    final x = _chart.cursorPosition(_cursor!) * size.width;
    final left = x + 10 + width <= size.width ? x + 10 : x - width - 10;
    return Positioned(
      left: left.clamp(0.0, size.width - width),
      top: ((_cursorY ?? 0) * size.height - 46).clamp(6.0, size.height - 48),
      width: width,
      child: IgnorePointer(
        child: Align(
          alignment: Alignment.centerLeft,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: scheme.inverseSurface,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Text(
                '${_chart.label(band)}  ${_resource.format(_chart.rows[sample][band])}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: scheme.onInverseSurface,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _legend(List<Color> colors, int? index, int? band) {
    final theme = Theme.of(context);
    final ms = _cursor ?? _chart.ms(_chart.frames.length - 1);
    final when = _time(DateTime.fromMillisecondsSinceEpoch(ms));
    final readingTime = index == null ? when : _time(_chart.frames[index].time);
    Widget row(
      Color color,
      String label,
      double? v, {
      bool active = false,
      bool line = false,
      VoidCallback? onTap,
    }) {
      final style = theme.textTheme.bodySmall?.copyWith(
        fontWeight: active ? FontWeight.bold : null,
      );
      final content = Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Container(width: 12, height: line ? 2 : 10, color: color),
            const SizedBox(width: 7),
            Expanded(
              child: Tooltip(
                message: label,
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style,
                ),
              ),
            ),
            const SizedBox(width: 5),
            Text(_resource.format(v), style: style),
            if (onTap != null) const Icon(Icons.chevron_right, size: 15),
          ],
        ),
      );
      return onTap == null ? content : InkWell(onTap: onTap, child: content);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                _cursor == null ? 'Latest · $readingTime' : readingTime,
                style: theme.textTheme.titleSmall,
              ),
            ),
            if (_cursor != null)
              TextButton(
                onPressed: () => _setCursor(null),
                child: const Text('Live'),
              ),
          ],
        ),
        if (index == null)
          const Text('No sample in this gap.')
        else ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              'Ranked by usage over this period',
              style: theme.textTheme.labelSmall,
            ),
          ),
          for (final b in _chart.legendOrder)
            row(
              colors[b],
              _chart.label(b),
              _chart.rows[index][b],
              active: b == band,
              onTap: _chart.bands[b] == null
                  ? () => _findProcess(otherAt: index)
                  : null,
            ),
          if (_chart.showInterfaceTotal && _chart.totals.any((v) => v != null))
            row(
              theme.colorScheme.onSurface,
              'Interface total',
              _chart.totals[index],
              line: true,
            ),
        ],
      ],
    );
  }
}

class _TimelinePainter extends CustomPainter {
  _TimelinePainter(
    this.chart,
    this.colors,
    this.grid,
    this.ink,
    this.cursor,
    this.active,
    this.pin,
  );
  final _Chart chart;
  final List<Color> colors;
  final Color grid, ink;
  final int? cursor, active;
  final _SeriesKey? pin;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    if (w <= 0 || h <= 0) return;
    final paint = Paint()..color = grid;
    for (var i = 0; i <= 4; i++) {
      final y = h * i / 4;
      canvas.drawLine(Offset(0, y), Offset(w, y), paint);
    }
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    final paths = chart.paths(size);
    for (var b = 0; b < chart.bands.length; b++) {
      final highlighted = active == b || pin != null && chart.bands[b] == pin;
      final fade = active != null && !highlighted;
      paint
        ..style = chart.overlay ? PaintingStyle.stroke : PaintingStyle.fill
        ..strokeWidth = highlighted ? 3 : 2
        ..color = colors[b].withValues(alpha: fade ? .45 : .95);
      canvas.drawPath(paths[b], paint);
    }
    if (chart.showInterfaceTotal) {
      canvas.drawPath(
        paths.last,
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = ink,
      );
    }
    if (cursor != null) {
      final x = chart.cursorPosition(cursor!) * w;
      canvas.drawLine(
        Offset(x, 0),
        Offset(x, h),
        paint
          ..color = ink
          ..strokeWidth = 1,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_TimelinePainter old) =>
      chart != old.chart ||
      grid != old.grid ||
      ink != old.ink ||
      !listEquals(colors, old.colors) ||
      cursor != old.cursor ||
      active != old.active ||
      pin != old.pin;
}

class _ProcessPicker extends StatefulWidget {
  const _ProcessPicker({
    required this.names,
    required this.scores,
    required this.groupApps,
    required this.values,
    required this.resource,
    required this.measured,
    required this.title,
  });
  final Map<_SeriesKey, _Score>? scores;
  final Map<_SeriesKey, double> values;
  final _Resource resource;
  final DateTime? measured;
  final String title;
  final bool groupApps;
  final Map<_SeriesKey, String> names;
  @override
  State<_ProcessPicker> createState() => _ProcessPickerState();
}

class _ProcessPickerState extends State<_ProcessPicker> {
  var query = '';
  @override
  Widget build(BuildContext context) {
    final matches =
        widget.names.entries
            .where(
              (e) =>
                  e.value.toLowerCase().contains(query) ||
                  e.key.pid.toString().contains(query),
            )
            .toList()
          ..sort((a, b) {
            final scores = widget.scores;
            final byValue = scores == null
                ? (widget.values[b.key] ?? -1).compareTo(
                    widget.values[a.key] ?? -1,
                  )
                : scores[a.key]!.compareUsage(scores[b.key]!);
            if (byValue != 0) return byValue;
            final cmp = a.value.compareTo(b.value);
            return cmp == 0 ? a.key.pid.compareTo(b.key.pid) : cmp;
          });
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 400,
        height: 340,
        child: Column(
          children: [
            if (widget.measured case final t?)
              Align(
                alignment: Alignment.centerLeft,
                child: Text('${widget.resource.label} · ${_time(t)}'),
              ),
            TextField(
              autofocus: true,
              decoration: InputDecoration(
                hintText: widget.groupApps
                    ? 'Application name'
                    : 'Process name or PID',
              ),
              onChanged: (s) => setState(() => query = s.trim().toLowerCase()),
            ),
            Expanded(
              child: matches.isEmpty
                  ? const Center(child: Text('No matching processes.'))
                  : ListView.builder(
                      itemCount: matches.length,
                      itemBuilder: (_, i) {
                        final e = matches[i];
                        return ListTile(
                          title: Text(e.value),
                          trailing: Text(
                            widget.resource.format(widget.values[e.key]),
                          ),
                          subtitle: widget.groupApps
                              ? null
                              : Text('PID ${e.key.pid}'),
                          onTap: () => Navigator.pop(context, e.key),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
