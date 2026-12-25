import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'app_preferences.dart';
import 'app_updates.dart';
import 'desktop_integration.dart';
import 'battery_history.dart';
import 'diagnostics.dart';
import 'drives.dart';
import 'format.dart';
import 'paths.dart';
import 'process_history.dart';
import 'performance_recorder.dart';
import 'startup_impact.dart';
import 'platform.dart';
import 'src/rust/api/spaceman.dart' as core;

/// How much of the disk the app may read without macOS permission prompts.
enum DiskAccess {
  /// Full Disk Access (macOS) or All files access (Android) granted, or
  /// another platform.
  full,

  /// The user chose to scan without the folders that need permission.
  limited,

  /// The user is reading how to grant Full Disk Access.
  undecided,
}

/// What part of the space the scan does not see a block in Explore stands
/// for.
enum UnscannedKind {
  /// Unknown: folders the scan skipped or could not read, the system, ...
  unknown,

  /// Android: installed apps and their data, which live outside shared
  /// storage. Sized by Android once SpaceMan has usage access.
  apps,

  /// Android: what is left besides the apps and the user's files.
  system,
}

typedef UnscannedPart = ({UnscannedKind kind, int size});

/// App-wide state. The scanned tree itself lives in Rust; this only keeps
/// track of what the UI is showing and forwards actions to the core.
class AppModel extends ChangeNotifier {
  AppModel({AppUpdates? updates, DesktopIntegration? desktop})
    : updates = updates ?? AppUpdates(),
      desktop = desktop ?? DesktopIntegration();

  final performance = PerformanceRecorder();
  final batteries = BatteryHistory();

  /// What startup items cost at recent logins.
  final startupImpacts = StartupImpacts();
  final preferences = AppPreferences();
  final DesktopIntegration desktop;
  final AppUpdates updates;

  /// Set by the app entry point; tests and previews send nothing.
  Diagnostics? diagnostics;
  Timer? _updateTimer;
  AppLifecycleListener? _exitListener;
  bool _prepared = false;
  bool _deferScan = false;

  late String _configDir;

  String root = '';

  /// The disks the user can pick from, the main one first.
  List<Drive> drives = const [];

  /// The drive [root] is, if it is a whole drive rather than a folder.
  Drive? get rootDrive => drives.where((d) => d.path == root).firstOrNull;

  /// Reads the disks again, e.g. when the user opens the drive menu.
  Future<void> refreshDrives() async {
    drives = await loadDrives();
    notifyListeners();
  }

  core.NodeView? rootNode;

  /// Folder currently opened in the explorer.
  int currentId = 0;

  core.ScanUpdate? progress;
  bool get scanning => _scanSub != null;
  String? lastError;
  int? scannedAt;

  List<core.SuggestionView> suggestions = [];
  bool loadingSuggestions = false;

  List<String> protectedPaths = [];

  DiskAccess access = DiskAccess.full;

  StreamSubscription<core.ScanUpdate>? _scanSub;
  int _scanId = 0;
  int _suggestionRequest = 0;
  Future<void> _savingRoot = Future.value();

  File get _lastRootFile => File('$_configDir/last_root.txt');
  File get _viewFile => File('$_configDir/explorer_view.txt');
  File get _foldersFile => File('$_configDir/folders.json');

  /// Folders (not whole drives) the user scanned, for the sidebar, in the
  /// order they were added, with their size when known.
  final folders = <String, int?>{};
  final _foldersSaved = Stopwatch();
  bool _foldersDirty = false;

  Future<void> _loadFolders() async {
    try {
      final list = jsonDecode(await _foldersFile.readAsString()) as List;
      for (final f in list.cast<Map<String, dynamic>>()) {
        folders[f['path'] as String] = f['size'] as int?;
      }
    } on Object {
      // None yet, or unreadable: start with an empty list.
    }
  }

  /// Sizes change on every scan update, so those are written at most every
  /// few seconds; [now] for additions and removals.
  void _foldersChanged({bool now = false}) {
    _foldersDirty = true;
    if (now ||
        !_foldersSaved.isRunning ||
        _foldersSaved.elapsed > const Duration(seconds: 5)) {
      _writeFolders();
    }
  }

  void _writeFolders() {
    _foldersDirty = false;
    _foldersSaved
      ..reset()
      ..start();
    try {
      _foldersFile.parent.createSync(recursive: true);
      _foldersFile.writeAsStringSync(
        jsonEncode([
          for (final MapEntry(:key, :value) in folders.entries)
            {'path': key, 'size': value},
        ]),
      );
    } on FileSystemException {
      // Not worth bothering the user about.
    }
  }

  /// Takes a folder off the sidebar. Its scan stays cached.
  void removeFolder(String path) {
    if (folders.remove(path) == null) return;
    _foldersChanged(now: true);
    notifyListeners();
  }

  void _addFolder(String path) {
    if (path.isEmpty || folders.containsKey(path)) return;
    if (drives.any((d) => d.path == path)) return;
    folders[path] = null;
    _foldersChanged(now: true);
  }

