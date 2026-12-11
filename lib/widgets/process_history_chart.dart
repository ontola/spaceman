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
  gpu('GPU', 'Busiest GPU engine for each process');

  const _Resource(this.label, this.description);
  final String label;
  final String description;
  bool get percent => this == cpu || this == gpu;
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

typedef _Process = ({String app, int pid, int started});

_Process _identity(ProcessResourceLoad p, bool groupApps) => groupApps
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
}

class _Chart {
  _Chart(
    this.frames,
    this.resource,
    this.groupApps,
    _Process? pin, [
    _Chart? previous,
  ]) {
    final prior =
        previous?.resource == resource && previous?.groupApps == groupApps
        ? previous
        : null;
    // On a live update, revisit only the samples entering or leaving the
    // window. A 15-minute window can contain hundreds of thousands of rows.
    _scores = prior?._scores ?? {};
    final current = frames.toSet();
    if (prior != null) {
      for (final f in prior.frames) {
        if (!current.contains(f)) _score(f, -1);
      }
    }
    for (final f in frames) {
      if (!(prior?.rowsByFrame.containsKey(f) ?? false)) _score(f, 1);
    }
    for (final e in _scores.entries) {
      names[e.key] = e.value.name;
    }
    final ranked = _scores.keys.where((p) => _scores[p]!.measured > 0).toList()
      ..sort((a, b) {
        final cmp = _scores[b]!.sum.compareTo(_scores[a]!.sum);
        return cmp != 0 ? cmp : _compareProcesses(a, b);
      });
    hasProcessData = ranked.isNotEmpty;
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
    final base = resource.percent ? 100.0 : 1.0;
    if (peak <= base) {
      ceiling = base;
    } else {
      final power = math
          .pow(10, (math.log(peak) / math.ln10).floor())
          .toDouble();
      ceiling =
          [1, 2, 5, 10].firstWhere((n) => n * power >= peak, orElse: () => 10) *
          power;
    }
  }

  late final Map<_Process, _Score> _scores;
  final rowsByFrame = <ProcessHistoryFrame, List<double?>>{};

