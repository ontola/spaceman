import 'dart:io' show File, pid;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../history_chart_data.dart';
import '../platform.dart';
import '../process_history.dart';
import '../src/rust/api/performance.dart';
import '../src/rust/core/performance.dart';

enum _Action { follow, details, reveal, copyPath, copyPid, end }

/// One recorded process instance and what can be done with it now.
class ProcessTarget {
  ProcessTarget._(
    this.process,
    this.current,
    this.path,
    this.followed,
    this.onFollow,
  );

  /// A reused PID, even for the same executable, is a different target.
  factory ProcessTarget(
    ProcessResourceLoad process,
    ProcessHistoryFrame latest, {
    HistorySeriesKey? followed,
    void Function(HistorySeriesKey, String)? onFollow,
  }) {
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
    return ProcessTarget._(
      process,
      current,
      process.executablePath ?? current?.executablePath,
      followed,
      onFollow,
    );
  }

  final ProcessResourceLoad process;

  /// The same instance in the latest sample, if it is still running.
  final ProcessResourceLoad? current;
  final String? path;
  final HistorySeriesKey? followed;
  final void Function(HistorySeriesKey, String)? onFollow;

  String? get id => process.instanceId;
  bool get hasPath => path != null && path!.isNotEmpty;
  bool get canEnd => current != null && process.pid > 1 && process.pid != pid;
  bool get historicalOnly => id != null && current == null;
  String get name => process.name.isEmpty ? 'Process' : process.name;
  String get title => '$name · PID ${process.pid}';
  HistorySeriesKey get key => processKey(process);
  bool get isFollowed => key == followed;
}

/// Lets the user pick one instance when a series holds several processes.
Future<ProcessResourceLoad?> _choose(
  BuildContext context,
  RelativeRect position,
  List<ProcessResourceLoad> processes,
  String Function(ProcessResourceLoad) usage,
) async {
  if (processes.length == 1) return processes.single;
  final theme = Theme.of(context);
  return showMenu<ProcessResourceLoad>(
    context: context,
    position: position,
    constraints: const BoxConstraints.tightFor(width: 336),
    items: [
      PopupMenuItem(
        enabled: false,
        height: 36,
        child: Text('Choose a process', style: theme.textTheme.labelLarge),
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
}

RelativeRect _at(BuildContext context, Offset global) {
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  return RelativeRect.fromSize(
    overlay.globalToLocal(global) & Size.zero,
    overlay.size,
  );
}

/// A click opens the usage details of a process, with its actions.
Future<void> openProcessDetails(
  BuildContext context, {
  required Offset global,
  required List<ProcessResourceLoad> processes,
  required ProcessHistoryFrame latest,
  required String Function(ProcessResourceLoad) usage,
  required void Function(ProcessTarget) onDetails,
  HistorySeriesKey? followed,
  void Function(HistorySeriesKey, String)? onFollow,
}) async {
  if (processes.isEmpty) return;
  final process = await _choose(
    context,
    _at(context, global),
    processes,
    usage,
  );
  if (process == null || !context.mounted) return;
  onDetails(
    ProcessTarget(process, latest, followed: followed, onFollow: onFollow),
  );
}

/// The actions of [target] as buttons, such as in the usage details.
class ProcessActionBar extends StatelessWidget {
  const ProcessActionBar({super.key, required this.target, this.onFollowed});

  final ProcessTarget target;

  /// After following or unfollowing, for example to close a dialog.
  final VoidCallback? onFollowed;

  @override
  Widget build(BuildContext context) {
    final error = Theme.of(context).colorScheme.error;
    Widget button(
      _Action action,
      IconData icon,
      String label, {
      bool enabled = true,
    }) => OutlinedButton.icon(
      key: ValueKey('process-action-${action.name}'),
      style: action == _Action.end
          ? OutlinedButton.styleFrom(foregroundColor: error)
          : null,
      onPressed: enabled
          ? () async {
              await _perform(context, action, target);
              if (action == _Action.follow) onFollowed?.call();
            }
          : null,
      icon: Icon(icon, size: 18),
      label: Text(label),
    );

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        if (target.onFollow != null)
          button(
            _Action.follow,
            Icons.track_changes,
            target.isFollowed ? 'Stop following' : 'Follow',
          ),
        if (canReveal)
          button(
            _Action.reveal,
            Icons.folder_open_outlined,
            'Show in $fileManagerName',
            enabled: target.hasPath,
          ),
        button(
          _Action.copyPath,
          Icons.content_copy,
          'Copy path',
          enabled: target.hasPath,
        ),
        button(_Action.copyPid, Icons.tag, 'Copy PID'),
        button(
          _Action.end,
          Icons.stop_circle_outlined,
          'End process…',
          enabled: target.canEnd,
        ),
      ],
    );
  }
}

/// A context menu with every action, for a secondary click.
Future<void> showProcessMenu(
  BuildContext context, {
  required Offset global,
  required List<ProcessResourceLoad> processes,
  required ProcessHistoryFrame latest,
  required String Function(ProcessResourceLoad) usage,
  HistorySeriesKey? followed,
  void Function(HistorySeriesKey, String)? onFollow,
  void Function(ProcessTarget)? onDetails,
}) async {
  if (processes.isEmpty) return;
  final position = _at(context, global);
  final theme = Theme.of(context);
  final error = theme.colorScheme.error;
  final process = await _choose(context, position, processes, usage);
  if (process == null || !context.mounted) return;
  final target = ProcessTarget(
    process,
    latest,
    followed: followed,
    onFollow: onFollow,
  );
  final path = target.path;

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
              Text(target.title, style: theme.textTheme.titleSmall),
              const SizedBox(height: 3),
              if (target.hasPath)
                Tooltip(
                  message: path,
                  child: Text(
                    path!,
                    style: theme.textTheme.bodySmall,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                )
              else
                Text('File path unavailable', style: theme.textTheme.bodySmall),
              if (target.historicalOnly)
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
          target.isFollowed ? 'Stop following' : 'Follow process',
        ),
      if (onDetails != null)
        entry(_Action.details, Icons.insights, 'Usage details'),
      if (canReveal)
        entry(
          _Action.reveal,
          Icons.folder_open_outlined,
          'Show in $fileManagerName',
          enabled: target.hasPath,
        ),
      entry(
        _Action.copyPath,
        Icons.content_copy,
        'Copy path',
        enabled: target.hasPath,
      ),
      entry(_Action.copyPid, Icons.tag, 'Copy PID'),
      const PopupMenuDivider(),
      entry(
        _Action.end,
        Icons.stop_circle_outlined,
        'End process…',
        enabled: target.canEnd,
      ),
    ],
  );
  if (action == null || !context.mounted) return;
  if (action == _Action.details) {
    onDetails?.call(target);
    return;
  }
  await _perform(context, action, target);
}

Future<void> _perform(
  BuildContext context,
  _Action action,
  ProcessTarget target,
) async {
  final theme = Theme.of(context);
  final error = theme.colorScheme.error;
  final process = target.process;
  final path = target.path;
  final hasPath = target.hasPath;
  final id = target.id;
  final canEnd = target.canEnd;
  final title = target.title;
  final name = target.name;
  final key = target.key;

  void notify(String message) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  try {
    switch (action) {
      case _Action.follow:
        target.onFollow?.call(key, name);
      case _Action.details:
        return;
      case _Action.reveal:
        if (!hasPath) return;
        if (!await File(path!).exists()) {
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
                    SelectableText(path!, style: theme.textTheme.bodySmall),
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