  /// Sizes of the sidebar's folders that lie in the tree being shown.
  void _measureFolders() {
    final top = rootNode;
    if (top == null || folders.isEmpty) return;
    final sep = Platform.pathSeparator;
    final prefix = root.endsWith(sep) ? root : '$root$sep';
    var changed = false;
    for (final path in folders.keys.toList()) {
      final int? size;
      if (path == root) {
        size = top.size;
      } else if (path.startsWith(prefix)) {
        size = core.nodeAt(path: path)?.size;
      } else {
        continue;
      }
      if (size != null && size != folders[path]) {
        folders[path] = size;
        changed = true;
      }
    }
    if (changed) _foldersChanged();
  }

  /// Explore shows a treemap instead of the list (the default until the
  /// user picks the list).
  bool treemap = true;

  Future<void> setTreemap(bool on) async {
    treemap = on;
    notifyListeners();
    try {
      await _viewFile.writeAsString(on ? 'treemap' : 'list');
    } on FileSystemException {
      // Not remembering the view is not worth bothering the user about.
    }
  }

  /// The tab that is shown: Explore, Clean up, Do not touch, Performance,
  /// then Apps on Android or Startup on desktops.
  int tab = 0;

  void showTab(int i) {
    tab = i;
    preferences.tab = i;
    unawaited(preferences.save());
    if (_deferScan && i != performanceTab) {
      _deferScan = false;
      unawaited(_openDisk());
    }
    notifyListeners();
  }

  static const performanceTab = 3;
  static const appsTab = 4;

  /// Desktops only, where Android has its Apps tab.
  static const startupTab = 4;

