import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../platform.dart';
import '../updater.dart';

/// Shown above the content when a newer SpaceMan is available or ready.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key, required this.updater});

  final Updater updater;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: updater,
    builder: (context, _) {
      final latest = updater.latest;
      if (latest == null || updater.dismissed) return const SizedBox.shrink();
      final v = latest.version;
      final self = updater.canSelfUpdate;
      final (String text, List<Widget> actions) = switch (updater.status) {
        UpdateStatus.downloading => ('Downloading SpaceMan $v…', const []),
        UpdateStatus.installing => ('Installing SpaceMan $v…', const []),
        UpdateStatus.ready => (
          updater.error ?? 'SpaceMan $v is ready to install.',
          [
            _later(),
            FilledButton(
              onPressed: updater.installNow,
              child: Text(Platform.isAndroid ? 'Install' : 'Restart now'),
            ),
          ],
        ),
        UpdateStatus.failed => (
          'Could not update to SpaceMan $v. ${updater.error ?? ''}',
          [
            _later(),
            if (canOpenUrl)
              TextButton(
                onPressed: () => openUrl(latest.notesUrl),
                child: const Text('Download'),
              ),
            if (self)
              FilledButton(
                onPressed: updater.installNow,
                child: const Text('Try again'),
              ),
          ],
        ),
        _ => (
          'SpaceMan $v is available.',
          [
            _later(),
            if (canOpenUrl)
              TextButton(
                onPressed: () => openUrl(latest.notesUrl),
                child: Text(self ? "What's new" : 'Download'),
              ),
            if (self)
              FilledButton(
                onPressed: updater.installNow,
                child: const Text('Update'),
              ),
          ],
        ),
      };
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          MaterialBanner(
            leading: const Icon(Icons.system_update_alt),
            content: Text(text),
            actions: actions.isEmpty ? [const SizedBox.shrink()] : actions,
          ),
          if (updater.status == UpdateStatus.downloading)
            LinearProgressIndicator(value: updater.progress),
        ],
      );
    },
  );

  Widget _later() =>
      TextButton(onPressed: updater.dismiss, child: const Text('Later'));
}

/// Version, update status and the automatic updates switch, for the help.
class UpdateSettings extends StatelessWidget {
  const UpdateSettings({super.key, required this.updater});

  final Updater updater;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: updater,
    builder: (context, _) {
      final theme = Theme.of(context);
      final latest = updater.latest?.version;
      final status = switch (updater.status) {
        UpdateStatus.checking => 'Checking for updates…',
        UpdateStatus.upToDate => 'This is the newest version.',
        UpdateStatus.available => 'SpaceMan $latest is available.',
        UpdateStatus.downloading => 'Downloading SpaceMan $latest…',
        UpdateStatus.ready => 'SpaceMan $latest is ready to install.',
        UpdateStatus.installing => 'Installing SpaceMan $latest…',
        UpdateStatus.failed => 'Could not check for updates. ${updater.error}',
        UpdateStatus.idle => '',
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Version ${updater.currentVersion ?? '?'}. $status',
            style: theme.textTheme.bodyMedium,
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: updater.auto,
            onChanged: updater.setAuto,
            title: Text(
              updater.canSelfUpdate
                  ? 'Update automatically'
                  : 'Check for updates automatically',
            ),
          ),
          Wrap(
            spacing: 8,
            children: [
              OutlinedButton(
                onPressed: updater.busy ? null : updater.check,
                child: const Text('Check now'),
              ),
              if (updater.status == UpdateStatus.available ||
                  updater.status == UpdateStatus.ready)
                FilledButton(
                  onPressed: updater.canSelfUpdate
                      ? updater.installNow
                      : () => openUrl(updater.latest!.notesUrl),
                  child: Text(
                    updater.canSelfUpdate
                        ? (updater.status == UpdateStatus.ready
                              ? (Platform.isAndroid ? 'Install' : 'Restart now')
                              : 'Update')
                        : 'Download',
                  ),
                ),
            ],
          ),
        ],
      );
    },
  );
}
