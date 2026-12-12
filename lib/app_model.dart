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
import 'drives.dart';
import 'paths.dart';
import 'performance_recorder.dart';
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
  final preferences = AppPreferences();
  final DesktopIntegration desktop;
  final AppUpdates updates;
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

  File get _lastRootFile => File('$_configDir/last_root.txt');
  File get _viewFile => File('$_configDir/explorer_view.txt');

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

  /// The tab that is shown: Explore, Clean up, Do not touch, Performance, Apps.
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
    if (preferences.tab <= (onAndroid ? appsTab : performanceTab)) {
      tab = preferences.tab;
    }
    performance.retention = Duration(minutes: preferences.retentionMinutes);
    _prepared = true;
  }

  /// Called only by the desktop app entry point, never by widget previews.
  Future<bool> startDesktop() async {
    _exitListener = AppLifecycleListener(
      onExitRequested: () async {
        await preferences.pending;
        if (updates.ready && preferences.autoUpdates) {
          await updates.installOnExit();
        }
        return AppExitResponse.exit;
      },
    );
    final background = await desktop.initialize(
      tray: preferences.tray,
      onOpenPerformance: () => showTab(performanceTab),
    );
    if (background) tab = performanceTab;
    if (preferences.autoUpdates) {
      _scheduleChecks();
      unawaited(_checkIfDue());
    }
    return background;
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
    if (age != null && !age.isNegative && age < const Duration(days: 1)) return;
    await checkUpdates();
  }

  Future<void> checkUpdates() async {
    if (updates.busy || updates.ready) return;
    preferences.lastCheck = DateTime.now();
    unawaited(preferences.save());
    await updates.check(
      download: preferences.autoUpdates && updates.automaticSupported,
    );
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

    try {
      treemap = (await _viewFile.readAsString()).trim() == 'treemap';
    } on FileSystemException {
      // First launch: the list.
    }
    // Opening directly into the monitor should not create a disk spike.
    if (tab == performanceTab && !onAndroid) {
      _deferScan = true;
      notifyListeners();
      return;
    }
    await _openDisk();
  }

  Future<void> _openDisk() async {
    drives = await loadDrives();
    root = await _initialRoot();
    notifyListeners();

    scannedAt = await core.loadCachedScan(root: root);
    if (scannedAt != null) _reloadTree();
    loadingCache = false;
    notifyListeners();
    // With a cache this only revisits changed folders, so it is quick.
    scan();
  }

  /// Still reading the cached scan at startup; there is nothing to say
  /// about the folder yet.
  bool loadingCache = true;

  Future<String> _initialRoot() async {
    try {
      final saved = (await _lastRootFile.readAsString()).trim();
      if (saved.isNotEmpty && Directory(saved).existsSync()) return saved;
    } on FileSystemException {
      // First launch.
    }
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
    if (path == root) return;
    root = path;
    rootNode = null;
    currentId = 0;
    _currentPath = null;
    suggestions = [];
    try {
      await _lastRootFile.parent.create(recursive: true);
      await _lastRootFile.writeAsString(path);
    } on FileSystemException {
      // Not remembering the folder is not worth bothering the user about.
    }
    scannedAt = await core.loadCachedScan(root: path);
    if (scannedAt != null) _reloadTree();
    notifyListeners();
    scan();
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
    if (access == DiskAccess.undecided) return;
    _scanSub?.cancel();
    lastError = null;
    progress = null;
    _scanSub = core
        .scanDir(
          root: root,
          full: full,
          skipPromptingFolders: access == DiskAccess.limited,
        )
        .listen(
          (update) {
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
              }
            }
            notifyListeners();
          },
          onError: (Object e) {
            _scanSub = null;
            lastError = e.toString();
            notifyListeners();
          },
        );
    notifyListeners();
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
  }

  Future<void> refreshSuggestions() async {
    loadingSuggestions = true;
    notifyListeners();
    suggestions = await core.suggestions();
    loadingSuggestions = false;
    notifyListeners();
  }

  /// Selected items by path, shared by Explore and Clean up.
  final Map<String, core.NodeView> selection = {};

  bool isSelected(String path) => selection.containsKey(path);

  void setSelected(core.NodeView node, bool on) {
    on ? selection[node.path] = node : selection.remove(node.path);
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
      node.id != rootNode?.id &&
      node.kind != core.EntryKind.smallFiles &&
      node.protection == core.ProtectionState.none;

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
  }) async {
    final paths = items.map((n) => n.path).toList();
    late core.DeleteReport report;
    await for (final p in core.deletePathsWithProgress(
      paths: paths,
      permanent: permanent,
    )) {
      if (p.report != null) {
        report = p.report!;
      } else {
        onProgress?.call(p);
      }
    }
    _reloadTree();
    for (final p in report.deleted) {
      selection.removeWhere((key, _) => key == p || isInside(key, p));
    }
    notifyListeners();
    return report;
  }

  void protectSelection() {
    for (final node in selectionRoots) {
      core.protectPath(path: node.path);
    }
    selection.clear();
    _protectionChanged();
  }

  List<core.NodeView> children(int id) => core.children(id: id);
  List<core.NodeView> breadcrumbs(int id) => core.breadcrumbs(id: id);

  void open(int id) {
    currentId = id;
    _currentPath = id == 0 ? null : core.breadcrumbs(id: id).lastOrNull?.path;
    notifyListeners();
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
    // A volume root such as `/` or `C:\` already ends in a separator.
    final covers =
        root == home ||
        isInside(home, root) ||
        (root.endsWith('/') || root.endsWith(r'\')) && home.startsWith(root);
    return covers;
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
    _updateTimer?.cancel();
    _exitListener?.dispose();
    updates.dispose();
    performance.dispose();
    _lifecycle?.dispose();
    _scanSub?.cancel();
    super.dispose();
  }
}
