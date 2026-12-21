import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';

import '../app_preferences.dart' show historyDuration;

import '../format.dart';
import '../history_chart_data.dart';
import '../process_history.dart';
import '../process_usage.dart';
import 'process_actions.dart';

String _total(HistoryMetric metric, ProcessUsage usage) {
  final integral = usage.integral;
  if (integral == null) return '—';
  if (metric == HistoryMetric.cpu) {
    return '${(integral / 100).toStringAsFixed(1)} s';
  }
  if (metric.isNetwork ||
      metric == HistoryMetric.diskRead ||
      metric == HistoryMetric.diskWrite) {
    return formatBytes(integral.round());
  }
  return '—';
}

/// Every reading of one process instance in [frames], by metric.
Map<HistoryMetric, List<double?>> processReadings(
  List<ProcessHistoryFrame> frames,
  HistorySeriesKey key,
) {
  final readings = {
    for (final m in HistoryMetric.values)
      if (m != HistoryMetric.diskActive) m: <double?>[],
  };
  for (final frame in frames) {
    final process = frame.processes
        .where((p) => p.pid == key.pid && processKey(p) == key)
        .firstOrNull;
    for (final MapEntry(key: metric, value: values) in readings.entries) {
      values.add(process == null ? null : metric.value(process, frame: frame));
    }
  }
  return readings;
}

/// The recording behind the Performance screen, so that the details can
/// choose their period with the same setting as the charts.
class ProcessDetailsSource {
  const ProcessDetailsSource({
    required this.frames,
    required this.updates,
    required this.minutes,
    required this.ranges,
    required this.onRange,
    required this.end,
  });

  /// Every recorded sample.
  final List<ProcessHistoryFrame> Function() frames;
  final Listenable updates;
  final int Function() minutes;
  final List<int> Function() ranges;
  final void Function(int minutes) onRange;

  /// The end of an earlier period, or null for live readings.
  final DateTime? Function() end;
}

Future<void> showProcessDetails(
  BuildContext context,
  List<ProcessHistoryFrame> frames,
  ProcessTarget target, {
  ProcessDetailsSource? source,
}) {
  return showDialog<void>(
    context: context,
    builder: (context) =>
        _ProcessDetails(frames: frames, target: target, source: source),
  );
}

class _ProcessDetails extends StatefulWidget {
  const _ProcessDetails({
    required this.frames,
    required this.target,
    this.source,
  });

  final List<ProcessHistoryFrame> frames;
  final ProcessTarget target;
  final ProcessDetailsSource? source;

  @override
  State<_ProcessDetails> createState() => _ProcessDetailsState();
}

class _ProcessDetailsState extends State<_ProcessDetails> {
  late int? _minutes = widget.source?.minutes();

  /// The samples in the chosen period, and the interval it covers.
  (List<ProcessHistoryFrame>, DateTime, DateTime)? _window() {
    final source = widget.source;
    if (source == null) {
      final frames = widget.frames;
      if (frames.isEmpty) return null;
      return (frames, frames.first.time, frames.last.time);
    }
    final all = source.frames();
    final end = source.end() ?? all.lastOrNull?.time;
    if (end == null || all.isEmpty) return null;
    final from = end.subtract(Duration(minutes: _minutes!));
    final frames = [
      for (final f in all)
        if (!f.time.isBefore(from) && !f.time.isAfter(end)) f,
    ];
    if (frames.isEmpty) return null;
    final start = from.isBefore(all.first.time) ? all.first.time : from;
    return (frames, start, end);
  }

  void _range(int minutes) {
    if (minutes == _minutes) return;
    setState(() => _minutes = minutes);
    widget.source?.onRange(minutes);
  }

  @override
  Widget build(BuildContext context) {
    final updates = widget.source?.updates;
    if (updates == null) return _dialog(context);
    return ListenableBuilder(
      listenable: updates,
      builder: (context, _) => _dialog(context),
    );
  }

