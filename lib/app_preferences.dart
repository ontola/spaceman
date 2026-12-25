import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart' show IconData, Icons;

import 'history_chart_data.dart';

const historyRanges = [1, 5, 15, 60, 360, 1440];
const retentionOptions = [15, 60, 360, 1440];

String historyDuration(int minutes) =>
    minutes < 60 ? '$minutes min' : '${minutes ~/ 60} h';

/// What the menu bar or tray icon shows: the logo, or live graphs.
enum MenuBarMetric {
  cpu('CPU', Icons.memory),
  gpu('GPU', Icons.monitor_outlined),
  memory('Memory', Icons.storage_outlined),
  disk('Disk', Icons.save_outlined),
  network('Network', Icons.swap_vert),
  icon('Icon', Icons.speed);

  const MenuBarMetric(this.label, this.symbol);
  final String label;

  /// The icon SpaceMan uses for this reading, also beside its graph in the
  /// macOS menu bar.
  final IconData symbol;

  /// The readings that draw a graph, in menu bar order.
  static final graphs = values.where((m) => m != icon).toList();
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

  /// The graphs in the menu bar, in [MenuBarMetric.graphs] order. Empty
  /// shows only the icon. The Windows tray has room for the first only.
  List<MenuBarMetric> menuBarMetrics = [
    MenuBarMetric.cpu,
    MenuBarMetric.memory,
  ];

  /// What the Windows tray shows, and what one choice replaces the list with.
  MenuBarMetric get menuBarMetric =>
      menuBarMetrics.firstOrNull ?? MenuBarMetric.icon;
  set menuBarMetric(MenuBarMetric metric) =>
      menuBarMetrics = [if (metric != MenuBarMetric.icon) metric];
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
      final graphs = json['menuBarMetrics'];
      if (graphs is List) {
        menuBarMetrics = [
          for (final m in MenuBarMetric.graphs)
            if (graphs.contains(m.name)) m,
        ];
      } else if (json.containsKey('menuBarMetric')) {
        // Saved before the menu bar could show several graphs.
        menuBarMetric =
            MenuBarMetric.values
                .where((m) => m.name == json['menuBarMetric'])
                .firstOrNull ??
            menuBarMetric;
      }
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
      'menuBarMetrics': [for (final m in menuBarMetrics) m.name],
      // Read by versions that show one graph.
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
