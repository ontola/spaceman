import 'dart:convert';
import 'dart:io';

import 'history_chart_data.dart';

const historyRanges = [1, 5, 15, 60, 360, 1440];
const retentionOptions = [15, 60, 360, 1440];

String historyDuration(int minutes) =>
    minutes < 60 ? '$minutes min' : '${minutes ~/ 60} h';

/// What the macOS menu bar icon shows: the logo, or a live graph.
enum MenuBarMetric {
  cpu('CPU'),
  gpu('GPU'),
  memory('Memory'),
  disk('Disk'),
  network('Network'),
  icon('Icon');

  const MenuBarMetric(this.label);
  final String label;
}

/// Small, per-user preferences. Never persist selected PIDs, file paths or
/// a held timestamp here.
class AppPreferences {
  bool tray = false;

  /// Start at login: Windows' Run key, or a macOS login item.
  bool startWithWindows = false;

  /// The first-launch welcome was answered, so it never shows again.
  bool welcomed = false;
  bool globalMonitorShortcut = false;
  bool autoUpdates = true;
  bool crashReports = false;
  MenuBarMetric menuBarMetric = MenuBarMetric.cpu;
  bool rememberView = true;
  int retentionMinutes = 1440;
  int tab = 0;
  int minutes = 5;
  HistoryScope scope = Platform.isAndroid
      ? HistoryScope.system
      : HistoryScope.processes;
  bool byCore = false;
  final expanded = <HistoryMetric>{};
  DateTime? lastCheck;

  /// A version that was downloaded and verified but not installed yet, and
  /// how often SpaceMan started while it waited. The next start installs it.
  String? readyUpdate;
  int readyStarts = 0;
  // Session only. A restarted application is a different process.
  ({HistorySeriesKey key, String name})? following;
  File? _file;
  Future<void> _pending = Future.value();

  Future<void> load(Directory directory) async {
    final file = _file = File('${directory.path}/preferences.json');
    try {
      final json = jsonDecode(await file.readAsString());
      if (json is! Map<String, dynamic>) return;
      tray = json['tray'] == true;
      startWithWindows = json['startWithWindows'] == true;
      welcomed = json['welcomed'] == true;
      globalMonitorShortcut = json['globalMonitorShortcut'] == true;
      autoUpdates = json['autoUpdates'] != false;
      crashReports = json['crashReports'] == true;
      menuBarMetric =
          MenuBarMetric.values
              .where((m) => m.name == json['menuBarMetric'])
              .firstOrNull ??
          menuBarMetric;
      lastCheck = DateTime.tryParse(json['lastCheck'].toString());
      final ready = json['readyUpdate'];
      readyUpdate = ready is String ? ready : null;
      final starts = json['readyStarts'];
      readyStarts = starts is int ? starts : 0;
      rememberView = json['rememberView'] != false;
      final retention = json['retentionMinutes'];
      if (retention is int && retentionOptions.contains(retention)) {
        retentionMinutes = retention;
      }
      if (!rememberView) return;
      final lastTab = json['tab'];
      if (lastTab is int && lastTab >= 0) tab = lastTab;
      final range = json['minutes'];
      if (range is int &&
          historyRanges.contains(range) &&
          range <= retentionMinutes) {
        minutes = range;
      }
      byCore = json['byCore'] == true;
      scope =
          HistoryScope.values
              .where((s) => s.name == json['scope'])
              .firstOrNull ??
          scope;
      final panels = json['expanded'];
      if (panels is List) {
        expanded.addAll(
          HistoryMetric.values.where((m) => panels.contains(m.name)),
        );
      }
    } on FileSystemException {
      // First launch, or the configuration directory isn't available.
    } on FormatException {
      // A damaged preference file should never prevent startup.
    }
  }

  /// Keep consecutive toggles in order, even while the first write is pending.
  Future<void> save() {
    final file = _file;
    if (file == null) return _pending;
    final contents = jsonEncode({
      'tray': tray,
      'startWithWindows': startWithWindows,
      'welcomed': welcomed,
      'globalMonitorShortcut': globalMonitorShortcut,
      'autoUpdates': autoUpdates,
      'crashReports': crashReports,
      'menuBarMetric': menuBarMetric.name,
      'lastCheck': lastCheck?.toUtc().toIso8601String(),
      'readyUpdate': readyUpdate,
      'readyStarts': readyStarts,
      'retentionMinutes': retentionMinutes,
      'rememberView': rememberView,
      if (rememberView) ...{
        'tab': tab,
        'minutes': minutes,
        'scope': scope.name,
        'byCore': byCore,
        'expanded': [for (final metric in expanded) metric.name],
      },
    });
    return _pending = _pending.then((_) async {
      try {
        await file.writeAsString(contents);
      } on FileSystemException {
        // Preferences still apply for this session on a read-only profile.
      }
    });
  }

  Future<void> get pending => _pending;
}
