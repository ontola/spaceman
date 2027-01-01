import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart' show GestureBinding, PointerScrollEvent;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_preferences.dart' show historyRanges;
import '../history_axis.dart';
import '../history_chart_data.dart';
import '../process_history.dart';
import '../src/rust/core/performance.dart' show ProcessResourceLoad;
import 'core_heatmap.dart';
import 'core_readings.dart';
import 'history_chart_painter.dart';
import 'process_actions.dart';
import 'process_details.dart';

export '../history_chart_data.dart' show HistoryMetric, HistoryScope;

DateTime _at(double ms) => DateTime.fromMillisecondsSinceEpoch(ms.round());

String _time(DateTime time) {
  final local = time.toLocal();
  String pad(int n) => n.toString().padLeft(2, '0');
  return '${pad(local.hour)}:${pad(local.minute)}:${pad(local.second)}';
}

/// Reuses a contributor's color across all mounted metrics and time windows.
class HistoryPalette {
  final _hues = <HistorySeriesKey, double>{};

  List<double?> _assign(List<HistorySeriesKey?> bands) {
    final inUse = <double>[for (final p in bands) ?_hues[p]];
    for (final p in bands.nonNulls) {
      final current = _hues.remove(p);
      if (current != null) {
        _hues[p] = current;
        continue;
      }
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
    final result = [for (final p in bands) _hues[p]];
    // Recently displayed series stay stable while long-running sessions shed old PIDs.
    while (_hues.length > 1024) {
      _hues.remove(_hues.keys.first);
    }
    return result;
  }
}

/// Runs chart rebuild steps after each frame within a small time budget,
/// in turn, so that every visible chart makes progress.
abstract final class _HistoryRebuilds {
  static final _jobs = <bool Function()>[];

  /// Preparation for a likely next choice. One small step per frame, and
  /// only while no visible chart is catching up.
  static final _idle = <bool Function()>[];
  static bool _scheduled = false;

  static void add(bool Function() job) {
    if (!_jobs.contains(job)) _jobs.add(job);
    _schedule();
  }

  static void addIdle(bool Function() job) {
    if (!_idle.contains(job)) _idle.add(job);
    _schedule();
  }

  static void cancel(bool Function() job) {
    _jobs.remove(job);
    _idle.remove(job);
  }

  static void _schedule() {
    if (_scheduled || (_jobs.isEmpty && _idle.isEmpty)) return;
    _scheduled = true;
    SchedulerBinding.instance
      ..addPostFrameCallback((_) {
        _scheduled = false;
        _run();
      })
      ..ensureVisualUpdate();
  }

  static void _run() {
    final watch = Stopwatch()..start();
    while (_jobs.isNotEmpty && watch.elapsedMilliseconds < 12) {
      final job = _jobs.removeAt(0);
      if (!job()) _jobs.add(job);
    }
    if (_jobs.isEmpty && _idle.isNotEmpty) {
      final job = _idle.removeAt(0);
      if (!job()) _idle.add(job);
    }
    _schedule();
  }
}

typedef _Position = ({double x, double radius});
typedef _Reading = ({int ms, double toleranceMs});
typedef _Inspection = ({Object source, _Position? position, _Reading? fixed});

extension on _Position {
  bool hitsTimeline(HistorySpan span) =>
      span.spanMs != 0 || (x - .5).abs() <= radius;

  _Reading resolve(HistorySpan span) => (
    ms: (span.startMs + span.spanMs * x).round(),
    toleranceMs: span.spanMs * radius,
  );
}

/// Hover follows a position in the moving window. Only a held reading has a
/// fixed time. The clock, panels and click target resolve against the same axis.
class HistoryCursorController extends ChangeNotifier {
  _Inspection? _reading;

  /// The shared, moving time axis of a screen's charts.
  HistoryAxis? axis;

  HistorySpan spanOf(List<ProcessHistoryFrame> frames) =>
      axis?.spanOf(frames) ?? frames.dataSpan;

  bool get held => _reading?.fixed != null;

  _Reading? _resolve(List<ProcessHistoryFrame> frames) => frames.isEmpty
      ? null
      : _reading?.fixed ?? _reading?.position?.resolve(spanOf(frames));

  DateTime? readingTime(List<ProcessHistoryFrame> frames) {
    final reading = _resolve(frames);
    if (reading == null) return null;
    final index = frames.sampleAt(reading.ms, reading.toleranceMs);
    return index == null
        ? DateTime.fromMillisecondsSinceEpoch(reading.ms)
        : frames[index].time;
  }

  void clear() => _update(null);

  void _update(_Inspection? reading) {
    if (_reading == reading) return;
    _reading = reading;
    notifyListeners();
  }
}

class ProcessHistoryChart extends StatefulWidget {
  const ProcessHistoryChart.panel({
    super.key,
    required this.frames,
    required this.metric,
    required this.scope,
    this.observeCursor = true,
    this.compact = false,
    this.rowHeight = 0,
    this.byCore = false,
    this.onToggleSize,
    this.onToggleCores,
    this.followed,
    this.onFollow,
    this.latest,
    this.onZoom,
    this.historical = false,
    this.cursorController,
    this.palette,
    this.detailsSource,
  }) : assert(
         metric != HistoryMetric.diskActive || scope == HistoryScope.system,
       );

  final HistoryMetric metric;
  final HistoryScope scope;
  final bool observeCursor;
  final bool compact;

  /// Share of the viewport available for the compact panel.
  final double rowHeight;
  final bool byCore;
  final VoidCallback? onToggleSize;
  final VoidCallback? onToggleCores;
  final HistorySeriesKey? followed;
  final void Function(HistorySeriesKey, String)? onFollow;
  final ProcessHistoryFrame? latest;
  final bool historical;
  final void Function(double x, bool zoomIn)? onZoom;
  final HistoryCursorController? cursorController;
  final HistoryPalette? palette;

  /// Lets the usage details choose their own period.
  final ProcessDetailsSource? detailsSource;
  final List<ProcessHistoryFrame> frames;

