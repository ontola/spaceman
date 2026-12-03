import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:spaceman/updater.dart';

import 'support/fake_core.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The binding fakes every HTTP request; these talk to a local server.
  HttpOverrides.global = null;

  test('compares versions', () {
    expect(compareVersions('0.3.0', '0.2.0'), greaterThan(0));
    expect(compareVersions('0.10.0', '0.9.9'), greaterThan(0));
    expect(compareVersions('0.2.0', '0.2.0'), 0);
    expect(compareVersions('0.2', '0.2.0'), 0);
    expect(compareVersions('0.2.0+5', '0.2.0'), 0);
    expect(compareVersions('0.3.0-dev', '0.3.0'), lessThan(0));
    expect(compareVersions('0.3.0-dev', '0.2.9'), greaterThan(0));
    expect(compareVersions('1.0.0', '0.99.99'), greaterThan(0));
  });

  group('with a feed', () {
    late HttpServer server;
    late Directory tmp;
    late Map<String, Object?> feed;
    var feedStatus = 200;
    final payload = utf8.encode('new SpaceMan');

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('spaceman_update');
      PathProviderPlatform.instance = FakePathProvider(tmp.path);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      feedStatus = 200;
      feed = {
        'version': '0.3.0',
        'notes': 'https://example.org/notes',
        'assets': {
          for (final key in ['macos', 'windows', 'android', 'linux-appimage'])
            key: {
              'url': '$base/asset',
              'sha256': '${sha256.convert(payload)}',
              'size': payload.length,
            },
        },
      };
      server.listen((req) {
        if (req.uri.path == '/feed.json') {
          req.response.statusCode = feedStatus;
          if (feedStatus == 200) req.response.write(jsonEncode(feed));
        } else {
          req.response.add(payload);
        }
        req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
      tmp.deleteSync(recursive: true);
    });

    Updater updater(String current) =>
        Updater(feed: 'http://127.0.0.1:${server.port}/feed.json')
          ..currentVersion = current;

    test('finds a newer version', () async {
      final u = updater('0.2.0');
      await u.check();
      expect(u.status, UpdateStatus.available);
      expect(u.latest!.version, '0.3.0');
      expect(u.latest!.notesUrl, 'https://example.org/notes');
    });

    test('is up to date with the same or a newer version', () async {
      final u = updater('0.3.0');
      await u.check();
      expect(u.status, UpdateStatus.upToDate);
      expect(u.latest, isNull);
      final dev = updater('0.4.0');
      await dev.check();
      expect(dev.status, UpdateStatus.upToDate);
    });

    test('is up to date before any release has a feed', () async {
      feedStatus = 404;
      final u = updater('0.2.0');
      await u.check();
      expect(u.status, UpdateStatus.upToDate);
    });

    test('a broken feed shows no update', () async {
      feedStatus = 500;
      final u = updater('0.2.0');
      await u.check();
      expect(u.status, UpdateStatus.failed);
      expect(u.latest, isNull);
    });

    test('downloads and checks the hash', () async {
      final u = updater('0.2.0');
      await u.check();
      await u.download();
      expect(u.status, UpdateStatus.ready, reason: u.error);
    });

    test('rejects a download that does not match the feed', () async {
      ((feed['assets']! as Map)['linux-appimage'] as Map)['sha256'] =
          '${sha256.convert(utf8.encode('something else'))}';
      final u = updater('0.2.0');
      await u.check();
      await u.download();
      expect(u.status, UpdateStatus.failed);
      expect(u.error, contains('damaged'));
      expect(u.latest, isNotNull);
    });
  });
}
