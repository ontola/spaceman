import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/src/rust/frb_generated.dart';

import 'app_model.dart';
import 'desktop_integration.dart';
import 'diagnostics.dart';
import 'palette.dart';
import 'platform.dart';
import 'screens/access_intro.dart';
import 'screens/apps.dart';
import 'screens/cleanup.dart';
import 'screens/explorer.dart';
import 'screens/performance.dart';
import 'screens/protected.dart';
import 'screens/startup.dart';
import 'widgets/fly_to.dart';
import 'widgets/help.dart';
import 'widgets/logo.dart';
import 'widgets/scan_header.dart';
import 'widgets/delete_status_bar.dart';
import 'widgets/selection_bar.dart';
import 'widgets/update_banner.dart';
import 'widgets/welcome.dart';
import 'widgets/settings.dart';
import 'widgets/sidebar.dart';
import 'widgets/title_bar.dart';

Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  final model = AppModel();
  await model.prepare();
  model.welcome = !model.preferences.welcomed;
  final diagnostics = model.diagnostics = Diagnostics(
    version: model.updates.version,
    crashReports: () => model.preferences.crashReports,
  );
  await diagnostics.start();
  model.updates.onFailure = diagnostics.reportUpdateFailure;
  unawaited(model.updates.reportFailedSwaps());
  final background =
      canOpenUrl &&
      await model.startDesktop(
        openPerformance: arguments.contains('--performance'),
      );
  runApp(SpaceManApp(model: model));
  model.performance.start(background: background);
  unawaited(model.batteries.startRecording());
  await model.init();
}

class SpaceManApp extends StatelessWidget {
  const SpaceManApp({super.key, required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SpaceMan',
      navigatorKey: model.navigatorKey,
      builder: (context, child) => CallbackShortcuts(
        bindings: {
          // On macOS the menu bar below handles Cmd+, itself.
          if (defaultTargetPlatform != TargetPlatform.macOS)
            const SingleActivator(
              LogicalKeyboardKey.comma,
              control: true,
              includeRepeats: false,
            ): () =>
                openSettings(model),
          if (defaultTargetPlatform == TargetPlatform.windows)
            const SingleActivator(
              LogicalKeyboardKey.keyM,
              control: true,
              alt: true,
              includeRepeats: false,
            ): model.openMonitor,
        },
        child: defaultTargetPlatform == TargetPlatform.macOS
            ? _MacMenuBar(model: model, child: child!)
            : child!,
      ),
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: seedColor, useMaterial3: true),
      darkTheme: ThemeData(
        colorSchemeSeed: seedColor,
        brightness: Brightness.dark,
        useMaterial3: true,
      ),
      home: HomePage(model: model),
    );
  }
}

/// The macOS menu bar: the standard app and window menus, with Settings...
/// on Cmd+, as Mac apps have it.
class _MacMenuBar extends StatelessWidget {
  const _MacMenuBar({required this.model, required this.child});

  final AppModel model;
  final Widget child;

