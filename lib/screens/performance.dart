import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show RenderSliver;
import 'package:material_ui/material_ui.dart';

import '../app_preferences.dart';
import '../history_axis.dart';
import '../history_chart_data.dart' show HistorySeriesKey;
import '../performance_recorder.dart';
import '../process_history.dart';
import '../widgets/process_details.dart' show ProcessDetailsSource;
import '../widgets/process_history_chart.dart';

class PerformanceScreen extends StatefulWidget {
  const PerformanceScreen({
    super.key,
    required this.recorder,
    this.preferences,
    this.settingsButton,
    this.batterySection,
  });

  final PerformanceRecorder recorder;
  final AppPreferences? preferences;
  final Widget? settingsButton;
  final Widget? batterySection;

  @override
  State<PerformanceScreen> createState() => _PerformanceScreenState();
}

class _PerformanceScreenState extends State<PerformanceScreen>
    with SingleTickerProviderStateMixin {
  late final _local = AppPreferences();
  AppPreferences get _view => widget.preferences ?? _local;
  int get _minutes => _view.minutes;
  HistoryScope get _scope => _view.scope;
  Set<HistoryMetric> get _expanded => _view.expanded;
  bool get _byCore => _view.byCore;
  DateTime? _windowEnd;

  void _save(void Function() update) {
    setState(update);
    widget.recorder.trackCores = _byCore;
    unawaited(_view.save());
  }

  void _follow(HistorySeriesKey key, String name) {
    _save(() {
      if (_view.following?.key == key) {
        _view.following = null;
      } else {
        _view.following = (key: key, name: name);
        _view.scope = HistoryScope.processes;
        _view.byCore = false;
      }
    });
  }

  void _live() {
    _cursor.clear();
    if (_windowEnd != null) setState(() => _windowEnd = null);
    _moveAxis();
  }

  void _range(int minutes, {DateTime? end}) {
    _save(() {
      _view.minutes = minutes;
      _windowEnd = end;
    });
    _moveAxis(jump: true);
  }

  /// Live charts glide to each new sample. An earlier period stays put.
  void _moveAxis({bool jump = false}) {
    _axis.durationMs = Duration(minutes: _minutes).inMilliseconds;
    final end = _windowEnd ?? widget.recorder.frames.lastOrNull?.time;
    if (end == null) return;
    if (jump || _windowEnd != null) {
      _axis.hold(end.millisecondsSinceEpoch);
    } else {
      _axis.follow(end.millisecondsSinceEpoch);
    }
  }

  // Keep the time under the pointer stationary, except where the edges
  // would extend beyond the recorded interval.
  void _zoom(List<ProcessHistoryFrame> window, double x, bool zoomIn) {
    final step = historyRanges.indexOf(_minutes) + (zoomIn ? -1 : 1);
    if (step < 0 || step >= historyRanges.length) return;
    final minutes = historyRanges[step];
    if (minutes > _view.retentionMinutes) return;
    final all = widget.recorder.frames;
    if (all.isEmpty || window.isEmpty) return;
    final shown = _axis.spanOf(window)!;
    final left = shown.startMs.round();
    final span = shown.spanMs.round();
    final duration = Duration(minutes: minutes).inMilliseconds;
    final earliest = all.first.time.millisecondsSinceEpoch + duration;
    final latest = all.last.time.millisecondsSinceEpoch;
    final target = left + (span * x + duration * (1 - x)).round();
    final end = earliest >= latest ? latest : target.clamp(earliest, latest);
    // Summaries may be five minutes apart. Don't zoom into an empty interval.
    if (zoomIn) {
      final usable = all
          .where((frame) {
            final ms = frame.time.millisecondsSinceEpoch;
            return ms >= end - duration && ms <= end;
          })
          .take(2);
      if (usable.length < 2) return;
    }
    _range(
      minutes,
      end: end == latest ? null : DateTime.fromMillisecondsSinceEpoch(end),
    );
  }

  late final _axis = HistoryAxis(this);

  /// Glide only in the window the person is using. An unfocused, covered or
  /// minimised window still gets each new sample, without drawing every
  /// display frame in between, as behind a full-screen game.
  late final AppLifecycleListener _lifecycle;
  bool _reduceMotion = false;

  void _updateMotion() {
    final state = WidgetsBinding.instance.lifecycleState;
    _axis.animate =
        !_reduceMotion && (state == null || state == AppLifecycleState.resumed);
  }

  /// Usage details share the time range with the charts.
  late final _detailsSource = ProcessDetailsSource(
    frames: () => widget.recorder.frames,
    updates: widget.recorder,
    minutes: () => _minutes,
    ranges: () => [
      for (final m in historyRanges)
        if (m <= _view.retentionMinutes) m,
    ],
    onRange: (minutes) {
      if (mounted && minutes != _minutes) _range(minutes);
    },
    end: () => _windowEnd,
  );
  late final _cursor = HistoryCursorController()..axis = _axis;
  final _palette = HistoryPalette();
  final _built = <HistoryMetric>{};

  @override
  void initState() {
    super.initState();
    widget.recorder.addListener(_moveAxis);
    _lifecycle = AppLifecycleListener(onStateChange: (_) => _updateMotion());
    _moveAxis(jump: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    _updateMotion();
  }

  @override
  void didUpdateWidget(PerformanceScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.recorder != widget.recorder) {
      oldWidget.recorder.removeListener(_moveAxis);
      widget.recorder.addListener(_moveAxis);
    }
  }

  @override
  void dispose() {
    widget.recorder.removeListener(_moveAxis);
    _lifecycle.dispose();
    _cursor.dispose();
    _axis.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.recorder,
    builder: (context, _) => _content(context),
  );

  Widget _content(BuildContext context) {
    final recorder = widget.recorder;
    final theme = Theme.of(context);
    final frames = recorder.frames;
    final settings = MediaQuery.sizeOf(context).width < 720
        ? widget.settingsButton
        : null;
    final until = _windowEnd ?? frames.lastOrNull?.time;
    // A live chart trails the newest sample by up to an interval. Keep the
    // samples just before its left edge, so that curves glide in and out.
    final cutoff = until?.subtract(
      Duration(minutes: _minutes, seconds: _windowEnd == null ? 6 : 0),
    );
    _axis
      ..durationMs = Duration(minutes: _minutes).inMilliseconds
      // Repaint after the axis moves about half a physical pixel.
      ..minStepMs =
          Duration(minutes: _minutes).inMilliseconds /
          (MediaQuery.sizeOf(context).width *
              MediaQuery.devicePixelRatioOf(context) *
              2);
    final window = cutoff == null || until == null
        ? const <ProcessHistoryFrame>[]
        : [
            for (final frame in frames)
              if (!frame.time.isBefore(cutoff) && !frame.time.isAfter(until))
                frame,
          ];
    return CustomScrollView(
      slivers: [
        if (window.isEmpty || recorder.failed || recorder.isLoading)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (window.isEmpty)
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Performance',
                            style: theme.textTheme.headlineSmall,
                          ),
                        ),
                        ?settings,
                      ],
                    ),
                  if (window.isEmpty && _windowEnd != null)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        icon: const Icon(Icons.play_circle_outline),
                        onPressed: _live,
                        label: const Text('No samples here · Return to live'),
                      ),
                    ),
                  if (recorder.failed) ...[
                    const Text('Couldn’t read system performance.'),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: recorder.retry,
                        child: const Text('Retry'),
                      ),
                    ),
                  ] else if (recorder.isLoading) ...[
                    const LinearProgressIndicator(),
                    const SizedBox(height: 8),
                    const Text('Reading system counters…'),
                  ],
                ],
              ),
            ),
          ),
        if (window.isNotEmpty) ...[
          PinnedHeaderSliver(
            child: LayoutBuilder(
              builder: (context, box) =>
                  _header(context, box.maxWidth, window, settings),
            ),
          ),
        ],
        if (widget.batterySection case final batteries?)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18),
              child: batteries,
            ),
          ),
        if (window.isNotEmpty)
          SliverLayoutBuilder(
            builder: (context, constraints) {
              // The toolbar and optional battery section have already been
              // laid out. Scroll position must not change the row heights.
              final available =
                  constraints.viewportMainAxisExtent -
                  constraints.precedingScrollExtent -
                  _bottomInset;
              final share = available / HistoryMetric.values.length - _rowGap;
              // Leave small surpluses for labels that wrap to a second line.
              final height = share >= 68 ? share : 0.0;
              return SliverMainAxisGroup(
                slivers: [
                  for (final metric in HistoryMetric.values)
                    _timeline(metric, window, height),
                ],
              );
            },
          ),
        const SliverToBoxAdapter(child: SizedBox(height: _bottomInset)),
      ],
    );
  }

  Widget _header(
    BuildContext context,
    double width,
    List<ProcessHistoryFrame> window,
    Widget? settings,
  ) {
    final theme = Theme.of(context);
    final following = _view.following;
    return ColoredBox(
      color: theme.colorScheme.surface,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 16,
          children: [
            Wrap(
              spacing: 14,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('Performance', style: theme.textTheme.titleLarge),
                ListenableBuilder(
                  listenable: _cursor,
                  builder: (context, _) {
                    final time =
                        (_cursor.readingTime(window) ?? window.last.time)
                            .toLocal();
                    String pad(int n) => n.toString().padLeft(2, '0');
                    final clock =
                        '${pad(time.hour)}:${pad(time.minute)}:${pad(time.second)}';
                    return Tooltip(
                      message: _cursor.held && _windowEnd != null
                          ? 'Release the reading in this time range'
                          : _cursor.held
                          ? 'Press Space or click to return to live readings'
                          : 'Hover to compare readings. Press Space to hold.',
                      child: TextButton.icon(
                        key: const ValueKey('history-clock'),
                        onPressed: _cursor.held ? _cursor.clear : null,
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          disabledForegroundColor:
                              theme.colorScheme.onSurfaceVariant,
                        ),
                        icon: Icon(
                          _cursor.held
                              ? Icons.play_circle_outline
                              : Icons.schedule,
                          size: 16,
                        ),
                        label: Text(
                          clock,
                          style: const TextStyle(
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
            if (following != null)
              InputChip(
                key: const ValueKey('history-follow'),
                avatar: const Icon(Icons.track_changes, size: 16),
                label: Text(
                  '${following.name} · ${following.key.pid}',
                  overflow: TextOverflow.ellipsis,
                ),
                deleteButtonTooltipMessage: 'Stop following',
                onDeleted: () => _follow(following.key, following.name),
              ),
            Wrap(
              spacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (_windowEnd != null)
                  TextButton.icon(
                    key: const ValueKey('history-resume'),
                    onPressed: _live,
                    icon: const Icon(Icons.play_circle_outline, size: 16),
                    label: const Text('Live'),
                  ),
                _scopeControl(wide: width >= 1000),
                _rangeControl(wide: width >= 640),
                ?settings,
              ],
            ),
          ],
        ),
      ),
    );
  }

  void _setScope(HistoryScope scope) {
    if (scope == _scope) return;
    _save(() {
      _view.scope = scope;
      _view.following = null;
    });
  }

  /// Every option takes one click when there is room for all of them.
  Widget _scopeControl({required bool wide}) {
    if (wide) {
      return _segments<HistoryScope>(
        key: const ValueKey('history-grouping'),
        values: HistoryScope.values,
        selected: _scope,
        label: (scope) => scope.label,
        onSelected: _setScope,
      );
    }
    return DropdownButton<HistoryScope>(
      key: const ValueKey('history-grouping'),
      value: _scope,
      isDense: true,
      items: [
        for (final scope in HistoryScope.values)
          DropdownMenuItem(value: scope, child: Text(scope.label)),
      ],
      onChanged: (scope) {
        if (scope != null) _setScope(scope);
      },
    );
  }

  Widget _rangeControl({required bool wide}) {
    final ranges = [
      for (final m in historyRanges)
        if (m <= _view.retentionMinutes) m,
    ];
    if (wide) {
      return _segments<int>(
        key: const ValueKey('history-range'),
        values: ranges,
        selected: _minutes,
        label: historyDuration,
        onSelected: (m) {
          if (m != _minutes) _range(m);
        },
      );
    }
    return DropdownButton<int>(
      key: const ValueKey('history-range'),
      value: _minutes,
      isDense: true,
      hint: const Text('Time range'),
      items: [
        for (final m in ranges)
          DropdownMenuItem(
            value: m,
            child: Text(
              _windowEnd != null && m == _minutes
                  ? historyDuration(m)
                  : 'Last ${historyDuration(m)}',
            ),
          ),
      ],
      onChanged: (m) {
        if (m != null) _range(m);
      },
    );
  }

  Widget _segments<T>({
    required Key key,
    required List<T> values,
    required T selected,
    required String Function(T) label,
    required void Function(T) onSelected,
  }) {
    return SegmentedButton<T>(
      key: key,
      showSelectedIcon: false,
      style: SegmentedButton.styleFrom(
        visualDensity: const VisualDensity(horizontal: -3, vertical: -3),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        textStyle: Theme.of(context).textTheme.labelMedium,
      ),
      segments: [
        for (final value in values)
          ButtonSegment(value: value, label: Text(label(value))),
      ],
      selected: {if (values.contains(selected)) selected},
      emptySelectionAllowed: true,
      // Clicking the selected option again leaves it selected.
      onSelectionChanged: (chosen) {
        if (chosen.isNotEmpty) onSelected(chosen.single);
      },
    );
  }

  static const _bottomInset = 12.0;
  static const _rowGap = 4.0;

  Widget _timeline(
    HistoryMetric metric,
    List<ProcessHistoryFrame> frames,
    double height,
  ) {
    return SliverLayoutBuilder(
      key: ValueKey(metric),
      builder: (context, constraints) {
        // Build expensive process histories as they approach the viewport.
        // Once inspected, keep a panel's incremental model and pins alive.
        final compact = !_expanded.contains(metric);
        final estimatedExtent = compact ? math.max(height, 60.0) : 360.0;
        final sliver = context.findRenderObject() as RenderSliver?;
        final extent = sliver?.geometry?.scrollExtent ?? estimatedExtent;
        final nearViewport =
            constraints.remainingCacheExtent > 0 &&
            constraints.scrollOffset + constraints.cacheOrigin < extent;
        if (nearViewport) _built.add(metric);
        return SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, _rowGap),
            child: RepaintBoundary(
              key: ValueKey('history-panel-${metric.name}'),
              child: _built.contains(metric)
                  ? ProcessHistoryChart.panel(
                      frames: frames,
                      scope: metric == HistoryMetric.diskActive
                          ? HistoryScope.system
                          : _scope,
                      metric: metric,
                      compact: compact,
                      rowHeight: height,
                      byCore: metric == HistoryMetric.cpu && _byCore,
                      followed: _view.following?.key,
                      latest: widget.recorder.frames.lastOrNull,
                      onFollow: _follow,
                      historical: _windowEnd != null,
                      onZoom: (x, zoomIn) => _zoom(frames, x, zoomIn),
                      onToggleCores: metric == HistoryMetric.cpu
                          ? () => _save(() => _view.byCore = !_byCore)
                          : null,
                      onToggleSize: () => _save(() {
                        if (compact) {
                          _expanded.add(metric);
                        } else {
                          _expanded.remove(metric);
                        }
                      }),
                      cursorController: _cursor,
                      observeCursor: nearViewport,
                      palette: _palette,
                      detailsSource: _detailsSource,
                    )
                  : SizedBox(height: estimatedExtent),
            ),
          ),
        );
      },
    );
  }
}
