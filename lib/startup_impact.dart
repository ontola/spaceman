import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'src/rust/api/startup.dart' as core;
import 'src/rust/core/startup.dart';

/// How much a startup item slows down logging in, from what it used in
/// the first minutes of recent logins. The thresholds are Task Manager's.
enum StartupImpact {
  high('High'),
  medium('Medium'),
  low('Low');

  const StartupImpact(this.short);

  /// High, Medium or Low, for a column titled Impact.
  final String short;
  String get label => '$short impact';

  static StartupImpact of({required int cpuMs, required int ioBytes}) {
    if (cpuMs > 1000 || ioBytes > 3 * 1000 * 1000) return high;
    if (cpuMs > 300 || ioBytes > 300 * 1000) return medium;
    return low;
  }
}

/// One item at one login.
typedef ImpactReading = ({int cpuMs, int ioBytes, int startedAfter});

/// One login that SpaceMan measured.
class ImpactRecording {
  ImpactRecording({
    required this.loginAt,
    required this.windowSecs,
    required this.items,
  });

  final int loginAt;
  final int windowSecs;
  final Map<String, ImpactReading> items;

  Map<String, Object> toJson() => {
    'loginAt': loginAt,
    'windowSecs': windowSecs,
    'items': {
      for (final MapEntry(:key, :value) in items.entries)
        key: [value.cpuMs, value.ioBytes, value.startedAfter],
    },
  };

  static ImpactRecording fromJson(Map<String, Object?> json) => ImpactRecording(
    loginAt: json['loginAt'] as int,
    windowSecs: json['windowSecs'] as int,
    items: {
      for (final MapEntry(:key, :value)
          in (json['items'] as Map<String, Object?>).entries)
        key: (
          cpuMs: (value as List)[0] as int,
          ioBytes: value[1] as int,
          startedAfter: value[2] as int,
        ),
    },
  );
}

/// What an item did at recent logins, summed up.
class ItemStartupCost {
  ItemStartupCost(this.readings, this.logins);

  /// Its readings, newest first; logins where it did not start are left out.
  final List<ImpactReading> readings;

  /// How many measured logins there were.
  final int logins;

  int _median(int Function(ImpactReading) f) {
    final values = readings.map(f).toList()..sort();
    return values[values.length ~/ 2];
  }

  int get cpuMs => _median((r) => r.cpuMs);
  int get ioBytes => _median((r) => r.ioBytes);
  int get startedAfter => _median((r) => r.startedAfter);
  StartupImpact get impact => StartupImpact.of(cpuMs: cpuMs, ioBytes: ioBytes);
}

/// Measures startup cost a couple of minutes after each login that SpaceMan
/// is running for, and keeps the last few logins.
class StartupImpacts extends ChangeNotifier {
  StartupImpacts({
    this.measureAfter = const Duration(minutes: 2),
    Future<int> Function()? loginAt,
    Future<LoginImpact> Function()? measure,
    DateTime Function()? now,
  }) : _loginAt = loginAt ?? core.startupLoginAt,
       _measure = measure ?? core.startupLoginImpact,
       _now = now ?? DateTime.now;

  /// How long after the login it measures: long enough for apps to settle.
  final Duration measureAfter;
  final Future<int> Function() _loginAt;
  final Future<LoginImpact> Function() _measure;
  final DateTime Function() _now;

  /// Logins later than this after the session started are too late to say
  /// what was startup and what was use.
  static const lateness = Duration(minutes: 10);
  static const kept = 5;

  File? _file;
  Timer? _timer;
  List<ImpactRecording> recordings = [];

  /// When a measurement of this login is coming, if one is.
  DateTime? pendingAt;

  Future<void> start(String configDir) async {
    _file = File('$configDir/startup_impact.json');
    try {
      final json = jsonDecode(await _file!.readAsString()) as List<Object?>;
      recordings = [
        for (final r in json)
          ImpactRecording.fromJson(r as Map<String, Object?>),
      ];
    } on Object {
      recordings = [];
    }
    notifyListeners();
    final int login;
    try {
      login = await _loginAt();
    } on Object {
      return;
    }
    if (recordings.any((r) => (r.loginAt - login).abs() < 30)) return;
    final loginTime = DateTime.fromMillisecondsSinceEpoch(login * 1000);
    final since = _now().difference(loginTime);
    if (since.isNegative || since > lateness) return;
    final wait = measureAfter - since;
    pendingAt = _now().add(wait.isNegative ? Duration.zero : wait);
    notifyListeners();
    _timer = Timer(wait.isNegative ? Duration.zero : wait, measureNow);
  }

  Future<void> measureNow() async {
    pendingAt = null;
    final LoginImpact impact;
    try {
      impact = await _measure();
    } on Object {
      notifyListeners();
      return;
    }
    recordings = [
      ImpactRecording(
        loginAt: impact.loginAt,
        windowSecs: impact.windowSecs,
        items: {
          for (final i in impact.items)
            i.id: (
              cpuMs: i.cpuMs.toInt(),
              ioBytes: i.ioBytes.toInt(),
              startedAfter: i.startedAfterSecs,
            ),
        },
      ),
      ...recordings.where((r) => (r.loginAt - impact.loginAt).abs() >= 30),
    ].take(kept).toList();
    notifyListeners();
    try {
      await _file?.writeAsString(
        jsonEncode([for (final r in recordings) r.toJson()]),
      );
    } on FileSystemException {
      // Measured again at the next login.
    }
  }

  /// What [id] cost at recent logins, or null when it never started at one.
  ItemStartupCost? costOf(String id) {
    final readings = [for (final r in recordings) ?r.items[id]];
    return readings.isEmpty
        ? null
        : ItemStartupCost(readings, recordings.length);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
