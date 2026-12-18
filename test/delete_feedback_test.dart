import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/app_model.dart';
import 'package:spaceman/src/rust/api/spaceman.dart';
import 'package:spaceman/widgets/delete_status_bar.dart';
import 'package:spaceman/widgets/selection_bar.dart';

import 'support/fake_core.dart';

void main() {
  final core = setUpFakes();

  Future<void> remove(WidgetTester tester, DeleteReport report) async {
    core.reset(files: {'archive': 5000, 'notes': 0});
    core.deleteReport = (_) => report;
    final model = AppModel()
      ..root = core.root
      ..rootNode = core.node(core.root);
    addTearDown(model.dispose);
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    unawaited(
      confirmAndDelete(
        tester.element(find.byType(Scaffold)),
        model,
        items: [
          for (final path in report.deleted) core.node(path),
          for (final failure in report.failed) core.node(failure.path),
        ],
        permanent: true,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete permanently'));
    await tester.pumpAndSettle();
  }

  testWidgets('a different scan explains how to retry and keeps Details', (
    tester,
  ) async {
    const reason = 'item is outside the scanned folder';
    const path = '/home/u/archive';
    await remove(
      tester,
      const DeleteReport(
        deleted: [],
        freed: 0,
        failed: [FailedDelete(path: path, reason: reason)],
      ),
    );
    expect(find.textContaining('Nothing removed.'), findsOneWidget);
    expect(find.textContaining('outside the scanned folder'), findsOneWidget);
    expect(find.textContaining('Scan the correct drive'), findsOneWidget);
    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(find.text(path), findsOneWidget);
    expect(find.text(reason), findsOneWidget);
  });

  testWidgets('partial removal reports freed bytes even for a failed folder', (
    tester,
  ) async {
    await remove(
      tester,
      const DeleteReport(
        deleted: [],
        freed: 3000,
        failed: [FailedDelete(path: '/home/u/archive', reason: 'in use')],
      ),
    );
    expect(
      find.text('Removed 3.0 KB. 1 could not be removed.'),
      findsOneWidget,
    );
  });

  testWidgets('a zero-byte success still counts in a mixed result', (
    tester,
  ) async {
    await remove(
      tester,
      const DeleteReport(
        deleted: ['/home/u/notes'],
        freed: 0,
        failed: [FailedDelete(path: '/home/u/archive', reason: 'in use')],
      ),
    );
    expect(
      find.text('Removed 1 item. 1 could not be removed.'),
      findsOneWidget,
    );
  });

  testWidgets('the app stays usable while removing, with progress below', (
    tester,
  ) async {
    core.reset(files: {'archive': 5000, 'notes': 0});
    core.deleteGate = Completer();
    core.deleteSteps = [
      const DeleteProgress(
        done: 1,
        total: 2,
        freed: 0,
        filesDone: 1,
        filesTotal: 4,
        current: '/home/u/archive/big.bin',
      ),
    ];
    final model = AppModel()
      ..root = core.root
      ..rootNode = core.node(core.root);
    addTearDown(model.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: model,
            builder: (context, _) => Column(
              children: [
                const Expanded(child: Text('Explore')),
                DeleteStatusBar(model: model),
              ],
            ),
          ),
        ),
      ),
    );
    unawaited(
      confirmAndDelete(
        tester.element(find.text('Explore')),
        model,
        items: [core.node('/home/u/archive'), core.node('/home/u/notes')],
        permanent: true,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete permanently'));
    // The confirmation closes; the bar's progress keeps animating.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    // No dialog in the way: only the bar at the bottom.
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Deleting 1 of 2'), findsOneWidget);
    expect(find.text('/home/u/archive/big.bin'), findsOneWidget);

    await tester.tap(find.text('Stop'));
    await tester.pump();
    expect(core.cancelledDeletes, 1);
    expect(find.text('Stopping after this file...'), findsOneWidget);

    core.deleteGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Stop'), findsNothing);
    expect(find.text('Removed 5.0 KB'), findsOneWidget);
  });
}
