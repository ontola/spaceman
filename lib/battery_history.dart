import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'batteries.dart';

typedef BatteryPoint = ({int minute, int percent});

class BatteryHistory extends ChangeNotifier {
  final _samples = <int, Map<String, int>>{};
  List<Battery> levels = const [];
  int end = 0;
  int _minutes = 1440;
  int get start => end - _minutes;
  File? _file;
  Timer? _timer;
  bool _disposed = false;
  AppLifecycleListener? _lifecycle;
  bool _reading = false;
  bool _paused = false;
  Future<void> _writing = Future.value();

  set retention(Duration duration) {
    _minutes = duration.inMinutes;
    if (_samples.isEmpty) return;
    _prune();
    notifyListeners();
    unawaited(_save());
  }

  List<BatteryPoint> points(String name) => [
    for (final entry in _samples.entries)
      if (entry.value[name] case final percent?)
        (minute: entry.key, percent: percent),
  ];

  // Give the first few samples room, then widen the axis as history grows.
  int chartStart(String name) {
    final first = _samples.entries
        .where((e) => e.value.containsKey(name))
        .firstOrNull;
    final age = end - (first?.key ?? end);
    for (final span in [15, 60, 180, 360, 720]) {
      if (span >= _minutes) break;
      if (age <= span) return end - span;
    }
    return start;
  }

  static int _minute(DateTime time) => time.millisecondsSinceEpoch ~/ 60000;

  Future<void> startRecording() async {
    if (!Platform.isMacOS && !Platform.isAndroid) return;
    try {
      final cache = await getApplicationCacheDirectory();
      await restore(File('${cache.path}/battery-history.json'), DateTime.now());
    } on Exception {
      // Live readings still work without a cache.
    }
    if (_disposed) return;
    if (Platform.isAndroid) {
      _paused =
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused;
      _lifecycle = AppLifecycleListener(
        onPause: () {
          _paused = true;
          _timer?.cancel();
        },
        onResume: () {
          _paused = false;
          unawaited(_poll());
        },
      );
    }
    await _poll();
  }

  Future<void> _poll() async {
    if (_paused || _reading || _disposed) return;
    _timer?.cancel();
    _reading = true;
    try {
      final readings = await readBatteries();
      if (!_disposed) await record(readings, DateTime.now());
    } finally {
      _reading = false;
      if (!_disposed && !_paused) {
        final delay = 60000 - DateTime.now().millisecondsSinceEpoch % 60000;
        _timer = Timer(Duration(milliseconds: delay), _poll);
      }
    }
  }

  Future<void> restore(File file, DateTime now) async {
    _file = file;
    end = _minute(now);
    if (!await file.exists()) return;
    final data = jsonDecode(await file.readAsString());
    if (data is! List) return;
    for (final row in data) {
      if (row case [int minute, Map<String, dynamic> levels]) {
        if (minute < start || minute > end) continue;
        _samples[minute] = {
          for (final entry in levels.entries)
            if (entry.value case int value when value >= 0 && value <= 100)
              entry.key: value,
        };
      }
    }
  }

  Future<void> record(List<Battery> readings, DateTime time) async {
    end = _minute(time);
    levels = readings;
    _prune();
    _samples[end] = {for (final b in readings) b.name: b.percent};
    notifyListeners();
    await _save();
  }

  void _prune() =>
      _samples.removeWhere((minute, _) => minute < start || minute > end);

  // Serialize writes so shortening retention cannot race the next sample.
  Future<void> _save() => _writing = _writing.then((_) async {
    final file = _file;
    if (file == null) return;
    try {
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(
        jsonEncode([
          for (final entry in _samples.entries) [entry.key, entry.value],
        ]),
      );
      await temp.rename(file.path);
    } on FileSystemException {
      // Retry with the next sample.
    }
  });

  @override
  void dispose() {
    _disposed = true;
    _lifecycle?.dispose();
    _timer?.cancel();
    super.dispose();
  }
}

/// Minutes until the device reaches 0% or 100% at the current rate.
typedef BatteryForecast = ({int minutes, int target});

BatteryForecast? batteryForecast(Battery battery, List<BatteryPoint> points) {
  if (battery.state == ChargeState.idle || points.isEmpty) return null;
  final current = points.last;
  final charging = battery.state == ChargeState.charging;
  if (battery.remainingMinutes case final minutes? when minutes > 0) {
    final target = charging ? 100 : 0;
    if (current.percent == target) return null;
    return (minutes: minutes, target: target);
  }

  // Use only the latest uninterrupted trend. A change in direction can
  // mean the charger was plugged in or removed.
  var first = current;
  for (final point in points.reversed.skip(1)) {
    if (first.minute - point.minute != 1 ||
        current.minute - point.minute > 30) {
      break;
    }
    final step = first.percent - point.percent;
    final change = current.percent - first.percent;
    if (step * change < 0) break;
    first = point;
  }
  final elapsed = current.minute - first.minute;
  final delta = current.percent - first.percent;
  if (elapsed < 5 || delta.abs() < 2) return null;
  if (battery.state != ChargeState.unknown && charging != (delta > 0)) {
    return null;
  }
  final target = delta > 0 ? 100 : 0;
  final minutes = ((target - current.percent) * elapsed / delta).ceil();
  if (minutes <= 0 || minutes > 1440) return null;
  return (minutes: minutes, target: target);
}
