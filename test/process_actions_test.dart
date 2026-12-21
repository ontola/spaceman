import 'dart:io' show pid;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/src/rust/core/performance.dart';
import 'package:spaceman/src/rust/frb_generated.dart';
import 'package:spaceman/widgets/process_history_chart.dart';

class _MockApi extends Fake implements RustLibApi {
  final ended = <(int, String)>[];
  bool fail = false;

  @override
  Future<void> crateApiPerformanceEndProcess({
    required int pid,
    required String instanceId,
  }) async {
    ended.add((pid, instanceId));
    if (fail) throw Exception('The process has exited.');
  }
}

const _path = r'C:\Program Files\Editor\Editor.exe';
ProcessResourceLoad _process(
  int number, {
  String? id = 'one',
  String? path = _path,
  double cpu = 32,
}) => ProcessResourceLoad(
  name: 'Editor.exe',
  pid: number,
  appId: 'editor',
  startedAt: 10,
  instanceId: id,
  executablePath: path,
  cpuPercent: cpu,
);

ProcessHistoryFrame _frame(
  int second,
  List<ProcessResourceLoad> processes, {
  bool restored = false,
}) => ProcessHistoryFrame(
  time: DateTime(2026, 12, 12, 0, 0, second),
  processes: processes,
  restored: restored,
);

