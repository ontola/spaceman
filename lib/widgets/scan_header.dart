import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../drives.dart';
import '../format.dart';
import '../platform.dart';
import '../src/rust/api/spaceman.dart' as core;
import 'settings.dart';
import 'not_scanned.dart';

/// Top bar: which folder is scanned, disk usage and scan controls.
class ScanHeader extends StatelessWidget {
  const ScanHeader({super.key, required this.model, this.showSettings = false});

  final AppModel model;

  /// Narrow layouts have no sidebar to carry the settings button.
  final bool showSettings;

  Future<void> _pickFolder() async {
    final path = await getDirectoryPath(initialDirectory: model.root);
    if (path != null) await model.setRoot(path);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final disk = model.diskSpace;
    final progress = model.progress;
    final status =
        model.lastError ??
        (progress != null && progress.done && progress.partial
            ? 'Scan stopped'
            : null);

    // Even when drive discovery fails, desktop users can still pick a folder.
    final showMenu = canPickFolder || model.drives.length > 1;
    final drive = _DriveLabel(model: model, disk: disk, dropdown: showMenu);
    final selector = showMenu
        ? _DriveMenu(
            model: model,
            onPickFolder: canPickFolder ? _pickFolder : null,
            child: drive,
          )
        : drive;
    final details = _ScanDetails(model: model, disk: disk);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: LayoutBuilder(
        builder: (context, box) {
          final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
          final inline = box.maxWidth >= 460 * scale.clamp(1.0, 2.0);
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  if (inline) ...[
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: box.maxWidth * .36),
                      child: selector,
                    ),
                    const SizedBox(width: 16),
                    Expanded(child: details),
                    const SizedBox(width: 8),
                  ] else
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: selector,
                      ),
                    ),
                  if (model.tab == 0 && model.rootNode != null)
                    IconButton(
                      tooltip: model.treemap ? 'List' : 'Treemap',
                      onPressed: () => model.setTreemap(!model.treemap),
                      icon: Icon(
                        model.treemap
                            ? Icons.view_list_outlined
                            : Icons.dashboard_outlined,
                        size: 21,
                      ),
                    ),
                  if (showSettings) SettingsButton(model: model),
                  if (model.scanning)
                    IconButton(
                      tooltip: 'Stop scan',
                      onPressed: model.cancelScan,
                      icon: const Icon(Icons.stop_circle_outlined, size: 21),
                    )
                  else
                    MenuAnchor(
                      menuChildren: [
                        MenuItemButton(
                          onPressed: () => model.scan(full: true),
                          leadingIcon: const Icon(Icons.refresh),
                          child: const Text('Full rescan (ignore cache)'),
                        ),
                      ],
                      builder: (context, controller, _) => GestureDetector(
                        onSecondaryTap: controller.open,
                        onLongPress: controller.open,
                        child: IconButton(
                          tooltip: 'Rescan (right-click for a full rescan)',
                          onPressed: model.scan,
                          icon: const Icon(Icons.refresh, size: 21),
                        ),
                      ),
                    ),
                ],
              ),
              if (!inline)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: details,
                ),
              if (status != null || model.access == DiskAccess.limited)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  child: Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12,
                    children: [
                      if (status != null)
                        Text(
                          status,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: model.lastError == null
                                ? theme.colorScheme.onSurfaceVariant
                                : theme.colorScheme.error,
                          ),
                        ),
                      if (model.access == DiskAccess.limited)
                        _Chip(
                          icon: Icons.shield_outlined,
                          label: 'Full Disk Access',
                          tooltip:
                              'Desktop, Documents and other protected folders are '
                              'skipped. Click to grant access.',
                          onTap: model.showAccessIntro,
                        ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _DriveLabel extends StatelessWidget {
  const _DriveLabel({
    required this.model,
    required this.disk,
    required this.dropdown,
  });

  final AppModel model;
  final core.DiskSpace? disk;
  final bool dropdown;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final drive = model.rootDrive;
    final space = disk;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (drive != null && MediaQuery.sizeOf(context).width >= 380) ...[
            Icon(_driveIcon(drive), size: 19, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Tooltip(
              message: model.root,
              child: Text(
                drive?.name ?? model.root,
                style: theme.textTheme.titleMedium,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          if (space != null && space.total > 0) ...[
            const SizedBox(width: 8),
            _DiskPercent(free: space.free, total: space.total),
          ],
          if (dropdown) const Icon(Icons.arrow_drop_down, size: 20),
        ],
      ),
    );
  }
}

class _DiskPercent extends StatelessWidget {
  const _DiskPercent({required this.free, required this.total});

  final int free;
  final int total;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final used = ((total - free) / total).clamp(0.0, 1.0);
    final label = '${(used * 100).round()}%';
    return Text(
      label,
      semanticsLabel: '$label of disk used',
      style: theme.textTheme.labelLarge?.copyWith(
        color: used > .9 ? theme.colorScheme.error : theme.colorScheme.primary,
      ),
    );
  }
}

