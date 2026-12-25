import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../app_preferences.dart';
import '../diagnostics.dart';
import '../platform.dart';
import 'feedback.dart';
import 'help.dart';

class SettingsButton extends StatelessWidget {
  const SettingsButton({super.key, required this.model});
  final AppModel model;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model.updates,
    builder: (context, _) => IconButton(
      tooltip: 'Settings',
      icon: Badge(
        isLabelVisible: model.updates.availableVersion != null,
        child: const Icon(Icons.settings_outlined),
      ),
      onPressed: () => openSettings(model),
    ),
  );
}

/// Whether settings are open, per app.
final _settingsOpen = Expando<bool>();

/// Opens the settings, unless they are open already (Cmd+, twice).
Future<void> openSettings(AppModel model) async {
  final context = model.navigatorKey.currentContext;
  if (_settingsOpen[model] == true || context == null) return;
  _settingsOpen[model] = true;
  try {
    await showDialog<void>(
      context: context,
      builder: (_) => _SettingsDialog(model: model),
    );
  } finally {
    _settingsOpen[model] = null;
  }
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog({required this.model});
  final AppModel model;

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  AppModel get model => widget.model;
  AppPreferences get prefs => model.preferences;
  bool _savingDesktop = false;
  String? _error;

  Future<void> _desktop({bool? tray, bool? startup, bool? shortcut}) async {
    setState(() {
      _error = null;
      _savingDesktop = true;
    });
    try {
      if (shortcut != null) {
        if (!await model.desktop.setMonitorShortcut(shortcut)) {
          _error = shortcut
              ? 'Ctrl+Alt+M is unavailable. Another app may be using it.'
              : 'Windows could not release Ctrl+Alt+M. Please try again.';
          return;
        }
        model.monitorShortcutActive = shortcut;
        prefs.globalMonitorShortcut = shortcut;
      } else {
        await model.desktop.configure(
          tray: tray ?? prefs.tray,
          startWithWindows: startup ?? prefs.startWithWindows,
        );
        prefs.tray = tray ?? prefs.tray;
        prefs.startWithWindows = startup ?? prefs.startWithWindows;
        model.updateMenuBar(force: true);
      }
      await prefs.save();
    } on Exception {
      _error = Platform.isMacOS
          ? 'macOS could not apply the change. Please try again.'
          : 'Windows could not apply the change. Please try again.';
    } finally {
      if (mounted) setState(() => _savingDesktop = false);
    }
  }

  static Future<void> _notSent({
    required String message,
    String? contact,
    required Map<String, String> context,
  }) => Future.error(const FeedbackNotSent());

  Future<void> _retention(int? value) async {
    if (value == null || value == prefs.retentionMinutes) return;
    if (value < prefs.retentionMinutes) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Shorten history?'),
          content: Text(
            'Readings older than ${historyDuration(value)} will be removed from this device.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Shorten history'),
            ),
          ],
        ),
      );
      if (!mounted || confirm != true) return;
    }
    setState(() => model.setRetention(value));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final updates = model.updates;
    Widget heading(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(0, 14, 0, 6),
      child: Text(
        text,
        style: theme.textTheme.labelLarge?.copyWith(color: colors.primary),
      ),
    );
    Widget detail(String text) => Text(
      text,
      style: theme.textTheme.bodySmall?.copyWith(
        color: colors.onSurfaceVariant,
      ),
    );
    Widget toggle(
      String title,
      bool value,
      ValueChanged<bool>? change, [
      String? note,
    ]) => SwitchListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      title: Text(title, style: theme.textTheme.bodyMedium),
      subtitle: note == null ? null : detail(note),
      value: value,
      onChanged: change,
    );

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 468,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 14, 12, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text('Settings', style: theme.textTheme.titleLarge),
                  ),
                  const HelpButton(),
                  IconButton(
                    tooltip: 'Close',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    heading('General'),
                    toggle('Remember my view', prefs.rememberView, (value) {
                      setState(() => prefs.rememberView = value);
                      unawaited(prefs.save());
                    }, 'Reopen the last tab and restore graph settings.'),
                    if (Platform.isMacOS) ...[
                      if (model.canStartAtLogin)
                        toggle(
                          'Open at login',
                          prefs.startWithWindows,
                          _savingDesktop
                              ? null
                              : (value) => _desktop(startup: value),
                          prefs.tray
                              ? 'Start in the menu bar without opening a window.'
                              : null,
                        ),
                      toggle(
                        'Show in menu bar',
                        prefs.tray,
                        _savingDesktop
                            ? null
                            : (value) => _desktop(tray: value),
                        'Click the menu bar icon to show or hide the window. Recording continues while hidden. Right-click for Performance or Quit.',
                      ),
                      Text(
                        'Menu bar shows',
                        style: prefs.tray
                            ? null
                            : TextStyle(color: theme.disabledColor),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Wrap(
                          key: const ValueKey('menu-bar-metrics'),
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final m in MenuBarMetric.graphs)
                              FilterChip(
                                avatar: Icon(m.symbol, size: 16),
                                label: Text(m.label),
                                showCheckmark: false,
                                selected: prefs.menuBarMetrics.contains(m),
                                onSelected: prefs.tray
                                    ? (_) => setState(
                                        () => model.toggleMenuBarMetric(m),
                                      )
                                    : null,
                              ),
                          ],
                        ),
                      ),
                      if (prefs.menuBarMetrics.isEmpty)
                        Text(
                          'With none selected, the menu bar shows only the SpaceMan icon.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      if (_error case final message?)
                        Text(message, style: TextStyle(color: colors.error)),
                    ],
                    if (Platform.isWindows) ...[
                      toggle(
                        'Start with Windows',
                        prefs.startWithWindows,
                        _savingDesktop
                            ? null
                            : (value) => _desktop(startup: value),
                        prefs.tray
                            ? 'Start in the system tray without scanning the drive.'
                            : null,
                      ),
                      toggle(
                        'Keep running in the system tray',
                        prefs.tray,
                        _savingDesktop
                            ? null
                            : (value) => _desktop(tray: value),
                        'Click the tray icon to show or hide the window. Recording continues while hidden. Right-click for Performance or Exit.',
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Tray shows',
                              style: prefs.tray
                                  ? null
                                  : TextStyle(color: theme.disabledColor),
                            ),
                          ),
                          DropdownButton<MenuBarMetric>(
                            key: const ValueKey('tray-metric'),
                            value: prefs.menuBarMetric,
                            onChanged: prefs.tray
                                ? (value) {
                                    if (value == null) return;
                                    setState(
                                      () => model.setMenuBarMetric(value),
                                    );
                                  }
                                : null,
                            items: [
                              for (final m in MenuBarMetric.values)
                                DropdownMenuItem(
                                  value: m,
                                  child: Text(
                                    m == MenuBarMetric.icon
                                        ? 'Icon only'
                                        : '${m.label} graph',
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                      toggle(
                        'Use Ctrl+Alt+M system-wide',
                        prefs.globalMonitorShortcut,
                        _savingDesktop
                            ? null
                            : (value) => _desktop(shortcut: value),
                        'Open Performance from any app while SpaceMan is running.',
                      ),
                      if (_error case final message?)
                        Text(message, style: TextStyle(color: colors.error))
                      else if (prefs.globalMonitorShortcut &&
                          !model.monitorShortcutActive)
                        Text(
                          'Ctrl+Alt+M is unavailable. Switch it off and on to retry.',
                          style: TextStyle(color: colors.error),
                        ),
                    ],
                    const Divider(),
                    heading('Monitoring'),
                    Row(
                      children: [
                        const Expanded(child: Text('Keep history for')),
                        DropdownButton<int>(
                          key: const ValueKey('history-retention'),
                          value: prefs.retentionMinutes,
                          onChanged: _retention,
                          items: [
                            for (final m in retentionOptions)
                              DropdownMenuItem(
                                value: m,
                                child: Text(historyDuration(m)),
                              ),
                          ],
                        ),
                      ],
                    ),
                    detail(
                      'Stored on this device. After 15 minutes, older readings are averaged to save space.',
                    ),
                    const SizedBox(height: 12),
                    const Divider(),
                    heading('Feedback'),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilledButton.tonalIcon(
                        onPressed: () => showFeedback(
                          context,
                          send: model.diagnostics?.sendFeedback ?? _notSent,
                          details: feedbackContext(
                            version: updates.version,
                            screen: model.screenName,
                          ),
                        ),
                        icon: const Icon(Icons.feedback_outlined, size: 18),
                        label: const Text('Send feedback'),
                      ),
                    ),
                    toggle(
                      'Send crash reports',
                      prefs.crashReports,
                      (value) {
                        setState(() => prefs.crashReports = value);
                        unawaited(prefs.save());
                      },
                      'Send errors to Ontola to fix them. File and folder names are removed first.',
                    ),
                    const Divider(),
                    heading('Updates'),
                    ListenableBuilder(
                      listenable: updates,
                      builder: (context, _) {
                        final version = updates.availableVersion;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Wrap(
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 8,
                              children: [
                                Text(
                                  'SpaceMan ${updates.version}',
                                  style: theme.textTheme.titleSmall,
                                ),
                                if (canOpenUrl)
                                  TextButton(
                                    onPressed: updates.busy || updates.ready
                                        ? null
                                        : model.checkUpdates,
                                    child: Text(
                                      updates.busy
                                          ? 'Checking…'
                                          : 'Check for updates',
                                    ),
                                  ),
                              ],
                            ),
                            if (canOpenUrl)
                              toggle(
                                updates.automaticSupported
                                    ? 'Update automatically'
                                    : 'Check automatically',
                                prefs.autoUpdates,
                                (value) {
                                  setState(() => model.setAutoUpdates(value));
                                },
                                updates.automaticSupported
                                    ? 'Download new versions in the background and install them when SpaceMan restarts.'
                                    : 'Check GitHub for new versions.',
                              ),
                            if (updates.busy) const LinearProgressIndicator(),
                            if (updates.ready) ...[
                              detail(
                                'Version $version is ready. It installs when you quit or next open SpaceMan.',
                              ),
                              Wrap(
                                spacing: 8,
                                children: [
                                  FilledButton.icon(
                                    onPressed: model.updateNow,
                                    icon: const Icon(
                                      Icons.restart_alt,
                                      size: 18,
                                    ),
                                    label: const Text('Restart to update'),
                                  ),
                                  TextButton(
                                    onPressed: updates.cancelInstall,
                                    child: const Text('Not now'),
                                  ),
                                ],
                              ),
                            ] else ...[
                              if (updates.status case final message?)
                                updates.failed
                                    ? Padding(
                                        padding: const EdgeInsets.only(
                                          bottom: 8,
                                        ),
                                        child: Text(
                                          message,
                                          style: theme.textTheme.bodyMedium
                                              ?.copyWith(
                                                color: theme.colorScheme.error,
                                              ),
                                        ),
                                      )
                                    : detail(message),
                              if (version != null &&
                                  !updates.busy &&
                                  canOpenUrl)
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: updates.canInstall
                                      ? FilledButton.icon(
                                          onPressed: model.updateNow,
                                          icon: const Icon(
                                            Icons.system_update_alt,
                                            size: 18,
                                          ),
                                          label: Text('Update to $version'),
                                        )
                                      : FilledButton.tonalIcon(
                                          onPressed: () =>
                                              openUrl(updates.downloadUrl),
                                          icon: const Icon(
                                            Icons.open_in_new,
                                            size: 16,
                                          ),
                                          label: Text('Download $version'),
                                        ),
                                ),
                            ],
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
