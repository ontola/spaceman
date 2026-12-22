import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import 'logo.dart';

/// Asked once, on the first launch: keep SpaceMan in the menu bar or system
/// tray, start it at login, and send anonymous crash reports. Each choice
/// can be changed later in Settings.
Future<void> showWelcome(AppModel model) async {
  final context = model.navigatorKey.currentContext;
  if (context == null) return;
  model.welcome = false;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => WelcomeDialog(model: model),
  );
}

class WelcomeDialog extends StatefulWidget {
  const WelcomeDialog({super.key, required this.model});
  final AppModel model;

  @override
  State<WelcomeDialog> createState() => _WelcomeDialogState();
}

class _WelcomeDialogState extends State<WelcomeDialog> {
  AppModel get model => widget.model;
  static bool get _mac => defaultTargetPlatform == TargetPlatform.macOS;
  static bool get _hasTray =>
      _mac || defaultTargetPlatform == TargetPlatform.windows;

  // Suggested, not yet applied: nothing changes until a button is pressed.
  late bool _tray = _hasTray;
  late bool _startup = model.canStartAtLogin;
  bool _saving = false;
  String? _error;

  Future<void> _finish({required bool reports}) async {
    final prefs = model.preferences;
    setState(() {
      _saving = true;
      _error = null;
    });
    if (_hasTray &&
        (_tray != prefs.tray || _startup != prefs.startWithWindows)) {
      try {
        await model.desktop.configure(tray: _tray, startWithWindows: _startup);
        prefs.tray = _tray;
        prefs.startWithWindows = _startup;
        model.updateMenuBar(force: true);
      } on Exception {
        // Reports and the welcome itself still count; Settings can retry.
        _error = _mac
            ? 'macOS could not apply this. You can try again in Settings.'
            : 'Windows could not apply this. You can try again in Settings.';
      }
    }
    prefs.crashReports = reports;
    prefs.welcomed = true;
    unawaited(prefs.save());
    if (!mounted) return;
    if (_error == null) {
      Navigator.pop(context);
    } else {
      setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mac = _mac;
    Widget toggle(
      String title,
      String note,
      bool value,
      ValueChanged<bool> change,
    ) => SwitchListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      title: Text(title, style: theme.textTheme.bodyMedium),
      subtitle: Text(
        note,
        style: theme.textTheme.bodySmall?.copyWith(
          color: colors.onSurfaceVariant,
        ),
      ),
      value: value,
      onChanged: _saving ? null : (v) => setState(() => change(v)),
    );

    final done = _error != null;
    return AlertDialog(
      title: const Text('Welcome to SpaceMan'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_hasTray) ...[
                toggle(
                  mac ? 'Show in menu bar' : 'Keep running in the system tray',
                  mac
                      ? 'See CPU, memory and more at a glance, and keep recording performance after closing the window.'
                      : 'Keep recording performance after closing the window.',
                  _tray,
                  (v) => _tray = v,
                ),
                if (model.canStartAtLogin)
                  toggle(
                    mac ? 'Open at login' : 'Start with Windows',
                    _tray
                        ? 'Start quietly in the ${mac ? 'menu bar' : 'tray'}, so the performance history has no gaps.'
                        : 'Open SpaceMan when you sign in.',
                    _startup,
                    (v) => _startup = v,
                  ),
                const SizedBox(height: 16),
              ],
              Text(
                'Help make SpaceMan better',
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 6),
              Text(
                'Send anonymous crash reports, so we can find and fix problems '
                'quickly. File and folder names are removed first, and '
                'nothing about your files is ever sent.',
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 6),
              Text(
                'You can change all of this later in Settings.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              // Centered, so the stretched column doesn't widen it.
              const Padding(
                padding: EdgeInsets.only(top: 16),
                child: Center(child: SpaceManLogo(size: 64)),
              ),
              if (_error case final message?) ...[
                const SizedBox(height: 12),
                Text(message, style: TextStyle(color: colors.error)),
              ],
            ],
          ),
        ),
      ),
      actions: done
          ? [
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Continue'),
              ),
            ]
          : [
              TextButton(
                onPressed: _saving ? null : () => _finish(reports: false),
                child: const Text('Continue without reports'),
              ),
              FilledButton(
                onPressed: _saving ? null : () => _finish(reports: true),
                child: const Text('Send reports and continue'),
              ),
            ],
    );
  }
}
