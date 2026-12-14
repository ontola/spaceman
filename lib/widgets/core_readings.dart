import 'package:material_ui/material_ui.dart';

import '../history_chart_data.dart';
import '../process_history.dart';
import '../src/rust/core/performance.dart';
import 'core_heatmap.dart';

class CoreContributor {
  CoreContributor(this.name);

  final String name;
  final List<ProcessResourceLoad> processes = [];
  double percent = 0;
}

/// The selected logical CPU, or a separately labelled machine-wide list
/// when the scheduler refused access. Never infer placement from CPU totals.
class CoreBreakdown {
  CoreBreakdown(this.frame, this.core, {required this.groupApps}) {
    final groups = <Object, CoreContributor>{};
    for (final p in frame.processes) {
      if (core == null ? p.cpuPercent == null : p.coreUsage == null) continue;
      measured = true;
      final percent = share(p);
      if (percent <= 0) continue;
      final key = groupApps ? p.appId : processKey(p);
      final item = groups.putIfAbsent(
        key,
        () => CoreContributor(groupApps ? p.name : '${p.name} · ${p.pid}'),
      );
      item.processes.add(p);
      item.percent += percent;
    }
    contributors = groups.values.toList()
      ..sort((a, b) => b.percent.compareTo(a.percent));
    for (final entry in contributors) {
      entry.processes.sort((a, b) => share(b).compareTo(share(a)));
    }
  }

  final ProcessHistoryFrame frame;
  final int? core;
  final bool groupApps;
  bool measured = false;
  late final List<CoreContributor> contributors;

  double share(ProcessResourceLoad p) {
    if (core == null) return HistoryMetric.cpu.value(p, frame: frame) ?? 0;
    for (final v in p.coreUsage ?? const <CoreUsage>[]) {
      if (v.core == core && v.percent.isFinite) return v.percent.clamp(0, 100);
    }
    return 0;
  }

  String get emptyMessage {
    if (core == null) return 'No process time recorded.';
    return measured
        ? 'No process time recorded on this CPU.'
        : 'No per-process data for this reading.';
  }
}

/// Keep the full set of CPU readings visible without extending a normal
/// 24-core graph by a screenful of legend rows.
class CoreReadings extends StatelessWidget {
  const CoreReadings({
    super.key,
    required this.chart,
    required this.index,
    required this.active,
    required this.compact,
    required this.onInspect,
  });

  final HistoryChartData chart;
  final int? index;
  final int? active;
  final bool compact;
  final ValueChanged<int>? onInspect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final order = chart.legendOrder;
    if (order.isEmpty || index == null) return const SizedBox.shrink();
    final values = chart.rows[index!];
    final dense = compact && order.length > 6;
    final textStyle = theme.textTheme.labelSmall?.copyWith(
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return LayoutBuilder(
      builder: (context, box) {
        final target = MediaQuery.textScalerOf(context).scale(dense ? 78 : 112);
        final columns = (box.maxWidth / target).floor().clamp(1, dense ? 4 : 3);
        final width = (box.maxWidth - 6 * (columns - 1)) / columns;
        return Wrap(
          spacing: 6,
          runSpacing: compact ? 1 : 4,
          children: [
            for (final core in order)
              SizedBox(
                width: width,
                child: Material(
                  color: active == core
                      ? theme.colorScheme.secondaryContainer
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(4),
                  child: InkWell(
                    key: ValueKey('core-reading-$core'),
                    onTap: onInspect == null || values[core] == null
                        ? null
                        : () => onInspect!(core),
                    borderRadius: BorderRadius.circular(4),
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 3,
                        vertical: compact ? 1 : 3,
                      ),
                      child: Row(
                        children: [
                          if (!dense) ...[
                            Container(
                              width: 7,
                              height: 7,
                              color: values[core] == null
                                  ? theme.colorScheme.outlineVariant
                                  : CoreHeatmapPainter.colorFor(
                                      theme.colorScheme,
                                      values[core]!,
                                    ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          Expanded(
                            child: Text(
                              dense ? '#$core' : chart.label(core),
                              semanticsLabel: chart.label(core),
                              style: textStyle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Text(
                            chart.format(values[core]),
                            style: textStyle?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
