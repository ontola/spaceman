import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

const _repo = 'ontola/spaceman';
const _setup = 'SpaceMan-Windows-Setup.exe';
const _releases = 'https://github.com/$_repo/releases';

typedef WindowsUpdate = ({Uri url, int size, String sha256, String version});
typedef PreparedUpdate = ({
  Future<void> Function() install,
  Future<void> Function() discard,
});

/// Check only published, stable releases. An update is never launched during
/// a check, and leaving the app running in the tray doesn't count as exit.
class AppUpdates extends ChangeNotifier {
  AppUpdates({
    Future<Map<String, dynamic>> Function()? latest,
    Future<PreparedUpdate?> Function(WindowsUpdate)? prepare,
  }) : _latest = latest ?? _latestRelease,
       _prepare = prepare ?? (Platform.isWindows ? _prepareWindows : null);

  final Future<Map<String, dynamic>> Function() _latest;
  final Future<PreparedUpdate?> Function(WindowsUpdate)? _prepare;
  PreparedUpdate? _pending;
  bool _disposed = false;
  int _generation = 0;

  // Checked against pubspec.yaml in app_updates_test.dart and the tag in CI.
  String get version => '0.2.0';
  String? availableVersion;
  String? status;
  bool busy = false;
  bool get ready => _pending != null;
  bool get automaticSupported => _prepare != null;
  String get downloadUrl => availableVersion == null
      ? '$_releases/latest'
      : '$_releases/tag/v$availableVersion';

  Future<void> check({bool download = false}) async {
    if (_disposed || busy || ready) return;
    final generation = _generation;
    busy = true;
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
      final update = _windowsAsset(release, next);
      if (update == null) {
        status = 'No verified installer is available. See the release page.';
        return;
      }

      status = 'Preparing SpaceMan $next…';
      notifyListeners();
      final staged = await prepare(update);
      if (generation != _generation) {
        await staged?.discard();
        return;
      }
      _pending = staged;
      status = ready
          ? 'SpaceMan $next will install when you quit.'
          : 'Automatic updates require a signed installation for your Windows account. '
                'Download the release manually.';
    } on Exception {
      if (generation == _generation) {
        status = availableVersion == null
            ? 'Could not check for updates. Try again later.'
            : 'Could not verify the update. Try again or open the release page.';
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

  Future<void> installOnExit() async {
    _generation++;
    final pending = _pending;
    _pending = null;
    if (pending == null) return;
    try {
      await pending.install();
    } on Exception {
      // If the helper cannot start, leave the current installation intact.
      await pending.discard();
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

WindowsUpdate? _windowsAsset(Map<String, dynamic> release, String version) {
  final url = Uri.parse('$_releases/download/v$version/$_setup');
  final assets = release['assets'];
  if (assets is! List) return null;
  for (final asset in assets) {
    if (asset is! Map ||
        asset['name'] != _setup ||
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

  // Never fetch an installer for a portable, machine-wide, or unsigned build.
  if (!await verify(_checkInstall)) return null;
  final folder = await Directory.systemTemp.createTemp('SpaceMan-');
  final setup = File('${folder.path}/$_setup');
  environment['SPACEMAN_SETUP'] = setup.path;
  Future<void> discard() async {
    try {
      if (await setup.exists()) await setup.delete();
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
      install: () async {
        await Process.start(
          shell,
          command(_applyOnExit),
          environment: environment,
          mode: ProcessStartMode.detached,
        );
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
$app = Get-AuthenticodeSignature -LiteralPath $env:SPACEMAN_APP
if ($app.Status -ne 'Valid' -or !$app.SignerCertificate) { throw 'Untrusted app.' }
''';

const _checkPackage = r'''
$file = $env:SPACEMAN_SETUP
$setup = Get-AuthenticodeSignature -LiteralPath $file
if ($setup.Status -ne 'Valid' -or !$setup.SignerCertificate -or
    $setup.SignerCertificate.Thumbprint -ne $app.SignerCertificate.Thumbprint) { throw 'Untrusted publisher.' }
if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $env:SPACEMAN_SHA256) { throw 'Unexpected installer hash.' }
$info = [Diagnostics.FileVersionInfo]::GetVersionInfo($file)
$version = [Version]::new($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart)
$current = [Diagnostics.FileVersionInfo]::GetVersionInfo($env:SPACEMAN_APP)
$installed = [Version]::new($current.FileMajorPart, $current.FileMinorPart, $current.FileBuildPart)
if ($info.ProductName.TrimEnd() -cne 'SpaceMan' -or $version.ToString() -ne $env:SPACEMAN_VERSION -or $version -le $installed) { throw 'Unexpected installer version.' }
''';

// Recheck after the app has quit. Keep an exclusive write/delete lock through
// process creation, never close other running programs or restart Windows.
const _applyOnExit =
    r'''
$ErrorActionPreference = 'Stop'
$path = $env:SPACEMAN_SETUP
try {
  $parent = Get-Process -Id $env:SPACEMAN_PID -ErrorAction SilentlyContinue
  if ($parent -and !$parent.WaitForExit(30000)) { throw 'SpaceMan is still running.' }
  $lock = [IO.File]::Open($path, 'Open', 'Read', 'Read')
''' +
    _checkInstall +
    _checkPackage +
    r'''
  $arguments = '/CURRENTUSER /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /NOCLOSEAPPLICATIONS /NORESTARTAPPLICATIONS'
  Start-Process -FilePath $path -ArgumentList $arguments -WindowStyle Hidden -Wait
} finally {
  if ($lock) { $lock.Dispose() }
  [IO.File]::Delete($path)
  [IO.Directory]::Delete([IO.Path]::GetDirectoryName($path))
}
''';