  @override
  Widget build(BuildContext context) => PlatformMenuBar(
    menus: [
      PlatformMenu(
        label: 'SpaceMan',
        menus: [
          if (PlatformProvidedMenuItem.hasMenu(
            PlatformProvidedMenuItemType.about,
          ))
            const PlatformProvidedMenuItem(
              type: PlatformProvidedMenuItemType.about,
            ),
          PlatformMenuItemGroup(
            members: [
              PlatformMenuItem(
                label: 'Settings…',
                shortcut: const SingleActivator(
                  LogicalKeyboardKey.comma,
                  meta: true,
                ),
                onSelected: () => openSettings(model),
              ),
            ],
          ),
          const PlatformMenuItemGroup(
            members: [
              PlatformProvidedMenuItem(
                type: PlatformProvidedMenuItemType.servicesSubmenu,
              ),
            ],
          ),
          const PlatformMenuItemGroup(
            members: [
              PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hide),
              PlatformProvidedMenuItem(
                type: PlatformProvidedMenuItemType.hideOtherApplications,
              ),
              PlatformProvidedMenuItem(
                type: PlatformProvidedMenuItemType.showAllApplications,
              ),
            ],
          ),
          const PlatformProvidedMenuItem(
            type: PlatformProvidedMenuItemType.quit,
          ),
        ],
      ),
      const PlatformMenu(
        label: 'Window',
        menus: [
          PlatformProvidedMenuItem(
            type: PlatformProvidedMenuItemType.minimizeWindow,
          ),
          PlatformProvidedMenuItem(
            type: PlatformProvidedMenuItemType.zoomWindow,
          ),
          PlatformProvidedMenuItem(
            type: PlatformProvidedMenuItemType.toggleFullScreen,
          ),
        ],
      ),
    ],
    child: child,
  );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.model});

  final AppModel model;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  @override
  void initState() {
    super.initState();
    if (widget.model.welcome) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => showWelcome(widget.model),
      );
    }
  }

  static List<({IconData icon, IconData active, String label})>
  get _destinations => [
    (
      icon: Icons.folder_open_outlined,
      active: Icons.folder_open,
      label: 'Explore',
    ),
    (
      icon: Icons.cleaning_services_outlined,
      active: Icons.cleaning_services,
      label: 'Clean up',
    ),
    (icon: Icons.lock_outline, active: Icons.lock, label: 'Do not touch'),
    (icon: Icons.speed_outlined, active: Icons.speed, label: 'Performance'),
    // Android keeps apps out of reach of the file scan; see AppsScreen.
    if (AppModel.onAndroid)
      (icon: Icons.apps_outlined, active: Icons.apps, label: 'Apps'),
    if (AppModel.hasStartup)
      (
        icon: Icons.rocket_launch_outlined,
        active: Icons.rocket_launch,
        label: 'Startup',
      ),
  ];

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.model,
      builder: (context, _) {
        final model = widget.model;
        Widget performance() => PerformanceScreen(
          recorder: model.performance,
          preferences: model.preferences,
          settingsButton: SettingsButton(model: model),
          batterySection: AppModel.onAndroid
              ? ListenableBuilder(
                  listenable: model.batteries,
                  builder: (_, _) => BatterySection(
                    levels: model.batteries.levels,
                    history: model.batteries,
                  ),
                )
              : null,
        );
        if (model.access == DiskAccess.undecided) {
          return _framed(
            Scaffold(
              body: SafeArea(
                child: AccessIntro(
                  model: model,
                  onPerformance: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => Scaffold(
                        appBar: AppBar(toolbarHeight: 44),
                        body: SafeArea(child: performance()),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        }
        final page = switch (model.tab) {
          0 => ExplorerScreen(key: ValueKey(model.root), model: model),
          1 => CleanupScreen(key: ValueKey(model.root), model: model),
          2 => ProtectedScreen(model: model),
          AppModel.performanceTab => performance(),
          _ when AppModel.hasStartup => StartupScreen(
            impacts: model.startupImpacts,
            onMeasureAtLogin: model.measureAtLogin,
          ),
          _ => AppsScreen(model: model),
        };
        final cleanupBadge = model.suggestions.isEmpty
            ? null
            : '${model.suggestions.length}';

        // Back on another tab returns to Explore first.
        return PopScope(
          canPop: model.tab == 0,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) model.showTab(0);
          },
          child: CallbackShortcuts(
            bindings: {const CharacterActivator('?'): () => showHelp(context)},
            child: LayoutBuilder(
              builder: (context, constraints) {
                final wide = constraints.maxWidth >= 720;
                final body = Column(
                  children: [
                    UpdateBanner(model: model),
                    if (!model.systemTab) ...[
                      ScanHeader(model: model, wide: wide),
                      const Divider(height: 1),
                    ],
                    Expanded(child: page),
                    if (model.tab < 2 && model.selection.isNotEmpty)
                      SelectionBar(model: model),
                    DeleteStatusBar(model: model),
                  ],
                );
                if (!wide) {
                  return _framed(
                    Scaffold(
                      body: SafeArea(child: body),
                      bottomNavigationBar: NavigationBar(
                        selectedIndex: model.tab,
                        onDestinationSelected: widget.model.showTab,
                        destinations: [
                          for (final (i, d) in _destinations.indexed)
                            NavigationDestination(
                              icon: _badge(
                                _icon(i, d.icon),
                                i == 1 ? cleanupBadge : null,
                              ),
                              selectedIcon: _icon(i, d.active),
                              label: d.label,
                            ),
                        ],
                      ),
                    ),
                  );
                }
                if (!AppModel.onAndroid &&
                    DesktopIntegration.customTitleBar &&
                    defaultTargetPlatform != TargetPlatform.windows) {
                  // macOS: only the sidebar steps down for the traffic
                  // lights; the content runs up to the top of the window,
                  // with a thin strip there to drag the window by.
                  return Scaffold(
                    body: Row(
                      children: [
                        SizedBox(
                          width: Sidebar.width,
                          child: Material(
                            color: Theme.of(context)
                                .colorScheme
                                .surfaceContainerLow,
                            child: Column(
                              children: [
                                TitleBar(desktop: model.desktop),
                                Expanded(child: Sidebar(model: model)),
                              ],
                            ),
                          ),
                        ),
                        const VerticalDivider(width: 1),
                        Expanded(
                          child: Stack(
                            children: [
                              Positioned.fill(child: body),
                              Positioned(
                                top: 0,
                                left: 0,
                                right: 0,
                                child: WindowDragStrip(desktop: model.desktop),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                }
                if (!AppModel.onAndroid) {
                  return Scaffold(
                    body: Column(
                      children: [
                        if (DesktopIntegration.customTitleBar)
                          TitleBar(
                            desktop: model.desktop,
                            sidebarWidth: Sidebar.width,
                          ),
                        Expanded(
                          child: Row(
                            children: [
                              Sidebar(model: model),
                              const VerticalDivider(width: 1),
                              Expanded(child: SafeArea(child: body)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                }
                // Android tablets keep the rail, with the Apps tab.
                return Scaffold(
                  body: Row(
                    children: [
                      NavigationRail(
                        selectedIndex: model.tab,
                        onDestinationSelected: widget.model.showTab,
                        labelType: NavigationRailLabelType.all,
                        // The logo sits flush at the bottom, out of the way of
                        // the tabs.
                        trailing: Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              if (constraints.maxHeight > 500)
                                const HelpButton(),
                              SettingsButton(model: model),
                              if (constraints.maxHeight > 450) ...[
                                const SizedBox(height: 8),
                                canOpenUrl
                                    ? Tooltip(
                                        message: 'SpaceMan website',
                                        child: MouseRegion(
                                          cursor: SystemMouseCursors.click,
                                          child: GestureDetector(
                                            onTap: () => openUrl(websiteUrl),
                                            child: const SpaceManLogo(size: 40),
                                          ),
                                        ),
                                      )
                                    : const SpaceManLogo(size: 40),
                              ],
                            ],
                          ),
                        ),
                        destinations: [
                          for (final (i, d) in _destinations.indexed)
                            NavigationRailDestination(
                              icon: _badge(
                                _icon(i, d.icon),
                                i == 1 ? cleanupBadge : null,
                              ),
                              selectedIcon: _icon(i, d.active),
                              label: Text(d.label),
                            ),
                        ],
                      ),
                      const VerticalDivider(width: 1),
                      Expanded(child: SafeArea(child: body)),
                    ],
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }

  /// Adds SpaceMan's own title bar above [page] where it draws one.
  Widget _framed(Widget page) => DesktopIntegration.customTitleBar
      ? Column(
          children: [
            TitleBar(desktop: widget.model.desktop),
            Expanded(child: page),
          ],
        )
      : page;

  /// The icon of tab [i]. Items marked do not touch fly to the one of
  /// the Do not touch tab.
  Widget _icon(int i, IconData icon) => i == 2
      ? KeyedSubtree(key: doNotTouchTarget, child: Icon(icon))
      : Icon(icon);

  Widget _badge(Widget icon, String? label) =>
      label == null ? icon : Badge(label: Text(label), child: icon);
}
