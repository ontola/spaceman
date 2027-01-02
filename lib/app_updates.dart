import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'windows_launch.dart';

const _repo = 'ontola/spaceman';
const _setup = 'SpaceMan-Windows-Setup.exe';
const _dmg = 'SpaceMan-macOS.dmg';
const _releases = 'https://github.com/$_repo/releases';

/// On macOS only an app signed by this Apple team may replace SpaceMan.
const appleTeamId = 'Q9WPWRTU7G';
const _bundleId = 'io.ontola.spaceman';

/// Why this copy cannot replace itself, such as a folder it cannot write to.
/// The reason holds no paths, so it can go into a crash report as is.
class UpdateUnsupported implements Exception {
  const UpdateUnsupported(this.reason, {this.unsigned = false});
  final String reason;

  /// Not signed by Ontola, such as a local development build.
  final bool unsigned;

  @override
  String toString() => 'UpdateUnsupported: $reason';
}

/// An update that was ready did not replace the app after SpaceMan quit.
/// The reason comes from the swap script's log and holds no paths.
class UpdateNotApplied implements Exception {
  const UpdateNotApplied(this.reason);
  final String reason;

  @override
  String toString() => 'UpdateNotApplied: $reason';
}

/// Receives update failures for crash reports. Set by the app entry point.
typedef UpdateFailure = void Function(
  Object error,
  StackTrace stack, {
  required String step,
});

typedef WindowsUpdate = ({Uri url, int size, String sha256, String version});
typedef PreparedUpdate = ({
  /// Starts the installer once SpaceMan has quit; relaunch opens the new
  /// version afterwards.
  Future<void> Function({bool relaunch}) install,
  Future<void> Function() discard,
});

/// Check only published, stable releases. An update is never launched during
/// a check, and leaving the app running in the tray doesn't count as exit.
///
/// Signed installations download a verified update in the background. It
/// installs when SpaceMan quits, or right away with [installNow].
class AppUpdates extends ChangeNotifier {
  AppUpdates({
    Future<Map<String, dynamic>> Function()? latest,
    Future<PreparedUpdate?> Function(WindowsUpdate)? prepare,
    bool? macOS,
    String? swapLog,
  }) : _latest = latest ?? _latestRelease,
       _macOS = macOS ?? Platform.isMacOS,
       _swapLog =
           swapLog ??
           (Platform.isMacOS
               ? macSwapLog
               : Platform.isWindows
               ? windowsUpdateLog
               : null),
       _prepare =
           prepare ??
           (Platform.isWindows
               ? _prepareWindows
               : Platform.isMacOS
               ? _prepareMac
               : null);

  final Future<Map<String, dynamic>> Function() _latest;

  /// Told about every failed check, download or install.
  UpdateFailure? onFailure;

  /// Where the macOS swap script or the Windows install helper writes what
  /// went wrong after SpaceMan quit.
  final String? _swapLog;

  /// Reports, once, what the swap script logged since the last start.
  Future<void> reportFailedSwaps() async {
    final path = _swapLog;
    if (path == null) return;
    final log = File(path);
    try {
      if (!await log.exists()) return;
      final lines = (await log.readAsLines())
          .where((line) => line.trim().isNotEmpty)
          .toList();
      await log.delete();
      if (lines.isEmpty) return;
      _report(
        UpdateNotApplied(lines.reversed.take(3).join(' / ')),
        StackTrace.current,
        'swap',
      );
    } on FileSystemException {
      // Nothing to report.
    }
  }

  void _report(Object error, StackTrace stack, String step) {
    try {
      onFailure?.call(error, stack, step: step);
    } on Object {
      // Reporting must never break updating.
    }
  }

  /// Which download to look for: the disk image or the Windows installer.
  final bool _macOS;
  final Future<PreparedUpdate?> Function(WindowsUpdate)? _prepare;
  PreparedUpdate? _pending;
  bool _disposed = false;
  int _generation = 0;

  // Checked against pubspec.yaml in app_updates_test.dart and the tag in CI.
  String get version => '0.7.0';
  String? availableVersion;
  String? status;
  bool busy = false;

  /// The user chose Later; the banner returns for a newer version or at the
  /// next start.
  String? dismissedVersion;
  bool get showBanner =>
      availableVersion != null && availableVersion != dismissedVersion;

  void dismiss() {
    dismissedVersion = availableVersion;
    notifyListeners();
  }

  bool get ready => _pending != null;

