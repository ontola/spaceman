// Renders the promo screenshots in docs/screenshots (README and website)
// from sample data, with real fonts:
//
//   flutter test tool/screenshots_test.dart
//
// Explore uses a made-up home folder, Performance five minutes of made-up
// readings, so no real machine's files or processes end up in them.
//
// It sits in tool/, not test/, so CI does not rewrite the pictures.
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:spaceman/app_model.dart';
import 'package:spaceman/batteries.dart';
import 'package:spaceman/desktop_integration.dart';
import 'package:spaceman/drives.dart';
import 'package:spaceman/main.dart';
import 'package:spaceman/widgets/treemap.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/startup_impact.dart';
import 'package:spaceman/src/rust/api/spaceman.dart';
import 'package:spaceman/src/rust/core/performance.dart';
import 'package:spaceman/src/rust/core/startup.dart';

import '../test/support/fake_core.dart';

final _out = Platform.environment['SHOTS_OUT'] ?? 'docs/screenshots';
const _ratio = 2.0;

Future<void> _loadFonts() async {
  final fonts =
      '${Platform.environment['FLUTTER_ROOT']}'
      '/bin/cache/artifacts/material_fonts';
  Future<void> family(String name, List<String> files) async {
    final loader = FontLoader(name);
    for (final f in files) {
      final bytes = File('$fonts/$f').readAsBytesSync();
      loader.addFont(Future.value(ByteData.view(bytes.buffer)));
    }
    await loader.load();
  }

  await family('Roboto', [
    'Roboto-Regular.ttf',
    'Roboto-Medium.ttf',
    'Roboto-Bold.ttf',
    'Roboto-Light.ttf',
  ]);
  await family('MaterialIcons', ['MaterialIcons-Regular.otf']);
  debugTreemapFont = 'Roboto';
}

/// A made-up home folder: sizes in bytes.
const _gb = 1000 * 1000 * 1000;
const _mb = 1000 * 1000;
final _home = <String, int>{
  'Library/Caches/com.apple.Safari/Cache.db': 3 * _gb,
  'Library/Caches/Google/Chrome/Default/Cache': 4 * _gb,
  'Library/Caches/pip/http': 2 * _gb,
  'Library/Application Support/Steam/steamapps/common/Game': 38 * _gb,
  'Library/Application Support/Code/User/workspaceStorage': 3 * _gb,
  'Library/Developer/Xcode/DerivedData/App-abc': 22 * _gb,
  'Library/Developer/CoreSimulator/Devices/iPhone': 17 * _gb,
  'Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw': 41 * _gb,
  'Library/Mail/V10/mailbox': 6 * _gb,
  'Movies/Holiday 2026/day1.mov': 14 * _gb,
  'Movies/Holiday 2026/day2.mov': 11 * _gb,
  'Movies/Screen recordings/demo.mov': 4 * _gb,
  'Movies/Final Cut/Project.fcpbundle': 26 * _gb,
  'Pictures/Photos Library.photoslibrary/originals': 61 * _gb,
  'Pictures/Exports/album.zip': 3 * _gb,
  'Music/Music/Media/Music': 18 * _gb,
  'Music/Logic/Sessions': 7 * _gb,
  'Documents/Archive/2024.zip': 9 * _gb,
  'Documents/Archive/2025.zip': 7 * _gb,
  'Documents/Scans/receipts': 2 * _gb,
  'Documents/Projects/report.key': 800 * _mb,
  'Downloads/ubuntu-24.04.iso': 6 * _gb,
  'Downloads/Xcode_17.xip': 12 * _gb,
  'Downloads/old-installers/setup.dmg': 3 * _gb,
  'Downloads/dataset.csv': 2 * _gb,
  'dev/website/node_modules/.pnpm': 3 * _gb,
  'dev/app/target/debug': 14 * _gb,
  'dev/app/target/release': 6 * _gb,
  'dev/app/src/main.rs': 2 * _mb,
  'dev/ml/models/llama.gguf': 9 * _gb,
  'dev/ml/.venv/lib': 5 * _gb,
  'dev/api/node_modules': 2 * _gb,
  'Desktop/screenshots/shot.png': 1 * _gb,
  '.cache/huggingface/hub': 16 * _gb,
  '.npm/_cacache': 4 * _gb,
  '.cargo/registry/cache': 3 * _gb,
  '.rustup/toolchains/stable': 2 * _gb,
};