IconData _driveIcon(Drive d) => switch ((d.main, AppModel.onAndroid)) {
  (true, true) => Icons.smartphone_outlined,
  (true, false) => Icons.computer_outlined,
  (false, true) => Icons.sd_card_outlined,
  (false, false) => Icons.storage_outlined,
};

/// What is scanned, as a dropdown: the drive's name or the folder's path,
/// with the other drives and a folder picker in the menu.
class _DriveMenu extends StatelessWidget {
  const _DriveMenu({
    required this.model,
    required this.child,
    this.onPickFolder,
  });

  final Widget child;

  final AppModel model;

  /// Null where folders can not be picked, as on Android.
  final VoidCallback? onPickFolder;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return MenuAnchor(
      alignmentOffset: const Offset(0, 4),
      menuChildren: [
        for (final d in model.drives)
          MenuItemButton(
            leadingIcon: Icon(
              d.path == model.root ? Icons.check : _driveIcon(d),
              size: 20,
            ),
            onPressed: () => model.setRoot(d.path),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          d.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (d.total > 0) ...[
                        const SizedBox(width: 8),
                        _DiskPercent(free: d.free, total: d.total),
                      ],
                    ],
                  ),
                  Text(
                    '${formatBytes(d.free)} free of ${formatBytes(d.total)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (onPickFolder != null) ...[
          if (model.drives.isNotEmpty) const Divider(height: 8),
          MenuItemButton(
            leadingIcon: const Icon(Icons.folder_open_outlined, size: 20),
            onPressed: onPickFolder,
            child: const Text('Choose folder...'),
          ),
        ],
      ],
      builder: (context, controller, _) => InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () {
          if (controller.isOpen) {
            controller.close();
          } else {
            model.refreshDrives();
            controller.open();
          }
        },
        child: child,
      ),
    );
  }
}

/// A small tappable label with an icon, for the status line.
class _Chip extends StatelessWidget {
  const _Chip({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: theme.colorScheme.primary),
              const SizedBox(width: 4),
              Text(
                label,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Move the scan details below the controls when space is limited.
class _ScanDetails extends StatelessWidget {
  const _ScanDetails({required this.model, required this.disk});

  final AppModel model;
  final core.DiskSpace? disk;

  String? _notScanned() {
    if (model.scanning || model.rootNode == null) return null;
    final outside = model.unscanned;
    if (outside >= AppModel.unscannedThreshold) {
      return '${formatBytes(outside)} not scanned';
    }
    final unreadable = core.unreadableFolders().length;
    if (unreadable == 0) return null;
    return '${unreadable >= 200 ? '200+' : unreadable} unreadable';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final space = disk;
    final p = model.progress;
    final missing = _notScanned();
    final scanning = model.scanning;
    final fraction = model.scanFraction;
    final label = !scanning
        ? (space == null || space.total <= 0
              ? null
              : '${formatBytes(space.free)} free')
        : model.stopping
        ? 'Stopping...'
        : p == null
        ? 'Starting scan...'
        : fraction == null
        ? 'Scanning · ${formatBytes(p.bytes)}'
        : 'Scanning ${(fraction * 100).floor()}% · ${formatBytes(p.bytes)}';
    if (label == null && missing == null) return const SizedBox.shrink();
    final summary = [
      if (space != null && space.total > 0)
        '${formatBytes(space.total - space.free)} used of ${formatBytes(space.total)}',
      if (!scanning && model.rootNode != null)
        '${formatBytes(model.rootNode!.size)} scanned'
            '${p != null && p.done ? ' in ${(p.elapsedMs / 1000).toStringAsFixed(1)} s' : ''}',
      if (!scanning && model.scannedAt != null)
        'Last scan ${formatAgo(model.scannedAt!)}',
    ].join('\n');
    return LayoutBuilder(
      builder: (context, box) {
        final compact =
            box.maxWidth < 26 * MediaQuery.textScalerOf(context).scale(12);
        return Row(
          children: [
            if (scanning) ...[
              SizedBox.square(
                dimension: 14,
                child: CircularProgressIndicator(
                  // Spins until there is something to measure against.
                  value: p == null || model.stopping ? null : fraction,
                  strokeWidth: 2,
                  backgroundColor: fraction == null
                      ? null
                      : colors.primary.withValues(alpha: 0.15),
                ),
              ),
              const SizedBox(width: 8),
            ],
            if (label != null)
              Flexible(
                child: Tooltip(
                  message: summary,
                  child: Text(
                    label,
                    style: theme.textTheme.bodySmall,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            if (missing != null) ...[
              if (label != null) const SizedBox(width: 10),
              Tooltip(
                message: compact ? missing : 'What wasn’t scanned?',
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => showNotScanned(context, model),
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.info_outline,
                          size: 16,
                          color: colors.onSurfaceVariant,
                        ),
                        if (!compact) ...[
                          const SizedBox(width: 6),
                          Text(
                            missing,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}
