import 'dart:io' show File, pid;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../history_chart_data.dart';
import '../platform.dart';
import '../process_history.dart';
import '../src/rust/api/performance.dart';
import '../src/rust/core/performance.dart';

enum _Action { follow, details, reveal, copyPath, copyPid, end }

/// Keep the selected sample fixed while the chart continues to update.
Future<void> showProcessMenu(
  BuildContext context, {
  required Offset global,
  required List<ProcessResourceLoad> processes,
  required ProcessHistoryFrame latest,
  required String Function(ProcessResourceLoad) usage,
  HistorySeriesKey? followed,
  void Function(HistorySeriesKey, String)? onFollow,
  void Function(HistorySeriesKey, String)? onDetails,
}) async {
  if (processes.isEmpty) return;
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final position = RelativeRect.fromSize(
    overlay.globalToLocal(global) & Size.zero,
    overlay.size,
  );
  final theme = Theme.of(context);
  final error = theme.colorScheme.error;
  final process = processes.length == 1
      ? processes.single
      : await showMenu<ProcessResourceLoad>(
          context: context,
          position: position,
          constraints: const BoxConstraints.tightFor(width: 336),
          items: [
            PopupMenuItem(
              enabled: false,
              height: 36,
              child: Text(
                'Choose a process',
                style: theme.textTheme.labelLarge,
              ),
            ),
            const PopupMenuDivider(),
            for (final p in processes)
              PopupMenuItem(
                value: p,
                height: 40,
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        'PID ${p.pid} · ${p.name}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Text(usage(p), style: theme.textTheme.bodySmall),
                  ],
                ),
              ),
          ],
        );
  if (process == null || !context.mounted) return;

  // A reused PID, even for the same executable, is a different target.
  final id = process.instanceId;
  final current = latest.restored || id == null
      ? null
      : latest.processes
            .where(
              (p) =>
                  p.pid == process.pid &&
                  p.instanceId == id &&
                  p.appId == process.appId &&
                  p.startedAt == process.startedAt,
            )
            .firstOrNull;
  final path = process.executablePath ?? current?.executablePath;
  final hasPath = path != null && path.isNotEmpty;
  final canEnd = current != null && process.pid > 1 && process.pid != pid;
  final name = process.name.isEmpty ? 'Process' : process.name;
  final title = '$name · PID ${process.pid}';
  final key = processKey(process);

  PopupMenuItem<_Action> entry(
    _Action action,
    IconData icon,
    String label, {
    bool enabled = true,
  }) {
    final color = enabled && action == _Action.end ? error : null;
    return PopupMenuItem(
      value: action,
      enabled: enabled,
      height: 40,
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 12),
          Expanded(
            child: Text(label, style: TextStyle(color: color)),
          ),
        ],
      ),
    );
  }

  final action = await showMenu<_Action>(
    context: context,
    position: position,
    constraints: const BoxConstraints.tightFor(width: 296),
    items: [
      PopupMenuItem(
        enabled: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: theme.textTheme.titleSmall),
              const SizedBox(height: 3),
              if (hasPath)
                Tooltip(
                  message: path,
                  child: Text(
                    path,
                    style: theme.textTheme.bodySmall,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                )
              else
                Text('File path unavailable', style: theme.textTheme.bodySmall),
              if (id != null && current == null)
                Text(
                  'Historical sample only',
                  style: theme.textTheme.labelSmall,
                ),
            ],
          ),
        ),
      ),
      const PopupMenuDivider(),
      if (onFollow != null)
        entry(
          _Action.follow,
          Icons.track_changes,
          key == followed ? 'Stop following' : 'Follow process',
        ),
      if (onDetails != null)
        entry(_Action.details, Icons.insights, 'Usage details'),
      if (canReveal)
        entry(
          _Action.reveal,
          Icons.folder_open_outlined,
          'Show in $fileManagerName',
          enabled: hasPath,
        ),
      entry(
        _Action.copyPath,
        Icons.content_copy,
        'Copy path',
        enabled: hasPath,
      ),
      entry(_Action.copyPid, Icons.tag, 'Copy PID'),
      const PopupMenuDivider(),
      entry(
        _Action.end,
        Icons.stop_circle_outlined,
        'End process…',
        enabled: canEnd,
      ),
    ],
  );
  if (action == null || !context.mounted) return;

  void notify(String message) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  try {
    switch (action) {
      case _Action.follow:
        onFollow?.call(key, name);
      case _Action.details:
        onDetails?.call(key, name);
      case _Action.reveal:
        if (!hasPath) return;
        if (!await File(path).exists()) {
          notify('Couldn’t find $path');
          return;
        }
        await reveal(path);
      case _Action.copyPath:
      case _Action.copyPid:
        final copyPath = action == _Action.copyPath;
        await Clipboard.setData(
          ClipboardData(text: copyPath ? path! : process.pid.toString()),
        );
        notify(copyPath ? 'Path copied' : 'PID copied');
      case _Action.end:
        if (!canEnd || id == null) return;
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('End process?'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: theme.textTheme.titleSmall),
                  if (hasPath)
                    SelectableText(path, style: theme.textTheme.bodySmall),
                  const SizedBox(height: 16),
                  const Text(
                    'This will force the process to quit. Unsaved work may be lost.',
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                autofocus: true,
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: error,
                  foregroundColor: theme.colorScheme.onError,
                ),
                onPressed: () => Navigator.pop(context, true),
                child: const Text('End process'),
              ),
            ],
          ),
        );
        if (confirmed != true || !context.mounted) return;
        await endProcess(pid: process.pid, instanceId: id);
        notify('End requested for $title');
    }
  } catch (error) {
    notify(
      'Couldn’t ${switch (action) {
        _Action.follow => 'follow the process',
        _Action.details => 'open usage details',
        _Action.reveal => 'show the file',
        _Action.copyPid || _Action.copyPath => 'copy to the clipboard',
        _Action.end => 'end $title',
      }}. $error',
    );
  }
}