const _apps = [
  ('Browser', 17304, 0.0),
  ('Editor', 4532, 1.3),
  ('Archive', 2816, 2.1),
  ('Sync', 9824, 3.7),
  ('Music', 6120, 4.4),
  ('Terminal', 3310, 5.2),
];

/// Five minutes of made-up readings, one every two seconds.
List<ProcessHistoryFrame> _frames(DateTime end) {
  final frames = <ProcessHistoryFrame>[];
  const count = 150;
  double wave(double t, double phase, double speed) =>
      (math.sin(t * speed + phase) + 1) / 2;
  double bump(double t, double at, double width) =>
      math.exp(-math.pow((t - at) / width, 2).toDouble());
  for (var i = 0; i < count; i++) {
    final t = i / count;
    final time = end.subtract(Duration(seconds: (count - 1 - i) * 2));
    final processes = <ProcessResourceLoad>[];
    var cpu = 0.0;
    for (final (name, pid, phase) in _apps) {
      final k = _apps.indexWhere((a) => a.$1 == name);
      final busy =
          wave(t * 30, phase, 1) * (k < 3 ? 6 : 2) +
          bump(t, .2 + k * .12, .03) * (14 - k * 2) +
          bump(t, .65 + k * .05, .04) * (10 - k);
      cpu += busy;
      processes.add(
        ProcessResourceLoad(
          appId: 'app-$name',
          executablePath: '/Applications/$name.app/Contents/MacOS/$name',
          instanceId: '$pid',
          name: name,
          pid: pid,
          startedAt: 1766300000,
          cpuPercent: busy,
          memoryBytes: (1.2 + (5 - k) * .8 + wave(t * 4, phase, 1) * .2) * _gb,
          readBytesPerSecond: k == 2 || k == 1 ? busy * 300000 : busy * 20000,
          writeBytesPerSecond: k == 2 ? busy * 400000 : busy * 15000,
          gpuPercent: k == 0
              ? 4 + bump(t, .35, .05) * 14 + bump(t, .8, .04) * 10
              : k == 1
              ? 2 + bump(t, .5, .06) * 9
              : 0.3,
          gpuMemoryBytes: (k == 0 ? 900 * _mb : 120 * _mb).toDouble(),
          receiveBytesPerSecond: k == 0 || k == 3 ? busy * 280000 : busy * 9000,
          sendBytesPerSecond: k == 3 ? busy * 220000 : busy * 6000,
          networkBytesPerSecond: k == 0 || k == 3
              ? busy * 500000
              : busy * 15000,
        ),
      );
    }
    final gpu = processes.fold(0.0, (s, p) => s + (p.gpuPercent ?? 0));
    final rx = processes.fold(0.0, (s, p) => s + p.receiveBytesPerSecond!);
    final tx = processes.fold(0.0, (s, p) => s + p.sendBytesPerSecond!);
    frames.add(
      ProcessHistoryFrame(
        time: time,
        processes: processes,
        cpuPercent: cpu.clamp(0, 100),
        busiestCorePercent: (cpu * 2.4).clamp(0, 100),
        corePercents: [
          for (var c = 0; c < 10; c++)
            (cpu * (0.4 + wave(t * 20, c * .9, 1) * 1.4)).clamp(0, 100),
        ],
        memoryPercent: 58 + wave(t * 3, 0, 1) * 4,
        gpus: [
          GpuLoad(name: 'Apple M2', busyPercent: gpu, memoryBytes: 2.0 * _gb),
        ],
        disks: [
          DiskLoad(
            name: 'Macintosh HD',
            busyPercent: 6 + bump(t, .3, .04) * 30 + bump(t, .7, .05) * 20,
            readBytesPerSecond: processes.fold(
              0.0,
              (s, p) => s! + p.readBytesPerSecond!,
            ),
            writeBytesPerSecond: processes.fold(
              0.0,
              (s, p) => s! + p.writeBytesPerSecond!,
            ),
          ),
        ],
        receiveBytesPerSecond: rx,
        sendBytesPerSecond: tx,
        gapBefore: i == 0,
      ),
    );
  }
  return frames;
}

