import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../app_updates.dart';
import '../platform.dart';

/// A new version, right above the content on every tab: one click installs
/// it and reopens SpaceMan.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key, required this.model});

  final AppModel model;

  AppUpdates get updates => model.updates;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: updates,
    builder: (context, _) {
      if (!updates.showBanner) return const SizedBox.shrink();
      final v = updates.availableVersion!;
      final later = TextButton(
        onPressed: updates.dismiss,
        child: const Text('Later'),
      );
      final (String text, List<Widget> actions) = updates.busy
          ? ('Downloading SpaceMan $v…', const <Widget>[])
          : updates.ready
          ? (
              'SpaceMan $v is ready.',
              [
                later,
                FilledButton.icon(
                  onPressed: model.updateNow,
                  icon: const Icon(Icons.restart_alt, size: 18),
                  label: const Text('Restart to update'),
                ),
              ],
            )
          : updates.automaticSupported
          ? (
              'SpaceMan $v is available.',
              [
                later,
                FilledButton.icon(
                  onPressed: model.updateNow,
                  icon: const Icon(Icons.system_update_alt, size: 18),
                  label: const Text('Update'),
                ),
              ],
            )
          : (
              'SpaceMan $v is available.',
              [
                later,
                if (canOpenUrl)
                  FilledButton.tonalIcon(
                    onPressed: () => openUrl(updates.downloadUrl),
                    icon: const Icon(Icons.open_in_new, size: 16),
                    label: const Text('Download'),
                  ),
              ],
            );
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          MaterialBanner(
            leading: const Icon(Icons.system_update_alt),
            content: Text(text),
            actions: actions.isEmpty ? const [SizedBox.shrink()] : actions,
          ),
          if (updates.busy) const LinearProgressIndicator(minHeight: 2),
        ],
      );
    },
  );
}