  @override
  State<ProcessHistoryChart> createState() => _ProcessHistoryChartState();
}

class _ProcessHistoryChartState extends State<ProcessHistoryChart> {
  bool get _byCore => widget.byCore && widget.metric == HistoryMetric.cpu;
  bool get _groupApps => widget.scope == HistoryScope.applications;
  bool get _system => widget.scope == HistoryScope.system || _gpuFallback;
  bool _gpuFallback = false;

  // A Mac reports device totals without process counters. Check each metric
  // separately and keep genuine zero readings in the requested grouping.
  // Cache per immutable frame so a tick only inspects new process lists.
  static final _hasGpu = Expando<bool>();
  static final _hasGpuMemory = Expando<bool>();

  bool _useGpuTotals() {
    final metric = widget.metric;
    if (widget.scope == HistoryScope.system ||
        (metric != HistoryMetric.gpu && metric != HistoryMetric.gpuMemory)) {
      return false;
    }
    final usage = metric == HistoryMetric.gpu;
    final measured = usage ? _hasGpu : _hasGpuMemory;
    var hasDevice = false;
    for (final frame in widget.frames.reversed) {
      if (measured[frame] ??= frame.processes.any(
        (p) => metric.value(p) != null,
      )) {
        return false;
      }
      hasDevice |= frame.gpus.any(
        (g) => (usage ? g.busyPercent : g.memoryBytes) != null,
      );
    }
    return hasDevice;
  }

  final _focus = FocusNode();
  final _plotImage = HistoryPlotImage();
  HistorySeriesKey? _pin;
  late HistoryCursorController _inspection;
  final _cursorOwner = Object();
  ({_Position position, double y})? _pointer;
  double? _selectedY;
  _Reading? get _reading => _inspection._resolve(_chart.frames);
  int? get _cursor => _reading?.ms;
  bool get _ownsCursor => _inspection._reading?.source == _cursorOwner;
  double? get _cursorY {
    if (!_ownsCursor) return null;
    final point = _inspection._reading?.position;
    return point == null ||
            point.hitsTimeline(_inspection.spanOf(_chart.frames))
        ? _selectedY
        : null;
  }

  int? get _selected {
    final reading = _reading;
    if (reading != null) {
      return _chart.frames.sampleAt(reading.ms, reading.toleranceMs);
    }
    return _chart.frames.isEmpty ? null : _chart.frames.length - 1;
  }

  late HistoryChartData _chart;

  /// A hovered position, which stays under the pointer as the axis moves.
  double? get _hoverFraction {
    final reading = _inspection._reading;
    final point = reading?.position;
    if (reading?.fixed != null || point == null) return null;
    return point.hitsTimeline(_inspection.spanOf(_chart.frames))
        ? point.x
        : null;
  }

  /// Rebuilds [build] as the shared axis moves.
  Widget _moving(Widget Function() build) {
    final axis = _inspection.axis;
    if (axis == null) return build();
    return ListenableBuilder(listenable: axis, builder: (_, _) => build());
  }

  late final _localPalette = HistoryPalette();
  List<double?> _bandHues = const [];

  static const _compactPadding = EdgeInsets.symmetric(vertical: 1);
  late double _legendRowHeight;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Measure once per theme or text scale change, not on every cursor move.
    final sample = TextPainter(
      text: TextSpan(
        text: '100%',
        style: Theme.of(context).textTheme.bodySmall,
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    _legendRowHeight = math.max(10.0, sample.height) + _compactPadding.vertical;
    sample.dispose();
  }

  @override
  void initState() {
    super.initState();
    _attachCursor();
    _gpuFallback = _useGpuTotals();
    if (_byCore || _system) {
      _refresh();
    } else {
      final first = _nextWindow(const []);
      _refresh(null, first);
      if (!identical(first, widget.frames)) _HistoryRebuilds.add(_advance);
    }
  }

  @override
  void didUpdateWidget(ProcessHistoryChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cursorController != widget.cursorController) {
      _detachCursor(oldWidget.cursorController);
      _attachCursor();
    }
    final changedMetric =
        widget.scope != oldWidget.scope || widget.metric != oldWidget.metric;
    if (changedMetric) _pin = null;
    if (widget.byCore != oldWidget.byCore) _selectedY = null;
    if (changedMetric ||
        widget.followed != oldWidget.followed ||
        widget.byCore != oldWidget.byCore ||
        !listEquals(widget.frames, _chart.frames)) {
      _gpuFallback = _useGpuTotals();
      _update();
    } else if (widget.palette != oldWidget.palette && !_byCore) {
      _bandHues = (widget.palette ?? _localPalette)._assign(_chart.bands);
    }
  }

  /// Whether the current chart can be updated incrementally to the widget.
  bool get _compatible =>
      !_chart.system &&
      !_byCore &&
      !_system &&
      _chart.metric == widget.metric &&
      _chart.groupApps == _groupApps;

  // Rebuilding a process chart costs time in proportion to the samples that
  // enter or leave its window. After a range or scope change, take the window
  // there in steps across frames, so that the controls respond at once.
  void _update() {
    if (_rebuildStep()) {
      _HistoryRebuilds.cancel(_advance);
      _prepareOther();
    } else {
      _HistoryRebuilds.add(_advance);
    }
  }

  /// The other grouping, built in the background, so that switching between
  /// Processes and Applications is quick on long ranges too.
  HistoryChartData? _other;

  void _prepareOther() {
    if (_byCore || _system || widget.frames.isEmpty) return;
    final key = (widget.metric, !_groupApps, _bucket(widget.frames));
    if (_earlier.containsKey(key)) return;
    _HistoryRebuilds.addIdle(_buildOther);
  }

  bool _buildOther() {
    if (!mounted || _byCore || _system) return true;
    final target = widget.frames;
    if (target.isEmpty) return true;
    final apps = !_groupApps;
    final key = (widget.metric, apps, _bucket(target));
    if (_earlier.containsKey(key)) return true;
    var other = _other;
    if (other == null ||
        other.groupApps != apps ||
        other.metric != widget.metric) {
      other = null;
    }
    final next = _nextWindow(
      other?.frames ?? const [],
      to: target,
      grow: false,
    );
    other = _other = HistoryChartData.processes(
      List.of(next),
      widget.metric,
      groupApps: apps,
      previous: other,
    );
    if (!identical(next, target)) return false;
    _other = null;
    _remember(key, other);
    return true;
  }

