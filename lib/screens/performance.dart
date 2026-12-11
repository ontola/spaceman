import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../format.dart';
import '../src/rust/api/performance.dart';
import '../src/rust/core/performance.dart';

const _interval = Duration(seconds: 2);
const _historyLength = 30;
const _sustainedSamples = 3;

class PerformanceScreen extends StatefulWidget {
  const PerformanceScreen({
    super.key,
    this.openMonitor = createPerformanceMonitor,
  });

  final Future<PerformanceMonitor> Function() openMonitor;

  @override
  State<PerformanceScreen> createState() => _PerformanceScreenState();
}

class _PerformanceScreenState extends State<PerformanceScreen>
    with WidgetsBindingObserver {
  final _history = <Map<_Metric, double?>>[];
  PerformanceSnapshot? _latest;
  PerformanceMonitor? _idleMonitor;
  Timer? _timer;
  int _session = 0;
  bool _active = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || _visible(state)) _start();
  }

  // An unfocused desktop window can still be visible beside another app.
  bool _visible(AppLifecycleState state) =>
      state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_visible(state) && !_active) {
      setState(_start);
    } else if (!_visible(state) && _active) {
      _stop();
    }
  }

  void _start() {
    _active = true;
    _failed = false;
    _latest = null;
    _history.clear();
    unawaited(_poll(++_session));
  }

  void _stop() {
    _active = false;
    _session++;
    _timer?.cancel();
    _idleMonitor?.dispose();
    _idleMonitor = null;
  }

  Future<void> _poll(int session) async {
    // While a native call is in flight, it owns the handle until it returns.
    // Leaving the page can cancel the next tick without invalidating that call.
    var monitor = _idleMonitor;
    _idleMonitor = null;
    try {
      monitor ??= await widget.openMonitor();
      if (session != _session) return;
      final sample = await monitor.sample();
      if (session != _session) return;
      setState(() {
        _latest = sample;
        if (_history.length == _historyLength) _history.removeAt(0);
        _history.add(_percentages(sample));
      });
      _idleMonitor = monitor;
      monitor = null;
      _timer = Timer(_interval, () => _poll(session));
    } catch (_) {
      if (session == _session) setState(() => _failed = true);
    } finally {
      monitor?.dispose();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final latest = _latest;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text('Performance', style: theme.textTheme.headlineSmall),
        const SizedBox(height: 12),
        if (_failed) ...[
          const Text('Couldn’t read system performance.'),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => setState(_start),
              child: const Text('Retry'),
            ),
          ),
        ] else if (latest == null) ...[
          const LinearProgressIndicator(),
          const SizedBox(height: 8),
          const Text('Reading system counters…'),
        ] else ...[
          _LoadSummary(history: _history),
          const SizedBox(height: 20),
          Text('Recent utilization', style: theme.textTheme.titleMedium),
          Text(
            'Up to 30 readings · 2 s apart · 0–100%',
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
                  for (final metric in _history.last.keys)
                    SizedBox(
                      width: width,
                      child: _MetricCard(
                        metric: metric,
                        values: [for (final sample in _history) sample[metric]],
                        disk: metric.kind == _Resource.disk
                            ? latest.disks
                                  .where((d) => d.name == metric.device)
                                  .firstOrNull
                            : null,
                      ),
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
    );
  }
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
  const _MetricCard({required this.metric, required this.values, this.disk});

  final _Metric metric;
  final List<double?> values;
  final DiskLoad? disk;

  String _rate(double? rate) =>
      rate == null ? 'unavailable' : '${formatBytes(rate.round())}/s';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final kind = metric.kind;
    final device = metric.device;
    final String title;
    if (device.isEmpty) {
      title = kind.label;
    } else if (device.toLowerCase().startsWith(kind.label.toLowerCase())) {
      title = device;
    } else {
      title = '${kind.label} · $device';
    }
    final percent = values.last;
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(kind.icon, size: 18, color: colors.primary),
                const SizedBox(width: 8),
                Expanded(child: Text(title, style: theme.textTheme.titleSmall)),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              percent == null ? 'Unavailable' : '${percent.round()}%',
              style: theme.textTheme.titleLarge,
            ),
            Text(kind.measure, style: theme.textTheme.bodySmall),
            const SizedBox(height: 10),
            SizedBox(
              height: 24,
              width: double.infinity,
              child: CustomPaint(
                painter: _HistoryPainter(
                  values,
                  colors.primary,
                  colors.outlineVariant,
                ),
              ),
            ),
            if (disk case final d?) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 16,
                runSpacing: 4,
                children: [
                  Text(
                    'Read ${_rate(d.readBytesPerSecond)}',
                    style: theme.textTheme.bodySmall,
                  ),
                  Text(
                    'Write ${_rate(d.writeBytesPerSecond)}',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _HistoryPainter extends CustomPainter {
  _HistoryPainter(this.values, this.color, this.grid);
  final List<double?> values;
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
      ..strokeWidth = 2;
    Offset? previous;
    for (final (i, value) in values.indexed) {
      if (value == null) {
        previous = null;
        continue;
      }
      final x =
          size.width * (1 - (values.length - 1 - i) / (_historyLength - 1));
      final y = size.height * (1 - value.clamp(0, 100) / 100);
      final point = Offset(x, y);
      if (previous != null) canvas.drawLine(previous, point, paint);
      canvas.drawCircle(point, 1.5, paint);
      previous = point;
    }
  }

  @override
  bool shouldRepaint(_HistoryPainter oldDelegate) =>
      values != oldDelegate.values ||
      color != oldDelegate.color ||
      grid != oldDelegate.grid;
}
