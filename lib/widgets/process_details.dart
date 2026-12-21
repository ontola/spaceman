import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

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

Future<void> showProcessDetails(
  BuildContext context,
  List<ProcessHistoryFrame> frames,
  ProcessTarget target,
) {
  final key = target.key;
  final stats = processUsage(frames, key);
  final readings = processReadings(frames, key);
  return showDialog<void>(
    context: context,
    builder: (context) => _ProcessDetails(
      frames: frames,
      target: target,
      stats: stats,
      readings: readings,
    ),
  );
}

class _ProcessDetails extends StatelessWidget {
  const _ProcessDetails({
    required this.frames,
    required this.target,
    required this.stats,
    required this.readings,
  });

  final List<ProcessHistoryFrame> frames;
  final ProcessTarget target;
  final Map<HistoryMetric, ProcessUsage> stats;
  final Map<HistoryMetric, List<double?>> readings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    String time(DateTime t) => t.toLocal().toString().substring(0, 19);
    final start = time(frames.first.time);
    final end = time(frames.last.time);
    final small = MediaQuery.sizeOf(context).width < 600;
    final path = target.path;
    // Show when the process was active: the series it used, busiest first.
    final shown = [
      for (final m in HistoryMetric.values)
        if (stats[m] case final usage?)
          if ((usage.peak ?? 0) > 0) m,
    ];
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: Text(target.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      content: SizedBox(
        width: 640,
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
              Text(
                '$start  –  ${start.substring(0, 10) == end.substring(0, 10) ? end.substring(11) : end}',
                style: muted,
              ),
              const SizedBox(height: 8),
              if (stats.isEmpty)
                const Text('No measurements in this period.')
              else if (shown.isEmpty)
                const Text('No activity in this period.')
              else
                for (final metric in shown)
                  _MetricHistory(
                    key: ValueKey('process-details-${metric.name}'),
                    metric: metric,
                    usage: stats[metric]!,
                    values: readings[metric]!,
                    frames: frames,
                    small: small,
                  ),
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

class _MetricHistory extends StatelessWidget {
  const _MetricHistory({
    super.key,
    required this.metric,
    required this.usage,
    required this.values,
    required this.frames,
    required this.small,
  });

  final HistoryMetric metric;
  final ProcessUsage usage;
  final List<double?> values;
  final List<ProcessHistoryFrame> frames;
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
    final chart = SizedBox(
      height: 44,
      child: CustomPaint(
        size: Size.infinite,
        painter: _ReadingsPainter(
          frames: frames,
          values: values,
          color: scheme.primary,
          grid: scheme.outlineVariant,
        ),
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
    required this.color,
    required this.grid,
  });

  final List<ProcessHistoryFrame> frames;
  final List<double?> values;
  final Color color, grid;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || frames.isEmpty) return;
    canvas.drawLine(
      Offset(0, size.height - .5),
      Offset(size.width, size.height - .5),
      Paint()..color = grid,
    );
    final peak = values.nonNulls.fold<double>(0, math.max);
    if (peak <= 0) return;
    final first = frames.first.time.millisecondsSinceEpoch;
    final span = frames.last.time.millisecondsSinceEpoch - first;
    double x(int i) => span == 0
        ? size.width / 2
        : (frames[i].time.millisecondsSinceEpoch - first) / span * size.width;
    double y(double v) => size.height - v / peak * (size.height - 2);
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
      values != old.values ||
      color != old.color ||
      grid != old.grid;
}
