import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:spaceman/app_model.dart';
import 'package:spaceman/batteries.dart';
import 'package:spaceman/drives.dart';
import 'package:spaceman/format.dart';
import 'package:spaceman/main.dart';
import 'package:spaceman/platform.dart';
import 'package:spaceman/src/rust/api/spaceman.dart';
import 'package:spaceman/widgets/item_actions.dart';
import 'package:spaceman/widgets/logo.dart';
import 'package:spaceman/widgets/not_scanned.dart';
import 'package:spaceman/widgets/scan_header.dart';
import 'package:spaceman/widgets/sidebar.dart';
import 'package:spaceman/widgets/treemap.dart';

import 'support/fake_core.dart';

void main() {
  final core = setUpFakes();
  late Directory tmp;
  late AppModel model;

  String at(String rel) => '${core.root}/$rel';

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('spaceman_widgets');
    PathProviderPlatform.instance = FakePathProvider(tmp.path);
    core.reset(
      root: '${tmp.path}/home',
      files: {
        'Movies/film.mkv': 6000000,
        'Movies/clip.mov': 1000000,
        'code/app/target/x': 3000000,
        'code/lib/target/x': 2000000,
        'notes.txt': 500,
      },
    );
    Directory(core.root).createSync();
    core.cachedScanAt = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 120;
    core.disk = const DiskSpace(total: 100000000, free: 40000000);
    model = AppModel();
  });

  tearDown(() async {
    model.dispose();
    // The model saves files without awaiting (view, last root, prefs), and
    // such a write can land while the folder is being deleted. Give those
    // writes time to finish instead of failing on "Directory not empty".
    for (var attempt = 0; ; attempt++) {
      try {
        tmp.deleteSync(recursive: true);
        return;
      } on FileSystemException {
        if (attempt >= 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  /// Starts the app on a [width] wide window with a finished scan, showing
  /// the treemap (the default) or the [list].
  Future<void> start(
    WidgetTester tester, {
    double width = 1600,
    bool list = false,
  }) async {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await model.init();
      core.scan!.add(scanUpdate(files: 5, elapsedMs: 1500, done: true));
      await pumpEventQueue();
    });
    if (list) model.treemap = false;
    await tester.pumpWidget(SpaceManApp(model: model));
    await tester.pumpAndSettle();
  }

  Finder rowOf(String name) =>
      find.ancestor(of: find.text(name), matching: find.byType(ListTile));

  group('home', () {
    testWidgets('wide windows get a sidebar with the tabs', (tester) async {
      core.suggestionList = [suggestion(core, at('Movies'))];
      await start(tester);
      expect(find.byType(Sidebar), findsOneWidget);
      for (final tab in [
        'Explore',
        'Clean up',
        'Do not touch',
        'PERFORMANCE',
      ]) {
        expect(find.text(tab), findsOneWidget);
      }
      final sidebar = find.byType(Sidebar);
      final logo = find.descendant(
        of: sidebar,
        matching: find.byType(SpaceManLogo),
      );
      expect(tester.getCenter(logo).dx, tester.getCenter(sidebar).dx);
      expect(tester.getSize(logo).width, 80);
      // How much there is to gain sits on the Clean up tab.
      final gain = formatBytes(core.suggestionList.single.node.size);
      expect(find.widgetWithText(Badge, gain), findsOneWidget);
    });

    testWidgets('Batteries stays above Performance as drives scroll', (
      tester,
    ) async {
      debugDrives = () => [
        for (var i = 0; i < 40; i++)
          Drive(path: '/drive$i', name: 'Drive $i', total: 100, free: 50),
      ];
      addTearDown(() => debugDrives = () => const []);
      await start(tester);
      await tester.runAsync(
        () => model.batteries.record([
          const Battery('MacBook', BatteryKind.laptop, 75),
        ], DateTime.now()),
      );
      await tester.pumpAndSettle();
      final batteries = find.text('BATTERIES');
      final performance = find.text('PERFORMANCE');
      final charts = find.descendant(
        of: find.byType(Sidebar),
        matching: find.byWidgetPredicate(
          (w) => w is SizedBox && w.width == 70 && w.height == 18,
        ),
      );
      expect(charts, findsAtLeastNWidgets(3));
      final x = tester.getTopLeft(charts.first).dx;
      for (final chart in charts.evaluate()) {
        expect(tester.getTopLeft(find.byWidget(chart.widget)).dx, x);
      }
      final position = tester.getTopLeft(batteries);
      expect(position.dx, tester.getTopLeft(performance).dx);
      expect(
        tester.getBottomLeft(find.text('MacBook')).dy,
        closeTo(tester.getTopLeft(performance).dy, 24),
      );
      final drive = find.descendant(
        of: find.byType(Sidebar),
        matching: find.text('Drive 0'),
      );
      final before = tester.getTopLeft(drive).dy;
      await tester.drag(drive, const Offset(0, -250));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(drive).dy, lessThan(before));
      expect(tester.getTopLeft(batteries), position);
    });

    testWidgets('the sidebar lists drives and opens them', (tester) async {
      final other = Directory('${tmp.path}/usb')..createSync();
      final mainPath = core.root;
      debugDrives = () => [
        Drive(path: mainPath, name: 'Main', total: 400, free: 100, main: true),
        Drive(path: other.path, name: 'USB', total: 100, free: 95),
      ];
      addTearDown(() => debugDrives = () => const []);
      await start(tester);
      final sidebar = find.byType(Sidebar);
      Finder inSidebar(Finder f) => find.descendant(of: sidebar, matching: f);
      expect(inSidebar(find.text('Main')), findsOneWidget);
      expect(inSidebar(find.text('75%')), findsOneWidget);
      expect(inSidebar(find.text('5%')), findsOneWidget);

      final scan = core.scan;
      final folder = core.idOf(at('code/app'));
      model.open(folder);
      await tester.pumpAndSettle();
      await tester.tap(inSidebar(find.text('Main')));
      await tester.pumpAndSettle();
      expect(model.currentId, 0);
      expect(model.backId, folder);
      expect(core.scan, same(scan));
      await tester.tap(inSidebar(find.text('Main')));
      await tester.pumpAndSettle();
      expect(model.backId, folder);
      expect(core.scan, same(scan));

      // The pinned section lines up with the scrollable sections.
      expect(
        tester.getTopLeft(inSidebar(find.text('PERFORMANCE'))).dx,
        tester.getTopLeft(inSidebar(find.text('DRIVES'))).dx,
      );
      await tester.tap(inSidebar(find.text('PERFORMANCE')));
      await tester.pumpAndSettle();
      expect(model.tab, AppModel.performanceTab);
      // The scanned drive folds up while Performance shows.
      expect(inSidebar(find.text('Explore')), findsNothing);

      // A drive opens in Explore.
      core.reset(root: other.path, files: {'usb.bin': 4000000});
      await tester.tap(inSidebar(find.text('USB')));
      for (var i = 0; i < 40 && model.root != other.path; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      expect(model.root, other.path);
      expect(model.tab, 0);
      await tester.pump();
      expect(inSidebar(find.text('Explore')), findsOneWidget);
    });

    testWidgets('scanned folders stay in the sidebar with their size', (
      tester,
    ) async {
      await start(tester);
      final sidebar = find.byType(Sidebar);
      Finder inSidebar(Finder f) => find.descendant(of: sidebar, matching: f);
      final size = model.rootNode!.size;
      expect(model.folders, {core.root: size});
      expect(inSidebar(find.text('home')), findsOneWidget);
      expect(inSidebar(find.text(formatBytes(size))), findsOneWidget);

      // A restart brings it back, size and all.
      final again = AppModel();
      addTearDown(again.dispose);
      await tester.runAsync(again.init);
      expect(again.folders, {core.root: size});

      model.removeFolder(core.root);
      expect(model.folders, isEmpty);
    });

    testWidgets('narrow windows get a bottom bar', (tester) async {
      await start(tester, width: 400);
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(find.byType(NavigationRail), findsNothing);
    });

    testWidgets(
      'Android Performance and battery history work without file access',
      (tester) async {
        await start(tester, width: 390);
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        await tester.runAsync(
          () => model.batteries.record([
            const Battery(
              'This device',
              BatteryKind.device,
              73,
              state: ChargeState.charging,
              remainingMinutes: 168,
            ),
          ], DateTime.now()),
        );
        model.showAccessIntro();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Open Performance without file access'));
        await tester.pumpAndSettle();
        expect(find.text('Performance'), findsOneWidget);
        expect(find.text('73%'), findsOneWidget);
        expect(find.textContaining('2h48', findRichText: true), findsOneWidget);
        expect(find.byIcon(Icons.bolt), findsOneWidget);
        await tester.tap(find.text('This device'));
        await tester.pumpAndSettle();
        expect(find.text('Battery level · Last 15 min'), findsOneWidget);
        expect(model.access, DiskAccess.undecided);
        debugDefaultTargetPlatformOverride = null;
      },
    );

    testWidgets('asks about access first when undecided', (tester) async {
      await start(tester);
      model.showAccessIntro();
      await tester.pumpAndSettle();
      expect(find.text('Continue without Full Disk Access'), findsOneWidget);
      await tester.tap(find.text('Continue without Full Disk Access'));
      await tester.pumpAndSettle();
      expect(model.access, DiskAccess.limited);
      expect(find.text('Full Disk Access'), findsNothing);
    });

    testWidgets('? opens the help', (tester) async {
      await start(tester);
      await tester.tap(find.byTooltip('Help (?)'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('Send feedback'), findsOneWidget);
      expect(find.text('Made by Ontola'), findsOneWidget);
      expect(find.text('Source code'), findsOneWidget);
    });
  });

  group('explore', () {
    testWidgets('lists the largest items first', (tester) async {
      await start(tester, list: true);
      final names = tester
          .widgetList<ListTile>(find.byType(ListTile))
          .map((t) => ((t.title as Row).children.first as Flexible).child)
          .whereType<Text>()
          .map((t) => t.data)
          .toList();
      expect(names, ['Movies', 'code', 'notes.txt']);
      expect(find.text('12.0 MB in 5 files'), findsNothing);
      expect(find.text('58.3%'), findsOneWidget);
    });

    testWidgets('opens folders and goes back up', (tester) async {
      await start(tester, list: true);
      await tester.tap(find.text('Movies'));
      await tester.pumpAndSettle();
      expect(find.text('film.mkv'), findsOneWidget);
      expect(model.currentId, core.idOf(at('Movies')));

      expect(find.widgetWithText(TextButton, 'Movies'), findsOneWidget);
      expect(find.widgetWithText(TextButton, '7.0 MB'), findsOneWidget);
      await tester.tap(find.byTooltip('Back to scan root'));
      await tester.pumpAndSettle();
      expect(model.currentId, 0);
      expect(find.byTooltip('Back to scan root'), findsNothing);

      // The folder we came out of keeps the focus, so Enter opens it
      // again, and the arrows move on from there.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(model.currentId, core.idOf(at('Movies')));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(model.currentId, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(model.currentId, core.idOf(at('code')));
    });

    testWidgets('ticking items shows the selection bar', (tester) async {
      await start(tester, list: true);
      await tester.tap(
        find.descendant(of: rowOf('Movies'), matching: find.byType(Checkbox)),
      );
      await tester.pumpAndSettle();
      expect(find.text('1 selected, 7.0 MB'), findsOneWidget);

      // Delete toggles the focused item and moves on.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      expect(find.text('2 selected, 12.0 MB'), findsOneWidget);

      await tester.tap(find.byTooltip('Clear selection'));
      await tester.pumpAndSettle();
      expect(model.selection, isEmpty);
    });

    testWidgets(
      'Space only selects files on the current drive after a switch',
      (tester) async {
        final d = core.root;
        final e = Directory('${tmp.path}/drive-e')..createSync();
        debugDrives = () => [
          Drive(path: d, name: 'D:', total: 100, free: 50, main: true),
          Drive(path: e.path, name: 'E:', total: 100, free: 40),
        ];
        addTearDown(() => debugDrives = () => const []);
        core.reset(root: d, files: {'old.dat': 4000000});
        await start(tester);
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer();
        final tile = tester.getCenter(find.byType(Treemap));
        await mouse.moveTo(tile);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(model.selection.keys, [at('old.dat')]);

        // Keep the pointer still as a cached tree reuses the same node IDs.
        await mouse.moveTo(tile + const Offset(1, 0));
        await tester.runAsync(() async {
          core.reset(root: e.path, files: {'new.dat': 5000000});
          core.cachedScanAt = 123;
          await model.setRoot(e.path);
          core.scan!.add(scanUpdate(files: 1, done: true));
          await pumpEventQueue();
        });
        await tester.pumpAndSettle();
        expect(model.selection, isEmpty);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(model.selection, isEmpty);

        await mouse.moveTo(tile);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(model.selection.keys, [at('new.dat')]);
        expect(model.root, e.path);
        final header = find.byType(ScanHeader);
        expect(
          find.descendant(of: header, matching: find.text('E:')),
          findsNothing,
        );
        expect(
          find.descendant(of: header, matching: find.text('D:')),
          findsNothing,
        );
        await mouse.removePointer();
      },
    );

    testWidgets('the lock marks an item do not touch', (tester) async {
      await start(tester, list: true);
      await tester.tap(
        find.descendant(
          of: rowOf('code'),
          matching: find.byTooltip('Mark as do not touch'),
        ),
      );
      await tester.pumpAndSettle();
      expect(core.protectedList, [at('code')]);
      // Protected items move out of the way, to their own tab.
      expect(find.text('code'), findsNothing);
      await tester.tap(find.text('Do not touch'));
      await tester.pumpAndSettle();
      expect(find.text(at('code')), findsOneWidget);
      expect(find.text('2 files'), findsOneWidget);
      await tester.tap(find.byTooltip('Allow touching again'));
      await tester.pumpAndSettle();
      expect(core.protectedList, isEmpty);
      expect(
        find.text('Nothing marked yet. Click the lock in front of any item.'),
        findsOneWidget,
      );
    });

    testWidgets('the treemap draws the folder', (tester) async {
      await start(tester, list: true);
      expect(find.byTooltip('List'), findsNothing);
      await tester.tap(find.byTooltip('Treemap'));
      await tester.pumpAndSettle();
      expect(model.treemap, isTrue);
      expect(find.byTooltip('Treemap'), findsNothing);
      expect(find.byTooltip('List'), findsOneWidget);
      expect(find.byType(Treemap), findsOneWidget);
      expect(
        find.text('Click a folder to open it. Right-click for more.'),
        findsOneWidget,
      );
      // Clicking the biggest tile opens it.
      final box = tester.getRect(find.byType(Treemap));
      await tester.tapAt(box.topLeft + const Offset(40, 40));
      await tester.pumpAndSettle();
      expect(model.currentId, core.idOf(at('Movies')));

      // Switching back keeps the open folder and its navigation.
      await tester.tap(find.byTooltip('List'));
      await tester.pumpAndSettle();
      expect(model.treemap, isFalse);
      expect(find.byTooltip('List'), findsNothing);
      expect(find.byTooltip('Treemap'), findsOneWidget);
      expect(rowOf('film.mkv'), findsOneWidget);
      await tester.tap(find.byTooltip('Back to scan root'));
      await tester.pumpAndSettle();
      expect(model.currentId, 0);
    });
  });

  testWidgets('hover outlines the path to the innermost tile', (tester) async {
    core.reset(root: core.root, files: {'work/app/file': 1000});
    await start(tester);
    final map = find.byType(Treemap);
    final paint = find
        .descendant(of: map, matching: find.byType(CustomPaint))
        .first;
    final tiles = treemapLayouts[0]!.tiles;
    Rect outline(String path) =>
        tiles[core.idOf(at(path))]!.shift(const Offset(-16, 0)).deflate(1);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    await mouse.moveTo(tester.getCenter(map));
    await tester.pump();
    final pattern = paints
      ..rrect()
      ..rrect()
      ..rrect();
    for (final path in ['work/app', 'work']) {
      pattern.rrect(
        rrect: RRect.fromRectAndRadius(outline(path), const Radius.circular(3)),
        style: PaintingStyle.stroke,
        strokeWidth: 1,
      );
    }
    pattern.rect(rect: outline('work/app/file'), strokeWidth: 2);
    expect(paint, pattern);
    await mouse.removePointer();
    await tester.pump();
    expect(paint, isNot(pattern));
  });

  testWidgets('large treemap tiles show deeper folders with distinct headers', (
    tester,
  ) async {
    core.reset(
      root: core.root,
      files: {
        'work/app/data/photos/image.jpg': 5000,
        'work/app/data/videos/movie.mov': 5000,
      },
    );
    await start(tester);
    final tiles = treemapLayouts[0]!.tiles;
    final parent = tiles[core.idOf(at('work/app/data'))]!;
    for (final name in ['photos', 'videos']) {
      final child = tiles[core.idOf(at('work/app/data/$name'))]!;
      expect(child.top, greaterThanOrEqualTo(parent.top + 18));
      expect(child.width, greaterThanOrEqualTo(72));
      expect(child.height, greaterThanOrEqualTo(24));
    }
    final map = tester.getTopLeft(find.byType(Treemap));
    await tester.tapAt(map + parent.topLeft + const Offset(10, 9));
    await tester.pumpAndSettle();
    expect(model.currentId, core.idOf(at('work/app/data')));
  });

  testWidgets('deep folders collapse when their labels become too narrow', (
    tester,
  ) async {
    core.reset(
      root: core.root,
      files: {for (var i = 0; i < 30; i++) 'work/app/data/set$i/item': 1000},
    );
    await start(tester);
    final child = core.idOf(at('work/app/data/set0'));
    expect(treemapLayouts[0]!.tiles, contains(child));
    tester.view.physicalSize = const Size(360, 540);
    await tester.pumpAndSettle();
    expect(treemapLayouts[0]!.tiles, contains(core.idOf(at('work/app/data'))));
    expect(treemapLayouts[0]!.tiles, isNot(contains(child)));
  });

  testWidgets('a crowded deep treemap keeps the folder title', (tester) async {
    core.reset(
      root: core.root,
      files: {for (var i = 0; i < 120; i++) 'work/app/data/set$i/item': 1000},
    );
    await start(tester);
    final tiles = treemapLayouts[0]!.tiles;
    expect(tiles, contains(core.idOf(at('work/app/data'))));
    expect(tiles, hasLength(3));
  });

  testWidgets('arrows and the menu work in the treemap', (tester) async {
    await start(tester);
    final map = tester.state<TreemapState>(find.byType(Treemap));
    // Nothing focused yet: the biggest tile; then by position.
    expect(map.neighbor(null, AxisDirection.right)?.path, at('Movies'));
    final next = map.neighbor(at('Movies'), AxisDirection.right);
    expect(next?.path, isNot(at('Movies')));
    expect(map.neighbor(at('Movies'), AxisDirection.left), isNull);

    final box = tester.getRect(find.byType(Treemap));
    await tester.tapAt(
      box.topLeft + const Offset(40, 40),
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    // The deepest tile there is a file: it can be ticked, not opened.
    expect(find.text('Open'), findsNothing);
    await tester.tap(find.text('Select'));
    await tester.pumpAndSettle();
    expect(model.selection.keys, [at('Movies/film.mkv')]);

    await tester.tapAt(
      box.topLeft + const Offset(40, 40),
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('Unselect'), findsOneWidget);
    await tester.tap(find.text('Do not touch').last);
    await tester.pumpAndSettle();
    expect(core.protectedList, [at('Movies/film.mkv')]);
  });

  group('item actions', () {
    testWidgets('right-click on a row offers everything', (tester) async {
      await start(tester, list: true);
      await tester.tapAt(
        tester.getCenter(find.text('Movies')),
        buttons: kSecondaryButton,
      );
      await tester.pumpAndSettle();
      for (final label in [
        'Open',
        'Select',
        'Do not touch',
        'Show in $fileManagerName',
        'Move to $trashName',
        'Delete permanently',
      ]) {
        expect(
          find.descendant(
            of: find.byType(PopupMenuItem<ItemAction>),
            matching: find.text(label),
          ),
          findsOneWidget,
          reason: label,
        );
      }
      // Removing from the menu removes just that item, after confirming.
      await tester.tap(find.text('Delete permanently').last);
      await tester.pumpAndSettle();
      expect(find.text('Delete "Movies" permanently?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Delete permanently'));
      await tester.runAsync(() => pumpEventQueue());
      await tester.pumpAndSettle();
      expect(core.deleted, [at('Movies')]);
      expect(core.deletedPermanently, isTrue);
      expect(model.selection, isEmpty);
    });

    testWidgets(
      'the button and Space highlight the open folder and show the selection',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        await start(tester);
        model.open(core.idOf(at('Movies')));
        await tester.pumpAndSettle();
        final overlay = find.byKey(const ValueKey('selected-folder-map'));
        expect(overlay, findsNothing);
        expect(
          find.descendant(
            of: find.byType(FolderBar),
            matching: find.text('Space'),
          ),
          findsOneWidget,
        );
        await tester.tap(find.text('Select this folder'));
        await tester.pumpAndSettle();
        expect(overlay, findsOneWidget);
        expect(
          tester.getSize(overlay),
          treemapLayouts[model.currentId]!.area.size,
        );
        expect(find.text(at('Movies')), findsOneWidget);
        await tester.tap(find.byTooltip('Hide selected items'));
        await tester.pumpAndSettle();
        expect(find.text(at('Movies')), findsNothing);
        await tester.tap(find.byTooltip('Clear selection'));
        await tester.pumpAndSettle();
        expect(overlay, findsNothing);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(overlay, findsOneWidget);
        expect(find.text(at('Movies')), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(overlay, findsNothing);
        debugDefaultTargetPlatformOverride = null;
      },
    );

    testWidgets(
      'a narrow selection panel keeps the path and actions available',
      (tester) async {
        await start(tester, width: 390);
        model.open(core.idOf(at('Movies')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Select'));
        await tester.pumpAndSettle();
        expect(find.text(at('Movies')), findsOneWidget);
        expect(find.byTooltip('Remove from selection'), findsOneWidget);
        await tester.tap(find.byTooltip('Remove from selection'));
        await tester.pumpAndSettle();
        expect(model.selection, isEmpty);
      },
    );

    testWidgets('the bar acts on the open folder', (tester) async {
      await start(tester, list: true);
      // The scanned folder itself can not be removed.
      expect(
        tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.delete_outline),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('Movies'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select this folder'));
      await tester.pumpAndSettle();
      expect(model.selection.keys, [at('Movies')]);
      await tester.tap(find.byTooltip('Move to $trashName this folder'));
      await tester.pumpAndSettle();
      expect(find.text('Move "Movies" to the $trashName?'), findsOneWidget);
    });
  });

  group('going up', () {
    testWidgets('the treemap is the default view', (tester) async {
      await start(tester);
      expect(find.byType(Treemap), findsOneWidget);
    });

    testWidgets('Esc goes up a folder', (tester) async {
      await start(tester, list: true);
      await tester.tap(find.text('Movies'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(model.currentId, 0);
    });

    testWidgets('back returns to the previous folder, not the parent', (
      tester,
    ) async {
      await start(tester, list: true);
      final target = core.idOf(at('code/app/target'));
      model.open(target);
      await tester.pumpAndSettle();
      // The breadcrumbs jump to the top in one go; back jumps down again.
      await tester.tap(find.byTooltip('Back to scan root'));
      await tester.pumpAndSettle();
      expect(model.currentId, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(model.currentId, target);
      // And back again leaves three levels at once, the way it came.
      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pumpAndSettle();
      expect(model.currentId, 0);
      // Forward undoes it.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pumpAndSettle();
      expect(model.currentId, target);
      // Up is still one level.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pumpAndSettle();
      expect(model.currentId, core.idOf(at('code/app')));
    });

    testWidgets('back goes up a folder, then to Explore', (tester) async {
      await start(tester, list: true);
      await tester.tap(find.text('Movies'));
      await tester.pumpAndSettle();
      // Android's back button; true means the app handled it and stays.
      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pumpAndSettle();
      expect(model.currentId, 0);

      model.showTab(2);
      await tester.pumpAndSettle();
      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pumpAndSettle();
      expect(model.tab, 0);
    });

    testWidgets('pulling the list past its top goes up', (tester) async {
      await start(tester, list: true);
      await tester.tap(find.text('Movies'));
      await tester.pumpAndSettle();
      // A short pull springs back.
      await tester.drag(find.byType(ListView), const Offset(0, 30));
      await tester.pumpAndSettle();
      expect(model.currentId, core.idOf(at('Movies')));
      await tester.drag(find.byType(ListView), const Offset(0, 200));
      await tester.pumpAndSettle();
      expect(model.currentId, 0);
    });

    testWidgets('pinch and scroll in the treemap', (tester) async {
      await start(tester);
      final box = tester.getRect(find.byType(Treemap));
      final onMovies = box.topLeft + const Offset(40, 40);
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.addPointer(location: onMovies));
      await tester.sendEventToBinding(mouse.hover(onMovies));
      // Pinching in opens the folder under the pointer.
      final trackpad = TestPointer(2, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(trackpad.panZoomStart(onMovies));
      await tester.sendEventToBinding(
        trackpad.panZoomUpdate(onMovies, scale: 1.5),
      );
      await tester.sendEventToBinding(trackpad.panZoomEnd());
      await tester.pumpAndSettle();
      expect(model.currentId, core.idOf(at('Movies')));

      // Turning the wheel up goes back.
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -100)));
      await tester.pumpAndSettle();
      expect(model.currentId, 0);
    });
  });

  group('scan header', () {
    testWidgets('desktop shows the drive only in the sidebar', (tester) async {
      const disk = DiskSpace(total: 140000000, free: 40000000);
      core.disk = disk;
      core.unreadable = [at('locked')];
      debugDrives = () => [
        Drive(
          path: core.root,
          name: 'D:',
          total: disk.total,
          free: disk.free,
          main: true,
        ),
      ];
      addTearDown(() => debugDrives = () => const []);
      await start(tester, width: 1024);

      final header = find.byType(ScanHeader);
      final drive = find.descendant(of: header, matching: find.text('D:'));
      final percent = find.descendant(of: header, matching: find.text('71%'));
      final refresh = find.byTooltip('Rescan (right-click for a full rescan)');
      final toggle = find.byTooltip('List');
      expect(drive, findsNothing);
      expect(percent, findsNothing);
      expect(find.text('D:'), findsOneWidget);
      expect(find.text('71%'), findsOneWidget);
      expect(find.byTooltip('Back to scan root'), findsNothing);
      expect(find.byTooltip('Choose folder'), findsNothing);
      expect(
        find.descendant(
          of: header,
          matching: find.byIcon(Icons.folder_open_outlined),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: header,
          matching: find.byType(LinearProgressIndicator),
        ),
        findsNothing,
      );
      final y = tester.getCenter(refresh).dy;
      for (final item in [
        find.text('40.0 MB free'),
        find.text('1 unreadable'),
        refresh,
        toggle,
      ]) {
        expect(
          tester.getCenter(item).dy,
          closeTo(y, 4),
          reason: item.toString(),
        );
      }

      tester.view.physicalSize = const Size(390, 900);
      await tester.pumpAndSettle();
      for (final item in [drive, percent, refresh, toggle]) {
        expect(item.hitTestable(), findsOneWidget);
      }
      model.open(core.idOf(at('Movies')));
      await tester.pumpAndSettle();
      expect(drive, findsOneWidget);
      expect(find.byTooltip('Back to scan root'), findsOneWidget);
      model.showTab(1);
      await tester.pumpAndSettle();
      expect(find.byTooltip('List'), findsNothing);
      expect(find.byTooltip('Treemap'), findsNothing);
    });

    testWidgets('shows the scan, disk and what was not read', (tester) async {
      core.unreadable = [at('locked')];
      await start(tester);
      expect(find.text(core.root), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(ScanHeader),
          matching: find.textContaining('files'),
        ),
        findsNothing,
      );
      expect(find.text('40.0 MB free'), findsOneWidget);
      // The 48 MB gap is small enough to show just the unreadable folder.
      expect(find.text('1 unreadable'), findsOneWidget);
      await tester.tap(find.text('1 unreadable'));
      await tester.pumpAndSettle();
      expect(find.text('Folders that could not be read:'), findsOneWidget);
      expect(find.text(at('locked')), findsOneWidget);
    });

    testWidgets('shows the space it did not see as a tile', (tester) async {
      // 20 GB in use on disk, about 12 MB of it scanned.
      core.disk = const DiskSpace(total: 50000000000, free: 30000000000);
      await start(tester);
      expect(find.textContaining('GB not scanned'), findsOneWidget);
      expect(find.byType(UnscannedTile), findsOneWidget);
      expect(find.text('Not scanned'), findsOneWidget);
      expect(find.textContaining('about 2'), findsOneWidget);
      // Clicking it explains what it is.
      await tester.tap(find.text('Not scanned'));
      await tester.pumpAndSettle();
      expect(find.text('Not in this scan'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      // Inside a folder there is no such tile.
      model.open(core.idOf(at('Movies')));
      await tester.pumpAndSettle();
      expect(find.byType(UnscannedTile), findsNothing);
    });

    testWidgets('offers Full Disk Access on macOS without it', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      core.disk = const DiskSpace(total: 50000000000, free: 30000000000);
      core.fullDiskAccess = false;
      await start(tester);
      expect(
        find.text('Protected folders, macOS, apps and other users'),
        findsOneWidget,
      );
      expect(find.text('Grant Full Disk Access'), findsOneWidget);
      await tester.tap(find.text('Why?'));
      await tester.pumpAndSettle();
      expect(find.textContaining('folders macOS protects'), findsOneWidget);
      expect(find.text('Grant Full Disk Access'), findsNWidgets(2));
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('lists the space it did not see in its place', (tester) async {
      core.disk = const DiskSpace(total: 50000000000, free: 30000000000);
      await start(tester, list: true);
      final rows = find.byType(ListTile);
      expect(
        tester.widget(rows.first),
        isA<ListTile>().having((t) => t.onTap, 'onTap', isNotNull),
      );
      expect(find.byType(UnscannedRow), findsOneWidget);
      expect(find.textContaining('~'), findsOneWidget);
      expect(find.text('estimate'), findsOneWidget);
      // Biggest first: above Movies.
      expect(
        tester.getTopLeft(find.byType(UnscannedRow)).dy,
        lessThan(tester.getTopLeft(rowOf('Movies')).dy),
      );
    });

    testWidgets('on Android shows apps instead, then links to them', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var usage = false;
      const channel = MethodChannel('spaceman/storage');
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call.method);
        return switch (call.method) {
          'hasUsageAccess' => usage,
          'appSizes' => {
            'total': 50000000000,
            'free': 30000000000,
            'apps': [
              {
                'package': 'com.big',
                'label': 'Big app',
                'app': 2000000000,
                'data': 13000000000,
                'cache': 0,
                'system': false,
              },
            ],
          },
          _ => null,
        };
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      core.disk = const DiskSpace(total: 50000000000, free: 30000000000);
      await start(tester);
      // Without usage access: one Apps block that asks for it.
      expect(find.byType(UnscannedTile), findsOneWidget);
      expect(find.text('Not scanned'), findsNothing);
      expect(find.text('Apps'), findsWidgets);
      await tester.tap(find.text('Allow usage access'));
      expect(calls.last, 'requestUsageAccess');

      // With it: the apps at their real size, the rest as System.
      usage = true;
      await tester.runAsync(model.loadApps);
      await tester.pumpAndSettle();
      expect(find.byType(UnscannedTile), findsNWidgets(2));
      expect(find.text('System and other'), findsOneWidget);
      expect(find.text('15.0 GB'), findsOneWidget);
      await tester.tap(find.text('See apps'));
      await tester.pumpAndSettle();
      expect(model.tab, AppModel.appsTab);
      expect(find.text('Big app'), findsOneWidget);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('no tile for a folder smaller than home', (tester) async {
      core.disk = const DiskSpace(total: 50000000000, free: 30000000000);
      await start(tester);
      expect(find.byType(UnscannedTile), findsOneWidget);
      await tester.runAsync(() async {
        await model.setRoot(at('code'));
        core.scan!.add(scanUpdate(files: 2, done: true));
        await pumpEventQueue();
      });
      await tester.pumpAndSettle();
      expect(find.byType(UnscannedTile), findsNothing);
    });

    testWidgets('keeps folder selection available without detected drives', (
      tester,
    ) async {
      await start(tester);
      expect(model.drives, isEmpty);
      await tester.tap(find.text(core.root));
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(MenuItemButton, 'Choose folder...').hitTestable(),
        findsOneWidget,
      );
    });

    testWidgets('Space works in Explore after picking a drive from the menu', (
      tester,
    ) async {
      final mainPath = core.root;
      final other = Directory('${tmp.path}/usb')..createSync();
      debugDrives = () => [
        Drive(
          path: mainPath,
          name: 'Macintosh HD',
          total: 500,
          free: 100,
          main: true,
        ),
        Drive(path: other.path, name: 'USB', total: 64, free: 32),
      ];
      addTearDown(() => debugDrives = () => const []);
      await start(tester, width: 680);
      expect(model.root, core.root);
      final header = find.byType(ScanHeader);
      expect(
        find.descendant(of: header, matching: find.text('Macintosh HD')),
        findsOneWidget,
      );
      await tester.tap(find.byIcon(Icons.arrow_drop_down));
      await tester.pumpAndSettle();
      for (final (name, used) in [('Macintosh HD', '80%'), ('USB', '50%')]) {
        final item = find.widgetWithText(MenuItemButton, name);
        final label = find.descendant(of: item, matching: find.text(name));
        final percent = find.descendant(of: item, matching: find.text(used));
        expect(percent, findsOneWidget);
        expect(
          tester.getRect(percent).left,
          greaterThan(tester.getRect(label).right),
        );
        expect(
          tester.getCenter(percent).dy,
          closeTo(tester.getCenter(label).dy, 4),
        );
      }
      expect(find.text('32 B free of 64 B'), findsOneWidget);
      expect(find.text('Choose folder...'), findsOneWidget);
      core.reset(root: other.path, files: {'usb.bin': 4000000});
      core.cachedScanAt = 123;
      await tester.tap(find.widgetWithText(MenuItemButton, 'USB'));
      // Remembering the choice writes a file: let real time pass.
      for (var i = 0; i < 40 && core.lastScan?.root != other.path; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      expect(model.root, other.path);
      expect(core.lastScan!.root, other.path);
      core.scan!.add(scanUpdate(files: 1, done: true));
      await tester.pumpAndSettle();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(tester.getCenter(find.byType(Treemap)));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(model.selection.keys, [at('usb.bin')]);
      expect(model.root, other.path);
      expect(
        find.descendant(of: header, matching: find.text('Macintosh HD')),
        findsNothing,
      );
      await mouse.removePointer();
    });

    testWidgets('follows a running scan', (tester) async {
      await start(tester);
      await tester.tap(
        find.byTooltip('Rescan (right-click for a full rescan)'),
      );
      await tester.pump();
      expect(find.text('Starting scan...'), findsOneWidget);
      core.scan!.add(scanUpdate(files: 1200, bytes: 3000000));
      await tester.pump();
      // Measured against the previous scan of the same folder.
      expect(model.scanFraction, isNotNull);
      expect(
        find.textContaining(RegExp(r'^Scanning \d+% · 3\.0 MB$')),
        findsOneWidget,
      );
      final circle = tester.widget<CircularProgressIndicator>(
        find.descendant(
          of: find.byType(ScanHeader),
          matching: find.byType(CircularProgressIndicator),
        ),
      );
      expect(circle.value, model.scanFraction);
      await tester.tap(find.byTooltip('Stop scan'));
      await tester.pump();
      expect(find.text('Stopping...'), findsOneWidget);
      core.scan!.add(scanUpdate(files: 1200, done: true, partial: true));
      await tester.pumpAndSettle();
      expect(find.text('Scan stopped'), findsOneWidget);
    });

    testWidgets('shows scan errors', (tester) async {
      await start(tester);
      model.scan();
      core.scan!.add(scanUpdate(done: true, error: 'cannot read /x'));
      await tester.pumpAndSettle();
      expect(find.text('cannot read /x'), findsOneWidget);
    });
  });

  group('clean up', () {
    Future<void> openCleanup(WidgetTester tester) async {
      await tester.tap(find.text('Clean up'));
      await tester.pumpAndSettle();
    }

    testWidgets('says when there is nothing to do', (tester) async {
      await start(tester);
      await openCleanup(tester);
      expect(find.text('Nothing to clean up. Nice and tidy!'), findsOneWidget);
    });

    testWidgets('groups build output and sums sections', (tester) async {
      core.suggestionList = [
        suggestion(
          core,
          at('code/app/target'),
          title: 'Rust build output',
          category: SuggestionCategory.buildOutput,
        ),
        suggestion(
          core,
          at('code/lib/target'),
          title: 'Rust build output',
          category: SuggestionCategory.buildOutput,
        ),
        suggestion(
          core,
          at('Movies/film.mkv'),
          title: 'film.mkv',
          category: SuggestionCategory.largeOldFile,
          safe: false,
        ),
      ];
      await start(tester);
      await openCleanup(tester);
      expect(find.text('Developer build output'), findsOneWidget);
      expect(find.text('Rust build output (2)'), findsOneWidget);
      expect(find.text('5.0 MB'), findsWidgets);
      expect(find.text('Large files'), findsOneWidget);
      expect(find.text('Caches'), findsNothing);

      // One checkbox ticks the whole group.
      final group = rowOf('Rust build output (2)');
      await tester.tap(
        find.descendant(of: group, matching: find.byType(Checkbox)),
      );
      await tester.pumpAndSettle();
      expect(model.selectionRoots, hasLength(2));

      // Opening it shows each folder, relative to the home folder.
      await tester.tap(find.text('Rust build output (2)'));
      await tester.pumpAndSettle();
      expect(find.text('~/code/app/target'), findsOneWidget);
      await tester.tap(find.text('~/code/app/target'));
      await tester.pumpAndSettle();
      expect(model.selectionRoots, hasLength(1));
    });

    testWidgets('ticks what is safe or not built for a month', (tester) async {
      final now = DateTime.now();
      core.suggestionList = [
        suggestion(
          core,
          at('code/app/target'),
          title: 'Rust build output',
          category: SuggestionCategory.buildOutput,
          modified: now.subtract(const Duration(days: 90)),
        ),
        suggestion(
          core,
          at('code/lib/target'),
          title: 'Rust build output',
          category: SuggestionCategory.buildOutput,
          modified: now.subtract(const Duration(hours: 2)),
        ),
        suggestion(
          core,
          at('Movies/film.mkv'),
          title: 'film.mkv',
          category: SuggestionCategory.largeOldFile,
          safe: false,
        ),
      ];
      await start(tester);
      await openCleanup(tester);
      expect(find.textContaining('can go safely'), findsOneWidget);
      expect(find.textContaining('more to check first'), findsOneWidget);
      expect(find.text('1 not built in 30 days'), findsOneWidget);

      await tester.tap(find.textContaining('Tick not built in 30 days'));
      await tester.pumpAndSettle();
      expect(model.isSelected(at('code/app/target')), isTrue);
      expect(model.isSelected(at('code/lib/target')), isFalse);

      // Opened, each folder says when it was last built.
      await tester.tap(find.text('Rust build output (2)'));
      await tester.pumpAndSettle();
      expect(find.text('Last built 3 months ago'), findsOneWidget);

      // Everything safe, but never the large file.
      await tester.tap(find.text('Tick all safe'));
      await tester.pumpAndSettle();
      expect(model.isSelected(at('code/lib/target')), isTrue);
      expect(model.isSelected(at('Movies/film.mkv')), isFalse);
      await tester.tap(find.text('Untick safe items'));
      await tester.pumpAndSettle();
      expect(model.selection, isEmpty);
    });

    testWidgets('long sections show more on request', (tester) async {
      core.reset(
        root: core.root,
        files: {for (var i = 1; i <= 7; i++) 'c$i/x': i * 1000},
      );
      core.suggestionList = [
        for (var i = 7; i >= 1; i--) suggestion(core, at('c$i'), title: 'c$i'),
      ];
      await start(tester);
      await openCleanup(tester);
      expect(find.text('c3'), findsOneWidget);
      expect(find.text('c2'), findsNothing);
      await tester.tap(find.text('Show 2 more'));
      await tester.pumpAndSettle();
      expect(find.text('c1'), findsOneWidget);
    });

    testWidgets('space ticks the row under the pointer', (tester) async {
      core.suggestionList = [suggestion(core, at('Movies'), title: 'Movies')];
      await start(tester);
      await openCleanup(tester);
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: tester.getCenter(rowOf('Movies')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(model.isSelected(at('Movies')), isTrue);
      await gesture.removePointer();
    });
  });

  group('removing', () {
    Future<void> selectMovies(WidgetTester tester) async {
      await tester.tap(
        find.descendant(of: rowOf('Movies'), matching: find.byType(Checkbox)),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('moves to the trash after confirming', (tester) async {
      await start(tester, list: true);
      await selectMovies(tester);
      await tester.tap(find.text('Move to $trashName'));
      await tester.pumpAndSettle();
      expect(find.text('Move "Movies" to the $trashName?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(core.deleted, isNull);

      await tester.tap(find.text('Move to $trashName'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(FilledButton, 'Move to $trashName').last,
      );
      await tester.runAsync(() => pumpEventQueue());
      await tester.pumpAndSettle();
      expect(core.deleted, [at('Movies')]);
      expect(core.deletedPermanently, isFalse);
      expect(find.text('Removed 7.0 MB'), findsOneWidget);
      expect(find.text('Movies'), findsNothing);
    });

    testWidgets('permanent removal warns and lists failures', (tester) async {
      core.deleteReport = (paths) => DeleteReport(
        deleted: const [],
        freed: 0,
        failed: [FailedDelete(path: paths.single, reason: 'in use')],
      );
      await start(tester, list: true);
      await selectMovies(tester);
      await tester.tap(find.text('Delete permanently'));
      await tester.pumpAndSettle();
      expect(find.text('Delete "Movies" permanently?'), findsOneWidget);
      expect(find.textContaining('cannot be undone'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Delete permanently'));
      await tester.runAsync(() => pumpEventQueue());
      await tester.pumpAndSettle();
      expect(core.deletedPermanently, isTrue);
      expect(find.textContaining('Nothing removed.'), findsOneWidget);
      await tester.tap(find.text('Details'));
      await tester.pumpAndSettle();
      expect(find.text('in use'), findsOneWidget);
    });

    testWidgets('the selection bar lists and protects items', (tester) async {
      await start(tester, list: true);
      await selectMovies(tester);
      expect(find.text(at('Movies')), findsOneWidget);
      await tester.tap(find.byTooltip('Hide selected items'));
      await tester.pumpAndSettle();
      expect(find.text(at('Movies')), findsNothing);
      await tester.tap(find.byTooltip('Show selected items'));
      await tester.pumpAndSettle();
      expect(find.text(at('Movies')), findsOneWidget);
      await tester.tap(find.widgetWithText(OutlinedButton, 'Do not touch'));
      await tester.pumpAndSettle();
      expect(core.protectedList, [at('Movies')]);
      expect(find.text('1 selected, 7.0 MB'), findsNothing);
    });
  });
}