  void _score(ProcessHistoryFrame f, int direction) {
    final peaks = <_Process, double>{};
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

  List<double?> _reduce(ProcessHistoryFrame f, Map<_Process, int> indices) {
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
  final names = <_Process, String>{};
  final bands = <_Process?>[]; // null represents the remaining processes.
  final rows = <List<double?>>[];
  final totals = <double?>[];
  late final bool hasProcessData;
  late final double ceiling;

  int _compareProcesses(_Process a, _Process b) {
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

  String seriesName(_Process p) {
    return groupApps ? names[p]! : '${names[p]} · ${p.pid}';
  }

  int ms(int i) => frames[i].time.millisecondsSinceEpoch;
  int get span => frames.isEmpty ? 0 : ms(frames.length - 1) - ms(0);
  double position(int i) => span == 0 ? .5 : (ms(i) - ms(0)) / span;
  double left(int i) => i == 0 || frames[i].gapBefore
      ? position(i)
      : (position(i - 1) + position(i)) / 2;
  double right(int i) => i + 1 == frames.length || frames[i + 1].gapBefore
      ? position(i)
      : (position(i) + position(i + 1)) / 2;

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

  int? at(int target) {
    if (frames.isEmpty) return null;
    final i = nearest(target);
    if (span == 0) return i;
    final frac = (target - ms(0)) / span;
    if (frac < left(i) || frac > right(i)) return null;
    return i;
  }

  Size? _pathSize;
  List<Path> _paths = [];

  List<Path> paths(Size size) {
    if (size == _pathSize) return _paths;
    _pathSize = size;
    final w = size.width, h = size.height;
    Path line(double? Function(int) value) {
      final path = Path();
      var connected = false;
      for (var i = 0; i < frames.length; i++) {
        final v = value(i);
        if (v == null) {
          connected = false;
          continue;
        }
        final x = left(i) * w, y = h * (1 - v / ceiling);
        if (connected && !frames[i].gapBefore) {
          path.lineTo(x, y);
        } else {
          path.moveTo(x, y);
        }
        path.lineTo(math.max(right(i) * w, x + 1), y);
        connected = true;
      }
      return path;
    }

    final bottoms = List<double>.filled(frames.length, 0);
    Path area(int band) {
      final path = Path();
      for (var i = 0; i < frames.length; i++) {
        final v = rows[i][band];
        if (v == null || v == 0) continue;
        final bottom = h * (1 - bottoms[i] / ceiling);
        bottoms[i] += v;
        final top = h * (1 - bottoms[i] / ceiling);
        final x = left(i) * w;
        path.addRect(
          Rect.fromLTRB(x, top, math.max(right(i) * w, x + .7), bottom),
        );
      }
      return path;
    }

    return _paths = [
      for (var b = 0; b < bands.length; b++)
        resource == _Resource.gpu ? line((i) => rows[i][b]) : area(b),
      if (resource.network) line((i) => totals[i]),
    ];
  }

  int? bandAt(int i, double fraction) {
    final height = (1 - fraction) * ceiling;
    var bottom = 0.0;
    var closest = .04 * ceiling;
    int? line;
    for (final (band, v) in rows[i].indexed) {
      if (v == null) continue;
      if (resource == _Resource.gpu) {
        final distance = (height - v).abs();
        if (distance <= closest) {
          closest = distance;
          line = band;
        }
      } else {
        bottom += v;
        if (v > 0 && height <= bottom) return band;
      }
    }
    return line;
  }
}

class ProcessHistoryChart extends StatefulWidget {
  const ProcessHistoryChart({
    super.key,
    required this.frames,
    this.timeRangeControl,
  });
  final Widget? timeRangeControl;
  final List<ProcessHistoryFrame> frames;

  @override
  State<ProcessHistoryChart> createState() => _ProcessHistoryChartState();
}

class _ProcessHistoryChartState extends State<ProcessHistoryChart> {
  var _resource = _Resource.cpu;
  bool _groupApps = false;
  final _focus = FocusNode();
  _Process? _pin;
  int? _cursor;
  bool _hold = false;
  double? _cursorY;
  _Chart _chart = _Chart(const [], _Resource.cpu, false, null);
  final _hues = <_Process, double>{};

  @override
  void initState() {
    super.initState();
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
    _chart = _Chart(
      List.of(widget.frames),
      _resource,
      _groupApps,
      _pin,
      _chart,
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
    for (final p in _chart.bands.whereType<_Process>()) {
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

  void _setCursor(int? ms, [double? y]) {
    if (ms == null) _hold = false;
    if (_cursor == ms && _cursorY == y) return;
    setState(() {
      _cursor = ms;
      _cursorY = y;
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

  void _setPin(_Process? key) => setState(() {
    _pin = key;
    _refresh();
  });

  Future<void> _findProcess({int? otherAt}) async {
    final index =
        otherAt ??
        (_cursor == null ? _chart.frames.length - 1 : _chart.at(_cursor!));
    final values = <_Process, double>{};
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
      values: values,
      resource: _resource,
      measured: frame?.time,
      title: otherAt != null
          ? (_groupApps ? 'Other applications' : 'Other processes')
          : (_groupApps ? 'Find an application' : 'Find a process'),
    );
    final chosen = await showDialog<_Process>(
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
    final hasData =
        _chart.hasProcessData || _chart.totals.any((v) => v != null);
    final i = _cursor == null
        ? (_chart.frames.isEmpty ? null : _chart.frames.length - 1)
        : _chart.at(_cursor!);
    final band = i != null && _cursorY != null
        ? _chart.bandAt(i, _cursorY!)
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
                Text('Process history', style: theme.textTheme.titleLarge),
                Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    ?widget.timeRangeControl,
                    DropdownButton<bool>(
                      key: const ValueKey('history-grouping'),
                      value: _groupApps,
                      isDense: true,
                      items: const [
                        DropdownMenuItem(
                          value: false,
                          child: Text('Processes'),
                        ),
                        DropdownMenuItem(
                          value: true,
                          child: Text('Applications'),
                        ),
                      ],
                      onChanged: (groupApps) {
                        if (groupApps == null) return;
                        setState(() {
                          _groupApps = groupApps;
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
                  deleteButtonTooltipMessage: 'Unpin process',
                ),
              ),
            const SizedBox(height: 12),
            if (!hasData)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 36),
                child: Text(
                  _chart.frames.isEmpty
                      ? 'Waiting for process readings…'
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
              if (_resource.network)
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
    if (!_chart.hasProcessData) {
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
      _setCursor(t, (p.dy / size.height).clamp(0.0, 1.0));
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
                                      selected,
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
    final x = _chart.position(sample) * size.width;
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
          for (var b = 0; b < _chart.bands.length; b++)
            row(
              colors[b],
              _chart.label(b),
              _chart.rows[index][b],
              active: b == band,
              onTap: _chart.bands[b] == null
                  ? () => _findProcess(otherAt: index)
                  : null,
            ),
          if (_resource.network && _chart.totals.any((v) => v != null))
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
    this.selected,
    this.active,
    this.pin,
  );
  final _Chart chart;
  final List<Color> colors;
  final Color grid, ink;
  final int? cursor, selected, active;
  final _Process? pin;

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
        ..style = chart.resource == _Resource.gpu
            ? PaintingStyle.stroke
            : PaintingStyle.fill
        ..strokeWidth = highlighted ? 3 : 2
        ..color = colors[b].withValues(alpha: fade ? .45 : .95);
      canvas.drawPath(paths[b], paint);
    }
    if (chart.resource.network) {
      canvas.drawPath(
        paths.last,
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = ink,
      );
    }
    if (cursor != null) {
      final fraction = selected != null
          ? chart.position(selected!)
          : (cursor! - chart.ms(0)) / math.max(chart.span, 1);
      final x = fraction * w;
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
      cursor != old.cursor ||
      active != old.active ||
      pin != old.pin;
}

class _ProcessPicker extends StatefulWidget {
  const _ProcessPicker({
    required this.names,
    required this.groupApps,
    required this.values,
    required this.resource,
    required this.measured,
    required this.title,
  });
  final Map<_Process, double> values;
  final _Resource resource;
  final DateTime? measured;
  final String title;
  final bool groupApps;
  final Map<_Process, String> names;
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
            final byValue = (widget.values[b.key] ?? -1).compareTo(
              widget.values[a.key] ?? -1,
            );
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