  void _remember((HistoryMetric, bool, int) key, HistoryChartData chart) {
    _earlier.remove(key);
    _earlier[key] = chart;
    while (_earlier.length > 6) {
      _earlier.remove(_earlier.keys.first);
    }
  }

  /// Whether the chart has reached the widget's window.
  bool _rebuildStep() {
    if (_byCore || _system) {
      _refresh(_chart);
      return true;
    }
    _resume();
    final next = _nextWindow(
      _compatible ? _chart.frames : const <ProcessHistoryFrame>[],
    );
    _refresh(_chart, next);
    return identical(next, widget.frames);
  }

  /// Charts of earlier ranges and groupings, so that switching back to one
  /// only has to catch up on the samples since.
  final _earlier = <(HistoryMetric, bool, int), HistoryChartData>{};

  static int _bucket(List<ProcessHistoryFrame> frames) {
    final minutes = frames.spanMs / 60000;
    return historyRanges.firstWhere(
      (r) => r >= minutes * .9,
      orElse: () => historyRanges.last,
    );
  }

  void _resume() {
    final target = widget.frames;
    if (target.isEmpty) return;
    final wanted = (widget.metric, _groupApps, _bucket(target));
    final current = _chart.system || _chart.frames.isEmpty
        ? null
        : (_chart.metric, _chart.groupApps, _bucket(_chart.frames));
    if (current == wanted) return;
    final cached = _earlier.remove(wanted);
    // Narrowing a long window costs as much as building it. Keep the long one
    // for later and start the short one afresh.
    final narrower =
        current != null &&
        _compatible &&
        target.spanMs < _chart.frames.spanMs * .8;
    if (current != null && (cached != null || narrower || !_compatible)) {
      _remember(current, _chart);
    }
    if (cached != null) {
      // Incremental updates change a chart's state, so each is used once.
      _chart = cached;
    } else if (narrower) {
      _chart = HistoryChartData.processes(
        const [],
        widget.metric,
        groupApps: _groupApps,
      );
    }
  }

  bool _advance() {
    if (!mounted) return true;
    var done = true;
    setState(() => done = _rebuildStep());
    return done;
  }

  List<ProcessHistoryFrame> _nextWindow(
    List<ProcessHistoryFrame> current, {
    List<ProcessHistoryFrame>? to,
    bool grow = true,
  }) {
    final target = to ?? widget.frames;
    final rows = target.lastOrNull?.processes.length ?? 0;
    // Grow by half the window each time, so that a day of samples takes
    // a few steps rather than dozens.
    final step = math.max(
      math.max(8, 12000 ~/ math.max(1, rows)),
      grow ? current.length ~/ 2 : 0,
    );
    if (target.length <= step) return target;
    if (current.isEmpty ||
        current.first.time.isAfter(target.last.time) ||
        current.last.time.isBefore(target.first.time)) {
      return target.sublist(target.length - step);
    }
    final first = current.first.time;
    if (target.first.time.isBefore(first)) {
      // Extend to the left. Samples within the shared interval are reused.
      final shared = target.indexWhere((f) => !f.time.isBefore(first));
      return shared <= step ? target : target.sublist(shared - step);
    }
    final leaving = current.indexWhere(
      (f) => !f.time.isBefore(target.first.time),
    );
    if (leaving <= step) return target;
    return [...current.sublist(step, leaving), ...target];
  }