/// The traffic lights macOS draws over SpaceMan's title bar.
class _Window extends StatelessWidget {
  const _Window({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    Widget light(Color c) => Container(
      width: 12,
      height: 12,
      margin: const EdgeInsets.only(right: 8),
      decoration: BoxDecoration(
        color: c,
        shape: BoxShape.circle,
        border: Border.all(color: Colors.black.withValues(alpha: .15)),
      ),
    );
    return Stack(
      textDirection: TextDirection.ltr,
      children: [
        child,
        Positioned(
          left: 13,
          top: 10,
          child: Row(
            textDirection: TextDirection.ltr,
            children: [
              light(const Color(0xFFFF5F57)),
              light(const Color(0xFFFEBC2E)),
              light(const Color(0xFF28C840)),
            ],
          ),
        ),
      ],
    );
  }
}

Future<void> _shot(WidgetTester tester, String name) async {
  await tester.pumpAndSettle();
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('screenshot')),
  );
  final image = await tester.runAsync(() async {
    final img = await boundary.toImage(pixelRatio: _ratio);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  });
  File('$_out/$name.png').writeAsBytesSync(image!);
}

void main() {
  late Directory tmp;
  late FakeCore core;
  late AppModel model;

  setUpAll(() async {
    await _loadFonts();
    core = FakeCore.instance;
  });

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('spaceman_shots');
    PathProviderPlatform.instance = FakePathProvider(tmp.path);
    const home = '/Users/sam';
    core.reset(root: home, files: _home);
    core.cachedScanAt = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 120;
    // Everything in use is in the scan, so no "not scanned" tile.
    final used = _home.values.fold(0, (a, b) => a + b);
    core.disk = DiskSpace(total: 1000 * _gb, free: 1000 * _gb - used);
    core.suggestionList = [];
    debugDrives = () => [
      Drive(
        path: home,
        name: 'Macintosh HD',
        total: 1000 * _gb,
        free: 1000 * _gb - used,
        main: true,
      ),
      Drive(
        path: '/Volumes/T7',
        name: 'Samsung T7',
        total: 2000 * _gb,
        free: 1180 * _gb,
      ),
      Drive(
        path: '/Volumes/Backup',
        name: 'Time Machine',
        total: 4000 * _gb,
        free: 680 * _gb,
      ),
    ];
    DesktopIntegration.debugCustomTitleBar = true;
    model = AppModel();
    // A folder scanned on its own earlier, listed under Folders.
    model.folders['$home/dev'] = null;
  });

  tearDown(() {
    DesktopIntegration.debugCustomTitleBar = null;
    debugDrives = () => const [];
    model.dispose();
    tmp.deleteSync(recursive: true);
  });

  Future<void> start(
    WidgetTester tester,
    Size size, {
    bool list = false,
  }) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await model.init();
      core.scan!.add(scanUpdate(files: 431000, elapsedMs: 1900, done: true));
      await pumpEventQueue();
    });
    model.treemap = !list;
    final end = DateTime.now();
    model.performance.frames.addAll(_frames(end));
    // Eight hours of made-up charge levels: the laptop unplugged after a
    // charge, the headphones used in two sessions, the mouse slowly draining.
    final now = end;
    const minutes = 8 * 60;
    await tester.runAsync(() async {
      for (var m = minutes; m >= 0; m--) {
        final t = (minutes - m) / minutes;
        final laptop = t < .3
            ? 54 + t / .3 * 46
            : 100 - (t - .3) / .7 * 29 + math.sin(t * 40);
        final headphones = t < .2
            ? 92 - t / .2 * 30
            : t < .55
            ? 62 + (t - .2) / .35 * 38
            : 100 - (t - .55) / .45 * 42;
        final batteries = [
          Battery(
            'MacBook',
            BatteryKind.laptop,
            laptop.round().clamp(0, 100),
            state: m == 0 ? ChargeState.discharging : ChargeState.unknown,
            remainingMinutes: m == 0 ? 7 * 60 + 40 : null,
          ),
          Battery(
            'AirPods',
            BatteryKind.headphones,
            headphones.round().clamp(0, 100),
          ),
          Battery('Mouse', BatteryKind.mouse, (64 - t * 5).round()),
          Battery('Keyboard', BatteryKind.keyboard, (88 - t * 3).round()),
        ];
        await model.batteries.record(
          batteries,
          now.subtract(Duration(minutes: m)),
        );
      }
    });
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('screenshot'),
        child: DesktopIntegration.customTitleBar
            ? _Window(child: SpaceManApp(model: model))
            : SpaceManApp(model: model),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('explore', (tester) async {
    await start(tester, const Size(1280, 800));
    await _shot(tester, 'explore');
    await _shot(tester, 'desktop-treemap');
  });

  List<StartupItem> startupItems() {
    StartupItem item(
      String name,
      String publisher,
      StartupKind kind, {
      StartupScope scope = StartupScope.currentUser,
      StartupTrigger trigger = StartupTrigger.login,
      bool enabled = true,
      int memory = 0,
      int running = 0,
      double cpu = 0,
      int cpuMs = 0,
      int io = 0,
      List<StartupFlag> flags = const [],
    }) => StartupItem(
      id: name,
      name: name,
      command: '"/Applications/$name.app/Contents/MacOS/$name" --background',
      program: '/Applications/$name.app/Contents/MacOS/$name',
      location: '/Users/sam/Library/LaunchAgents/$name.plist',
      kind: kind,
      scope: scope,
      trigger: trigger,
      publisher: publisher,
      enabled: enabled,
      canToggle: true,
      needsAdmin: scope != StartupScope.currentUser,
      flags: flags,
      running: running,
      memoryBytes: BigInt.from(memory),
      cpuPercent: cpu,
      cpuMs: BigInt.from(cpuMs),
      ioBytes: BigInt.from(io),
      startedAt: null,
    );
    return [
      item(
        'Steam',
        'Valve',
        StartupKind.registry,
        memory: 612 * _mb,
        running: 7,
        cpu: 3.2,
        cpuMs: 184000,
        io: 820 * _mb,
      ),
      item(
        'OneDrive',
        'Microsoft Corporation',
        StartupKind.registry,
        memory: 188 * _mb,
        running: 1,
        cpu: .4,
        cpuMs: 41000,
        io: 310 * _mb,
      ),
      item(
        'Docker Desktop',
        'Docker Inc.',
        StartupKind.startupFolder,
        memory: 154 * _mb,
        running: 3,
        cpu: 1.1,
        cpuMs: 22000,
        io: 95 * _mb,
      ),
      item(
        'Discord',
        'Discord Inc.',
        StartupKind.registry,
        memory: 98 * _mb,
        running: 4,
        cpu: .2,
        cpuMs: 12000,
        io: 40 * _mb,
      ),
      item(
        'Logitech G HUB',
        'Logitech',
        StartupKind.registry,
        scope: StartupScope.allUsers,
        memory: 76 * _mb,
        running: 2,
        cpu: .1,
        cpuMs: 9000,
        io: 12 * _mb,
      ),
      item('Spotify', 'Spotify AB', StartupKind.registry, enabled: false),
      item(
        'Epic Games Launcher',
        'Epic Games, Inc.',
        StartupKind.registry,
        enabled: false,
      ),
      item(
        'Updater',
        'Unknown',
        StartupKind.startupFolder,
        flags: [StartupFlag.missingProgram],
      ),
      item(
        'Adobe Update Service',
        'Adobe Inc.',
        StartupKind.launchDaemon,
        scope: StartupScope.system,
        trigger: StartupTrigger.periodic,
      ),
      item(
        'Keystone',
        'Google LLC',
        StartupKind.launchAgent,
        trigger: StartupTrigger.onDemand,
      ),
    ];
  }

  testWidgets('startup apps', (tester) async {
    core.startupList = startupItems();
    await start(tester, const Size(1280, 800));
    model.startupImpacts.recordings = [
      ImpactRecording(
        loginAt: 1,
        windowSecs: 120,
        items: {
          'Steam': (cpuMs: 9400, ioBytes: 210 * _mb, startedAfter: 4),
          'OneDrive': (cpuMs: 2100, ioBytes: 30 * _mb, startedAfter: 9),
          'Docker Desktop': (cpuMs: 700, ioBytes: 2 * _mb, startedAfter: 12),
          'Discord': (cpuMs: 1400, ioBytes: 8 * _mb, startedAfter: 15),
          'Logitech G HUB': (cpuMs: 200, ioBytes: 100000, startedAfter: 3),
        },
      ),
    ];
    model.showTab(AppModel.startupTab);
    await tester.runAsync(() => pumpEventQueue());
    await _shot(tester, 'startup');
    tester.view.physicalSize = const Size(2200, 1300);
    await tester.runAsync(() => pumpEventQueue());
    await _shot(tester, 'startup-wide');
  });

  testWidgets('clean up', (tester) async {
    const home = '/Users/sam';
    SuggestionView tip(
      String rel,
      String title,
      String reason,
      SuggestionCategory category, {
      RemovalMode removal = RemovalMode.whole,
      bool safe = true,
    }) => SuggestionView(
      node: core.node('$home/$rel'),
      removal: removal,
      title: title,
      reason: reason,
      category: category,
      safe: safe,
    );
    const fetched = 'Downloaded packages, fetched again when needed.';
    core.suggestionList = [
      tip(
        'Library/Developer/Xcode/DerivedData',
        'Xcode DerivedData',
        'Xcode build intermediates. Xcode rebuilds them when needed.',
        SuggestionCategory.buildOutput,
        removal: RemovalMode.contents,
      ),
      tip(
        'dev/app/target',
        'Rust build output',
        'Compiled Rust artifacts. Rebuilt by `cargo build`.',
        SuggestionCategory.buildOutput,
      ),
      tip(
        'dev/website/node_modules',
        'node_modules',
        'JavaScript dependencies. Restore with `npm install`.',
        SuggestionCategory.buildOutput,
      ),
      tip(
        'dev/api/node_modules',
        'node_modules',
        'JavaScript dependencies. Restore with `npm install`.',
        SuggestionCategory.buildOutput,
      ),
      tip(
        '.cache',
        'Tool caches',
        'Command line tools keep downloads and caches here. They fetch '
            'them again when needed.',
        SuggestionCategory.cache,
        removal: RemovalMode.contents,
      ),
      tip(
        'Library/Caches',
        'App caches',
        'Apps store temporary data here and recreate it when needed.',
        SuggestionCategory.cache,
        removal: RemovalMode.contents,
      ),
      tip('.npm/_cacache', 'npm cache', fetched, SuggestionCategory.cache),
      tip(
        'Downloads',
        'Downloads',
        'Installers and files you downloaded. Often no longer needed.',
        SuggestionCategory.downloads,
        removal: RemovalMode.contents,
        safe: false,
      ),
      tip(
        'Library/Developer/CoreSimulator/Devices',
        'iOS Simulator devices',
        'Simulator devices and their apps.',
        SuggestionCategory.cache,
        safe: false,
      ),
    ];
    await start(tester, const Size(1280, 800));
    model.showTab(1);
    for (final s in core.suggestionList.where((s) => s.safe).take(4)) {
      model.setSelected(s.node, true);
    }
    await tester.pumpAndSettle();
    await _shot(tester, 'cleanup');
  });

  testWidgets('performance', (tester) async {
    await start(tester, const Size(1280, 800));
    model.showTab(AppModel.performanceTab);
    await _shot(tester, 'performance');
  });

  testWidgets('performance by core', (tester) async {
    await start(tester, const Size(1280, 800));
    model.showTab(AppModel.performanceTab);
    await tester.pumpAndSettle();
    await tester.tap(find.text('By core'));
    await tester.pumpAndSettle();
    await _shot(tester, 'performance-cores');
  });

  testWidgets('process usage', (tester) async {
    await start(tester, const Size(1280, 800));
    model.showTab(AppModel.performanceTab);
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Browser').first);
    await tester.pumpAndSettle();
    await _shot(tester, 'performance-usage');
  });

  testWidgets('batteries', (tester) async {
    await start(tester, const Size(1280, 800));
    model.showTab(AppModel.performanceTab);
    await tester.pumpAndSettle();
    await _shot(tester, 'batteries-sidebar');
    await tester.tap(find.text('MacBook'));
    await tester.pumpAndSettle();
    await _shot(tester, 'batteries');
  });

  testWidgets('phone-sized list', (tester) async {
    DesktopIntegration.debugCustomTitleBar = false;
    await start(tester, const Size(400, 800), list: true);
    await _shot(tester, 'mobile-list');
  });
}