  /// Whether [version] is newer than this copy.
  bool isNewer(String version) =>
      RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version) &&
      _newer(version, this.version);
  bool get automaticSupported => _prepare != null;

  /// The last attempt to install [availableVersion] here failed or is not
  /// possible for this copy; [status] says why. Only a download by hand is
  /// left, so the banner says so plainly.
  bool failed = false;
  bool get canInstall => automaticSupported && !failed;
  String get downloadUrl => availableVersion == null
      ? '$_releases/latest'
      : '$_releases/tag/v$availableVersion';

  Future<void> check({bool download = false}) async {
    if (_disposed || busy || ready) return;
    final generation = _generation;
    busy = true;
    failed = false;
    status = 'Checking for updates…';
    notifyListeners();
    try {
      final release = await _latest();
      if (generation != _generation) return;
      final tag = release['tag_name'];
      if (release['draft'] != false ||
          release['prerelease'] != false ||
          tag is! String ||
          !RegExp(r'^v(0|[1-9]\d{0,4})\.(0|[1-9]\d{0,4})\.(0|[1-9]\d{0,4})$')
              .hasMatch(tag)) {
        throw const FormatException('Expected a stable version.');
      }
      final next = tag.substring(1);
      if (!_newer(next, version)) {
        availableVersion = null;
        status = 'SpaceMan is up to date.';
        return;
      }
      availableVersion = next;
      status = 'SpaceMan $next is available.';
      final prepare = _prepare;
      if (!download || prepare == null) return;
      final update = _asset(release, next, _macOS ? _dmg : _setup);
      if (update == null) {
        failed = true;
        status = 'No verified installer is available. See the release page.';
        return;
      }

      status = 'Preparing SpaceMan $next…';
      notifyListeners();
      PreparedUpdate? staged;
      var unsigned = false;
      try {
        staged = await prepare(update);
      } on UpdateUnsupported catch (error, stack) {
        unsigned = error.unsigned;
        _report(error, stack, 'prepare');
      }
      if (generation != _generation) {
        await staged?.discard();
        return;
      }
      _pending = staged;
      failed = !ready;
      status = ready
          ? 'SpaceMan $next is ready. It installs when you quit or next open SpaceMan.'
          : unsigned
          ? 'This build is not signed by Ontola, so it cannot update itself. '
                'Download the release.'
          : _macOS
          ? 'This copy cannot update itself. Move SpaceMan to Applications, '
                'or download the release.'
          : 'This copy cannot update itself: it is portable or installed '
                'for all users. Download the installer instead.';
    } on Exception catch (error, stack) {
      _report(error, stack, availableVersion == null ? 'check' : 'download');
      if (generation == _generation) {
        failed = availableVersion != null;
        status = availableVersion == null
            ? 'Could not check for updates. Try again later.'
            : 'Could not download or verify the update. Try again, or '
                  'download it yourself.';
      }
    } finally {
      busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  void cancelInstall() {
    _generation++;
    final pending = _pending;
    _pending = null;
    if (pending != null) unawaited(pending.discard());
    status = null;
    if (!_disposed) notifyListeners();
  }

  Future<void> installOnExit() => _install(relaunch: false);

  /// Starts the installer, which opens the new version once SpaceMan has
  /// quit. Returns false when nothing was started; otherwise the caller
  /// quits.
  Future<bool> installNow() => _install(relaunch: true);

  Future<bool> _install({required bool relaunch}) async {
    _generation++;
    final pending = _pending;
    _pending = null;
    if (pending == null) return false;
    try {
      if (availableVersion != null) {
        status = 'Installing SpaceMan $availableVersion…';
        if (!_disposed) notifyListeners();
      }
      await pending.install(relaunch: relaunch);
      return true;
    } on Exception catch (error, stack) {
      _report(error, stack, 'install');
      // If the helper cannot start, leave the current installation intact.
      await pending.discard();
      status = 'Could not start the update. Try again later.';
      if (!_disposed) notifyListeners();
      return false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    cancelInstall();
    super.dispose();
  }
}

bool _newer(String next, String current) {
  final candidate = next.split('.');
  final installed = current.split('.');
  for (var i = 0; i < 3; i++) {
    final delta = int.parse(candidate[i]) - int.parse(installed[i]);
    if (delta != 0) return delta > 0;
  }
  return false;
}

WindowsUpdate? _asset(
  Map<String, dynamic> release,
  String version,
  String name,
) {
  final url = Uri.parse('$_releases/download/v$version/$name');
  final assets = release['assets'];
  if (assets is! List) return null;
  for (final asset in assets) {
    if (asset is! Map ||
        asset['name'] != name ||
        asset['browser_download_url'] != url.toString()) {
      continue;
    }
    final size = asset['size'];
    final digest = asset['digest'];
    if (size is! int ||
        size <= 0 ||
        size > 256 * 1024 * 1024 ||
        digest is! String ||
        !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(digest)) {
      return null;
    }
    return (
      url: url,
      size: size,
      sha256: digest.substring(7),
      version: version,
    );
  }
  return null;
}

Future<Map<String, dynamic>> _latestRelease() async {
  final bytes = BytesBuilder(copy: false);
  await _fetch(
    Uri.https('api.github.com', '/repos/$_repo/releases/latest'),
    1024 * 1024,
    bytes.add,
  );
  final data = jsonDecode(utf8.decode(bytes.takeBytes()));
  if (data is! Map<String, dynamic>) throw const FormatException();
  return data;
}

/// Bound the download and restrict redirects to GitHub's release hosts.
Future<int> _fetch(Uri url, int limit, void Function(List<int>) add) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..userAgent = 'SpaceMan';
  const timeout = Duration(seconds: 15);
  try {
    for (var redirects = 0; redirects < 4; redirects++) {
      if (url.scheme != 'https' ||
          url.port != 443 ||
          !const {
            'api.github.com',
            'github.com',
            'release-assets.githubusercontent.com',
            'objects.githubusercontent.com',
          }.contains(url.host)) {
        throw const HttpException('Unexpected release host.');
      }
      final request = await client.getUrl(url).timeout(timeout);
      request.followRedirects = false;
      final response = await request.close().timeout(timeout);
      if (response.isRedirect) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        if (location == null) break;
        url = url.resolve(location);
        continue;
      }
      if (response.statusCode != HttpStatus.ok ||
          response.contentLength > limit) {
        throw const HttpException('Release unavailable.');
      }
      var count = 0;
      await for (final chunk in response.timeout(timeout)) {
        count += chunk.length;
        if (count > limit) throw const HttpException('Release too large.');
        add(chunk);
      }
      return count;
    }
    throw const HttpException('Invalid redirect.');
  } finally {
    client.close(force: true);
  }
}

