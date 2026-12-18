import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../format.dart';
import '../platform.dart';
import '../src/rust/api/spaceman.dart';

/// Bottom strip that shows removals running in the background, with a way
/// to stop them. Empty when nothing is being removed.
class DeleteStatusBar extends StatelessWidget {
  const DeleteStatusBar({super.key, required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    final jobs = model.deletes;
    if (jobs.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final toTrash = hasTrash && !jobs.first.permanent;
    final verb = toTrash ? 'Moving to $trashName' : 'Deleting';
    final waiting = jobs.length - 1;
    final stopping = model.stoppingDeletes;
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      child: ValueListenableBuilder<DeleteProgress?>(
        valueListenable: model.deleteProgress,
        builder: (context, p, _) {
          // By files when the scan knows them, so one big folder moves the
          // bar too; otherwise by items.
          final double? value = p == null
              ? null
              : p.filesTotal > 0
              ? (p.filesDone / p.filesTotal).clamp(0.0, 1.0)
              : p.total > 0
              ? p.done / p.total
              : null;
          final title = [
            p == null || p.total <= 1 ? verb : '$verb ${p.done} of ${p.total}',
            if (p != null && p.freed > 0) '${formatBytes(p.freed)} freed',
            if (waiting > 0) '$waiting more waiting',
          ].join(' · ');
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinearProgressIndicator(value: value, minHeight: 3),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 12, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(title, style: theme.textTheme.titleSmall),
                          Text(
                            stopping
                                ? 'Stopping after this file...'
                                : p?.current ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: stopping ? null : model.stopDeletes,
                      child: const Text('Stop'),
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