  /// Programs that start at login can be listed and switched here.
  static bool get hasStartup =>
      !onAndroid &&
      (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  /// Has SpaceMan start (hidden) at login, so it can measure startup
  /// impact then. Null where that is not possible or already on.
  VoidCallback? get measureAtLogin =>
      !canStartAtLogin || preferences.startWithWindows
      ? null
      : () async {
          await desktop.configure(
            tray: preferences.tray,
            startWithWindows: true,
          );
          preferences.startWithWindows = true;
          await preferences.save();
          notifyListeners();
        };

  /// Tabs about the whole computer rather than the scanned place.
  bool get systemTab =>
      tab == performanceTab || (tab == startupTab && hasStartup);

  /// The open tab, by its label, for feedback.
  String get screenName => switch (tab) {
    0 => 'Explore',
    1 => 'Clean up',
    2 => 'Do not touch',
    performanceTab => 'Performance',
    _ => onAndroid ? 'Apps' : 'Startup',
  };

  /// Android: whether SpaceMan may read app sizes (usage access), unknown
  /// until checked.
  bool? usageAccess;

  /// Android: the sizes of installed apps: from the last time, until read
  /// again.
  AppSizes? apps;
  bool loadingApps = false;
  String? appsError;

  /// Null until [init] knows where settings go.
  File? get _appsFile =>
      _configured ? File('$_configDir/app_sizes.json') : null;
  bool _configured = false;

  /// Reads app sizes from Android, which takes a while with hundreds of
  /// apps. Done at start and whenever SpaceMan comes back to the front
  /// (usage access may have been granted, apps cleared or uninstalled).
  Future<void> loadApps() async {
    if (!onAndroid || loadingApps) return;
    usageAccess = await hasUsageAccess();
    notifyListeners();
    if (usageAccess != true) return;
    loadingApps = true;
    notifyListeners();
    try {
      apps = await appSizes();
      appsError = null;
      try {
        await _appsFile?.writeAsString(jsonEncode(appSizesToJson(apps!)));
      } on FileSystemException {
        // Next start just waits for Android again.
      }
    } on Exception catch (e) {
      appsError = '$e';
    } finally {
      loadingApps = false;
      notifyListeners();
    }
  }

  Future<void> _loadCachedApps() async {
    try {
      apps = appSizesFromJson(
        jsonDecode(await _appsFile!.readAsString()) as Map<String, Object?>,
      );
    } on Object {
      // No earlier result, or an unreadable one: wait for Android.
    }
  }

  AppLifecycleListener? _lifecycle;

  /// Android, or a test that pretends to be (tests default to Android as
  /// the target platform, so only an explicit override counts).
  static bool get onAndroid =>
      Platform.isAndroid ||
      debugDefaultTargetPlatformOverride == TargetPlatform.android;

  /// Load small preferences before the first window is displayed.
  Future<void> prepare() async {
    if (_prepared) return;
    final directory = await getApplicationSupportDirectory();
    _configDir = directory.path;
    await preferences.load(directory);
    if (preferences.tab <=
        (onAndroid ? appsTab : (hasStartup ? startupTab : performanceTab))) {
      tab = preferences.tab;
    }
    performance.retention = Duration(minutes: preferences.retentionMinutes);
    batteries.retention = performance.retention;
    performance.trackCores = preferences.byCore;
    _prepared = true;
  }

  final navigatorKey = GlobalKey<NavigatorState>();

  void openMonitor() {
    // Don't leave Settings or a menu covering the monitor. Keep blocking
    // progress dialogs and their owning screen mounted until work finishes.
    final navigator = navigatorKey.currentState;
    navigator?.popUntil(
      (route) => route is! PopupRoute || !route.barrierDismissible,
    );
    if (navigator?.canPop() ?? false) return;
    if (tab != performanceTab) showTab(performanceTab);
  }

  // Another application may have claimed the saved shortcut since last run.
  bool monitorShortcutActive = false;

  /// Windows, or macOS 13 and later. Known once [startDesktop] ran.
  bool canStartAtLogin = false;

  /// Show the first-launch welcome. Only the app entry point sets it, so
  /// tests and previews never see it.
  bool welcome = false;

  /// Called only by the desktop app entry point, never by widget previews.
  Future<bool> startDesktop({bool openPerformance = false}) async {
    _exitListener = AppLifecycleListener(
      onExitRequested: () async {
        // Stop removing after the file at hand, so nothing is cut off
        // halfway without the user knowing.
        if (deletes.isNotEmpty) {
          final running = deletes.first.done;
          stopDeletes();
          await running.timeout(
            const Duration(seconds: 5),
            onTimeout: () {
              return const core.DeleteReport(deleted: [], freed: 0, failed: []);
            },
          );
        }
        await preferences.pending;
        if (updates.ready && preferences.autoUpdates) {
          await updates.installOnExit();
        }
        return AppExitResponse.exit;
      },
    );
    final background = await desktop.initialize(
      tray: preferences.tray,
      onOpenPerformance: openMonitor,
      onMenuBarMetric: (name) {
        for (final m in MenuBarMetric.values) {
          if (m.name == name) setMenuBarMetric(m);
        }
      },
      onToggleMenuBarMetric: (name) {
        for (final m in MenuBarMetric.graphs) {
          if (m.name == name) toggleMenuBarMetric(m);
        }
      },
    );
    canStartAtLogin = await desktop.canStartAtLogin();
    performance.addListener(updateMenuBar);
    if (background || openPerformance) tab = performanceTab;
    if (preferences.globalMonitorShortcut) {
      monitorShortcutActive = await desktop.setMonitorShortcut(true);
    }
    if (preferences.autoUpdates) {
      _scheduleChecks();
      unawaited(_checkAtStart());
    }
    return background;
  }

  /// Every start checks for a new version and downloads it. One that was
  /// already waiting since an earlier start installs right away, so an app
  /// that lives in the tray and is never quit still gets updated.
  Future<void> _checkAtStart() async {
    final waiting = preferences.readyUpdate;
    if (waiting != null && !updates.isNewer(waiting)) {
      // Installed: nothing waits anymore.
      preferences.readyUpdate = null;
      preferences.readyStarts = 0;
      unawaited(preferences.save());
    }
    await checkUpdates();
    final version = updates.availableVersion;
    if (!updates.ready || version == null) return;
    if (preferences.readyUpdate == version) {
      // Twice is enough: if the installer keeps failing, the banner and its
      // Try again and Download buttons take over.
      if (preferences.readyStarts++ < 2) {
        await preferences.save();
        await updateNow();
        return;
      }
    } else {
      preferences.readyUpdate = version;
      preferences.readyStarts = 0;
    }
    await preferences.save();
  }

  void _scheduleChecks() {
    _updateTimer?.cancel();
    _updateTimer = Timer.periodic(
      const Duration(hours: 1),
      (_) => _checkIfDue(),
    );
  }

  Future<void> _checkIfDue() async {
    final last = preferences.lastCheck;
    final age = last == null ? null : DateTime.now().difference(last);
    if (age != null && !age.isNegative && age < const Duration(hours: 6)) {
      return;
    }
    await checkUpdates();
  }

  /// One click: download the update if needed, then quit and let the
  /// installer open the new version.
  Future<void> updateNow() async {
    // A background download may be under way: wait for it.
    for (var i = 0; updates.busy && i < 600; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (!updates.ready) {
      await updates.check(download: true);
      if (!updates.ready) return;
    }
    if (await updates.installNow()) exitApp();
  }

  @visibleForTesting
  void Function() exitApp = () => exit(0);

  Future<void> checkUpdates() async {
    if (updates.busy || updates.ready) return;
    preferences.lastCheck = DateTime.now();
    unawaited(preferences.save());
    await updates.check(
      download: preferences.autoUpdates && updates.automaticSupported,
    );
  }

  DateTime? _menuBarFrame;
  String? _menuBarShown;

  /// Sends the chosen graphs to the menu bar after each new reading.
  void updateMenuBar({bool force = false}) {
    if (force) _menuBarShown = null;
    final metrics = preferences.tray
        ? preferences.menuBarMetrics
        : const <MenuBarMetric>[];
    final shown = metrics.map((m) => m.name).join(',');
    final last = performance.frames.lastOrNull;
    if (shown == _menuBarShown && last?.time == _menuBarFrame) return;
    _menuBarShown = shown;
    _menuBarFrame = last?.time;
    // About a minute of live readings, since the last gap.
    final frames = <ProcessHistoryFrame>[];
    if (metrics.isNotEmpty) {
      for (final frame in performance.frames.reversed) {
        if (frames.length == menuBarSamples || frame.restored) break;
        frames.add(frame);
        if (frame.gapBefore) break;
      }
    }
    MenuBarReading reading(MenuBarMetric metric) {
      final values = [
        for (final f in frames.reversed) menuBarValue(metric, f) ?? 0,
      ];
      final current = frames.isEmpty ? 0.0 : values.last;
      // Network has no fixed maximum: scale to the busiest moment, at least
      // 1 MB/s, so an idle connection stays a flat line.
      final scale = metric == MenuBarMetric.network
          ? values.fold(1e6, math.max)
          : 100.0;
      return (
        metric: metric.name,
        title: metric.label,
        label: metric == MenuBarMetric.network
            ? '${formatBytes(current.round())}/s'
            : '${current.round()}%',
        history: [for (final v in values) (v / scale * 100).clamp(0, 100)],
        icon: metric.symbol.codePoint,
      );
    }

    unawaited(desktop.setMenuBarStatus([for (final m in metrics) reading(m)]));
  }

  /// The reading of [metric] in [frame]: a percentage, or bytes per second
  /// for the network. The busiest GPU or disk counts.
  static double? menuBarValue(MenuBarMetric metric, ProcessHistoryFrame f) {
    double? busiest(Iterable<double?> values) {
      final known = values.nonNulls;
      return known.isEmpty ? null : known.reduce(math.max);
    }

    return switch (metric) {
      MenuBarMetric.cpu => f.cpuPercent,
      MenuBarMetric.gpu => busiest(f.gpus.map((g) => g.busyPercent)),
      MenuBarMetric.memory => f.memoryPercent,
      MenuBarMetric.disk => busiest(f.disks.map((d) => d.busyPercent)),
      MenuBarMetric.network =>
        f.receiveBytesPerSecond == null && f.sendBytesPerSecond == null
            ? null
            : (f.receiveBytesPerSecond ?? 0) + (f.sendBytesPerSecond ?? 0),
      MenuBarMetric.icon => null,
    };
  }

  static const menuBarSamples = 30;

  /// Shows only [metric], or only the icon.
  void setMenuBarMetric(MenuBarMetric metric) {
    preferences.menuBarMetric = metric;
    _menuBarMetricsChanged();
  }

  /// Adds [metric]'s graph to the menu bar, or takes it away.
  void toggleMenuBarMetric(MenuBarMetric metric) {
    final shown = preferences.menuBarMetrics;
    preferences.menuBarMetrics = [
      for (final m in MenuBarMetric.graphs)
        if ((m == metric) != shown.contains(m)) m,
    ];
    _menuBarMetricsChanged();
  }

  void _menuBarMetricsChanged() {
    unawaited(preferences.save());
    updateMenuBar();
    notifyListeners();
  }

  void setAutoUpdates(bool enabled) {
    preferences.autoUpdates = enabled;
    unawaited(preferences.save());
    if (enabled) {
      _scheduleChecks();
      unawaited(checkUpdates());
    } else {
      _updateTimer?.cancel();
      updates.cancelInstall();
    }
    notifyListeners();
  }

  void setRetention(int minutes) {
    preferences.retentionMinutes = minutes;
    preferences.minutes = math.min(preferences.minutes, minutes);
    performance.retention = Duration(minutes: minutes);
    batteries.retention = performance.retention;
    unawaited(preferences.save());
    notifyListeners();
  }

  /// Loads the cached scan, then refreshes it in the background.
  Future<void> init() async {
    await prepare();
    _configured = true;
    final cacheDir = (await getApplicationCacheDirectory()).path;
    core.configure(configDir: _configDir, cacheDir: cacheDir);
    protectedPaths = core.protectedPaths();
    if (hasStartup) unawaited(startupImpacts.start(_configDir));
    if (onAndroid) {
      await _loadCachedApps();
      _lifecycle = AppLifecycleListener(onResume: loadApps);
      unawaited(loadApps());
    }
    // Without Full Disk Access, start with a scan that never makes macOS
    // prompt; the header offers to grant access. Android without access
    // would only see the app's own files, so explain that first.
    if (await hasDiskAccess()) {
      access = DiskAccess.full;
    } else {
      access = Platform.isAndroid ? DiskAccess.undecided : DiskAccess.limited;
    }

    await _loadFolders();
    try {
      treemap = (await _viewFile.readAsString()).trim() == 'treemap';
    } on FileSystemException {
      // First launch: the list.
    }
    // Opening directly into the monitor should not create a disk spike.
    if (tab == performanceTab && !onAndroid) {
      _deferScan = true;
      // Listing drives is cheap, and the sidebar shows them.
      drives = await loadDrives();
      notifyListeners();
      return;
    }
    await _openDisk();
  }

  Future<void> _openDisk() async {
    final request = _scanId;
    // The cached scan of the last folder does not need the drives, so read
    // both at once: listing drives can take a moment on macOS.
    final listed = loadDrives().then((found) {
      drives = found;
      notifyListeners();
    });
    var path = await _savedRoot();
    if (path == null) {
      await listed;
      path = await _defaultRoot();
    }
    if (request != _scanId) return;
    await _loadRoot(path, drivesListed: listed);
  }

  /// Still reading the cached scan at startup; there is nothing to say
  /// about the folder yet.
  bool loadingCache = true;

  Future<String?> _savedRoot() async {
    try {
      final saved = (await _lastRootFile.readAsString()).trim();
      if (saved.isNotEmpty && Directory(saved).existsSync()) return saved;
    } on FileSystemException {
      // First launch.
    }
    return null;
  }

  Future<String> _defaultRoot() async {
    if (Platform.isAndroid) {
      final storage = await androidStorageRoot();
      if (storage != null) return storage;
    }
    // The whole main disk, so nothing is hidden by default.
    final main = mainDrive(drives);
    if (main != null) return main.path;
    return core.homeDir() ?? (await getApplicationDocumentsDirectory()).path;
  }

  Future<void> setRoot(String path) async {
    if (path == root) {
      // Re-selecting a drive is navigation within the existing scan.
      if (rootDrive != null) {
        if (tab != 0) showTab(0);
        if (currentId != 0) open(0);
      }
      return;
    }
    await _loadRoot(path, remember: true);
  }

  /// [drivesListed] completes once [drives] is known, which the scan's
  /// progress estimate needs.
  Future<void> _loadRoot(
    String path, {
    bool remember = false,
    Future<void>? drivesListed,
  }) async {
    final id = _beginScan();
    root = path;
    _addFolder(path);
    rootNode = null;
    currentId = 0;
    _currentPath = null;
    _backStack.clear();
    _forwardStack.clear();
    scannedAt = null;
    loadingCache = true;
    selection.clear();
    _suggestionRequest++;
    suggestions = [];
    loadingSuggestions = false;
    notifyListeners();

    if (remember) {
      // Rapid drive changes must persist in the order they were requested.
      _savingRoot = _savingRoot.then((_) => _rememberRoot(path));
      await _savingRoot;
      if (id != _scanId) return;
    }
    final at = await core.loadCachedScan(root: path, scanId: id);
    if (id != _scanId) return;
    scannedAt = at;
    loadingCache = false;
    if (at != null) _reloadTree();
    if (drivesListed != null) {
      notifyListeners();
      await drivesListed;
    }
    _startScan(id);
  }

  Future<void> _rememberRoot(String path) async {
    try {
      await _lastRootFile.parent.create(recursive: true);
      await _lastRootFile.writeAsString(path);
    } on FileSystemException {
      // Not remembering the folder is not worth bothering the user about.
    }
  }

  /// Back from the explanation without granting access: keep scanning
  /// without the folders that make macOS ask for permission.
  void chooseLimitedAccess() {
    access = DiskAccess.limited;
    notifyListeners();
  }

  /// Goes back to the explanation, e.g. to grant Full Disk Access after all.
  void showAccessIntro() {
    access = DiskAccess.undecided;
    notifyListeners();
  }

  /// Checks again after the user visited System Settings. Returns whether
  /// access is now granted.
  Future<bool> recheckAccess() async {
    if (access == DiskAccess.full || !await hasDiskAccess()) return false;
    access = DiskAccess.full;
    notifyListeners();
    scan();
    return true;
  }

  /// Scans [root]. Unless [full] is set, unchanged folders come from cache.
  void scan({bool full = false}) {
    if (access == DiskAccess.undecided || root.isEmpty) return;
    loadingCache = false;
    _startScan(_beginScan(), full: full);
  }

  int _beginScan() {
    _scanSub?.cancel();
    _scanSub = null;
    stopping = false;
    if (live) rootNode = null;
    live = false;
    lastError = null;
    progress = null;
    return _scanId = core.beginScan();
  }

  void _startScan(int id, {bool full = false}) {
    if (id != _scanId) return;
    if (access == DiskAccess.undecided) {
      notifyListeners();
      return;
    }
    _scanEstimate = _estimateScan();
    _scanSub = core
        .scanDir(
          root: root,
          scanId: id,
          full: full,
          skipPromptingFolders: access == DiskAccess.limited,
        )
        .listen(
          (update) {
            if (id != _scanId) return;
            progress = update;
            if (update.live) {
              live = true;
              rootNode = core.rootNode();
              _findCurrent();
            }
            if (update.done) {
              live = false;
              _scanSub = null;
              stopping = false;
              if (update.error != null) {
                lastError = update.error;
              } else {
                scannedAt = core.scannedAt();
                _reloadTree();
                // The final sizes, even if one was written just before.
                if (_foldersDirty) _writeFolders();
              }
            }
            notifyListeners();
          },
          onError: (Object e) {
            if (id != _scanId) return;
            _scanSub = null;
            lastError = e.toString();
            notifyListeners();
          },
        );
    notifyListeners();
  }

  /// What the running scan is expected to add up to: the size of the last
  /// scan of this folder, or else the space in use on the drive it is the
  /// root of. Null when there is no sensible guess.
  int? _scanEstimate;

  int? _estimateScan() {
    final previous = live ? null : rootNode?.size;
    if (previous != null && previous > 0) return previous;
    if (rootDrive == null) return null;
    final disk = diskSpace;
    if (disk == null || disk.total <= 0) return null;
    final used = disk.total - disk.free;
    return used > 0 ? used : null;
  }

  /// How far the running scan is, from 0 to 1, measured against
  /// [_scanEstimate]. Stays below 1 until the scan is done, since the
  /// estimate is only a guess. Null when there is nothing to measure against.
  double? get scanFraction {
    final p = progress;
    final estimate = _scanEstimate;
    if (!scanning || p == null || estimate == null) return null;
    return (p.bytes / estimate).clamp(0.0, 0.99);
  }

  /// Set between pressing Stop and the scanner handing over its results.
  bool stopping = false;

  void cancelScan() {
    stopping = true;
    notifyListeners();
    core.cancelScan();
  }

  void _reloadTree() {
    rootNode = core.rootNode();
    _findCurrent();
    refreshSuggestions();
  }

  /// Keeps the user's place if that folder still exists.
  void _findCurrent() {
    final path = _currentPath;
    final id = rootNode == null || path == null
        ? null
        : core.nodeAt(path: path)?.id;
    if (id == null) {
      currentId = 0;
      // Not there yet in a live view: keep looking for it.
      if (!live) _currentPath = null;
    } else {
      currentId = id;
    }
    _measureFolders();
  }

  Future<void> refreshSuggestions() async {
    final request = ++_suggestionRequest;
    loadingSuggestions = true;
    notifyListeners();
    final result = await core.suggestions();
    if (request != _suggestionRequest) return;
    suggestions = result;
    loadingSuggestions = false;
    notifyListeners();
  }

  /// Selected items by path, shared by Explore and Clean up.
  final Map<String, core.NodeView> selection = {};

  bool isSelected(String path) => selection.containsKey(path);

  void setSelected(core.NodeView node, bool on) {
    if (on && root.isNotEmpty && !isInside(node.path, root)) return;
    on ? selection[node.path] = node : selection.remove(node.path);
    notifyListeners();
  }

  /// Ticks or unticks all of [nodes] at once.
  void setSelectedAll(Iterable<core.NodeView> nodes, bool on) {
    for (final node in nodes) {
      if (on && root.isNotEmpty && !isInside(node.path, root)) continue;
      on ? selection[node.path] = node : selection.remove(node.path);
    }
    notifyListeners();
  }

  void clearSelection() {
    selection.clear();
    notifyListeners();
  }

  /// The selection without items inside another selected folder, so
  /// nothing is counted or removed twice.
  List<core.NodeView> get selectionRoots {
    final paths = selection.keys.toList()..sort();
    final roots = <core.NodeView>[];
    String? last;
    for (final p in paths) {
      if (last != null && isInside(p, last)) continue;
      roots.add(selection[p]!);
      last = p;
    }
    return roots;
  }

  int get selectionSize =>
      selectionRoots.fold(0, (sum, node) => sum + node.size);

  /// Whether removing the selection empties the Trash for good.
  bool get selectionEmptiesTrash => emptiesTrash(selectionRoots);

  /// Whether removing [items] empties the Trash for good.
  bool emptiesTrash(Iterable<core.NodeView> items) {
    final paths = {for (final n in items) n.path};
    return suggestions.any(
      (sug) =>
          sug.removal == core.RemovalMode.emptyTrash &&
          paths.contains(sug.node.path),
    );
  }

  /// Whether [node] may be ticked, protected and removed: not while a
  /// first scan runs, not the scan's own folder, nor what is marked do
  /// not touch.
  bool canRemove(core.NodeView node) =>
      !live &&
      (root.isEmpty || isInside(node.path, root)) &&
      node.id != rootNode?.id &&
      node.kind != core.EntryKind.smallFiles &&
      node.protection == core.ProtectionState.none &&
      !isBeingDeleted(node.path);

  /// Removes the selection, reporting progress to [onProgress] as it goes.
  Future<core.DeleteReport> deleteSelection({
    bool permanent = false,
    void Function(core.DeleteProgress)? onProgress,
  }) =>
      deleteItems(selectionRoots, permanent: permanent, onProgress: onProgress);

  /// Removes [items], reporting progress to [onProgress] as it goes.
  Future<core.DeleteReport> deleteItems(
    List<core.NodeView> items, {
    bool permanent = false,
    void Function(core.DeleteProgress)? onProgress,
  }) => queueDelete(items, permanent: permanent, onProgress: onProgress).done;

  /// Removals waiting or running, oldest first. They run one at a time in
  /// the background, so the app stays usable meanwhile.
  final List<DeleteJob> deletes = [];

  /// How far the running removal is. Separate from [notifyListeners] so
  /// progress ten times a second does not rebuild the whole app.
  final ValueNotifier<core.DeleteProgress?> deleteProgress = ValueNotifier(
    null,
  );

  /// Whether the user asked to stop the removals.
  bool stoppingDeletes = false;

  /// Whether [path] is waiting to be removed or being removed.
  bool isBeingDeleted(String path) => deletes.any(
    (job) => job.paths.any((p) => p == path || isInside(path, p)),
  );

  /// Queues removing [items] and returns at once; [DeleteJob.done]
  /// completes with the report.
  DeleteJob queueDelete(
    List<core.NodeView> items, {
    bool permanent = false,
    void Function(core.DeleteProgress)? onProgress,
  }) {
    final job = DeleteJob(
      [for (final n in items) n.path],
      permanent: permanent,
      onProgress: onProgress,
    );
    // Out of the selection while they go, so the user can pick what is next;
    // what fails is ticked again afterwards.
    for (final p in job.paths) {
      selection.removeWhere((key, _) => key == p || isInside(key, p));
    }
    deletes.add(job);
    notifyListeners();
    if (deletes.length == 1) unawaited(_runDeletes());
    return job;
  }

  Future<void> _runDeletes() async {
    while (deletes.isNotEmpty) {
      final job = deletes.first;
      var freed = 0;
      core.DeleteReport? report;
      try {
        await for (final p in core.deletePathsWithProgress(
          paths: job.paths,
          permanent: job.permanent,
        )) {
          if (p.report != null) {
            report = p.report!;
            continue;
          }
          deleteProgress.value = p;
          job.onProgress?.call(p);
          // Let the treemap shrink as items go, not only at the end.
          if (p.freed != freed) {
            freed = p.freed;
            rootNode = core.rootNode();
            _findCurrent();
            notifyListeners();
          }
        }
      } catch (e) {
        report = core.DeleteReport(
          deleted: const [],
          freed: freed,
          failed: [
            for (final p in job.paths) core.FailedDelete(path: p, reason: '$e'),
          ],
        );
      }
      report ??= core.DeleteReport(
        deleted: const [],
        freed: freed,
        failed: const [],
      );
      deletes.remove(job);
      deleteProgress.value = null;
      if (deletes.isEmpty) stoppingDeletes = false;
      // What failed and still exists stays ticked, so it can be retried.
      for (final f in report.failed) {
        final node = core.nodeAt(path: f.path);
        if (node != null) selection[f.path] = node;
      }
      _reloadTree();
      notifyListeners();
      job._done.complete(report);
    }
  }

  /// Stops the running removal after the file at hand and drops the ones
  /// waiting. What is gone by then stays gone.
  void stopDeletes() {
    if (deletes.isEmpty) return;
    stoppingDeletes = true;
    core.cancelDelete();
    for (final job in deletes.skip(1).toList()) {
      deletes.remove(job);
      job.dropped = true;
      job._done.complete(
        const core.DeleteReport(deleted: [], freed: 0, failed: []),
      );
    }
    notifyListeners();
  }

  void protectSelection() {
    for (final node in selectionRoots) {
      core.protectPath(path: node.path);
    }
    selection.clear();
    _protectionChanged();
  }

  /// Children of [id], largest first. Kept until the tree or what is
  /// protected changes: the explorer and treemap ask on every rebuild, and
  /// a scan's progress rebuilds many times a second.
  List<core.NodeView> children(int id) {
    if (!identical(_childrenOf, rootNode) ||
        !identical(_childrenProtected, protectedPaths) ||
        _children.length > 4000) {
      _children.clear();
      _childrenOf = rootNode;
      _childrenProtected = protectedPaths;
    }
    return _children[id] ??= core.children(id: id);
  }

  final _children = <int, List<core.NodeView>>{};
  core.NodeView? _childrenOf;
  List<String>? _childrenProtected;
  List<core.NodeView> breadcrumbs(int id) => core.breadcrumbs(id: id);

  /// Opens folder [id] in the explorer, remembering where the user was so
  /// [back] can return there, however far away that is.
  void open(int id) {
    if (id != currentId) {
      _backStack.add(_currentPath);
      _forwardStack.clear();
    }
    _show(id);
  }

  void _show(int id) {
    currentId = id;
    _currentPath = id == 0 ? null : core.breadcrumbs(id: id).lastOrNull?.path;
    notifyListeners();
  }

  /// Folders opened before (and, after going back, after) the current one,
  /// by path so they survive a rescan; null is the scan root. Like a web
  /// browser: back returns to the previous folder, not its parent.
  final _backStack = <String?>[];
  final _forwardStack = <String?>[];

  /// Folder [back] would open, or null when there is no earlier folder.
  int? get backId => _peek(_backStack)?.$2;

  /// Folder [forward] would open, or null.
  int? get forwardId => _peek(_forwardStack)?.$2;

  /// Index and id of the newest entry of [stack] that still exists and is
  /// not the open folder (folders can be removed in the meantime).
  (int, int)? _peek(List<String?> stack) {
    if (rootNode == null) return null;
    for (var i = stack.length - 1; i >= 0; i--) {
      final path = stack[i];
      final id = path == null ? 0 : core.nodeAt(path: path)?.id;
      if (id != null && id != currentId) return (i, id);
    }
    return null;
  }

  /// Returns to the previously opened folder. False if there is none.
  bool back() => _step(_backStack, _forwardStack);

  /// Undoes a [back]. False if there is nothing to redo.
  bool forward() => _step(_forwardStack, _backStack);

  bool _step(List<String?> from, List<String?> to) {
    final found = _peek(from);
    if (found == null) {
      from.clear();
      return false;
    }
    final (i, id) = found;
    from.removeRange(i, from.length);
    to.add(_currentPath);
    _show(id);
    return true;
  }

  /// Path of the open folder, to find it again in a new tree (ids differ
  /// between the live view of a scan and its result).
  String? _currentPath;

  /// Showing the scan as it runs, not a finished one. Items can not be
  /// removed yet: their folders are not fully known.
  bool live = false;

  void protect(String path) {
    core.protectPath(path: path);
    // Protected items can not be removed, so they can not stay ticked.
    selection.removeWhere((key, _) => key == path || isInside(key, path));
    _protectionChanged();
  }

  void unprotect(String path) {
    core.unprotectPath(path: path);
    _protectionChanged();
  }

  void _protectionChanged() {
    protectedPaths = core.protectedPaths();
    rootNode = core.rootNode();
    notifyListeners();
    refreshSuggestions();
  }

  Future<core.DeleteReport> delete(
    List<String> paths, {
    bool permanent = false,
  }) async {
    final report = await core.deletePaths(paths: paths, permanent: permanent);
    _reloadTree();
    notifyListeners();
    return report;
  }

  core.DiskSpace? get diskSpace =>
      root.isEmpty ? null : core.diskSpace(path: root);

  /// Disk space in use that the scan does not account for: folders it
  /// skipped or could not read, the system, apps, other users, snapshots.
  /// An estimate: what is used on the disk minus what the scan found.
  int get unscanned {
    final disk = diskSpace;
    final scanned = rootNode?.size;
    if (disk == null || scanned == null || disk.total <= 0) return 0;
    return math.max(0, disk.total - disk.free - scanned);
  }

  /// Whether Explore shows [unscanned] as an item of its own at the top of
  /// the scan. Only when the scan covers the home folder (or all of
  /// Android's storage): for a smaller folder most of the disk lies
  /// outside it, and showing that would only crowd out what was asked for.
  /// Not while a first scan grows either: the gap shrinks as it goes.
  bool get showsUnscanned {
    if (live || rootNode == null) return false;
    // Small gaps are rounding and metadata, not worth a tile.
    if (unscanned < unscannedThreshold) return false;
    if (onAndroid) return true;
    final home = core.homeDir();
    if (home == null) return false;
    return root == home || isInside(home, root);
  }

  static const unscannedThreshold = 1024 * 1024 * 1024;

  /// The blocks Explore shows for [unscanned]. On Android: the apps (sized
  /// by Android once it lets us) and what is left. Elsewhere: one block.
  List<UnscannedPart> get unscannedParts {
    if (!showsUnscanned) return const [];
    final gap = unscanned;
    // Apps live on internal storage, not on an SD card.
    if (!onAndroid || rootDrive?.main == false) {
      return [(kind: UnscannedKind.unknown, size: gap)];
    }
    final known = apps;
    if (known == null || usageAccess == false) {
      return [(kind: UnscannedKind.apps, size: gap)];
    }
    final appsTotal = known.apps.fold<int>(0, (s, a) => s + a.total);
    final rest = gap - appsTotal;
    return [
      (kind: UnscannedKind.apps, size: math.min(appsTotal, gap)),
      if (rest >= unscannedThreshold) (kind: UnscannedKind.system, size: rest),
    ];
  }

  @override
  void dispose() {
    _scanId = -1;
    _suggestionRequest++;
    _updateTimer?.cancel();
    if (_foldersDirty) _writeFolders();
    _exitListener?.dispose();
    updates.dispose();
    batteries.dispose();
    performance.dispose();
    _lifecycle?.dispose();
    _scanSub?.cancel();
    deleteProgress.dispose();
    super.dispose();
  }
}

/// One removal the user confirmed, waiting or running in the background.
class DeleteJob {
  DeleteJob(this.paths, {required this.permanent, this.onProgress});

  final List<String> paths;
  final bool permanent;
  final void Function(core.DeleteProgress)? onProgress;

  /// Dropped by [AppModel.stopDeletes] before it started.
  bool dropped = false;

  final Completer<core.DeleteReport> _done = Completer();

  /// Completes with the report once the removal is over.
  Future<core.DeleteReport> get done => _done.future;
}