  Widget _dialog(BuildContext context) {
    final target = widget.target;
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final window = _window();
    final small = MediaQuery.sizeOf(context).width < 600;
    final path = target.path;
    final source = widget.source;
    String time(DateTime t) => t.toLocal().toString().substring(0, 19);
    final children = <Widget>[];
    if (window == null) {
      children.add(const Text('No measurements in this period.'));
    } else {
      final (frames, from, to) = window;
      final stats = processUsage(frames, target.key);
      final readings = processReadings(frames, target.key);
      final start = time(from), end = time(to);
      children.add(
        Text(
          '$start  –  ${start.substring(0, 10) == end.substring(0, 10) ? end.substring(11) : end}',
          style: muted,
        ),
      );
      children.add(const SizedBox(height: 8));
      // Show when the process was active: every resource it used.
      final shown = [
        for (final m in HistoryMetric.values)
          if (stats[m] case final usage?)
            if ((usage.peak ?? 0) > 0) m,
      ];
      if (stats.isEmpty) {
        children.add(const Text('No measurements in this period.'));
      } else if (shown.isEmpty) {
        children.add(const Text('No activity in this period.'));
      } else {
        for (final metric in shown) {
          children.add(
            _MetricHistory(
              key: ValueKey('process-details-${metric.name}'),
              metric: metric,
              usage: stats[metric]!,
              values: readings[metric]!,
              frames: frames,
              from: from,
              to: to,
              small: small,
            ),
          );
        }
      }
    }
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: Text(target.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      content: SizedBox(
        width: 680,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (target.hasPath)
                SelectableText(path!, style: muted)
              else
                Text('File path unavailable', style: muted),
              if (target.historicalOnly)
                Text(
                  'Historical sample only · the process is no longer running',
                  style: theme.textTheme.labelSmall,
                ),
              const SizedBox(height: 12),
              ProcessActionBar(
                target: target,
                onFollowed: () => Navigator.pop(context),
              ),
              const SizedBox(height: 16),
              if (source != null && _minutes != null) ...[
                Align(
                  alignment: Alignment.centerLeft,
                  child: SegmentedButton<int>(
                    key: const ValueKey('process-details-range'),
                    showSelectedIcon: false,
                    style: SegmentedButton.styleFrom(
                      visualDensity: const VisualDensity(
                        horizontal: -3,
                        vertical: -3,
                      ),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      textStyle: theme.textTheme.labelMedium,
                    ),
                    segments: [
                      for (final m in source.ranges())
                        ButtonSegment(
                          value: m,
                          label: Text(historyDuration(m)),
                        ),
                    ],
                    selected: {
                      if (source.ranges().contains(_minutes)) _minutes!,
                    },
                    emptySelectionAllowed: true,
                    onSelectionChanged: (chosen) {
                      if (chosen.isNotEmpty) _range(chosen.single);
                    },
                  ),
                ),
                const SizedBox(height: 10),
              ],
              ...children,
              const SizedBox(height: 10),
              Text(
                'Estimates cover measured intervals only. CPU total is equivalent time at full system capacity. Older readings are averaged and can hide short peaks.',
                style: muted,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

/// Percentages use their full range. Amounts use a round ceiling from zero,
/// shown beside the chart, so a small reading looks small.
double _ceiling(HistoryMetric metric, double peak) {
  if (metric.isPercentage()) return 100;
  if (peak <= 0) return 1;
  final power = math.pow(10, (math.log(peak) / math.ln10).floor()).toDouble();
  return [1, 2, 5, 10].firstWhere((n) => n * power >= peak) * power;
}

class _MetricHistory extends StatelessWidget {
  const _MetricHistory({
    super.key,
    required this.metric,
    required this.usage,
    required this.values,
    required this.frames,
    required this.from,
    required this.to,
    required this.small,
  });

  final HistoryMetric metric;
  final ProcessUsage usage;
  final List<double?> values;
  final List<ProcessHistoryFrame> frames;
  final DateTime from, to;
  final bool small;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final figures = theme.textTheme.bodySmall?.copyWith(
      fontFeatures: const [FontFeature.tabularFigures()],
      color: scheme.onSurfaceVariant,
    );
    final total = _total(metric, usage);
    final summary = Text.rich(
      TextSpan(
        children: [
          TextSpan(text: 'Avg ${metric.format(usage.average)}'),
          TextSpan(text: '  ·  Peak ${metric.format(usage.peak)}'),
          if (total != '—') TextSpan(text: '  ·  Total $total'),
        ],
      ),
      style: figures,
    );
    final ceiling = _ceiling(metric, usage.peak ?? 0);
    final chart = SizedBox(
      height: 56,
      child: Stack(
        children: [
          Positioned.fill(
            child: CustomPaint(
              painter: _ReadingsPainter(
                frames: frames,
                values: values,
                ceiling: ceiling,
                from: from,
                to: to,
                color: scheme.primary,
                grid: scheme.outlineVariant,
              ),
            ),
          ),
          Positioned(
            top: 0,
            right: 2,
            child: Text(
              metric.format(ceiling),
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: small
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(metric.label, style: theme.textTheme.titleSmall),
                summary,
                const SizedBox(height: 4),
                chart,
              ],
            )
          : Row(
              children: [
                SizedBox(
                  width: 190,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(metric.label, style: theme.textTheme.titleSmall),
                      const SizedBox(height: 2),
                      summary,
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(child: chart),
              ],
            ),
    );
  }
}

/// A process's readings over the period. Breaks where it wasn't measured.
class _ReadingsPainter extends CustomPainter {
  _ReadingsPainter({
    required this.frames,
    required this.values,
    required this.ceiling,
    required this.from,
    required this.to,
    required this.color,
    required this.grid,
  });

  final List<ProcessHistoryFrame> frames;
  final List<double?> values;
  final double ceiling;
  final DateTime from, to;
  final Color color, grid;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || frames.isEmpty) return;
    final lines = Paint()..color = grid;
    for (final y in [.5, size.height / 2, size.height - .5]) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), lines);
    }
    final first = from.millisecondsSinceEpoch;
    final span = to.millisecondsSinceEpoch - first;
    double x(int i) => span == 0
        ? size.width / 2
        : (frames[i].time.millisecondsSinceEpoch - first) / span * size.width;
    double y(double v) =>
        size.height - (v / ceiling).clamp(0.0, 1.0) * (size.height - 1);
    final area = Path();
    final line = Path();
    var i = 0;
    while (i < frames.length) {
      if (values[i] == null) {
        i++;
        continue;
      }
      final from = i;
      line.moveTo(x(i), y(values[i]!));
      while (i + 1 < frames.length &&
          values[i + 1] != null &&
          !frames[i + 1].gapBefore) {
        i++;
        line.lineTo(x(i), y(values[i]!));
      }
      if (i == from) {
        // A single reading.
        area.addRect(
          Rect.fromLTRB(x(i) - 1, y(values[i]!), x(i) + 1, size.height),
        );
      } else {
        area.moveTo(x(from), size.height);
        for (var j = from; j <= i; j++) {
          area.lineTo(x(j), y(values[j]!));
        }
        area.lineTo(x(i), size.height);
        area.close();
      }
      i++;
    }
    canvas.drawPath(area, Paint()..color = color.withValues(alpha: .25));
    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(_ReadingsPainter old) =>
      frames != old.frames ||
      !listEquals(values, old.values) ||
      ceiling != old.ceiling ||
      from != old.from ||
      to != old.to ||
      color != old.color ||
      grid != old.grid;
}
