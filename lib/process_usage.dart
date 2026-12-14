import 'dart:math' as math;

import 'history_chart_data.dart';
import 'process_history.dart';

/// Time-weighted readings for a single process lifetime. Missing samples break
/// intervals, so an overnight gap cannot add hours of CPU or network usage.
class ProcessUsage {
  double _sum = 0, _area = 0, _seconds = 0;
  double? _previous;
  int _count = 0;
  double? peak;

  double? get average => _seconds > 0
      ? _area / _seconds
      : _count > 0
      ? _sum / _count
      : null;
  double? get integral => _seconds == 0 ? null : _area;

  void _add(double? value, double seconds) {
    final prior = _previous;
    _previous = value;
    if (value == null) return;
    _count++;
    _sum += value;
    peak = math.max(peak ?? value, value);
    if (prior != null && seconds > 0) {
      _seconds += seconds;
      _area += (prior + value) * .5 * seconds;
    }
  }
}

Map<HistoryMetric, ProcessUsage> processUsage(
  List<ProcessHistoryFrame> frames,
  HistorySeriesKey key,
) {
  final stats = {
    for (final m in HistoryMetric.values)
      if (m != HistoryMetric.diskActive) m: ProcessUsage(),
  };
  DateTime? last;
  for (final frame in frames) {
    final process = frame.processes
        .where((p) => p.pid == key.pid && processKey(p) == key)
        .firstOrNull;
    final seconds = frame.gapBefore || last == null
        ? 0.0
        : frame.time.difference(last).inMicroseconds / 1e6;
    for (final entry in stats.entries) {
      entry.value._add(
        process == null ? null : entry.key.value(process, frame: frame),
        seconds,
      );
    }
    last = frame.time;
  }
  stats.removeWhere((_, usage) => usage.peak == null);
  return stats;
}
