import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sentry/sentry.dart';
import 'package:spaceman/diagnostics.dart';
import 'package:spaceman/widgets/feedback.dart';

void main() {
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
                details: {'app.version': '1.2.3', 'screen': 'Explore'},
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
      find.text('Sent along: app.version: 1.2.3 · screen: Explore'),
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
      'context': {'app.version': '1.2.3', 'screen': 'Explore'},
    });
    expect(find.text('Thanks! Your feedback was sent.'), findsOneWidget);
  });
}
