import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../app_preferences.dart';
import '../batteries.dart';
import '../battery_history.dart';
import '../drives.dart';
import '../format.dart';
import '../platform.dart';
import '../process_history.dart';
import 'battery_chart.dart';
import 'fly_to.dart';
import 'help.dart';
import 'logo.dart';
import 'settings.dart';

/// The desktop sidebar: the drives (and a picked folder) as places, with
/// Explore, Clean up and Do not touch under the one being scanned, and a
/// live section at the bottom that opens Performance.
class Sidebar extends StatefulWidget {
  const Sidebar({super.key, required this.model});

  final AppModel model;

  static const width = 272.0;

  @override
  State<Sidebar> createState() => _SidebarState();
}

class _SidebarState extends State<Sidebar> {
  Timer? _drives;

  @override
  void initState() {
    super.initState();
    // Free space changes as files come and go, and drives get plugged in.
    _drives = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(widget.model.refreshDrives()),
    );
  }

  @override
  void dispose() {
    _drives?.cancel();
    super.dispose();
  }

  Future<void> _open(String path) async {
    final model = widget.model;
    if (model.systemTab) model.showTab(0);
    await model.setRoot(path);
  }

  Future<void> _folderMenu(BuildContext context, String path, Offset at) async {
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: const [
        PopupMenuItem(value: 'remove', child: Text('Remove from sidebar')),
      ],
    );
    if (choice == 'remove') widget.model.removeFolder(path);
  }

  Future<void> _pickFolder() async {
    final path = await getDirectoryPath(initialDirectory: widget.model.root);
    if (path != null) await _open(path);
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final theme = Theme.of(context);
    final tall = MediaQuery.sizeOf(context).height > 560;
    final scanned = model.drives.indexWhere((d) => d.path == model.root);
    // The folder being scanned is always listed, even before it is saved.
    final folders = {
      for (final e in model.folders.entries)
        if (!model.drives.any((d) => d.path == e.key)) e.key: e.value,
      if (model.root.isNotEmpty &&
          scanned < 0 &&
          !model.folders.containsKey(model.root))
        model.root: null,
    };
    // Expanded only while one of its own views shows, not on Performance
    // or Startup.
    final expanded = !model.systemTab;
    final open = expanded ? scanned : -1;
    // How much there is to gain says more than how many items there are.
    final cleanup = model.suggestions.isEmpty
        ? null
        : formatBytes(
            model.suggestions.fold<int>(0, (sum, s) => sum + s.node.size),
          );
    final tabs = _Tabs(model: model, cleanupBadge: cleanup);

    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      child: SizedBox(
        width: Sidebar.width,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              // Not a lazy list: the tabs, with the Do not touch target,
              // move between places as the scanned one changes.
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (model.drives.isNotEmpty) const _SectionLabel('Drives'),
                    for (final (i, d) in model.drives.indexed) ...[
                      _Place(
                        icon: driveIcon(d),
                        name: d.name,
                        tooltip: d.path,
                        used: d.total > 0 ? (d.total - d.free) / d.total : null,
                        open: i == open,
                        onTap: () => _open(d.path),
                      ),
                      if (i == open) tabs,
                    ],
                    if (folders.isNotEmpty || canPickFolder)
                      const _SectionLabel('Folders'),
                    for (final MapEntry(key: path, value: size)
                        in folders.entries) ...[
                      GestureDetector(
                        onSecondaryTapUp: (d) =>
                            _folderMenu(context, path, d.globalPosition),
                        child: _Place(
                          icon: Icons.folder_outlined,
                          name: _folderName(path),
                          tooltip: path,
                          detail: size == null ? null : formatBytes(size),
                          open: expanded && path == model.root,
                          onTap: () => _open(path),
                        ),
                      ),
                      if (expanded && path == model.root) tabs,
                    ],
                    if (canPickFolder)
                      _Row(
                        // Its icon lines up with the folders' icons.
                        indent: 16,
                        icon: Icons.add,
                        label: 'Choose a folder…',
                        muted: true,
                        onTap: _pickFolder,
                      ),
                    // Nothing to scan yet: still reach the tabs.
                    if (model.root.isEmpty) tabs,
                  ],
                ),
              ),
            ),
            if (AppModel.hasStartup)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: _StartupSection(model: model),
              ),
            // Keep both monitors in view while drives and folders scroll.
            // A long device list can scroll without crowding out navigation.
            ListenableBuilder(
              listenable: model.batteries,
              builder: (_, _) => ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * .3,
                ),
                child: SingleChildScrollView(
                  primary: false,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: BatterySection(
                    levels: model.batteries.levels,
                    history: model.batteries,
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: _PerformanceSection(model: model),
            ),
            Padding(
              // No bottom padding: the astronaut stands on the window's edge.
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
              child: Row(
                children: [
                  const Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: HelpButton(),
                    ),
                  ),
                  _FooterLogo(size: tall ? 80 : 48),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: SettingsButton(model: model),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FooterLogo extends StatelessWidget {
  const _FooterLogo({required this.size});
  final double size;

  @override
  Widget build(BuildContext context) {
    final logo = SpaceManLogo(size: size);
    if (!canOpenUrl) return logo;
    return Tooltip(
      message: 'SpaceMan website',
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () => openUrl(websiteUrl),
        child: logo,
      ),
    );
  }
}

String _folderName(String path) {
  final parts = path.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty);
  return parts.isEmpty ? path : parts.last;
}

