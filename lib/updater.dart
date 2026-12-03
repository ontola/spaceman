import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

/// What the newest release is. Tagged releases publish it next to the
/// downloads; "latest" skips prereleases such as the dev build. Set
/// SPACEMAN_UPDATE_FEED to another URL or a local file to test updates.
const defaultUpdateFeed =
    'https://github.com/ontola/spaceman/releases/latest/download/SpaceMan-update.json';

/// On macOS only an app signed by this Apple team may replace SpaceMan.
const appleTeamId = 'Q9WPWRTU7G';
const _bundleId = 'io.ontola.spaceman';

const _channel = MethodChannel('spaceman/update');

/// One download in the feed.
class UpdateAsset {
  UpdateAsset({required this.url, required this.sha256, this.size});

  UpdateAsset.fromJson(Map<String, Object?> j)
    : url = j['url']! as String,
      sha256 = (j['sha256']! as String).toLowerCase(),
      size = j['size'] as int?;

  final String url;
  final String sha256;
  final int? size;
}

/// The newest release, as the feed describes it.
class UpdateInfo {
  UpdateInfo({
    required this.version,
    required this.notesUrl,
    required this.assets,
  });

  UpdateInfo.fromJson(Map<String, Object?> j)
    : version = j['version']! as String,
      notesUrl =
          j['notes'] as String? ??
          'https://github.com/ontola/spaceman/releases/latest',
      assets = {
        for (final MapEntry(:key, :value)
            in (j['assets'] as Map<String, Object?>? ?? const {}).entries)
          key: UpdateAsset.fromJson(value! as Map<String, Object?>),
      };

  final String version;
  final String notesUrl;

  /// By platform: macos, windows, android, linux-appimage.
  final Map<String, UpdateAsset> assets;
}

