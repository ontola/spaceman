import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';

import '../format.dart';
import '../performance_recorder.dart';
import '../widgets/process_history_chart.dart';
import '../src/rust/core/performance.dart';

const _historyLength = 30;
const _sustainedSamples = 3;

class PerformanceScreen extends StatefulWidget {
  const PerformanceScreen({super.key, required this.recorder});

  final PerformanceRecorder recorder;

  @override
  State<PerformanceScreen> createState() => _PerformanceScreenState();
}

class _PerformanceScreenState extends State<PerformanceScreen> {
  int _minutes = 5;
  final _chartAnchor = GlobalKey();
  int _chartRequest = 0;
  SystemHistoryMetric? _requestedMetric;
  String? _requestedSeries;

  void _openHistory(SystemHistoryMetric metric, [String? series]) {
    setState(() {
      _chartRequest++;
      _requestedMetric = metric;
      _requestedSeries = series;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final anchor = _chartAnchor.currentContext;
      if (anchor != null) {
        Scrollable.ensureVisible(
          anchor,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.recorder,
    builder: (context, _) => _content(context),
  );

  Widget _content(BuildContext context) {
    final recorder = widget.recorder;
    final history = recorder.recent.map(_percentages).toList();
    final theme = Theme.of(context);
    final latest = recorder.recent.lastOrNull;
    final frames = recorder.frames;
    final cutoff = frames.lastOrNull?.time.subtract(
      Duration(minutes: _minutes),
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Performance', style: theme.textTheme.headlineSmall),
          const SizedBox(height: 12),
          if (recorder.failed) ...[
            const Text('Couldn’t read system performance.'),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: recorder.retry,
                child: const Text('Retry'),
              ),
            ),
          ] else if (latest == null) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: 8),
            const Text('Reading system counters…'),
          ] else ...[
            _LoadSummary(history: history),
          ],
          if (cutoff != null) ...[
            const SizedBox(height: 20),
            KeyedSubtree(
              key: _chartAnchor,
              child: ProcessHistoryChart(
                key: ValueKey(_chartRequest),
                initialSystemMetric: _requestedMetric,
                initialSeries: _requestedSeries,
                timeRangeControl: DropdownButton<int>(
                  value: _minutes,
                  isDense: true,
                  hint: const Text('Time range'),
                  items: [
                    for (final m in [1, 5, 15])
                      DropdownMenuItem(value: m, child: Text('Last $m min')),
                  ],
                  onChanged: (m) {
                    if (m != null) setState(() => _minutes = m);
                  },
                ),
                frames: [
                  for (final f in frames)
                    if (!f.time.isBefore(cutoff)) f,
                ],
              ),
            ),
          ],
          if (latest != null) ...[
            const SizedBox(height: 20),
            Text('Recent utilization', style: theme.textTheme.titleMedium),
            Text(
              'Up to 30 readings · 2 s apart',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            LayoutBuilder(
              builder: (context, constraints) {
                const gap = 12.0;
                final columns = constraints.maxWidth >= 900
                    ? 3
                    : constraints.maxWidth >= 530
                    ? 2
                    : 1;
                final width =
                    (constraints.maxWidth - (columns - 1) * gap) / columns;
                return Wrap(
                  spacing: gap,
                  runSpacing: gap,
                  children: [
                    for (final metric in history.last.keys)
                      SizedBox(
                        width: width,
                        child: _utilizationCard(metric, history, latest),
                      ),
                    SizedBox(
                      width: width,
                      child: _networkCard(recorder.recent),
                    ),
                  ],
                );
              },
            ),
            if (latest.topCpuProcesses.isNotEmpty) ...[
              const SizedBox(height: 20),
              _CpuProcesses(processes: latest.topCpuProcesses),
            ],
          ],
        ],
      ),
    );
  }

  Widget _utilizationCard(
    _Metric metric,
    List<Map<_Metric, double?>> history,
    PerformanceSnapshot latest,
  ) {
    final (kind: kind, device: device) = metric;
    final values = [for (final sample in history) sample[metric]];
    final value = values.last;
    final title = device.isEmpty
        ? kind.label
        : device.toLowerCase().startsWith(kind.label.toLowerCase())
        ? device
        : '${kind.label} · $device';
    final (metricType, series) = switch (kind) {
      _Resource.cpu => (SystemHistoryMetric.cpu, 'Overall CPU'),
      _Resource.core => (SystemHistoryMetric.cpu, 'Busiest core'),
      _Resource.memory => (SystemHistoryMetric.memory, 'Physical memory'),
      _Resource.gpu => (
        SystemHistoryMetric.gpu,
        device.isEmpty ? null : device,
      ),
      _Resource.disk => (
        SystemHistoryMetric.diskActive,
        device.isEmpty ? null : device,
      ),
    };
    final disk = kind == _Resource.disk
        ? latest.disks.where((d) => d.name == device).firstOrNull
        : null;
    return _MetricCard(
      title: title,
      icon: kind.icon,
      reading: value == null ? 'Unavailable' : '${value.round()}%',
      measure: kind.measure,
      values: values,
      onTap: () => _openHistory(metricType, series),
      details: disk == null
          ? null
          : Wrap(
              spacing: 8,
              children: [
                TextButton(
                  onPressed: () =>
                      _openHistory(SystemHistoryMetric.diskRead, device),
                  child: Text('Read ${_rate(disk.readBytesPerSecond)}'),
                ),
                TextButton(
                  onPressed: () =>
                      _openHistory(SystemHistoryMetric.diskWrite, device),
                  child: Text('Write ${_rate(disk.writeBytesPerSecond)}'),
                ),
              ],
            ),
    );
  }

  Widget _networkCard(List<PerformanceSnapshot> recent) {
    final latest = recent.last;
    final totals = [
      for (final sample in recent)
        switch ((sample.receiveBytesPerSecond, sample.sendBytesPerSecond)) {
          (final double rx, final double tx) => rx + tx,
          _ => null,
        },
    ];
    return _MetricCard(
      title: 'Network',
      icon: Icons.swap_vert,
      measure: 'Total traffic',
      reading: totals.last == null ? 'Unavailable' : _rate(totals.last),
      values: totals,
      maximum: totals.nonNulls.fold(1.0, math.max),
      onTap: () => _openHistory(SystemHistoryMetric.network),
      details: Wrap(
        spacing: 16,
        children: [
          Text('Received ${_rate(latest.receiveBytesPerSecond)}'),
          Text('Sent ${_rate(latest.sendBytesPerSecond)}'),
        ],
      ),
    );
  }

  String _rate(double? rate) =>
      rate == null ? 'unavailable' : '${formatBytes(rate.round())}/s';
}