IconData driveIcon(Drive d) =>
    d.main ? Icons.computer_outlined : Icons.storage_outlined;

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 14, 12, 6),
      child: Text(
        text.toUpperCase(),
        style: theme.textTheme.labelSmall?.copyWith(
          letterSpacing: 1,
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// A drive or folder: its name, how full it is, and whether it is the one
/// being scanned.
class _Place extends StatelessWidget {
  const _Place({
    required this.icon,
    required this.name,
    required this.tooltip,
    required this.open,
    required this.onTap,
    this.used,
    this.detail,
  });

  final IconData icon;

  /// Shown on the right instead of how full it is, such as a folder's size.
  final String? detail;
  final String name;
  final String tooltip;
  final double? used;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fraction = used?.clamp(0.0, 1.0);
    final color = fraction != null && fraction > .9
        ? scheme.error
        : scheme.primary;
    final percent = fraction == null ? null : '${(fraction * 100).round()}%';
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 600),
      child: Material(
        color: open ? scheme.surfaceContainerHighest : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
            child: Row(
              children: [
                Icon(
                  open ? Icons.expand_more : Icons.chevron_right,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Icon(icon, size: 20, color: scheme.onSurfaceVariant),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelLarge,
                            ),
                          ),
                          if (detail != null && percent == null)
                            Text(
                              detail!,
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          if (percent != null)
                            Text(
                              percent,
                              semanticsLabel: '$percent used',
                              style: theme.textTheme.labelLarge?.copyWith(
                                color: color,
                              ),
                            ),
                        ],
                      ),
                      if (fraction != null) ...[
                        const SizedBox(height: 5),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(2),
                          child: LinearProgressIndicator(
                            value: fraction,
                            minHeight: 4,
                            color: color,
                            backgroundColor: scheme.outlineVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Explore, Clean up and Do not touch, under the place being scanned.
class _Tabs extends StatelessWidget {
  const _Tabs({required this.model, required this.cleanupBadge});

  final AppModel model;
  final String? cleanupBadge;

  @override
  Widget build(BuildContext context) {
    Widget tab(int i, IconData icon, IconData active, String label) {
      final selected = model.tab == i;
      final shown = Icon(selected ? active : icon, size: 20);
      return _Row(
        indent: 26,
        icon: null,
        leading: i == 2
            ? KeyedSubtree(key: doNotTouchTarget, child: shown)
            : shown,
        label: label,
        selected: selected,
        badge: i == 1 ? cleanupBadge : null,
        onTap: () => model.showTab(i),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          tab(0, Icons.folder_outlined, Icons.folder, 'Explore'),
          tab(
            1,
            Icons.cleaning_services_outlined,
            Icons.cleaning_services,
            'Clean up',
          ),
          tab(2, Icons.lock_outline, Icons.lock, 'Do not touch'),
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.label,
    required this.onTap,
    this.icon,
    this.leading,
    this.indent = 0,
    this.selected = false,
    this.muted = false,
    this.badge,
  });

  final IconData? icon;
  final Widget? leading;
  final String label;
  final double indent;
  final bool selected;
  final bool muted;
  final String? badge;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final color = selected
        ? scheme.onSecondaryContainer
        : muted
        ? scheme.onSurfaceVariant
        : scheme.onSurface;
    return Padding(
      padding: EdgeInsets.only(left: indent, top: 1, bottom: 1),
      child: Semantics(
        selected: selected,
        button: true,
        child: Material(
          color: selected ? scheme.secondaryContainer : Colors.transparent,
          shape: const StadiumBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: SizedBox(
              height: 38,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: IconTheme.merge(
                  data: IconThemeData(color: color, size: 20),
                  child: Row(
                    children: [
                      leading ?? Icon(icon),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: color,
                            fontWeight: selected ? FontWeight.w600 : null,
                          ),
                        ),
                      ),
                      if (badge != null) Badge(label: Text(badge!)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A header like Performance's that opens Startup apps.
class _StartupSection extends StatelessWidget {
  const _StartupSection({required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final selected = model.tab == AppModel.startupTab;
    return Semantics(
      selected: selected,
      button: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => model.showTab(AppModel.startupTab),
        child: Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Row(
            children: [
              const Expanded(child: _SectionLabel('Startup apps')),
              Padding(
                padding: const EdgeInsets.only(right: 12, top: 8),
                child: Icon(
                  Icons.chevron_right,
                  size: 16,
                  color: selected ? scheme.primary : scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// CPU, memory and GPU right now, each with its last minute as a line.
/// Opens Performance.
class _PerformanceSection extends StatelessWidget {
  const _PerformanceSection({required this.model});

  final AppModel model;

  static const _samples = 60;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final selected = model.tab == AppModel.performanceTab;
    return ListenableBuilder(
      listenable: model.performance,
      builder: (context, _) {
        // The last minute of live readings, since the last gap.
        final frames = <ProcessHistoryFrame>[];
        for (final f in model.performance.frames.reversed) {
          if (frames.length == _samples || f.restored) break;
          frames.add(f);
          if (f.gapBefore) break;
        }
        final recent = frames.reversed.toList();
        final hasGpu = recent.any((f) => f.gpus.isNotEmpty);
        final metrics = [
          (MenuBarMetric.cpu, MenuBarMetric.cpu.symbol, scheme.primary),
          (MenuBarMetric.memory, MenuBarMetric.memory.symbol, scheme.tertiary),
          if (hasGpu)
            (MenuBarMetric.gpu, MenuBarMetric.gpu.symbol, scheme.secondary),
        ];
        return Semantics(
          selected: selected,
          button: true,
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => model.showTab(AppModel.performanceTab),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const Expanded(child: _SectionLabel('Performance')),
                    Padding(
                      padding: const EdgeInsets.only(right: 12, top: 8),
                      child: Icon(
                        Icons.chevron_right,
                        size: 16,
                        color: selected
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                for (final (metric, icon, color) in metrics)
                  _ReadingRow(
                    icon: icon,
                    label: metric.label,
                    percent: recent.isEmpty
                        ? null
                        : AppModel.menuBarValue(metric, recent.last)?.round(),
                    color: color,
                    chart: CustomPaint(
                      painter: _Sparkline([
                        for (final f in recent)
                          AppModel.menuBarValue(metric, f) ?? 0,
                      ], color),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ReadingRow extends StatelessWidget {
  const _ReadingRow({
    required this.icon,
    required this.label,
    required this.percent,
    required this.color,
    required this.chart,
    this.status,
    this.statusIcon,
    this.statusSemantics,
  });

  final IconData icon;
  final String label;
  final String? status;

  /// Drawn before [status], with [statusSemantics] read in its place.
  final IconData? statusIcon;
  final String? statusSemantics;
  final int? percent;
  final Color color;
  final Widget chart;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final current = percent == null ? '–' : '$percent%';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          Icon(icon, size: 18, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelLarge,
                ),
                if (status case final detail?)
                  Text.rich(
                    TextSpan(
                      children: [
                        if (statusIcon case final icon?)
                          WidgetSpan(
                            alignment: PlaceholderAlignment.middle,
                            child: Semantics(
                              label: statusSemantics,
                              child: Icon(
                                icon,
                                size: 12,
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        TextSpan(text: detail),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          SizedBox(width: 70, height: 18, child: chart),
          const SizedBox(width: 8),
          SizedBox(
            width: 44,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                current,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: color,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Sparkline extends CustomPainter {
  _Sparkline(this.values, this.color);

  final List<double> values;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.length < 2) return;
    final step = size.width / (_PerformanceSection._samples - 1);
    // New readings enter at the right edge.
    final start = size.width - step * (values.length - 1);
    Offset at(int i) => Offset(
      start + i * step,
      size.height - (values[i].clamp(0, 100) / 100) * size.height,
    );
    final line = Path()..moveTo(at(0).dx, at(0).dy);
    for (var i = 1; i < values.length; i++) {
      line.lineTo(at(i).dx, at(i).dy);
    }
    final area = Path.from(line)
      ..lineTo(size.width, size.height)
      ..lineTo(start, size.height)
      ..close();
    canvas.drawPath(area, Paint()..color = color.withValues(alpha: .16));
    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_Sparkline old) =>
      old.color != color || !identical(old.values, values);
}

class BatterySection extends StatelessWidget {
  const BatterySection({super.key, required this.levels, this.history});

  final BatteryHistory? history;

  final List<Battery> levels;

  /// A bolt and "2h48" while charging, or "2h48 left" on battery, with the
  /// same estimate as the battery history chart. The bolt keeps it on one
  /// line in the narrow sidebar.
  String? _batteryStatus(Battery battery) {
    final forecast = history == null
        ? null
        : batteryForecast(battery, history!.points(battery.name));
    final time = switch (forecast) {
      (:final minutes, target: _) =>
        '${minutes ~/ 60}h${(minutes % 60).toString().padLeft(2, '0')}',
      null => null,
    };
    if (battery.state == ChargeState.charging) {
      return time ?? 'Charging';
    }
    return time == null ? battery.status : '$time left';
  }

  @override
  Widget build(BuildContext context) {
    if (levels.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionLabel('Batteries'),
        for (final battery in levels)
          Tooltip(
            message: battery.name,
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: history == null
                  ? null
                  : () => showBatteryHistory(context, history!, battery.name),
              child: _ReadingRow(
                icon: switch (battery.kind) {
                  BatteryKind.device => Icons.smartphone,
                  BatteryKind.laptop => Icons.laptop_mac,
                  BatteryKind.mouse => Icons.mouse_outlined,
                  BatteryKind.headphones => Icons.headphones,
                  BatteryKind.keyboard => Icons.keyboard_outlined,
                  BatteryKind.accessory => Icons.bluetooth,
                },
                label: battery.name,
                status: _batteryStatus(battery),
                statusIcon: battery.state == ChargeState.charging
                    ? Icons.bolt
                    : null,
                statusSemantics: battery.state == ChargeState.charging
                    ? 'Charging'
                    : null,
                percent: battery.percent,
                color: battery.percent <= 20 ? scheme.error : scheme.primary,
                chart: history == null
                    ? const SizedBox.shrink()
                    : BatteryChart(history: history!, name: battery.name),
              ),
            ),
          ),
      ],
    );
  }
}
