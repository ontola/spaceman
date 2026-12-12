import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/app_model.dart';
import 'package:spaceman/src/rust/api/spaceman.dart';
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
}