enum _Resource {
  cpu('CPU', 'Overall utilization', Icons.memory, 90),
  core('Busiest CPU core', 'Peak core utilization', Icons.speed, 95),
  memory('Memory', 'Physical memory used', Icons.storage_outlined, 90),
  gpu('GPU', 'GPU utilization', Icons.monitor, 90),
  disk('Disk', 'Active time', Icons.album_outlined, 90);

  const _Resource(this.label, this.measure, this.icon, this.threshold);
  final String label;
  final String measure;
  final IconData icon;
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
      detail = 'Keep this view open while you repeat the slow task.';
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
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(heading, style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(detail),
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

class _CpuProcesses extends StatelessWidget {
  const _CpuProcesses({required this.processes});
  final List<CpuProcessLoad> processes;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    TableRow row(
      String name,
      String pid,
      String percent, {
      bool header = false,
    }) {
      final style = header
          ? theme.textTheme.labelMedium
          : theme.textTheme.bodyMedium;
      Widget cell(String value, {bool numeric = false}) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Text(
          value,
          style: style,
          textAlign: numeric ? TextAlign.right : TextAlign.left,
        ),
      );
      return TableRow(
        children: [
          cell(name),
          cell(pid, numeric: true),
          cell(percent, numeric: true),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Top CPU processes', style: theme.textTheme.titleMedium),
        Text(
          'Share of total CPU capacity',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        Table(
          columnWidths: const {
            1: IntrinsicColumnWidth(),
            2: IntrinsicColumnWidth(),
          },
          children: [
            row('Process', 'PID', 'CPU', header: true),
            for (final process in processes.take(5))
              row(
                process.name,
                process.pid.toString(),
                '${process.cpuPercent.toStringAsFixed(1)}%',
              ),
          ],
        ),
      ],
    );
  }
}

class _MetricCard extends StatelessWidget {
  const _MetricCard({
    required this.title,
    required this.icon,
    required this.measure,
    required this.reading,
    required this.values,
    required this.onTap,
    this.maximum = 100,
    this.details,
  });

  final String title;
  final IconData icon;
  final String measure;
  final String reading;
  final List<double?> values;
  final VoidCallback onTap;
  final double maximum;
  final Widget? details;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Card.outlined(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(icon, size: 18, color: colors.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(title, style: theme.textTheme.titleSmall),
                  ),
                  Icon(
                    Icons.chevron_right,
                    size: 16,
                    color: colors.onSurfaceVariant,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(reading, style: theme.textTheme.titleLarge),
              Text(measure, style: theme.textTheme.bodySmall),
              const SizedBox(height: 10),
              SizedBox(
                height: 24,
                width: double.infinity,
                child: CustomPaint(
                  painter: _HistoryPainter(
                    values,
                    maximum,
                    colors.primary,
                    colors.outlineVariant,
                  ),
                ),
              ),
              if (details case final content?) ...[
                const SizedBox(height: 8),
                DefaultTextStyle(
                  style: theme.textTheme.bodySmall!,
                  child: content,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _HistoryPainter extends CustomPainter {
  _HistoryPainter(this.values, this.maximum, this.color, this.grid);
  final List<double?> values;
  final double maximum;
  final Color color;
  final Color grid;

  @override
  void paint(Canvas canvas, Size size) {
    final axis = Paint()..color = grid;
    for (final y in [0.0, size.height / 2, size.height]) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), axis);
    }
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final path = Path();
    final dx = (size.width - 2) / (_historyLength - 1);
    final ys = [
      for (final v in values)
        if (v == null)
          null
        else
          1 + (size.height - 2) * (1 - (v / maximum).clamp(0, 1)),
    ];
    // Monotone cubic tangents pass through each sample and preserve its peaks.
    double tangent(int i) {
      final y = ys[i]!;
      final prev = i > 0 ? ys[i - 1] : null;
      final next = i + 1 < ys.length ? ys[i + 1] : null;
      final rise = y - (prev ?? y);
      final run = (next ?? y) - y;
      if (prev == null) return run;
      if (next == null) return rise;
      if (rise * run <= 0) return 0;
      return 2 * rise * run / (rise + run);
    }

    for (final (i, y) in ys.indexed) {
      if (y == null) continue;
      final x = size.width - 1 - dx * (ys.length - 1 - i);
      final previous = i > 0 ? ys[i - 1] : null;
      if (previous == null) {
        path.moveTo(x, y);
        if (i + 1 == ys.length || ys[i + 1] == null) {
          path.lineTo(math.max(1, x - 2), y);
        }
      } else {
        path.cubicTo(
          x - dx * 2 / 3,
          previous + tangent(i - 1) / 3,
          x - dx / 3,
          y - tangent(i) / 3,
          x,
          y,
        );
      }
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_HistoryPainter oldDelegate) =>
      !listEquals(values, oldDelegate.values) ||
      maximum != oldDelegate.maximum ||
      color != oldDelegate.color ||
      grid != oldDelegate.grid;
}
