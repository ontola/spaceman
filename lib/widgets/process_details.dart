import 'package:material_ui/material_ui.dart';

import '../format.dart';
import '../history_chart_data.dart';
import '../process_history.dart';
import '../process_usage.dart';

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

Future<void> showProcessDetails(
  BuildContext context,
  List<ProcessHistoryFrame> frames,
  HistorySeriesKey key,
  String name,
) {
  final stats = processUsage(frames, key);
  final theme = Theme.of(context);
  final textStyle = theme.textTheme.bodySmall?.copyWith(
    color: theme.colorScheme.onSurfaceVariant,
  );
  String time(DateTime t) => t.toLocal().toString().substring(0, 19);
  final start = time(frames.first.time);
  final end = time(frames.last.time);
  final small = MediaQuery.sizeOf(context).width < 550;
  TableRow row(List<String> cells, {bool heading = false}) {
    return TableRow(
      children: [
        for (final (i, text) in cells.indexed)
          Padding(
            padding: EdgeInsets.fromLTRB(i == 0 ? 0 : 6, 9, 0, 9),
            child: Text(
              text,
              textAlign: i == 0 ? TextAlign.left : TextAlign.right,
              style: heading
                  ? textStyle?.copyWith(color: theme.colorScheme.primary)
                  : (small
                            ? theme.textTheme.bodySmall
                            : theme.textTheme.bodyMedium)
                        ?.copyWith(
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
            ),
          ),
      ],
    );
  }

  return showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: Text(
        '$name · PID ${key.pid}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '$start  –  ${start.substring(0, 10) == end.substring(0, 10) ? end.substring(11) : end}',
                style: textStyle,
              ),
              const SizedBox(height: 8),
              if (stats.isEmpty)
                const Text('No measurements in this period.')
              else
                Table(
                  defaultVerticalAlignment: TableCellVerticalAlignment.middle,
                  columnWidths: {0: FlexColumnWidth(small ? 1.3 : 1.5)},
                  border: TableBorder(
                    horizontalInside: BorderSide(
                      color: theme.dividerColor,
                      width: .5,
                    ),
                  ),
                  children: [
                    row([
                      'Resource',
                      'Average',
                      'Peak',
                      'Total',
                    ], heading: true),
                    for (final e in stats.entries)
                      row([
                        e.key.label,
                        e.key.format(e.value.average),
                        e.key.format(e.value.peak),
                        _total(e.key, e.value),
                      ]),
                  ],
                ),
              const SizedBox(height: 10),
              Text(
                'Estimates cover measured intervals only. CPU total is equivalent time at full system capacity. Older readings are averaged and can hide short peaks.',
                style: textStyle,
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
    ),
  );
}
