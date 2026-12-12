import 'package:flutter/rendering.dart' show RenderSliver;
import 'package:material_ui/material_ui.dart';

import '../performance_recorder.dart';
import '../process_history.dart';
import '../widgets/process_history_chart.dart';
import '../src/rust/core/performance.dart';

const _sustainedSamples = 3;

class PerformanceScreen extends StatefulWidget {
  const PerformanceScreen({super.key, required this.recorder});

  final PerformanceRecorder recorder;

  @override
  State<PerformanceScreen> createState() => _PerformanceScreenState();
}

class _PerformanceScreenState extends State<PerformanceScreen> {
  int _minutes = 5;
  var _scope = HistoryScope.processes;
  final _cursor = HistoryCursorController();
  final _palette = HistoryPalette();
  final _built = <HistoryMetric>{};
  final _collapsed = <HistoryMetric>{};
  HistoryMetric? _detail;
  bool _byCore = false;

  @override
  void dispose() {
    _cursor.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.recorder,
    builder: (context, _) => _content(context),
  );

  Widget _content(BuildContext context) {
    final recorder = widget.recorder;
    final recent = recorder.recent;
    final history = recent
        .skip(
          recent.length > _sustainedSamples
              ? recent.length - _sustainedSamples
              : 0,
        )
        .map(_percentages)
        .toList();
    final theme = Theme.of(context);
    final frames = recorder.frames;
    final cutoff = frames.lastOrNull?.time.subtract(
      Duration(minutes: _minutes),
    );
    final window = cutoff == null
        ? const <ProcessHistoryFrame>[]
        : [
            for (final frame in frames)
              if (!frame.time.isBefore(cutoff)) frame,
          ];
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (window.isEmpty)
                  Text('Performance', style: theme.textTheme.headlineSmall),
                if (recorder.failed) ...[
                  const Text('Couldn’t read system performance.'),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      onPressed: recorder.retry,
                      child: const Text('Retry'),
                    ),
                  ),
                ] else if (recent.isEmpty) ...[
                  const LinearProgressIndicator(),
                  const SizedBox(height: 8),
                  const Text('Reading system counters…'),
                ] else ...[
                  _LoadSummary(history: history),
                ],
              ],
            ),
          ),
        ),
        if (window.isNotEmpty) ...[
          PinnedHeaderSliver(
            child: ColoredBox(
              color: theme.colorScheme.surface,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 8,
                ),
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
                            final inspected = _cursor.timestamp != null;
                            final ms =
                                _cursor.sampleTimestamp ?? _cursor.timestamp;
                            final time = ms == null
                                ? window.last.time.toLocal()
                                : DateTime.fromMillisecondsSinceEpoch(ms);
                            String pad(int n) => n.toString().padLeft(2, '0');
                            final clock =
                                '${pad(time.hour)}:${pad(time.minute)}:${pad(time.second)}';
                            return Tooltip(
                              message: _cursor.held
                                  ? 'Return to live readings'
                                  : 'Hover to compare graphs. Click to hold a reading.',
                              child: TextButton.icon(
                                key: const ValueKey('history-clock'),
                                onPressed: inspected ? _cursor.clear : null,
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
                                    fontFeatures: [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                    Wrap(
                      spacing: 16,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        IconButton(
                          key: const ValueKey('history-density'),
                          tooltip: _collapsed.isEmpty && _detail == null
                              ? 'Collapse all graphs'
                              : 'Show all compact graphs',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            _collapsed.isEmpty && _detail == null
                                ? Icons.unfold_less
                                : Icons.unfold_more,
                          ),
                          onPressed: () => setState(() {
                            if (_collapsed.isEmpty && _detail == null) {
                              _collapsed.addAll(HistoryMetric.values);
                            } else {
                              _detail = null;
                              _collapsed.clear();
                            }
                          }),
                        ),
                        DropdownButton<HistoryScope>(
                          key: const ValueKey('history-grouping'),
                          value: _scope,
                          isDense: true,
                          items: [
                            for (final scope in HistoryScope.values)
                              DropdownMenuItem(
                                value: scope,
                                child: Text(scope.label),
                              ),
                          ],
                          onChanged: (scope) {
                            if (scope == null || scope == _scope) return;
                            setState(() {
                              _scope = scope;
                              _built.clear();
                            });
                          },
                        ),
                        DropdownButton<int>(
                          key: const ValueKey('history-range'),
                          value: _minutes,
                          isDense: true,
                          items: [
                            for (final m in [1, 5, 15])
                              DropdownMenuItem(
                                value: m,
                                child: Text('Last $m min'),
                              ),
                          ],
                          onChanged: (m) {
                            if (m == null || m == _minutes) return;
                            setState(() {
                              _minutes = m;
                              _built.clear();
                            });
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          for (final metric in HistoryMetric.values) _timeline(metric, window),
        ],
        const SliverToBoxAdapter(child: SizedBox(height: 12)),
      ],
    );
  }

  Widget _timeline(HistoryMetric metric, List<ProcessHistoryFrame> frames) {
    return SliverLayoutBuilder(
      key: ValueKey(metric),
      builder: (context, constraints) {
        // Build expensive process histories as they approach the viewport.
        // Once inspected, keep a panel's incremental model and pins alive.
        final compact = _detail != metric;
        final estimatedExtent = compact ? 68.0 : 360.0;
        final sliver = context.findRenderObject() as RenderSliver?;
        final extent = sliver?.geometry?.scrollExtent ?? estimatedExtent;
        final nearViewport =
            constraints.remainingCacheExtent > 0 &&
            constraints.scrollOffset + constraints.cacheOrigin < extent;
        if (nearViewport) _built.add(metric);
        return SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(18, 0, 18, compact ? 4 : 12),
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
                      byCore: metric == HistoryMetric.cpu && _byCore,
                      onToggleCores: metric == HistoryMetric.cpu
                          ? () => setState(() => _byCore = !_byCore)
                          : null,
                      collapsed: _collapsed.contains(metric),
                      onToggleCollapse: () => setState(() {
                        if (!_collapsed.remove(metric)) _collapsed.add(metric);
                        if (_detail == metric) _detail = null;
                      }),
                      onToggleSize: () => setState(() {
                        _detail = compact ? metric : null;
                        _collapsed.remove(metric);
                      }),
                      cursorController: _cursor,
                      observeCursor: nearViewport,
                      palette: _palette,
                    )
                  : SizedBox(height: estimatedExtent),
            ),
          ),
        );
      },
    );
  }
}