  void _refresh([
    HistoryChartData? previous,
    List<ProcessHistoryFrame>? window,
  ]) {
    final complete = window == null || identical(window, widget.frames);
    final frames = List.of(window ?? widget.frames);
    _chart = _byCore
        ? HistoryChartData.cores(frames)
        : _system
        ? HistoryChartData.system(frames, widget.metric)
        : HistoryChartData.processes(
            frames,
            widget.metric,
            groupApps: _groupApps,
            pin: _pin,
            followed: _groupApps ? null : widget.followed,
            previous: previous,
          );
    if (!_byCore) {
      if (complete && !_chart.names.containsKey(_pin)) _pin = null;
      _bandHues = (widget.palette ?? _localPalette)._assign(_chart.bands);
    }
    final fixed = _inspection._reading?.fixed;
    if (widget.observeCursor &&
        fixed != null &&
        complete &&
        _outsideWindow(fixed.ms)) {
      // Sibling panels can still be building when the recorded window changes.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            widget.observeCursor &&
            _inspection._reading?.fixed == fixed &&
            _outsideWindow(fixed.ms)) {
          _inspection.clear();
        }
      });
    }
  }

  bool _outsideWindow(int ms) =>
      _chart.frames.isEmpty ||
      ms < _chart.frames.timeMs(0) ||
      ms > _chart.frames.timeMs(_chart.frames.length - 1);

  void _attachCursor() {
    _inspection = widget.cursorController ?? HistoryCursorController();
    _inspection.addListener(_cursorChanged);
  }

  void _detachCursor(HistoryCursorController? external) {
    _inspection.removeListener(_cursorChanged);
    if (external == null) _inspection.dispose();
  }

  void _cursorChanged() {
    if (widget.observeCursor || _ownsCursor) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _HistoryRebuilds.cancel(_advance);
    _HistoryRebuilds.cancel(_buildOther);
    _detachCursor(widget.cursorController);
    _focus.dispose();
    _plotImage.dispose();
    super.dispose();
  }

  void _hover(_Position position, double y) {
    // A vertical movement needs to repaint only the source panel.
    if (_selectedY != y) setState(() => _selectedY = y);
    _inspection._update((
      source: _cursorOwner,
      position: position,
      fixed: null,
    ));
  }

  void _toggleHold() {
    if (_inspection.held) {
      if (_pointer case final point?) {
        _hover(point.position, point.y);
      } else {
        _inspection.clear();
      }
    } else if (_chart.frames.isNotEmpty) {
      final reading =
          _reading ??
          (
            ms: _chart.frames.timeMs(_chart.frames.length - 1),
            toleranceMs: 0.0,
          );
      _selectedY = _cursorY;
      _inspection._update((
        source: _cursorOwner,
        position: null,
        fixed: reading,
      ));
    }
  }

  void _clearHover() {
    _pointer = null;
    if (!_inspection.held && _ownsCursor) _inspection.clear();
  }

  void _step(int delta) {
    final frames = _chart.frames;
    if (frames.isEmpty) return;
    final current = _cursor == null
        ? frames.length - 1
        : frames.nearestSample(_cursor!);
    _selectedY = null;
    _inspection._update((
      source: _cursorOwner,
      position: null,
      fixed: (
        ms: frames.timeMs((current + delta).clamp(0, frames.length - 1)),
        toleranceMs: 0.0,
      ),
    ));
  }

  void _setPin(HistorySeriesKey? key) => setState(() {
    _pin = key;
    _refresh(_chart, _chart.frames);
  });

  /// A click opens the usage details. A secondary click opens a menu.
  void _processMenu(
    HistoryChartData chart,
    HistorySeriesKey key,
    int? index,
    Offset global, {
    bool menu = false,
  }) {
    if (!mounted || chart.system || _chart.frames.isEmpty) return;
    String usage(ProcessResourceLoad p) => chart.format(
      chart.metric.value(p, frame: index == null ? null : chart.frames[index]),
    );
    final processes = chart.processesFor(key, index);
    final latest = widget.latest ?? _chart.frames.last;
    void details(ProcessTarget target) => showProcessDetails(
      context,
      chart.frames,
      target,
      source: widget.detailsSource,
    );
    if (menu) {
      showProcessMenu(
        context,
        global: global,
        processes: processes,
        latest: latest,
        usage: usage,
        followed: widget.followed,
        onFollow: widget.onFollow,
        onDetails: details,
      );
    } else {
      openProcessDetails(
        context,
        global: global,
        processes: processes,
        latest: latest,
        usage: usage,
        followed: widget.followed,
        onFollow: widget.onFollow,
        onDetails: details,
      );
    }
  }

  CoreBreakdown? _lastCore;

  CoreBreakdown _coreData(int index, int core) {
    final frame = _chart.frames[index];
    final last = _lastCore;
    if (last != null &&
        last.frame == frame &&
        last.core == core &&
        last.groupApps == _groupApps) {
      return last;
    }
    return _lastCore = CoreBreakdown(frame, core, groupApps: _groupApps);
  }

  Future<void> _inspectCore(int index, int core) async {
    final chart = _chart;
    final frame = chart.frames[index];
    final data = frame.coreTraceDenied
        ? CoreBreakdown(frame, null, groupApps: _groupApps)
        : _coreData(index, core);
    final total = chart.format(chart.rows[index][core]);
    final result = await showDialog<({CoreContributor item, Offset position})>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('CPU $core · $total'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (frame.coreTraceDenied) ...[
                const Text('Windows denied access to per-core process data.'),
                const SizedBox(height: 12),
                Text(
                  'All CPUs · ${_time(frame.time)}',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ] else
                Text('${_time(frame.time)} · Share of this logical CPU'),
              const SizedBox(height: 8),
              if (data.contributors.isEmpty)
                Text(data.emptyMessage)
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: data.contributors.length,
                    itemBuilder: (context, i) {
                      final item = data.contributors[i];
                      return Builder(
                        builder: (context) => ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            item.name,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Text(chart.format(item.percent)),
                          onTap: () => Navigator.pop(context, (
                            item: item,
                            position: _below(context),
                          )),
                        ),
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
            child: const Text('Close'),
          ),
        ],
      ),
    );
    if (!mounted || result == null) return;
    await openProcessDetails(
      context,
      global: result.position,
      processes: result.item.processes,
      latest: widget.latest ?? chart.frames.last,
      usage: (p) => chart.format(data.share(p)),
      followed: widget.followed,
      onFollow: widget.onFollow,
      onDetails: (target) => showProcessDetails(
        context,
        chart.frames,
        target,
        source: widget.detailsSource,
      ),
    );
  }

  Future<void> _findProcess({int? otherAt}) async {
    final chart = _chart;
    final index = otherAt ?? _selected;
    final picker = _ProcessPicker(
      onMenu: (key, position) =>
          _processMenu(chart, key, index, position, menu: true),
      candidates: chart.candidates(index, otherOnly: otherAt != null),
      chart: chart,
      measured: index == null ? null : chart.frames[index].time,
      title: otherAt != null
          ? (_groupApps ? 'Other applications' : 'Other processes')
          : (_groupApps ? 'Find an application' : 'Find a process'),
    );
    final chosen = await showDialog<HistorySeriesKey>(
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
    final i = _selected;
    final colors = _byCore
        ? const <Color>[]
        : [
            for (final hue in _bandHues)
              if (hue == null)
                scheme.outline
              else
                HSLColor.fromAHSL(
                  1,
                  hue,
                  dark ? .60 : .68,
                  dark ? .64 : .43,
                ).toColor(),
          ];
    final hasData = _chart.hasSeriesData || _chart.hasInterfaceData;
    final y = _cursorY;
    final reading = _reading;
    int? band;
    if (i != null && y != null && reading != null && hasData) {
      band = _byCore
          ? (y * _chart.bands.length).floor().clamp(0, _chart.bands.length - 1)
          : _chart.bandAt(i, reading.ms, y, reading.toleranceMs);
    }
    // Keep the hit area, background and title in place while the body opens.
    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(9),
      clipBehavior: Clip.antiAlias,
      child: AnimatedSize(
        alignment: Alignment.topCenter,
        duration: _expandDuration,
        curve: Curves.easeOutCubic,
        onEnd: _revealExpanded,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _panelHeader(colors, i, band, hasData),
            if (!widget.compact)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: _details(colors, i, band, hasData),
              ),
          ],
        ),
      ),
    );
  }

  Widget _searchButton() => IconButton(
    tooltip: _groupApps ? 'Find an application' : 'Find a process',
    icon: const Icon(Icons.search),
    onPressed: _chart.names.isEmpty ? null : _findProcess,
  );

  Widget _description() {
    final theme = Theme.of(context);
    return Text(switch ((widget.metric, _groupApps)) {
      (HistoryMetric.cpu, _) when _system =>
        'Overall CPU and busiest core utilization',
      (HistoryMetric.gpu, _) when _system => 'Utilization per GPU',
      (HistoryMetric.gpuMemory, _) when _system =>
        'Video memory in use per GPU',
      (HistoryMetric.gpuMemory, _) when Platform.isWindows =>
        'Dedicated and shared GPU memory',
      (HistoryMetric.diskRead || HistoryMetric.diskWrite, _) when _system =>
        'Transfer rate per disk',
      (HistoryMetric.network || HistoryMetric.received || HistoryMetric.sent, _)
          when _system =>
        'Transfer rate across network interfaces',
      (HistoryMetric.memory, _) when _system => 'Physical memory used',
      (HistoryMetric.memory, _) when Platform.isWindows =>
        'Private working set',
      (HistoryMetric.gpu, true) => "Busiest process engine per application",
      _ => widget.metric.description,
    }, style: theme.textTheme.bodySmall);
  }

  Widget _details(List<Color> colors, int? i, int? band, bool hasData) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_pin case final p? when !_byCore)
          Align(
            alignment: Alignment.centerLeft,
            child: InputChip(
              avatar: const Icon(Icons.push_pin, size: 15),
              label: Text(_chart.seriesName(p)),
              onDeleted: () => _setPin(null),
              deleteButtonTooltipMessage: 'Unpin process',
            ),
          ),
        if (_pin != null && !_byCore) const SizedBox(height: 12),
        if (!hasData)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 36),
            child: Text(
              _chart.frames.isEmpty
                  ? (_system
                        ? 'Waiting for system readings…'
                        : 'Waiting for process readings…')
                  : _byCore
                  ? 'No per-core readings for this period.'
                  : 'No ${widget.metric.label.toLowerCase()} measurements for this period.',
              textAlign: TextAlign.center,
            ),
          )
        else ...[
          LayoutBuilder(
            builder: (context, box) {
              final sideBySide = box.maxWidth >= 684;
              final plot = _plot(colors, i, band, sideBySide: sideBySide);
              final legend = _legend(colors, i, band);
              if (!sideBySide) {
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
                  SizedBox(width: 250, child: legend),
                ],
              );
            },
          ),
          if (_chart.showInterfaceTotal)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_networkNote(), style: theme.textTheme.bodySmall),
            ),
        ],
      ],
    );
  }

  static const _expandDuration = Duration(milliseconds: 180);
  bool _revealOnOpen = false;

  void _toggleDetails() {
    if (!_inspection.held) _inspection.clear();
    _revealOnOpen = widget.compact;
    widget.onToggleSize!();
  }

  // Scroll only once the panel has reached its full height, not on live updates.
  void _revealExpanded() {
    if (!_revealOnOpen || widget.compact || !mounted) return;
    _revealOnOpen = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.compact) return;
      final viewport = Scrollable.maybeOf(context);
      if (viewport == null) return;
      // Reveal the graph when the selected row was near the bottom of the list.
      final fits = context.size!.height <= viewport.position.viewportDimension;
      Scrollable.ensureVisible(
        context,
        alignmentPolicy: fits
            ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
            : ScrollPositionAlignmentPolicy.explicit,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
      );
    });
  }

  Widget _detailIndicator() => Tooltip(
    message: '${widget.compact ? 'Expand' : 'Minimize'} ${widget.metric.label}',
    child: SizedBox(
      key: const ValueKey('toggle-chart-size'),
      width: 30,
      height: 34,
      child: AnimatedRotation(
        duration: _expandDuration,
        turns: widget.compact ? 0 : .25,
        child: const Icon(Icons.chevron_right, size: 19),
      ),
    ),
  );

  Widget _coreToggle() {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      toggled: _byCore,
      child: TextButton(
        key: const ValueKey('cpu-by-core'),
        onPressed: widget.onToggleCores,
        style: TextButton.styleFrom(
          backgroundColor: _byCore
              ? scheme.primaryContainer
              : scheme.surfaceContainerHigh,
          foregroundColor: _byCore
              ? scheme.onPrimaryContainer
              : scheme.onSurfaceVariant,
          minimumSize: const Size(0, 26),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: Theme.of(context).textTheme.labelMedium,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_byCore) const Icon(Icons.check, size: 14),
            const Flexible(child: Text('By core')),
          ],
        ),
      ),
    );
  }

  Widget _coreScale({bool countOnly = false}) {
    final theme = Theme.of(context);
    return Wrap(
      spacing: 10,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          '${_chart.bands.length} logical CPUs',
          style: theme.textTheme.bodySmall,
        ),
        if (!countOnly)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('0%', style: theme.textTheme.labelSmall),
              const SizedBox(width: 4),
              for (var level = 0; level <= 100; level += 10)
                Container(
                  width: 6,
                  height: 9,
                  color: CoreHeatmapPainter.colorFor(
                    theme.colorScheme,
                    level.toDouble(),
                  ),
                ),
              const SizedBox(width: 4),
              Text('100%', style: theme.textTheme.labelSmall),
            ],
          ),
      ],
    );
  }

  static const _headerPadding = EdgeInsets.fromLTRB(4, 6, 16, 6);

  double get _rowHeight =>
      math.max(48.0, widget.rowHeight - _headerPadding.vertical);

  double get _coreHeight => widget.compact
      ? (_chart.bands.length * 7.0).clamp(94.0, 360.0)
      : (_chart.bands.length * 18.0).clamp(180.0, 900.0);

  Widget _coreAxis(double height) {
    final count = _chart.bands.length;
    final step = height / count;
    final labelHeight = MediaQuery.textScalerOf(context).scale(16);
    final stride = (labelHeight / step).ceil();
    return Stack(
      children: [
        for (var i = 0; i < count; i += stride)
          Positioned(
            top: ((i + .5) * step - labelHeight / 2).clamp(
              0,
              height - labelHeight,
            ),
            right: 0,
            child: Text(
              widget.compact ? '$i' : 'CPU $i',
              style: Theme.of(context).textTheme.labelSmall,
            ),
          ),
      ],
    );
  }

  Widget _panelHeader(List<Color> colors, int? index, int? band, bool hasData) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final heading = Text(
      widget.metric.label,
      style: theme.textTheme.titleSmall,
    );
    final total = Text(
      _chart.summary(index),
      style: theme.textTheme.bodySmall?.copyWith(
        color: scheme.onSurfaceVariant,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
    return InkWell(
      mouseCursor: widget.onToggleSize == null
          ? null
          : SystemMouseCursors.click,
      onTap: widget.onToggleSize == null ? null : _toggleDetails,
      child: Padding(
        padding: _headerPadding,
        child: LayoutBuilder(
          builder: (context, box) {
            final wide = box.maxWidth >= 696;
            final stacked =
                widget.compact &&
                !wide &&
                (hasData || widget.onToggleCores != null);
            // Narrow panels stack their legend below the plot.
            final available = stacked
                ? math.max(48.0, _rowHeight - 48)
                : _rowHeight;
            final plotHeight = widget.compact && _byCore
                ? math.max(available, _coreHeight)
                : available;
            final label = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                heading,
                const SizedBox(height: 2),
                if (_gpuFallback)
                  Wrap(
                    spacing: 6,
                    children: [
                      total,
                      Text(
                        'System view',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.primary,
                        ),
                      ),
                    ],
                  )
                else
                  total,
              ],
            );
            Widget compactLegend() {
              final legend = _legend(
                colors,
                index,
                band,
                compact: true,
                narrow: !wide,
              );
              if (widget.onToggleCores == null) return legend;
              if (_byCore && hasData) {
                return Column(
                  children: [
                    Row(
                      children: [
                        Expanded(child: _coreScale(countOnly: true)),
                        _coreToggle(),
                      ],
                    ),
                    const SizedBox(height: 3),
                    legend,
                  ],
                );
              }
              return Row(
                children: [
                  Expanded(child: legend),
                  const SizedBox(width: 6),
                  _coreToggle(),
                ],
              );
            }

            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(
                    minHeight: widget.compact
                        ? plotHeight
                        : math.min(64.0, _rowHeight),
                  ),
                  child: Row(
                    children: [
                      if (widget.onToggleSize != null) _detailIndicator(),
                      SizedBox(
                        width: wide ? 142 : math.min(108, box.maxWidth * .32),
                        child: Row(
                          children: [
                            Expanded(child: label),
                            if (widget.compact && _byCore && wide && hasData)
                              SizedBox(
                                width: 32,
                                height: plotHeight,
                                child: _coreAxis(plotHeight),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),

                      if (widget.compact) ...[
                        Expanded(
                          child: hasData
                              ? _plot(
                                  colors,
                                  index,
                                  band,
                                  compactHeight: plotHeight,
                                )
                              : Center(
                                  child: Text(
                                    _byCore
                                        ? 'No per-core readings for this period.'
                                        : 'No readings',
                                    style: theme.textTheme.bodySmall,
                                  ),
                                ),
                        ),
                        if (wide) ...[
                          const SizedBox(width: 18),
                          SizedBox(width: 252, child: compactLegend()),
                        ],
                      ] else ...[
                        if (!wide && widget.onToggleCores != null)
                          const Spacer()
                        else
                          Expanded(
                            child: _byCore ? _coreScale() : _description(),
                          ),
                        if (!_system && !_byCore) _searchButton(),
                        if (widget.onToggleCores != null) _coreToggle(),
                      ],
                    ],
                  ),
                ),
                if (stacked)
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: _rowHeight - available,
                    ),
                    child: compactLegend(),
                  ),
                if (!widget.compact && !wide && widget.onToggleCores != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 12),
                    child: _byCore ? _coreScale() : _description(),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  String _networkNote() {
    if (Platform.isWindows && widget.metric == HistoryMetric.network) {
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

  Widget _plot(
    List<Color> colors,
    int? selected,
    int? band, {
    bool sideBySide = false,
    double compactHeight = 48,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final frames = _chart.frames;
    final first = frames.first.time;
    final last = frames.last.time;
    final wide = MediaQuery.sizeOf(context).width >= 720;

    final plotHeight = widget.compact
        ? compactHeight
        : _byCore
        ? _coreHeight
        : wide
        ? 220.0
        : 180.0;
    final textStyle = theme.textTheme.labelSmall;
    void inspect(Offset p, Size size, {Offset? menuAt, bool menu = false}) {
      final point = (
        x: (p.dx / size.width).clamp(0.0, 1.0),
        radius: HistoryChartGeometry.markerRadius / size.width,
      );
      final y = (p.dy / size.height).clamp(0.0, 1.0);
      if (menuAt == null) {
        _pointer = (position: point, y: y);
        if (!_inspection.held) _hover(point, y);
        return;
      }

      final span = _inspection.spanOf(frames);
      if (_byCore) {
        final reading = point.resolve(span);
        final sample = _inspection.held
            ? _selected
            : point.hitsTimeline(span)
            ? frames.sampleAt(reading.ms, reading.toleranceMs)
            : null;
        if (sample != null) {
          final count = _chart.bands.length;
          _inspectCore(sample, (y * count).floor().clamp(0, count - 1));
        }
        return;
      }
      if (!point.hitsTimeline(span)) return;
      final reading = point.resolve(span);
      final index = frames.sampleAt(reading.ms, reading.toleranceMs);
      if (index == null) return;
      final hit = _chart.bandAt(index, reading.ms, y, reading.toleranceMs);
      if (hit == null) return;
      final key = _chart.bands[hit];
      if (key == null) {
        _findProcess(otherAt: index);
      } else {
        _processMenu(_chart, key, index, menuAt, menu: menu);
      }
    }

    return Column(
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!widget.compact) ...[
              SizedBox(
                // Match the compact rows' time axis when comparing panels.
                width: sideBySide
                    ? 160
                    : MediaQuery.textScalerOf(context).scale(64),
                height: plotHeight,
                child: _byCore
                    ? _coreAxis(plotHeight)
                    : Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          for (final fraction in [1.0, .5, 0.0])
                            Text(
                              _chart.format(fraction * _chart.ceiling),
                              style: textStyle,
                            ),
                        ],
                      ),
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Column(
                children: [
                  LayoutBuilder(
                    builder: (context, box) {
                      final size = Size(box.maxWidth, plotHeight);
                      void openDetails(TapUpDetails details) => inspect(
                        details.localPosition,
                        size,
                        menuAt: details.globalPosition,
                      );
                      void openMenu(TapUpDetails details) => inspect(
                        details.localPosition,
                        size,
                        menuAt: details.globalPosition,
                        menu: true,
                      );

                      return Semantics(
                        label:
                            '${_byCore ? 'Logical CPU' : widget.metric.label} history. Space holds or releases the reading. Left and right arrows inspect readings.',
                        onIncrease: () => _step(1),
                        onDecrease: () => _step(-1),
                        child: Focus(
                          focusNode: _focus,
                          onKeyEvent: (_, event) {
                            if (event is KeyUpEvent) {
                              return KeyEventResult.ignored;
                            }
                            if (event.logicalKey == LogicalKeyboardKey.space) {
                              if (event is KeyDownEvent) _toggleHold();
                              return KeyEventResult.handled;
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
                              _inspection.clear();
                            } else {
                              return KeyEventResult.ignored;
                            }
                            return KeyEventResult.handled;
                          },
                          child: Listener(
                            onPointerSignal: (event) {
                              final zoom = widget.onZoom;
                              if (zoom == null ||
                                  event is! PointerScrollEvent ||
                                  event.scrollDelta.dy == 0 ||
                                  !HardwareKeyboard.instance.isControlPressed) {
                                return;
                              }
                              final x = (event.localPosition.dx / size.width)
                                  .clamp(0.0, 1.0);
                              // Keep Ctrl+scroll on the graph even at a zoom limit.
                              GestureBinding.instance.pointerSignalResolver
                                  .register(event, (_) {
                                    if (mounted) {
                                      zoom(x, event.scrollDelta.dy < 0);
                                    }
                                  });
                            },
                            child: MouseRegion(
                              cursor: widget.compact || _byCore
                                  ? SystemMouseCursors.click
                                  : SystemMouseCursors.precise,
                              onHover: (event) {
                                // Space should work on the pointed graph without a preceding click.
                                if (!_focus.hasFocus) _focus.requestFocus();
                                inspect(event.localPosition, size);
                              },
                              onExit: (_) => _clearHover(),
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                // A compact row keeps its primary click for expansion.
                                onTapUp:
                                    widget.compact ||
                                        (_chart.system && !_byCore)
                                    ? null
                                    : openDetails,
                                onSecondaryTapUp: _chart.system && !_byCore
                                    ? null
                                    : openMenu,
                                onHorizontalDragUpdate: (details) =>
                                    inspect(details.localPosition, size),
                                onHorizontalDragEnd: (_) => _clearHover(),
                                onHorizontalDragCancel: _clearHover,
                                child: Stack(
                                  children: [
                                    // The axis repaints only the plot.
                                    RepaintBoundary(
                                      child: CustomPaint(
                                        key: const ValueKey(
                                          'process-history-plot',
                                        ),
                                        size: size,
                                        painter: _byCore
                                            ? CoreHeatmapPainter(
                                                frames: frames,
                                                coreCount: _chart.bands.length,
                                                colors: scheme,
                                                cursorFraction: _hoverFraction,
                                                cursorMs: _cursor,
                                                activeCore: band,
                                                axis: _inspection.axis,
                                              )
                                            : HistoryChartPainter(
                                                _chart,
                                                colors,
                                                scheme.outlineVariant,
                                                scheme.onSurface,
                                                _cursor,
                                                band,
                                                _pin,
                                                followed: widget.followed,
                                                axis: _inspection.axis,
                                                cursorFraction: _hoverFraction,
                                                plotImage: _plotImage,
                                                devicePixelRatio:
                                                    MediaQuery.devicePixelRatioOf(
                                                      context,
                                                    ),
                                              ),
                                      ),
                                    ),
                                    if (band != null && selected != null)
                                      _moving(
                                        () => _hoverLabel(size, selected, band),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                  if (!widget.compact) ...[
                    const SizedBox(height: 3),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        _moving(() {
                          final span = _inspection.spanOf(frames);
                          return Text(
                            _time(_at(span.startMs)),
                            style: textStyle,
                          );
                        }),
                        if (first != last)
                          _moving(() {
                            final span = _inspection.spanOf(frames);
                            return Text(
                              _time(_at(span.startMs + span.spanMs)),
                              style: textStyle,
                            );
                          }),
                      ],
                    ),
                  ],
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
    final details = _byCore && _chart.rows[sample][band] != null
        ? _coreData(sample, band)
        : null;
    final top =
        details?.contributors.take(widget.compact ? 1 : 3).toList() ?? [];
    final width = math.min(top.isEmpty ? 200.0 : 232.0, size.width);
    final height = 46.0 + top.length * 18;
    final x =
        (_hoverFraction ??
            _inspection.spanOf(_chart.frames).position(_cursor!)) *
        size.width;
    final left = x + 10 + width <= size.width ? x + 10 : x - width - 10;
    return Positioned(
      left: left.clamp(0.0, size.width - width),
      top: ((_cursorY ?? 0) * size.height - height).clamp(
        0.0,
        math.max(0.0, size.height - height),
      ),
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
              child: DefaultTextStyle(
                style: theme.textTheme.labelMedium!.copyWith(
                  color: scheme.onInverseSurface,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${_chart.label(band)}  ${_chart.format(_chart.rows[sample][band])}',
                    ),
                    for (final item in top)
                      Row(
                        children: [
                          Expanded(child: Text(item.name)),
                          const SizedBox(width: 8),
                          Text(_chart.format(item.percent)),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _legend(
    List<Color> colors,
    int? index,
    int? band, {
    bool compact = false,
    bool narrow = false,
  }) {
    final theme = Theme.of(context);
    final ms = _cursor ?? _chart.frames.timeMs(_chart.frames.length - 1);
    final when = _time(DateTime.fromMillisecondsSinceEpoch(ms));
    final readingTime = index == null ? when : _time(_chart.frames[index].time);
    Widget row(
      Color color,
      String label,
      double? v, {
      bool active = false,
      bool line = false,
      HistorySeriesKey? process,
      VoidCallback? onTap,
    }) {
      final style = theme.textTheme.bodySmall?.copyWith(
        fontWeight: active ? FontWeight.bold : null,
      );
      final name = Tooltip(
        message: process == null ? label : '$label · Click for actions',
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: style,
        ),
      );
      final chart = _chart;
      final content = Padding(
        padding: compact
            ? _compactPadding
            : const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Container(width: 12, height: line ? 2 : 10, color: color),
            const SizedBox(width: 7),
            Expanded(
              child: process == null
                  ? name
                  : Align(
                      alignment: Alignment.centerLeft,
                      child: Builder(
                        key: ValueKey(process),
                        builder: (context) {
                          void open() => _processMenu(
                            chart,
                            process,
                            index,
                            _below(context),
                          );
                          return InkWell(
                            onTap: open,
                            onLongPress: open,
                            onSecondaryTapUp: (details) => _processMenu(
                              chart,
                              process,
                              index,
                              details.globalPosition,
                              menu: true,
                            ),
                            child: name,
                          );
                        },
                      ),
                    ),
            ),
            const SizedBox(width: 5),
            Text(_chart.format(v), style: style),
            if (onTap != null) const Icon(Icons.chevron_right, size: 15),
          ],
        ),
      );
      return onTap == null ? content : InkWell(onTap: onTap, child: content);
    }

    final tracked = widget.followed == null || _chart.system
        ? -1
        : _chart.bands.indexOf(widget.followed);
    final order = compact && tracked >= 0
        ? [tracked, ..._chart.legendOrder.where((b) => b != tracked)]
        : _chart.legendOrder;
    // A stacked legend shares the row with the plot. Only the side
    // legend has the full plot height available for additional processes.
    final limit = !compact
        ? order.length
        : narrow
        ? (_system ? 2 : 1)
        : math.max(1, _rowHeight ~/ _legendRowHeight);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!compact) ...[
          Row(
            children: [
              Expanded(
                child: Text(
                  _cursor == null && !widget.historical
                      ? 'Latest · $readingTime'
                      : readingTime,
                  style: theme.textTheme.titleSmall,
                ),
              ),
              Visibility(
                visible: _inspection.held,
                maintainState: true,
                maintainAnimation: true,
                maintainSize: true,
                child: TextButton(
                  onPressed: _inspection.clear,
                  child: Text(widget.historical ? 'Release' : 'Live'),
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              index == null
                  ? 'No sample in this gap.'
                  : 'Ranked by usage over this period',
              style: theme.textTheme.labelSmall,
            ),
          ),
        ],
        if (compact && index == null)
          Text('No sample in this gap.', style: theme.textTheme.labelSmall)
        else if (_byCore)
          CoreReadings(
            chart: _chart,
            index: index,
            active: band,
            compact: compact,
            onInspect: compact || index == null
                ? null
                : (core) => _inspectCore(index, core),
          )
        else
          for (final b in order.take(limit))
            row(
              colors[b],
              _chart.label(b),
              index == null ? null : _chart.rows[index][b],
              active: b == band || b == tracked,
              process: _chart.system ? null : _chart.bands[b],
              onTap: !compact && _chart.bands[b] == null && index != null
                  ? () => _findProcess(otherAt: index)
                  : null,
            ),
        if (_byCore && !compact && index != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _chart.frames[index].coreTraceDenied
                  ? 'Windows blocked process tracking per core. Click for totals across all CPUs.'
                  : _chart.frames[index].processes.any(
                      (p) => p.coreUsage != null,
                    )
                  ? 'Select a CPU to see what ran on it.'
                  : 'No per-process data for this reading.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        if (_chart.hasInterfaceData && (!compact || _chart.bands.isEmpty))
          row(
            theme.colorScheme.onSurface,
            'Interface total',
            index == null ? null : _chart.totals[index],
            line: true,
          ),
      ],
    );
  }
}

Offset _below(BuildContext context) {
  final box = context.findRenderObject()! as RenderBox;
  return box.localToGlobal(Offset(0, box.size.height));
}

class _ProcessPicker extends StatefulWidget {
  const _ProcessPicker({
    required this.onMenu,
    required this.candidates,
    required this.chart,
    required this.measured,
    required this.title,
  });
  final void Function(HistorySeriesKey, Offset) onMenu;
  final List<HistoryCandidate> candidates;
  final HistoryChartData chart;
  final DateTime? measured;
  final String title;
  @override
  State<_ProcessPicker> createState() => _ProcessPickerState();
}

class _ProcessPickerState extends State<_ProcessPicker> {
  var query = '';
  @override
  Widget build(BuildContext context) {
    final matches = query.isEmpty
        ? widget.candidates
        : widget.candidates
              .where(
                (e) =>
                    e.name.toLowerCase().contains(query) ||
                    e.key.pid.toString().contains(query),
              )
              .toList();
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
                child: Text('${widget.chart.metric.label} · ${_time(t)}'),
              ),
            TextField(
              autofocus: true,
              decoration: InputDecoration(
                hintText: widget.chart.groupApps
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
                        return GestureDetector(
                          onSecondaryTapUp: (details) =>
                              widget.onMenu(e.key, details.globalPosition),
                          child: ListTile(
                            title: Text(
                              e.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(widget.chart.format(e.value)),
                                Builder(
                                  builder: (context) => IconButton(
                                    tooltip: 'Process actions',
                                    icon: const Icon(Icons.more_vert),
                                    onPressed: () =>
                                        widget.onMenu(e.key, _below(context)),
                                  ),
                                ),
                              ],
                            ),
                            subtitle: widget.chart.groupApps
                                ? null
                                : Text(
                                    e.count > 1
                                        ? '${e.count} processes'
                                        : 'PID ${e.key.pid}',
                                  ),
                            onTap: () => Navigator.pop(context, e.key),
                          ),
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
