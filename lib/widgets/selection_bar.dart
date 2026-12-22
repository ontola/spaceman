import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../format.dart';
import '../platform.dart';
import '../src/rust/api/spaceman.dart';

/// Bottom bar with everything that is ticked, and actions for all of it.
class SelectionBar extends StatefulWidget {
  const SelectionBar({super.key, required this.model});

  final AppModel model;

  @override
  State<SelectionBar> createState() => _SelectionBarState();
}

class _SelectionBarState extends State<SelectionBar> {
  bool _expanded = true;

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final theme = Theme.of(context);
    final items = model.selectionRoots;
    if (items.isEmpty) return const SizedBox.shrink();

    return Material(
      color: theme.colorScheme.surfaceContainer,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Divider(height: 1),
          if (_expanded)
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: (MediaQuery.sizeOf(context).height * .25).clamp(
                  64.0,
                  240.0,
                ),
              ),
              child: ListView.builder(
                primary: false,
                shrinkWrap: true,
                itemCount: items.length,
                itemBuilder: (context, index) {
                  final node = items[index];
                  return ListTile(
                    dense: true,
                    title: Text(
                      node.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      node.path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(formatBytes(node.size)),
                        IconButton(
                          tooltip: 'Remove from selection',
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () => model.setSelected(node, false),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
            child: LayoutBuilder(
              builder: (context, box) {
                final compact = box.maxWidth < 800;
                final summary = Tooltip(
                  message: _expanded
                      ? 'Hide selected items'
                      : 'Show selected items',
                  child: TextButton.icon(
                    onPressed: () => setState(() => _expanded = !_expanded),
                    icon: Icon(
                      _expanded ? Icons.expand_more : Icons.expand_less,
                    ),
                    label: Text(
                      '${items.length} selected, ${formatBytes(model.selectionSize)}',
                      style: theme.textTheme.titleSmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                );
                return Row(
                  children: [
                    IconButton(
                      tooltip: 'Clear selection',
                      icon: const Icon(Icons.close),
                      onPressed: model.clearSelection,
                    ),
                    if (compact) ...[
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: summary,
                        ),
                      ),
                      IconButton(
                        tooltip: 'Do not touch',
                        onPressed: model.protectSelection,
                        icon: const Icon(Icons.lock_outline),
                      ),
                      if (hasTrash)
                        IconButton(
                          tooltip: 'Delete permanently',
                          color: theme.colorScheme.error,
                          onPressed: () =>
                              confirmAndDelete(context, model, permanent: true),
                          icon: const Icon(Icons.delete_forever_outlined),
                        ),
                      IconButton.filled(
                        tooltip: hasTrash ? 'Move to $trashName' : 'Delete',
                        onPressed: () => confirmAndDelete(context, model),
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ] else ...[
                      summary,
                      const Spacer(),
                      OutlinedButton.icon(
                        onPressed: model.protectSelection,
                        icon: const Icon(Icons.lock_outline),
                        label: const Text('Do not touch'),
                      ),
                      if (hasTrash) ...[
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          onPressed: () =>
                              confirmAndDelete(context, model, permanent: true),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: theme.colorScheme.error,
                          ),
                          icon: const Icon(Icons.delete_forever_outlined),
                          label: const Text('Delete permanently'),
                        ),
                      ],
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: () => confirmAndDelete(context, model),
                        icon: const Icon(Icons.delete_outline),
                        label: Text(hasTrash ? 'Move to $trashName' : 'Delete'),
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Asks for confirmation, removes [items] (the selection by default) and
/// reports the result. With [permanent] (or without a trash) nothing can be
/// restored.
Future<void> confirmAndDelete(
  BuildContext context,
  AppModel model, {
  List<NodeView>? items,
  bool permanent = false,
}) async {
  final toTrash = hasTrash && !permanent;
  final List<NodeView> chosen = items ?? model.selectionRoots;
  final total = chosen.fold<int>(0, (s, n) => s + n.size);
  final what = chosen.length == 1
      ? '"${chosen.single.name}"'
      : '${chosen.length} items';
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(
        toTrash ? 'Move $what to the $trashName?' : 'Delete $what permanently?',
      ),
      content: Text(
        toTrash
            ? 'This frees up to ${formatBytes(total)} once the $trashName is emptied. '
                  'You can still restore it from the $trashName.'
                  '${model.emptiesTrash(chosen) ? '\n\nThe current contents of the $trashName are deleted for good.' : ''}'
            : 'This frees ${formatBytes(total)}. This cannot be undone.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          style: toTrash
              ? null
              : FilledButton.styleFrom(
                  backgroundColor: Theme.of(context).colorScheme.error,
                  foregroundColor: Theme.of(context).colorScheme.onError,
                ),
          child: Text(toTrash ? 'Move to $trashName' : 'Delete permanently'),
        ),
      ],
    ),
  );
  if (ok != true || !context.mounted) return;

  // Removing can take a while (big folders, permanently). It runs in the
  // background with its progress in a bar at the bottom, so the app stays
  // usable; the result shows once it is done.
  // The item's menu or screen may be gone by then: report through the
  // app's own messenger and navigator, which stay.
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context, rootNavigator: true);
  final job = model.queueDelete(chosen, permanent: permanent);
  final report = await job.done;
  if (job.dropped || !messenger.mounted || !navigator.mounted) return;
  showDeleteReport(messenger, navigator.context, report);
}

/// Tells how a removal went, with the failures one tap away in a dialog on
/// [context].
void showDeleteReport(
  ScaffoldMessengerState messenger,
  BuildContext context,
  DeleteReport report,
) {
  // A partially emptied folder can free bytes even if no whole item succeeded.
  final removed = switch (report.deleted.length) {
    _ when report.freed > 0 => 'Removed ${formatBytes(report.freed)}',
    0 => 'Nothing removed',
    1 => 'Removed 1 item',
    final count => 'Removed $count items',
  };
  if (report.failed.isEmpty) {
    messenger.showSnackBar(SnackBar(content: Text(removed)));
    return;
  }
  final failed = report.failed.length;
  final outside = report.failed.any(
    (failure) => failure.reason == 'item is outside the scanned folder',
  );
  final explanation = !outside
      ? '$failed could not be removed.'
      : failed == 1
      ? 'This item is outside the scanned folder. '
            'Scan the correct drive or folder and select it again.'
      : '$failed could not be removed. For items outside the scanned folder, '
            'scan the correct drive or folder and select them again.';
  // Failures stay until dismissed, so they can be read.
  messenger.showSnackBar(
    SnackBar(
      duration: const Duration(days: 1),
      showCloseIcon: true,
      content: Text('$removed. $explanation'),
      action: SnackBarAction(
        label: 'Details',
        onPressed: () => showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Not removed'),
            content: SizedBox(
              width: 500,
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final f in report.failed)
                    ListTile(
                      dense: true,
                      title: Text(f.path),
                      subtitle: Text(f.reason),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Close'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