Future<void> _display(
  WidgetTester tester,
  List<ProcessHistoryFrame> frames, {
  HistoryScope scope = HistoryScope.processes,
  bool compact = true,
  VoidCallback? onToggleSize,
}) async {
  tester.view.physicalSize = const Size(1120, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProcessHistoryChart.panel(
            frames: frames,
            scope: scope,
            metric: HistoryMetric.cpu,
            compact: compact,
            onToggleSize: onToggleSize,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(
  WidgetTester tester,
  Finder finder, {
  int buttons = kPrimaryMouseButton,
}) async {
  await tester.tap(finder, kind: PointerDeviceKind.mouse, buttons: buttons);
  await tester.pumpAndSettle();
}

/// A secondary click opens the process menu.
Future<void> _menu(WidgetTester tester, Finder finder) =>
    _tap(tester, finder, buttons: kSecondaryMouseButton);

bool _enabled(WidgetTester tester, String label) => tester
    .widget<PopupMenuItem>(
      find.ancestor(
        of: find.text(label),
        matching: find.byWidgetPredicate((w) => w is PopupMenuItem),
      ),
    )
    .enabled;

void main() {
  final api = _MockApi();
  setUpAll(() => RustLib.initMock(api: api));
  setUp(() {
    api.ended.clear();
    api.fail = false;
  });
  const end = 'End process…';
  final plot = find.byKey(const ValueKey('process-history-plot'));

  testWidgets(
    'a compact process opens a menu and copies its exact path while the graph still expands',
    (tester) async {
      var expanded = false;
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await _display(tester, [
        _frame(0, [_process(9021)]),
      ], onToggleSize: () => expanded = true);
      await _menu(tester, find.text('Editor.exe · 9021'));
      expect(expanded, isFalse);
      expect(find.text('Editor.exe · PID 9021'), findsOneWidget);
      expect(find.text(_path), findsOneWidget);
      expect(find.textContaining('Show in '), findsOneWidget);
      await _tap(tester, find.text('Copy path'));
      expect(copied, _path);
      await _menu(tester, find.text('Editor.exe · 9021'));
      await _tap(tester, find.text('Copy PID'));
      expect(copied, '9021');
      await _tap(tester, plot);
      expect(expanded, isTrue);
    },
  );

  testWidgets(
    'a normal click targets the process at that time without holding the timeline',
    (tester) async {
      await _display(tester, [
        _frame(0, [_process(9021, cpu: 65), _process(9022, id: 'two', cpu: 4)]),
        _frame(2, [_process(9021, cpu: 4), _process(9022, id: 'two', cpu: 65)]),
      ], compact: false);
      final rect = tester.getRect(plot);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      for (final (x, number) in [
        (rect.left + 2, 9021),
        (rect.right - 2, 9022),
      ]) {
        final point = Offset(x, rect.center.dy);
        await mouse.moveTo(point);
        await tester.pump();
        await mouse.down(point);
        await tester.pump();
        expect(find.text('Copy PID'), findsNothing);
        await mouse.up();
        await tester.pumpAndSettle();
        expect(find.text('Editor.exe · PID $number'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await mouse.moveTo(Offset.zero);
        await tester.pumpAndSettle();
        expect(find.text('Latest · 00:00:02'), findsOneWidget);
        expect(find.text('Live').hitTestable(), findsNothing);
      }
      await mouse.removePointer();
      expect(api.ended, isEmpty);
    },
  );

  testWidgets(
    'the hover and click target stay aligned as the graph moves under a stationary mouse',
    (tester) async {
      final frames = [
        for (final second in [0, 2])
          _frame(second, [
            _process(9021, cpu: 65),
            _process(9022, id: 'two', cpu: 4),
          ]),
      ];
      await _display(tester, frames, compact: false);
      final rect = tester.getRect(plot);
      final point = Offset(rect.right - 2, rect.center.dy);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(point);
      await tester.pump();
      expect(find.text('Editor.exe · 9021  65%'), findsOneWidget);

      await _display(tester, [
        ...frames,
        _frame(4, [_process(9021, cpu: 4), _process(9022, id: 'two', cpu: 65)]),
      ], compact: false);
      expect(find.text('Editor.exe · 9022  65%'), findsOneWidget);
      await mouse.down(point);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(find.text('Editor.exe · PID 9022'), findsOneWidget);
      await mouse.removePointer();
    },
  );

  testWidgets(
    'typing in an open process search preserves its readings and ranking across live updates',
    (tester) async {
      final frames = [
        for (final second in [0, 2])
          _frame(second, [
            _process(9021, cpu: 20),
            _process(9022, id: 'two', cpu: 15),
          ]),
      ];
      await _display(tester, frames, compact: false);
      await _tap(tester, find.byTooltip('Find a process'));

      void expectSnapshot() {
        expect(find.text('CPU · 00:00:02'), findsOneWidget);
        expect(
          tester.getTopLeft(find.text('PID 9021')).dy,
          lessThan(tester.getTopLeft(find.text('PID 9022')).dy),
        );
        for (final (pid, usage) in [(9021, '20%'), (9022, '15%')]) {
          final row = find.ancestor(
            of: find.text('PID $pid'),
            matching: find.byType(ListTile),
          );
          expect(
            find.descendant(of: row, matching: find.text(usage)),
            findsOneWidget,
          );
        }
      }

      expectSnapshot();
      await _display(tester, [
        ...frames,
        _frame(4, [_process(9021, cpu: 4), _process(9022, id: 'two', cpu: 65)]),
      ], compact: false);
      await tester.enterText(find.byType(TextField), 'Edit');
      await tester.pumpAndSettle();
      expectSnapshot();
    },
  );

  testWidgets(
    'a right click on a band targets the displayed instance and requires confirmation',
    (tester) async {
      await _display(tester, [
        _frame(0, [_process(9021)]),
        _frame(2, [_process(9021)]),
      ], compact: false);
      final rect = tester.getRect(plot);
      await tester.tapAt(
        rect.bottomCenter - const Offset(0, 12),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.text(end));
      expect(find.textContaining('Unsaved work'), findsOneWidget);
      expect(api.ended, isEmpty);
      await _tap(tester, find.text('Cancel'));
      expect(api.ended, isEmpty);
      await _tap(
        tester,
        find.text('Editor.exe · 9021'),
        buttons: kSecondaryMouseButton,
      );
      await _tap(tester, find.text(end));
      await _tap(tester, find.text('End process'));
      expect(api.ended, [(9021, 'one')]);
    },
  );

  testWidgets('new samples cannot retarget an open confirmation', (
    tester,
  ) async {
    await _display(tester, [
      _frame(0, [_process(9021)]),
    ]);
    await _menu(tester, find.text('Editor.exe · 9021'));
    await _tap(tester, find.text(end));
    await _display(tester, [
      _frame(2, [_process(9021, id: 'two')]),
    ]);
    await _tap(tester, find.text('End process'));
    // Native validation will reject this old ID if the process has exited.
    expect(api.ended, [(9021, 'one')]);
  });

  testWidgets('archive-only, unknown and own processes cannot be ended', (
    tester,
  ) async {
    for (final p in [
      _process(9021, id: null, path: null),
      _process(pid),
      _process(9022, path: null),
    ]) {
      await _display(tester, [
        _frame(0, [p], restored: p.pid == 9022),
      ]);
      await _menu(tester, find.text('Editor.exe · ${p.pid}').hitTestable());
      expect(_enabled(tester, end), isFalse);
      expect(_enabled(tester, 'Copy path'), p.executablePath != null);
      expect(_enabled(tester, 'Copy PID'), isTrue);
      await tester.tapAt(const Offset(2, 2));
      await tester.pumpAndSettle();
    }
    expect(api.ended, isEmpty);
  });

  testWidgets(
    'a recycled PID even in the same second cannot enable a historical target',
    (tester) async {
      await _display(tester, [
        _frame(0, [
          _process(9021, id: 'old', path: null, cpu: 88),
        ], restored: true),
        _frame(2, [_process(9021, id: 'new', cpu: 1)]),
      ]);
      final names = find.text('Editor.exe · 9021');
      expect(names, findsNWidgets(2));
      await _menu(tester, names.first);
      expect(_enabled(tester, end), isFalse);
      expect(_enabled(tester, 'Copy path'), isFalse);
      expect(find.text('Historical sample only'), findsOneWidget);
    },
  );

  testWidgets(
    'a held archive reading finds the file only for a matching live instance',
    (tester) async {
      await _display(tester, [
        _frame(0, [_process(9021, path: null)], restored: true),
        _frame(2, [_process(9021)]),
      ], compact: false);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(tester.getRect(plot).centerLeft + const Offset(1, 0));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await mouse.removePointer();
      await tester.pumpAndSettle();
      expect(find.text('00:00:00'), findsNWidgets(2)); // Axis and held legend.
      expect(find.text('Live').hitTestable(), findsOneWidget);
      await _menu(tester, find.text('Editor.exe · 9021').hitTestable());
      expect(find.text(_path), findsOneWidget);
      expect(_enabled(tester, end), isTrue);
    },
  );

  testWidgets(
    'applications require selecting an individual process and report native failures',
    (tester) async {
      api.fail = true;
      await _display(tester, [
        _frame(0, [_process(9021, cpu: 2), _process(9022, id: 'two')]),
      ], scope: HistoryScope.applications);
      await _tap(tester, find.text('Editor.exe'));
      expect(find.text(end), findsNothing);
      expect(
        tester.getTopLeft(find.text('PID 9022 · Editor.exe')).dy,
        lessThan(tester.getTopLeft(find.text('PID 9021 · Editor.exe')).dy),
      );
      await _tap(tester, find.text('PID 9022 · Editor.exe'));
      await _tap(tester, find.text(end));
      await _tap(tester, find.text('End process'));
      expect(api.ended, [(9022, 'two')]);
      expect(find.textContaining('The process has exited.'), findsOneWidget);
    },
  );

  testWidgets('the search list has actions for processes outside the top six', (
    tester,
  ) async {
    await _display(tester, [
      _frame(0, [
        for (int i = 0; i < 9; i++)
          _process(9021 + i, cpu: 10.0 - i, id: 'i$i'),
      ]),
    ], compact: false);
    await _tap(tester, find.byTooltip('Find a process'));
    await tester.enterText(find.byType(TextField), '9029');
    await tester.pumpAndSettle();
    await _tap(tester, find.byTooltip('Process actions'));
    expect(find.text('Editor.exe · PID 9029'), findsOneWidget);
  });

  testWidgets('a click opens usage details with history and actions', (
    tester,
  ) async {
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = call.arguments['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await _display(tester, [
      _frame(0, [_process(9021, cpu: 10)]),
      _frame(2, [_process(9021, cpu: 30)]),
      _frame(4, [_process(9022, cpu: 5, id: 'two')]),
      _frame(6, [_process(9021, cpu: 20)]),
    ]);
    await _tap(tester, find.text('Editor.exe · 9021'));
    expect(find.text('Editor.exe · PID 9021'), findsOneWidget);
    expect(find.text(_path), findsOneWidget);
    expect(find.byKey(const ValueKey('process-details-cpu')), findsOneWidget);
    expect(find.textContaining('Peak 30%'), findsOneWidget);
    expect(find.text('Follow process'), findsNothing);
    await _tap(tester, find.text('Copy path'));
    expect(copied, _path);
    await _tap(tester, find.text(end));
    await _tap(tester, find.text('End process'));
    expect(api.ended, [(9021, 'one')]);
    expect(tester.takeException(), isNull);
  });
}
