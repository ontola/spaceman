import 'package:flutter/rendering.dart' show RenderSliver;
import 'package:material_ui/material_ui.dart';

import '../performance_recorder.dart';
import '../process_history.dart';
import '../widgets/process_history_chart.dart';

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
  final _expanded = <HistoryMetric>{};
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
        if (window.isEmpty || recorder.failed || recorder.isLoading)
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
                                  : 'Hover to compare readings. Click a row for details.',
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
        final compact = !_expanded.contains(metric);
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
                      onToggleSize: () => setState(() {
                        if (compact) {
                          _expanded.add(metric);
                        } else {
                          _expanded.remove(metric);
                        }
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