Future<PreparedUpdate?> _prepareWindows(WindowsUpdate update) async {
  final shell =
      '${Platform.environment['SystemRoot']}/System32/WindowsPowerShell/v1.0/powershell.exe';
  List<String> command(String script) => [
    '-NoProfile',
    '-NonInteractive',
    '-WindowStyle',
    'Hidden',
    '-Command',
    script,
  ];
  final environment = {
    'SPACEMAN_APP': Platform.resolvedExecutable,
    'SPACEMAN_PID': '$pid',
    'SPACEMAN_VERSION': update.version,
    'SPACEMAN_SHA256': update.sha256,
  };
  Future<bool> verify(String script) async {
    final result = await Process.run(
      shell,
      command(script),
      environment: environment,
    ).timeout(const Duration(seconds: 30));
    return result.exitCode == 0;
  }

  // Never fetch an installer for a portable or machine-wide build.
  if (!await verify(_checkInstall)) {
    throw const UpdateUnsupported('not a per-user install');
  }
  final folder = await Directory.systemTemp.createTemp('SpaceMan-');
  final setup = File('${folder.path}/$_setup');
  final started = File('${folder.path}/$_helperStarted');
  environment['SPACEMAN_SETUP'] = setup.path;
  environment['SPACEMAN_LOG'] = windowsUpdateLog;
  Future<void> discard() async {
    try {
      if (await setup.exists()) await setup.delete();
      if (await started.exists()) await started.delete();
      await folder.delete();
    } on FileSystemException {
      // Windows may still have the file open.
    }
  }

  try {
    final output = setup.openWrite();
    try {
      if (await _fetch(update.url, update.size, output.add) != update.size) {
        throw const HttpException('Incomplete download.');
      }
    } finally {
      await output.close();
    }
    if (!await verify(_checkInstall + _checkPackage)) {
      throw const FormatException('Installer verification failed.');
    }
    return (
      discard: discard,
      install: ({bool relaunch = false}) async {
        // Not Process.start in detached mode: see startWithoutWindow.
        startWithoutWindow(
          shell,
          command(_applyOnExit),
          environment: {
            ...environment,
            'SPACEMAN_RELAUNCH': relaunch ? '1' : '0',
          },
        );
        // Quit only once the helper runs: otherwise SpaceMan closes and
        // nothing installs or reopens it.
        final deadline = DateTime.now().add(_helperTimeout);
        while (!await started.exists()) {
          if (DateTime.now().isAfter(deadline)) {
            throw const UpdateNotApplied('install helper did not start');
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      },
    );
  } catch (_) {
    await discard();
    rethrow;
  }
}

// All commands are constant. Paths, hashes and versions are passed as data.
const _checkInstall = r'''
$ErrorActionPreference = 'Stop'
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{2B6E8E87-06E4-4A7A-9915-1DE77E8A7F76}_is1'
$install = (Get-ItemProperty -LiteralPath $key -Name InstallLocation).InstallLocation
if (!$install -or [IO.Path]::Combine($install, 'SpaceMan.exe') -ne $env:SPACEMAN_APP) { throw 'Not installed for this user.' }
# An unsigned SpaceMan accepts an installer that matches the SHA-256 GitHub
# publishes for the release. Once SpaceMan is signed, only installers from the
# same publisher may replace it: the same certificate, or (for Artifact
# Signing, whose certificates renew daily) a Microsoft-issued certificate with
# the same durable EKU, which is unique to the certificate profile. Ontola's
# other apps share that profile, so the product name, version and GitHub's
# SHA-256 for this repository's release are checked below as well.
$app = Get-AuthenticodeSignature -LiteralPath $env:SPACEMAN_APP
$signed = $app.Status -eq 'Valid' -and $app.SignerCertificate
if (!$signed -and $app.Status -ne 'NotSigned') { throw 'Untrusted app.' }
function Get-SpaceManIdentity($certificate) {
  if ($certificate.Issuer -notmatch '(^|, )O=Microsoft Corporation(,|$)') { return $null }
  $usages = @($certificate.Extensions |
    Where-Object { $_ -is [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension] } |
    ForEach-Object { $_.EnhancedKeyUsages } | ForEach-Object { $_.Value } |
    Where-Object { $_.StartsWith('1.3.6.1.4.1.311.97.') -and $_ -ne '1.3.6.1.4.1.311.97.1.0' } |
    Sort-Object -Unique)
  if ($usages.Count -eq 0) { return $null }
  return $usages -join ','
}
''';

const _checkPackage = r'''
$file = $env:SPACEMAN_SETUP
$setup = Get-AuthenticodeSignature -LiteralPath $file
if ($signed) {
  if ($setup.Status -ne 'Valid' -or !$setup.SignerCertificate) { throw 'Untrusted publisher.' }
  if ($setup.SignerCertificate.Thumbprint -ne $app.SignerCertificate.Thumbprint) {
    $identity = Get-SpaceManIdentity $app.SignerCertificate
    if (!$identity -or $identity -cne (Get-SpaceManIdentity $setup.SignerCertificate)) { throw 'Untrusted publisher.' }
  }
} elseif ($setup.Status -ne 'NotSigned' -and $setup.Status -ne 'Valid') { throw 'Damaged installer.' }
if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $env:SPACEMAN_SHA256) { throw 'Unexpected installer hash.' }
$info = [Diagnostics.FileVersionInfo]::GetVersionInfo($file)
$version = [Version]::new($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart)
$current = [Diagnostics.FileVersionInfo]::GetVersionInfo($env:SPACEMAN_APP)
$installed = [Version]::new($current.FileMajorPart, $current.FileMinorPart, $current.FileBuildPart)
if ($info.ProductName.TrimEnd() -cne 'SpaceMan' -or $version.ToString() -ne $env:SPACEMAN_VERSION -or $version -le $installed) { throw 'Unexpected installer version.' }
''';

// Recheck after the app has quit. Keep an exclusive write/delete lock through
// process creation, never close other running programs or restart Windows.
// Failures go to the log without paths: only the reasons thrown here, or
// else the kind of error.
const _applyOnExit =
    r'''
$ErrorActionPreference = 'Stop'
$path = $env:SPACEMAN_SETUP
$started = [IO.Path]::Combine([IO.Path]::GetDirectoryName($path), 'helper-started')
try {
  [IO.File]::WriteAllText($started, '')
  $parent = Get-Process -Id $env:SPACEMAN_PID -ErrorAction SilentlyContinue
  if ($parent -and !$parent.WaitForExit(30000)) { throw 'SpaceMan is still running.' }
  $lock = [IO.File]::Open($path, 'Open', 'Read', 'Read')
''' +
    _checkInstall +
    _checkPackage +
    r'''
  $arguments = '/CURRENTUSER /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /NOCLOSEAPPLICATIONS /NORESTARTAPPLICATIONS'
  $installer = Start-Process -FilePath $path -ArgumentList $arguments -WindowStyle Hidden -Wait -PassThru
  if ($installer.ExitCode -ne 0) { throw ('installer exit code ' + $installer.ExitCode) }
  if ($env:SPACEMAN_RELAUNCH -eq '1') { Start-Process -FilePath $env:SPACEMAN_APP }
} catch {
  $reason = if ($_.CategoryInfo.Category -eq 'OperationStopped') { $_.Exception.Message } else { $_.Exception.GetType().Name }
  try {
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($env:SPACEMAN_LOG)) | Out-Null
    [IO.File]::AppendAllText($env:SPACEMAN_LOG, [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') + ' ' + $reason + [Environment]::NewLine)
  } catch {}
  # The installer did not run to the end: reopen the old version.
  if ($env:SPACEMAN_RELAUNCH -eq '1' -and !(Get-Process -Id $env:SPACEMAN_PID -ErrorAction SilentlyContinue)) {
    try { Start-Process -FilePath $env:SPACEMAN_APP } catch {}
  }
} finally {
  if ($lock) { $lock.Dispose() }
  [IO.File]::Delete($path)
  [IO.File]::Delete($started)
  [IO.Directory]::Delete([IO.Path]::GetDirectoryName($path))
}
''';

/// Written first thing by [_applyOnExit], so SpaceMan knows it may quit.
/// The script spells out the same name.
const _helperStarted = 'helper-started';
const _helperTimeout = Duration(seconds: 20);

/// Where [_applyOnExit] notes failures; read and cleared at the next start.
String get windowsUpdateLog =>
    '${Platform.environment['LOCALAPPDATA']}/Ontola/SpaceMan/update.log';

/// .../SpaceMan.app/Contents/MacOS/SpaceMan -> .../SpaceMan.app
String get _macBundle =>
    File(Platform.resolvedExecutable).parent.parent.parent.path;

Future<String> _run(String exe, List<String> args) async {
  final r = await Process.run(exe, args).timeout(const Duration(seconds: 120));
  if (r.exitCode != 0) throw ProcessException(exe, args, '${r.stderr}');
  return '${r.stdout}${r.stderr}';
}

/// Throws [UpdateUnsupported] unless [app] is intact and signed by Ontola's
/// Developer ID. The reason names the check that failed, without paths.
Future<void> _checkMacApp(String app, String which) async {
  final verify = await Process.run('/usr/bin/codesign', [
    '--verify',
    '--deep',
    '--strict',
    app,
  ]).timeout(const Duration(seconds: 120));
  if (verify.exitCode != 0 &&
      '${verify.stderr}'.contains('code object is not signed')) {
    throw UpdateUnsupported('$which: not signed', unsigned: true);
  }
  if (verify.exitCode != 0) {
    throw UpdateUnsupported(
      '$which: codesign --verify failed (${verify.exitCode}): '
      '${_codesignError('${verify.stderr}', app)}',
    );
  }
  final details = await Process.run('/usr/bin/codesign', [
    '-dv',
    '--verbose=2',
    app,
  ]).timeout(const Duration(seconds: 120));
  final text = '${details.stdout}${details.stderr}';
  if (!text.contains('TeamIdentifier=$appleTeamId')) {
    final team = RegExp(r'TeamIdentifier=(\S+)').firstMatch(text)?.group(1);
    throw UpdateUnsupported(
      '$which: signed by team ${team ?? 'none'}',
      unsigned: team == null || team == 'not',
    );
  }
  if (!text.contains('Identifier=$_bundleId')) {
    throw UpdateUnsupported('$which: unexpected bundle identifier');
  }
}

/// codesign names the app and files in it. Paths inside the bundle say
/// what is wrong and are kept; where the app lives is not.
String _codesignError(String stderr, String app) => stderr
    .replaceAll(app, 'SpaceMan.app')
    .split('\n')
    .map((line) => line.trim())
    .where((line) => line.isNotEmpty)
    .take(4)
    .join(' / ');

/// Downloads the disk image, checks its SHA-256, copies the app next to the
/// installed one (same volume, so the swap is a rename) and checks that the
/// copy is ours and the expected version. Returns null when this copy cannot
/// replace itself: run from the disk image, a folder the user cannot write
/// to, or a build that Ontola did not sign.
Future<PreparedUpdate?> _prepareMac(WindowsUpdate update) async {
  final bundle = _macBundle;
  final parent = File(bundle).parent.path;
  if (!bundle.endsWith('.app')) {
    throw const UpdateUnsupported('not an app bundle');
  }
  if (bundle.startsWith('/Volumes/')) {
    throw const UpdateUnsupported('runs from a disk image');
  }
  if (bundle.contains('/AppTranslocation/')) {
    throw const UpdateUnsupported('translocated by Gatekeeper');
  }
  try {
    final probe = File('$parent/.spaceman-write-test-$pid');
    probe.writeAsStringSync('');
    probe.deleteSync();
  } on FileSystemException catch (error) {
    throw UpdateUnsupported(
      'cannot write next to the app (errno ${error.osError?.errorCode})',
    );
  }
  await _checkMacApp(bundle, 'installed app');

  final folder = await Directory.systemTemp.createTemp('SpaceMan-');
  final dmg = File('${folder.path}/$_dmg');
  final staged = Directory('$parent/.SpaceMan-update.app');
  Future<void> discard() async {
    for (final dir in [folder, staged]) {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } on FileSystemException {
        // Left behind; the next update replaces it.
      }
    }
  }

  try {
    final output = dmg.openWrite();
    try {
      if (await _fetch(update.url, update.size, output.add) != update.size) {
        throw const HttpException('Incomplete download.');
      }
    } finally {
      await output.close();
    }
    final sum = await _run('/usr/bin/shasum', ['-a', '256', dmg.path]);
    if (sum.split(' ').first.trim() != update.sha256) {
      throw const FormatException('Unexpected disk image hash.');
    }
    final mount = '${folder.path}/mnt';
    await _run('/usr/bin/hdiutil', [
      'attach',
      '-nobrowse',
      '-readonly',
      '-noautoopen',
      '-mountpoint',
      mount,
      dmg.path,
    ]);
    try {
      if (await staged.exists()) await staged.delete(recursive: true);
      await _run('/usr/bin/ditto', ['$mount/SpaceMan.app', staged.path]);
    } finally {
      await Process.run('/usr/bin/hdiutil', ['detach', mount, '-force']);
    }
    await dmg.delete();
    final version = (await _run('/usr/libexec/PlistBuddy', [
      '-c',
      'Print :CFBundleShortVersionString',
      '${staged.path}/Contents/Info.plist',
    ])).trim();
    if (version != update.version) {
      throw FormatException('Unexpected app version $version.');
    }
    await _checkMacApp(staged.path, 'downloaded app');
    return (
      discard: discard,
      install: ({bool relaunch = false}) async {
        await Process.start('/bin/sh', [
          '-c',
          _swapMac,
          'sh',
          staged.path,
          bundle,
          relaunch ? '1' : '0',
          '$pid',
          folder.path,
          macSwapLog,
        ], mode: ProcessStartMode.detached);
      },
    );
  } catch (_) {
    await discard();
    rethrow;
  }
}

/// Where [_swapMac] notes failures; read and cleared at the next start.
String get macSwapLog =>
    '${Platform.environment['HOME']}/Library/Logs/SpaceMan/update.log';

// Waits for SpaceMan to quit, swaps the apps, and puts the old one back if
// that fails halfway. Paths are passed as arguments, never in the script.
// Failures go to the log in $6 without paths: mv's reason is the text after
// its last ": ".
const _swapMac = r'''
log="$6"
fail() { mkdir -p "${log%/*}" && echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $1: ${2##*: }" >> "$log"; }
while kill -0 "$4" 2>/dev/null; do sleep 0.2; done
old="$2.old.$$"
if err=$(mv "$2" "$old" 2>&1); then
  if err=$(mv "$1" "$2" 2>&1); then rm -rf "$old"; touch "$2"
  else
    fail "could not move the new app into place" "$err"
    err=$(mv "$old" "$2" 2>&1) || fail "could not restore the old app" "$err"
  fi
else
  fail "could not move the old app aside" "$err"
fi
rm -rf "$5"
[ "$3" = 1 ] && open "$2"
''';
