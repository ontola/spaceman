import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sentry/sentry.dart';
import 'package:spaceman/diagnostics.dart';
import 'package:spaceman/widgets/feedback.dart';

class _Outbox implements Transport {
  final events = <Map<String, dynamic>>[];
  bool online = true;

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    if (!online) return SentryId.empty();
    for (final item in envelope.items) {
      if (item.header.type == 'client_report') continue;
      final data = await item.dataFactory();
      events.add(jsonDecode(utf8.decode(data)) as Map<String, dynamic>);
    }
    return envelope.header.eventId;
  }
}

void main() {
  test('feedback is sent with crash reports off, errors are not', () async {
    final outbox = _Outbox();
    var crashReports = false;
    final diagnostics = Diagnostics(
      version: '1.2.3',
      crashReports: () => crashReports,
      configure: (options) => options.transport = outbox,
    );
    final flutterOnError = FlutterError.onError;
    final platformOnError = PlatformDispatcher.instance.onError;
    addTearDown(() async {
      FlutterError.onError = flutterOnError;
      PlatformDispatcher.instance.onError = platformOnError;
      await Sentry.close();
    });
    await diagnostics.start();
    expect(outbox.events, isEmpty);

    final context = feedbackContext(version: '1.2.3', screen: 'Explore');
    await diagnostics.sendFeedback(message: 'Nice', context: context);
    final feedback = outbox.events.single;
    expect(feedback['level'], 'info');
    // The title goes into alert emails, so it holds no user text.
    expect((feedback['message'] as Map)['formatted'], 'Feedback (Explore)');
    expect(feedback['tags'], {'soort': 'feedback', ...context});
    expect(feedback, isNot(contains('user')));
    final fingerprint = feedback['fingerprint'] as List;
    expect(fingerprint.first, 'feedback');
    // Nothing about the device, language or time zone goes along unseen.
    final contexts = feedback['contexts'] as Map;
    expect(contexts.keys, unorderedEquals(['trace', feedbackContextKey]));
    expect(contexts[feedbackContextKey], {'message': 'Nice'});

    outbox.events.clear();
    await diagnostics.sendFeedback(
      message: 'Slow scan\nOn my NAS /Volumes/x',
      contact: 'ann@example.com',
      context: context,
    );
    final withContact = outbox.events.single;
    expect(withContact['fingerprint'], isNot(fingerprint));
    expect(withContact, isNot(contains('user')));
    // Feedback is not scrubbed: the user wrote it and saw what goes along.
    expect((withContact['contexts'] as Map)[feedbackContextKey], {
      'message': 'Slow scan\nOn my NAS /Volumes/x',
      'email': 'ann@example.com',
    });

    outbox.events.clear();
    await diagnostics.sendFeedback(
      message: 'Hi',
      contact: 'Ann on Signal',
      context: context,
    );
    expect((outbox.events.single['contexts'] as Map)[feedbackContextKey], {
      'message': 'Hi',
      'contact': 'Ann on Signal',
    });

    outbox.events.clear();
    await Sentry.captureException(Exception('off'));
    expect(outbox.events, isEmpty);

    crashReports = true;
    await Sentry.captureException(Exception('Cannot open /Users/ann/My plan'));
    final error = outbox.events.single;
    expect(jsonEncode(error), isNot(contains('plan')));
    expect((error['contexts'] as Map).keys, isNot(contains('culture')));
    expect((error['contexts'] as Map).keys, contains('os'));
    expect(
      (error['contexts'] as Map).keys,
      isNot(contains(feedbackContextKey)),
    );

    outbox.online = false;
    await expectLater(
      diagnostics.sendFeedback(message: 'Nice', context: context),
      throwsA(isA<FeedbackNotSent>()),
    );
  });

  test('names with spaces or quotes do not slip through', () {
    for (final (text, clean) in [
      ('Cannot open /Users/ann/My plans.txt', 'Cannot open <path>'),
      (
        "Deletion failed, path = '/Users/ann/Ann's plans.txt' "
            '(OS Error: Permission denied, errno = 13)',
        "Deletion failed, path = '<path>' "
            '(OS Error: Permission denied, errno = 13)',
      ),
      (r'Access denied: C:\My Docs\Tax 2026.pdf', 'Access denied: <path>'),
      (r'Access denied: \\nas\My Docs\a.pdf', 'Access denied: <path>'),
      ('At file:///Users/ann/a%20b.txt', 'At <path>'),
      ('Not found: ~/My plans.txt', 'Not found: <path>'),
      (
        'FormatException: Bad JSON\n{"name": "secret"}',
        'FormatException: Bad JSON',
      ),
    ]) {
      expect(scrubText(text), clean);
    }
  });

  test('error reports never carry file paths', () {
    expect(
      scrubText(
        "PathNotFoundException: Cannot open file, path = '/Users/ann/Secret plans.txt'",
      ),
      "PathNotFoundException: Cannot open file, path = '<path>'",
    );
    expect(
      scrubText(r'Access denied: C:\Users\ann\x.doc'),
      'Access denied: <path>',
    );
    expect(
      scrubText('see https://github.com/ontola/spaceman'),
      'see https://github.com/ontola/spaceman',
    );
    expect(
      scrubText('package:spaceman/main.dart'),
      'package:spaceman/main.dart',
    );

    final event = scrub(
      SentryEvent(
        serverName: 'anns-macbook',
        exceptions: [
          SentryException(
            type: 'FileSystemException',
            value: 'Deletion failed, path = /home/ann/photos',
            stackTrace: SentryStackTrace(
              frames: [
                SentryStackFrame(
                  absPath: '/home/ann/dev/spaceman/lib/main.dart',
                  fileName: '/home/ann/dev/spaceman/lib/main.dart',
                ),
                SentryStackFrame(absPath: 'package:spaceman/app_model.dart'),
              ],
            ),
          ),
        ],
      ),
    );
    expect(event.serverName, isNull);
    final exception = event.exceptions!.single;
    expect(exception.value, 'Deletion failed, path = <path>');
    expect(exception.stackTrace!.frames.first.absPath, 'main.dart');
    expect(
      exception.stackTrace!.frames.last.absPath,
      'package:spaceman/app_model.dart',
    );
  });

  testWidgets('feedback shows and sends only what the user sees', (
    tester,
  ) async {
    Map<String, Object?>? sent;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showFeedback(
                context,
                send: ({required message, contact, required context}) async {
                  sent = {
                    'message': message,
                    'contact': contact,
                    'context': context,
                  };
                },
                details: {'version': '1.2.3', 'screen': 'Explore'},
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(
      find.text('Sent along: version: 1.2.3 · screen: Explore'),
      findsOneWidget,
    );
    final send = find.widgetWithText(FilledButton, 'Send');
    expect(tester.widget<FilledButton>(send).onPressed, isNull);
    await tester.enterText(find.byType(TextField).first, 'Treemap is great');
    await tester.pump();
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(sent, {
      'message': 'Treemap is great',
      'contact': null,
      'context': {'version': '1.2.3', 'screen': 'Explore'},
    });
    expect(find.text('Thanks! Your feedback was sent.'), findsOneWidget);
  });
}