enum _Resource {
  cpu(90),
  core(95),
  memory(90),
  gpu(90),
  disk(90);

  const _Resource(this.threshold);
  final int threshold;
}

typedef _Metric = ({_Resource kind, String device});

Map<_Metric, double?> _percentages(PerformanceSnapshot sample) => {
  (kind: _Resource.cpu, device: ''): sample.cpuPercent,
  (kind: _Resource.core, device: ''): sample.busiestCorePercent,
  (kind: _Resource.memory, device: ''): sample.memoryPercent,
  if (sample.gpus.isEmpty) (kind: _Resource.gpu, device: ''): null,
  for (final gpu in sample.gpus)
    (kind: _Resource.gpu, device: gpu.name): gpu.busyPercent,
  if (sample.disks.isEmpty) (kind: _Resource.disk, device: ''): null,
  for (final disk in sample.disks)
    (kind: _Resource.disk, device: disk.name): disk.busyPercent,
};

class _LoadSummary extends StatelessWidget {
  const _LoadSummary({required this.history});
  final List<Map<_Metric, double?>> history;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final saturated = <_Metric>[];
    if (history.length >= _sustainedSamples) {
      final recent = history.skip(history.length - _sustainedSamples);
      for (final metric in history.last.keys) {
        if (recent.every((s) => (s[metric] ?? -1) >= metric.kind.threshold)) {
          saturated.add(metric);
        }
      }
    }
    // A fully loaded CPU already accounts for its busiest core.
    if (saturated.any((m) => m.kind == _Resource.cpu)) {
      saturated.removeWhere((m) => m.kind == _Resource.core);
    }
    final String heading;
    final String detail;
    if (saturated.isNotEmpty) {
      heading = saturated.length == 1
          ? 'Possible bottleneck'
          : 'Possible bottlenecks';
      detail = saturated.map(_explain).join('\n');
    } else if (history.length < _sustainedSamples) {
      heading = 'Checking for sustained load';
      detail = 'Collecting three consecutive readings.';
    } else if (history.last.values.every((v) => v == null)) {
      heading = 'Utilization unavailable';
      detail = 'The latest reading contains no utilization measurements.';
    } else {
      heading = 'No sustained high load detected';
      detail = '';
    }
    final colors = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: saturated.isEmpty
            ? colors.surfaceContainerHigh
            : colors.tertiaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        child: Wrap(
          spacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(heading, style: theme.textTheme.labelLarge),
            if (detail.isNotEmpty)
              Text(detail, style: theme.textTheme.bodySmall),
          ],
        ),
      ),
    );
  }

  String _explain(_Metric metric) {
    final threshold = metric.kind.threshold;
    return switch (metric.kind) {
      _Resource.cpu =>
        'Overall CPU use was at least $threshold% for three readings.',
      _Resource.core =>
        'A CPU core was at least $threshold% busy in each of the last three readings. Work limited to one core may be waiting.',
      _Resource.memory =>
        'Physical memory was at least $threshold% used for three readings, leaving little memory available.',
      _Resource.gpu =>
        '${metric.device} reached at least $threshold% GPU utilization for three readings.',
      _Resource.disk =>
        '${metric.device} was active at least $threshold% of the time for three readings.',
    };
  }
}
