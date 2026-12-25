import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/app_updates.dart';

const setup = 'SpaceMan-Windows-Setup.exe';
const releases = 'https://github.com/ontola/spaceman/releases';
const version = '9.10.0';

Map<String, dynamic> release({
  String tag = 'v$version',
  bool draft = false,
  bool prerelease = false,
  String? url,
  String? digest,
  int size = 123,
  String name = setup,
}) => {
  'draft': draft,
  'prerelease': prerelease,
  'tag_name': tag,
  'assets': [
    {
      'name': name,
      'browser_download_url': url ?? '$releases/download/$tag/$name',
      'size': size,
      'digest': digest ?? 'sha256:${'a' * 64}',
    },
  ],
};

void main() {
  test('the displayed version matches the version packaged by CI', () {
    final app = AppUpdates();
    addTearDown(app.dispose);
    final manifest = File('pubspec.yaml').readAsStringSync();
    expect(
      RegExp(
        r'^version:\s*([^+\s]+)',
        multiLine: true,
      ).firstMatch(manifest)!.group(1),
      app.version,
    );
  });

  test('a manual check offers only the official release page', () async {
    final updates = AppUpdates(
      macOS: false,
      latest: () async => release(),
      prepare: (_) => fail('A manual check should not download an installer'),
    );
    addTearDown(updates.dispose);
    await updates.check();
    expect(updates.availableVersion, version);
    expect(updates.downloadUrl, '$releases/tag/v$version');
    expect(updates.busy, isFalse);
    expect(updates.ready, isFalse);
  });

  test('ignores dev, draft, prerelease, invalid and older versions', () async {
    final current = AppUpdates();
    addTearDown(current.dispose);
    for (final data in [
      release(tag: 'v0.0.1'),
      release(tag: 'v${current.version}'),
      release(tag: 'dev'),
      release(tag: 'v9.9.9-rc1'),
      release(tag: 'v9.9.9?x=3'),
      release(tag: 'v09.9.9'),
      release(prerelease: true),
      release(draft: true),
      <String, dynamic>{},
    ]) {
      final updates = AppUpdates(
        macOS: false,
        latest: () async => data,
        prepare: (_) => fail('Not a new stable release'),
      );
      await updates.check(download: true);
      expect(updates.availableVersion, isNull);
      expect(updates.ready, isFalse);
      expect(updates.downloadUrl, '$releases/latest');
      updates.dispose();
    }
  });

  test('untrusted assets fall back to a manual release', () async {
    for (final data in [
      release(url: 'https://example.com/$setup'),
      release(url: '$releases/download/dev/$setup'),
      release(size: 0),
      release(size: 5000000000),
      release(digest: ''),
      release(digest: 'sha256:bogus'),
      release()..remove('assets'),
    ]) {
      final updates = AppUpdates(
        macOS: false,
        latest: () async => data,
        prepare: (_) => fail('Invalid installer metadata'),
      );
      await updates.check(download: true);
      expect(updates.ready, isFalse);
      expect(updates.availableVersion, version);
      expect(updates.status, contains('release page'));
      updates.dispose();
    }
  });

  test('failures reach the crash reporter with the step and reason', () async {
    final reports = <(String, Object)>[];
    final updates =
        AppUpdates(
            macOS: true,
            latest: () async => release(name: 'SpaceMan-macOS.dmg'),
            prepare: (_) async => throw const UpdateUnsupported(
              'installed app: signed by team none',
            ),
          )
          ..onFailure = (error, stack, {required step}) =>
              reports.add((step, error));
    addTearDown(updates.dispose);
    await updates.check(download: true);
    expect(updates.failed, isTrue);
    expect(updates.status, contains('cannot update itself'));
    expect(reports, hasLength(1));
    expect(reports.single.$1, 'prepare');
    expect(reports.single.$2.toString(), contains('signed by team none'));

    final broken =
        AppUpdates(
            macOS: true,
            latest: () async => release(name: 'SpaceMan-macOS.dmg'),
            prepare: (_) async =>
                throw const HttpException('Release unavailable.'),
          )
          ..onFailure = (error, stack, {required step}) =>
              reports.add((step, error));
    addTearDown(broken.dispose);
    await broken.check(download: true);
    expect(broken.failed, isTrue);
    expect(reports.last.$1, 'download');
    expect(reports.last.$2, isA<HttpException>());
  });

  test('an unsigned build says so instead of asking to move it', () async {
    final updates = AppUpdates(
      macOS: true,
      latest: () async => release(name: 'SpaceMan-macOS.dmg'),
      prepare: (_) async => throw const UpdateUnsupported(
        'installed app: signed by team not',
        unsigned: true,
      ),
    );
    addTearDown(updates.dispose);
    await updates.check(download: true);
    expect(updates.failed, isTrue);
    expect(updates.status, contains('not signed by Ontola'));
    expect(updates.status, isNot(contains('Applications')));
  });

  test('a failed swap is reported once at the next start', () async {
    final folder = Directory.systemTemp.createTempSync('swap-log-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final log = File('${folder.path}/update.log')
      ..writeAsStringSync(
        '2026-12-25T09:00:00Z could not move the old app aside: '
        'Operation not permitted\n',
      );
    final reports = <(String, Object)>[];
    final updates = AppUpdates(macOS: true, swapLog: log.path)
      ..onFailure = (error, stack, {required step}) =>
          reports.add((step, error));
    addTearDown(updates.dispose);
    await updates.reportFailedSwaps();
    await updates.reportFailedSwaps();
    expect(reports, hasLength(1));
    expect(reports.single.$1, 'swap');
    expect(reports.single.$2, isA<UpdateNotApplied>());
    expect('${reports.single.$2}', contains('Operation not permitted'));
    expect(log.existsSync(), isFalse);
  });

  test('a prepared update is applied only once, on real exit', () async {
    var installs = 0;
    var requests = 0;
    final updates = AppUpdates(
      macOS: false,
      latest: () async {
        requests++;
        return release();
      },
      prepare: (asset) async {
        expect(asset.version, version);
        expect(asset.sha256, 'a' * 64);
        expect(asset.size, 123);
        expect(asset.url.toString(), '$releases/download/v$version/$setup');
        return (
          install: ({bool relaunch = false}) async {
            expect(relaunch, isFalse);
            installs++;
          },
          discard: () async => fail('Unexpected discard'),
        );
      },
    );
    addTearDown(updates.dispose);
    await Future.wait([updates.check(download: true), updates.check()]);
    expect(updates.ready, isTrue);
    expect(installs, 0);
    await updates.check(download: true);
    expect(requests, 1);
    await updates.installOnExit();
    await updates.installOnExit();
    expect(installs, 1);
    expect(updates.ready, isFalse);
  });

  test(
    'cancelling while preparing or after staging discards the package',
    () async {
      for (final cancelEarly in [true, false]) {
        final started = Completer<void>();
        final finished = Completer<void>();
        var discarded = false;
        final updates = AppUpdates(
          macOS: false,
          latest: () async => release(),
          prepare: (_) async {
            started.complete();
            await finished.future;
            return (
              install: ({bool relaunch = false}) async =>
                  fail('Cancelled installer should not run'),
              discard: () async {
                discarded = true;
              },
            );
          },
        );
        final pending = updates.check(download: true);
        await started.future;
        if (cancelEarly) updates.cancelInstall();
        finished.complete();
        await pending;
        if (!cancelEarly) updates.cancelInstall();
        await updates.installOnExit();
        expect(discarded, isTrue);
        expect(updates.ready, isFalse);
        updates.dispose();
      }
    },
  );

  test(
    'failed checks can retry and portable installations stay manual',
    () async {
      var online = false;
      final updates = AppUpdates(
        macOS: false,
        latest: () async {
          if (!online) throw const SocketException('offline');
          return release();
        },
        prepare: (_) async => null,
      );
      addTearDown(updates.dispose);
      await updates.check(download: true);
      expect(updates.status, contains('Try again'));
      expect(updates.failed, isFalse, reason: 'No version known yet');
      expect(updates.busy, isFalse);
      online = true;
      await updates.check(download: true);
      expect(updates.status, contains('cannot update itself'));
      expect(updates.failed, isTrue);
      expect(updates.canInstall, isFalse);
      expect(updates.ready, isFalse);
      expect(updates.availableVersion, version);
    },
  );

  test('Restart to update installs once and reopens SpaceMan', () async {
    final relaunches = <bool>[];
    final updates = AppUpdates(
      macOS: false,
      latest: () async => release(),
      prepare: (_) async => (
        install: ({bool relaunch = false}) async => relaunches.add(relaunch),
        discard: () async => fail('Unexpected discard'),
      ),
    );
    addTearDown(updates.dispose);
    expect(await updates.installNow(), isFalse);
    await updates.check(download: true);
    expect(updates.showBanner, isTrue);
    expect(await updates.installNow(), isTrue);
    await updates.installOnExit();
    expect(relaunches, [true]);
  });

  test('Later hides the banner until a newer version', () async {
    var tag = 'v$version';
    final updates = AppUpdates(
      macOS: false,
      latest: () async => release(tag: tag),
    );
    addTearDown(updates.dispose);
    await updates.check();
    expect(updates.showBanner, isTrue);
    updates.dismiss();
    expect(updates.showBanner, isFalse);
    await updates.check();
    expect(updates.showBanner, isFalse);
    tag = 'v9.11.0';
    await updates.check();
    expect(updates.showBanner, isTrue);
  });

  test('macOS looks for the disk image, not the Windows installer', () async {
    const dmg = 'SpaceMan-macOS.dmg';
    for (final (name, found) in [(dmg, true), (setup, false)]) {
      final updates = AppUpdates(
        macOS: true,
        latest: () async => release(name: name),
        prepare: (asset) async {
          expect(asset.url.toString(), '$releases/download/v$version/$dmg');
          return (
            install: ({bool relaunch = false}) async {},
            discard: () async {},
          );
        },
      );
      await updates.check(download: true);
      expect(updates.ready, found);
      updates.dispose();
    }
  });
}
