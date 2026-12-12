import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../drives.dart';
import '../format.dart';
import '../platform.dart';
import '../src/rust/api/spaceman.dart' as core;
import 'help.dart';
import 'not_scanned.dart';

/// Top bar: which folder is scanned, disk usage and scan controls.
class ScanHeader extends StatelessWidget {
  const ScanHeader({super.key, required this.model, this.showHelp = false});

  final AppModel model;

  /// Narrow layouts have no sidebar to carry the help button.
  final bool showHelp;

  Future<void> _pickFolder() async {
    final path = await getDirectoryPath(initialDirectory: model.root);
    if (path != null) await model.setRoot(path);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final disk = model.diskSpace;
    final used = disk != null && disk.total > 0
        ? (1 - disk.free / disk.total).clamp(0.0, 1.0)
        : null;
    final progress = model.progress;
    final status =
        model.lastError ??
        (progress != null && progress.done && progress.partial
            ? 'Scan stopped'
            : null);

    final showMenu = model.drives.length > (canPickFolder ? 0 : 1);
    final drive = _DriveLabel(model: model, used: used, dropdown: showMenu);
    final selector = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: showMenu
              ? _DriveMenu(
                  model: model,
                  onPickFolder: canPickFolder ? _pickFolder : null,
                  child: drive,
                )
              : drive,
        ),
        if (canPickFolder)
          IconButton(
            tooltip: 'Choose folder',
            onPressed: _pickFolder,
            icon: const Icon(Icons.folder_open_outlined, size: 21),
          ),
      ],
    );

    final meter = _Usage(model: model, disk: disk, used: used);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: LayoutBuilder(
        builder: (context, box) {
          final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
          final inline = box.maxWidth >= 580 * scale.clamp(1.0, 2.0);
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
                    const SizedBox(width: 14),
                    Expanded(child: meter),
                    const SizedBox(
                      width: 24,
                      height: 20,
                      child: VerticalDivider(thickness: 1),
                    ),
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
                  if (showHelp) const HelpButton(),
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
                  child: meter,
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
    required this.used,
    required this.dropdown,
  });

  final AppModel model;
  final double? used;
  final bool dropdown;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final drive = model.rootDrive;
    final fraction = used;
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
          if (fraction != null) ...[
            const SizedBox(width: 8),
            Text(
              '${(fraction * 100).round()}%',
              semanticsLabel: '${(fraction * 100).round()}% of disk used',
              style: theme.textTheme.labelLarge?.copyWith(
                color: fraction > .9
                    ? theme.colorScheme.error
                    : theme.colorScheme.primary,
              ),
            ),
          ],
          if (dropdown) const Icon(Icons.arrow_drop_down, size: 20),
        ],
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
                  Text(d.name),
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
          const Divider(height: 8),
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

/// Keep the meter and its labels together when they move below the controls.
class _Usage extends StatelessWidget {
  const _Usage({required this.model, required this.disk, required this.used});

  final AppModel model;
  final core.DiskSpace? disk;
  final double? used;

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
    final label = !scanning
        ? (used == null ? null : '${formatBytes(space!.free)} free')
        : model.stopping
        ? 'Stopping...'
        : p == null
        ? 'Starting scan...'
        : 'Scanning · ${formatBytes(p.bytes)}';
    if (label == null && missing == null) return const SizedBox.shrink();
    final summary = [
      if (space != null && used != null)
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
            box.maxWidth < MediaQuery.textScalerOf(context).scale(390);
        return Row(
          children: [
            if (label != null)
              Expanded(
                child: Tooltip(
                  message: summary,
                  child: Row(
                    children: [
                      Expanded(
                        child: LinearProgressIndicator(
                          value: scanning ? null : used,
                          minHeight: 6,
                          borderRadius: BorderRadius.circular(4),
                          color: !scanning && used! > .9
                              ? colors.error
                              : colors.primary,
                          semanticsLabel: scanning
                              ? 'Scanning'
                              : 'Disk space used',
                        ),
                      ),
                      const SizedBox(width: 12),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: box.maxWidth * .65,
                        ),
                        child: Text(
                          label,
                          style: theme.textTheme.bodySmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              )
            else
              const Spacer(),
            if (missing != null) ...[
              const SizedBox(width: 8),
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