/// Compares versions like 0.10.2: below zero when [a] is older than [b].
/// A suffix (0.3.0-dev) sorts before the version without one.
int compareVersions(String a, String b) {
  (List<int>, bool) parse(String v) {
    final core = v.split(RegExp('[-+]')).first;
    return (
      [for (final p in core.split('.')) int.tryParse(p) ?? 0],
      core.length < v.length && v[core.length] == '-',
    );
  }

  final (pa, preA) = parse(a);
  final (pb, preB) = parse(b);
  for (var i = 0; i < pa.length || i < pb.length; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  if (preA == preB) return 0;
  return preA ? -1 : 1;
}

enum UpdateStatus {
  idle,
  checking,
  upToDate,

  /// A newer version exists; nothing downloaded yet.
  available,
  downloading,

  /// Downloaded and verified: installs on restart or quit.
  ready,
  installing,
  failed,
}

/// Keeps SpaceMan up to date: checks the feed at start and twice a day,
/// downloads in the background and swaps in the new version when the user
/// restarts or quits.
///
/// - macOS: the new app is copied next to the running one and must be
///   signed by [appleTeamId]; it replaces the old one once SpaceMan quits.
/// - Windows: the Inno Setup installer runs silently over the installed
///   copy and starts SpaceMan again.
/// - Linux: the AppImage file is replaced. The tarball only gets a link.
/// - Android: the APK goes to the system installer, which checks it is
///   signed with the same key.
///
/// Every download must match the SHA-256 in the feed.
class Updater extends ChangeNotifier {
  Updater({String? feed})
    : feed =
          feed ??
          Platform.environment['SPACEMAN_UPDATE_FEED'] ??
          defaultUpdateFeed;

  /// The one the app uses.
  static final instance = Updater();

  final String feed;

  /// Set by [start].
  String? currentVersion;

  UpdateStatus status = UpdateStatus.idle;
  UpdateInfo? latest;

  /// 0 to 1 while downloading, when the size is known.
  double? progress;
  String? error;

  /// Check and download without asking. On by default.
  bool auto = true;

  /// The user chose Later for [latest]; ask again at the next start.
  bool dismissed = false;

  File? _download;
  String? _stagedApp;
  File? _settings;
  Timer? _timer;
  AppLifecycleListener? _lifecycle;

  /// Debug builds (`flutter run`) are left alone unless a test feed is set.
  bool get _testing => Platform.environment.containsKey('SPACEMAN_UPDATE_FEED');

  /// The feed's name for this platform, null where SpaceMan does not
  /// update itself (iOS).
  String? get platformKey {
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    if (Platform.isAndroid) return 'android';
    if (Platform.isLinux) return 'linux-appimage';
    return null;
  }

  bool get supported => platformKey != null;

  /// Whether this copy can replace itself. If not, updates are a link to
  /// the download: a build from source, the Linux tarball, an app in a
  /// folder the user may not write to.
  bool get canSelfUpdate {
    if (kDebugMode && !_testing) return false;
    if (Platform.isAndroid) return true;
    if (Platform.isMacOS) {
      final bundle = macBundle;
      if (!bundle.endsWith('.app')) return false;
      // Run straight from the disk image, or moved there by Gatekeeper.
      if (bundle.startsWith('/Volumes/') ||
          bundle.contains('/AppTranslocation/')) {
        return false;
      }
      return _writable(File(bundle).parent.path);
    }
    if (Platform.isWindows) {
      // Installed by Inno Setup, not unpacked from a zip.
      return File('$_exeDir\\unins000.exe').existsSync();
    }
    if (Platform.isLinux) {
      final appImage = Platform.environment['APPIMAGE'];
      return appImage != null && _writable(File(appImage).parent.path);
    }
    return false;
  }

  /// .../SpaceMan.app/Contents/MacOS/SpaceMan -> .../SpaceMan.app
  static String get macBundle =>
      File(Platform.resolvedExecutable).parent.parent.parent.path;

  static String get _exeDir => File(Platform.resolvedExecutable).parent.path;

  static bool _writable(String dir) {
    final probe = File(
      '$dir${Platform.pathSeparator}.spaceman-write-test-$pid',
    );
    try {
      probe.writeAsStringSync('');
      probe.deleteSync();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// Reads the settings and starts checking in the background.
  Future<void> start(String configDir) async {
    if (!supported) return;
    currentVersion = (await PackageInfo.fromPlatform()).version;
    _settings = File('$configDir/update.json');
    try {
      final s = jsonDecode(await _settings!.readAsString());
      auto = (s as Map<String, Object?>)['auto'] as bool? ?? true;
    } on Object {
      // First start, or a broken file: the defaults.
    }
    if (Platform.isAndroid) {
      _channel.setMethodCallHandler(_onAndroidResult);
    } else {
      _lifecycle = AppLifecycleListener(onExitRequested: _onExit);
    }
    notifyListeners();
    if (kDebugMode && !_testing) return;
    _timer = Timer(const Duration(seconds: 5), _autoCheck);
  }

  void _autoCheck() {
    _timer = Timer(const Duration(hours: 12), _autoCheck);
    if (auto) check();
  }

  void dismiss() {
    dismissed = true;
    notifyListeners();
  }

  Future<void> setAuto(bool on) async {
    auto = on;
    notifyListeners();
    try {
      await _settings?.writeAsString(jsonEncode({'auto': on}));
    } on FileSystemException {
      // Not remembering is not worth bothering the user about.
    }
    if (on && status == UpdateStatus.idle) unawaited(check());
  }

  bool get busy =>
      status == UpdateStatus.checking ||
      status == UpdateStatus.downloading ||
      status == UpdateStatus.installing;

  /// Asks the feed for a newer version. With [auto] on, desktop copies that
  /// can update themselves also download it right away.
  Future<void> check() async {
    if (busy || currentVersion == null) return;
    if (status == UpdateStatus.ready) return;
    status = UpdateStatus.checking;
    error = null;
    notifyListeners();
    try {
      final info = await _fetchFeed();
      if (info == null || compareVersions(info.version, currentVersion!) <= 0) {
        latest = null;
        status = UpdateStatus.upToDate;
        notifyListeners();
        return;
      }
      if (info.version != latest?.version) dismissed = false;
      latest = info;
      status = UpdateStatus.available;
      notifyListeners();
      // Phones may be on mobile data: download when the user taps Update.
      if (auto && canSelfUpdate && !Platform.isAndroid) await download();
    } on Object catch (e) {
      // Offline, most likely: no banner, the help says what happened.
      latest = null;
      _fail(e);
    }
  }

  void _fail(Object e) {
    status = UpdateStatus.failed;
    error = e is UpdateException ? e.message : '$e';
    progress = null;
    notifyListeners();
  }

  Future<UpdateInfo?> _fetchFeed() async {
    final String body;
    if (feed.startsWith('http')) {
      final client = _client();
      try {
        final res = await (await client.getUrl(Uri.parse(feed))).close();
        // No release with a feed yet.
        if (res.statusCode == 404) return null;
        if (res.statusCode != 200) {
          throw UpdateException(
            'The update server answered ${res.statusCode}.',
          );
        }
        body = await res.transform(utf8.decoder).join();
      } finally {
        client.close();
      }
    } else {
      body = await File(feed).readAsString();
    }
    return UpdateInfo.fromJson(jsonDecode(body) as Map<String, Object?>);
  }

  HttpClient _client() => HttpClient()
    ..userAgent = 'SpaceMan/$currentVersion'
    ..connectionTimeout = const Duration(seconds: 20);

  /// Downloads and verifies [latest]; then it is [UpdateStatus.ready].
  Future<void> download() async {
    final info = latest;
    if (info == null || busy) return;
    final asset = info.assets[platformKey];
    if (asset == null) {
      _fail(UpdateException('There is no download for this system.'));
      return;
    }
    status = UpdateStatus.downloading;
    progress = 0;
    notifyListeners();
    try {
      final file = await _target();
      if (file.existsSync()) file.deleteSync();
      final client = _client();
      try {
        final res = await (await client.getUrl(Uri.parse(asset.url))).close();
        if (res.statusCode != 200) {
          throw UpdateException('The download failed (${res.statusCode}).');
        }
        final total = res.contentLength > 0 ? res.contentLength : asset.size;
        final sink = file.openWrite();
        var got = 0;
        var shown = 0.0;
        try {
          await for (final chunk in res) {
            sink.add(chunk);
            got += chunk.length;
            if (total != null && total > 0) {
              progress = got / total;
              if (progress! - shown >= 0.01) {
                shown = progress!;
                notifyListeners();
              }
            }
          }
        } finally {
          await sink.close();
        }
      } finally {
        client.close();
      }
      final digest = await sha256.bind(file.openRead()).first;
      if ('$digest' != asset.sha256) {
        file.deleteSync();
        throw UpdateException(
          'The download is damaged or not the published one. Try again later.',
        );
      }
      if (Platform.isMacOS) {
        _stagedApp = await _stageMac(file);
        file.deleteSync();
      }
      _download = file;
      progress = null;
      status = UpdateStatus.ready;
      notifyListeners();
    } on Object catch (e) {
      _fail(e);
    }
  }

  /// Where the download goes. The AppImage goes next to the running one,
  /// so swapping them is a rename.
  Future<File> _target() async {
    final appImage = Platform.environment['APPIMAGE'];
    if (Platform.isLinux && appImage != null) return File('$appImage.update');
    final dir = await getTemporaryDirectory();
    final name = switch (platformKey) {
      'macos' => 'SpaceMan-update.dmg',
      'windows' => 'SpaceMan-update-setup.exe',
      _ => 'SpaceMan-update.apk',
    };
    return File('${dir.path}${Platform.pathSeparator}$name');
  }

  /// Copies the app out of the disk image to a hidden folder next to the
  /// running one (same volume, so the swap is a rename) and checks that
  /// Apple vouches for it as ours.
  Future<String> _stageMac(File dmg) async {
    final staged = '${File(macBundle).parent.path}/.SpaceMan-update.app';
    final mount = await Directory.systemTemp.createTemp('spaceman-update');
    await _run('hdiutil', [
      'attach',
      '-nobrowse',
      '-readonly',
      '-noautoopen',
      '-mountpoint',
      mount.path,
      dmg.path,
    ]);
    try {
      if (Directory(staged).existsSync()) {
        Directory(staged).deleteSync(recursive: true);
      }
      await _run('ditto', ['${mount.path}/SpaceMan.app', staged]);
    } finally {
      await Process.run('hdiutil', ['detach', mount.path, '-force']);
      try {
        mount.deleteSync();
      } on FileSystemException {
        // Left in the temporary folder; macOS cleans it up.
      }
    }
    try {
      await _run('codesign', ['--verify', '--deep', '--strict', staged]);
      final info = await Process.run('codesign', [
        '-dv',
        '--verbose=2',
        staged,
      ]);
      final details = '${info.stderr}';
      if (!details.contains('TeamIdentifier=$appleTeamId') ||
          !details.contains('Identifier=$_bundleId')) {
        throw UpdateException('The new version is not signed by Ontola.');
      }
    } on Object {
      Directory(staged).deleteSync(recursive: true);
      rethrow;
    }
    return staged;
  }

  static Future<void> _run(String exe, List<String> args) async {
    final r = await Process.run(exe, args);
    if (r.exitCode != 0) {
      throw UpdateException('$exe failed: ${'${r.stderr}'.trim()}');
    }
  }

  /// Installs the downloaded update and starts the new version. On the
  /// desktop this quits SpaceMan; on Android the system takes over.
  Future<void> installNow() async {
    if (status != UpdateStatus.ready) {
      await download();
      if (status != UpdateStatus.ready) return;
    }
    if (Platform.isAndroid) {
      await _installAndroid();
      return;
    }
    status = UpdateStatus.installing;
    notifyListeners();
    try {
      await _install(relaunch: true);
      exit(0);
    } on Object catch (e) {
      _fail(e);
    }
  }

  /// Quitting with an update ready installs it, like Sparkle does.
  Future<AppExitResponse> _onExit() async {
    if (status == UpdateStatus.ready) {
      try {
        await _install(relaunch: false);
      } on Object {
        // Try again next time.
      }
    }
    return AppExitResponse.exit;
  }

  Future<void> _install({required bool relaunch}) async {
    if (Platform.isMacOS) {
      // Waits for SpaceMan to quit, swaps the apps, and puts the old one
      // back if that fails halfway.
      const script = r'''
while kill -0 "$4" 2>/dev/null; do sleep 0.2; done
old="$2.old.$$"
if mv "$2" "$old"; then
  if mv "$1" "$2"; then rm -rf "$old"; touch "$2"; else mv "$old" "$2"; fi
fi
[ "$3" = 1 ] && open "$2"
''';
      await Process.start('/bin/sh', [
        '-c',
        script,
        'sh',
        _stagedApp!,
        macBundle,
        relaunch ? '1' : '0',
        '$pid',
      ], mode: ProcessStartMode.detached);
    } else if (Platform.isWindows) {
      await Process.start(_download!.path, [
        relaunch ? '/SILENT' : '/VERYSILENT',
        '/SUPPRESSMSGBOXES',
        '/NORESTART',
        '/CLOSEAPPLICATIONS',
        // Keep the install where it is: for this user, or (with an admin
        // prompt) for everyone in Program Files.
        _writable(_exeDir) ? '/CURRENTUSER' : '/ALLUSERS',
        if (relaunch) '/RELAUNCH=1',
      ], mode: ProcessStartMode.detached);
    } else if (Platform.isLinux) {
      final appImage = Platform.environment['APPIMAGE']!;
      await _run('chmod', ['755', _download!.path]);
      // The running AppImage keeps its open file; the next start gets the
      // new one.
      _download!.renameSync(appImage);
      status = UpdateStatus.idle;
      latest = null;
      if (relaunch) {
        await Process.start(appImage, [], mode: ProcessStartMode.detached);
      }
    }
  }

  Future<void> _installAndroid() async {
    status = UpdateStatus.installing;
    notifyListeners();
    try {
      final r = await _channel.invokeMethod<String>('install', {
        'path': _download!.path,
      });
      if (r == 'needsPermission') {
        status = UpdateStatus.ready;
        error =
            'Allow SpaceMan to install apps in the settings that just '
            'opened, then tap Update again.';
        notifyListeners();
      }
    } on PlatformException catch (e) {
      _fail(UpdateException(e.message ?? 'Android could not install it.'));
    }
  }

  /// The system installer's answer. On success Android restarts SpaceMan.
  Future<Object?> _onAndroidResult(MethodCall call) async {
    if (call.method != 'installResult') return null;
    final args = call.arguments as Map<Object?, Object?>;
    if (args['ok'] == true) return null;
    final code = args['status'] as int?;
    // The user said no: offer it again.
    if (code == 3) {
      status = UpdateStatus.ready;
      error = null;
      notifyListeners();
      return null;
    }
    _fail(
      UpdateException(switch (code) {
        // Signed with another key: builds before automatic updates were
        // signed with a throwaway key.
        5 || 7 =>
          'This copy of SpaceMan was signed differently. Uninstall it once '
              'and install the new version from the website.',
        6 => 'There is not enough space to install the update.',
        _ => '${args['message'] ?? 'Android could not install the update.'}',
      }),
    );
    return null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    _lifecycle?.dispose();
    super.dispose();
  }
}

class UpdateException implements Exception {
  UpdateException(this.message);
  final String message;

  @override
  String toString() => message;
}
