import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../app_preferences.dart';
import '../batteries.dart';
import '../drives.dart';
import '../format.dart';
import '../platform.dart';
import '../process_history.dart';
import 'fly_to.dart';
import 'help.dart';
import 'logo.dart';
import 'settings.dart';

/// The desktop sidebar: the drives (and a picked folder) as places, with
/// Explore, Clean up and Do not touch under the one being scanned, and a
/// live system card at the bottom that opens Performance.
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
    if (model.tab == AppModel.performanceTab) model.showTab(0);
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
    // Expanded only while one of its own views shows, not on Performance.
    final expanded = model.tab != AppModel.performanceTab;
    final open = expanded ? scanned : -1;
    final cleanup = model.suggestions.isEmpty
        ? null
        : '${model.suggestions.length}';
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
                    const _Batteries(),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: _SystemCard(model: model),
            ),
            Padding(
              // No bottom padding: the astronaut stands on the window's edge.
              padding: const EdgeInsets.fromLTRB(6, 6, 10, 0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(
                      children: [
                        if (tall) const HelpButton(),
                        SettingsButton(model: model),
                      ],
                    ),
                  ),
                  const Spacer(),
                  if (tall)
                    canOpenUrl
                        ? Tooltip(
                            message: 'SpaceMan website',
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: GestureDetector(
                                onTap: () => openUrl(websiteUrl),
                                child: const SpaceManLogo(size: 32),
                              ),
                            ),
                          )
                        : const SpaceManLogo(size: 32),
                ],
              ),
            ),
          ],
        ),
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

/// CPU, memory and GPU right now, each with its last minute as a line.
/// Opens Performance.
class _SystemCard extends StatelessWidget {
  const _SystemCard({required this.model});

  final AppModel model;

  static const _samples = 60;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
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
          (MenuBarMetric.cpu, scheme.primary),
          (MenuBarMetric.memory, scheme.tertiary),
          if (hasGpu) (MenuBarMetric.gpu, scheme.secondary),
        ];
        return Material(
          color: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => model.showTab(AppModel.performanceTab),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        selected ? Icons.speed : Icons.speed_outlined,
                        size: 18,
                        color: selected
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Performance',
                          style: theme.textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Icon(
                        Icons.chevron_right,
                        size: 16,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                  for (final (metric, color) in metrics) ...[
                    const SizedBox(height: 8),
                    _Metric(
                      label: metric.label,
                      values: [
                        for (final f in recent)
                          AppModel.menuBarValue(metric, f) ?? 0,
                      ],
                      color: color,
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _Metric extends StatelessWidget {
  const _Metric({
    required this.label,
    required this.values,
    required this.color,
  });

  final String label;
  final List<double> values;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final current = values.isEmpty ? null : '${values.last.round()}%';
    final style = theme.textTheme.labelMedium;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: style?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            Text(
              current ?? '–',
              style: style?.copyWith(
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: 3),
        SizedBox(
          height: 18,
          child: CustomPaint(
            painter: _Sparkline(values, color),
            size: Size.infinite,
          ),
        ),
      ],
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
    final step = size.width / (_SystemCard._samples - 1);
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

class _Batteries extends StatefulWidget {
  const _Batteries();

  @override
  State<_Batteries> createState() => _BatteriesState();
}

class _BatteriesState extends State<_Batteries> {
  List<Battery> _levels = const [];
  Timer? _timer;
  AppLifecycleListener? _listener;
  bool _reading = false;

  @override
  void initState() {
    super.initState();
    if (defaultTargetPlatform != TargetPlatform.macOS) return;
    _listener = AppLifecycleListener(
      onShow: _refresh,
      onHide: () => _timer?.cancel(),
    );
    _refresh();
  }

  Future<void> _refresh() async {
    if (_reading) return;
    _timer?.cancel();
    _reading = true;
    final levels = await readBatteries();
    _reading = false;
    if (!mounted) return;
    setState(() => _levels = levels);
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.hidden) {
      _timer = Timer(const Duration(minutes: 1), _refresh);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _listener?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => BatterySection(levels: _levels);
}

class BatterySection extends StatelessWidget {
  const BatterySection({super.key, required this.levels});

  final List<Battery> levels;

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
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
              child: Row(
                children: [
                  Icon(
                    switch (battery.kind) {
                      BatteryKind.laptop => Icons.laptop_mac,
                      BatteryKind.mouse => Icons.mouse_outlined,
                      BatteryKind.headphones => Icons.headphones,
                      BatteryKind.keyboard => Icons.keyboard_outlined,
                      BatteryKind.accessory => Icons.bluetooth,
                    },
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          battery.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelLarge,
                        ),
                        if (battery.status case final status?)
                          Text(
                            status,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${battery.percent}%',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: battery.percent <= 20
                          ? scheme.error
                          : scheme.primary,
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
