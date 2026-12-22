import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../platform.dart';

/// Opens the help: what the tabs are for and the keyboard shortcuts.
Future<void> showHelp(BuildContext context) =>
    showDialog<void>(context: context, builder: (_) => const _HelpDialog());

/// The help button, the same wherever it sits.
class HelpButton extends StatelessWidget {
  const HelpButton({super.key});

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: 'Help (?)',
    onPressed: () => showHelp(context),
    icon: const Icon(Icons.help_outline),
  );
}

class _HelpDialog extends StatelessWidget {
  const _HelpDialog();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget heading(String s) => Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 4),
      child: Text(s, style: theme.textTheme.titleSmall),
    );
    Widget para(String s) => Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(s, style: theme.textTheme.bodyMedium),
    );
    final keys = [
      if (Platform.isWindows)
        (
          'Ctrl+Alt+M',
          'Open Performance. Enable system-wide access in Settings to use it from other apps.',
        ),
      ('↑ ↓ ← →', 'Move the focus (in the list, ← goes up, → opens)'),
      ('Enter', 'Open the folder'),
      (
        'Space',
        'Explore selects the item under the mouse. Performance holds or releases the reading.',
      ),
      ('Backspace / Delete', 'Select or unselect the focused item'),
      (
        Platform.isMacOS ? 'Esc  Cmd+[' : 'Esc  Alt+←',
        'Back to the previous folder (Esc also closes dialogs)',
      ),
      (Platform.isMacOS ? 'Cmd+]' : 'Alt+→', 'Forward again'),
      (Platform.isMacOS ? 'Cmd+↑' : 'Alt+↑', 'Up one folder'),
      ('Scroll, pinch', 'Treemap: up or out goes up, down or in opens'),
      ('Pull down', 'At the top of the list: up one folder'),
      ('?', 'This help'),
    ];

    return AlertDialog(
      title: const Text('SpaceMan'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              para(
                'Explore shows where your space goes, biggest first, as a '
                'list or a treemap. Bars and tiles are sized by disk use.',
              ),
              para(
                'Clean up suggests caches, build output and big files that '
                'are usually safe to remove.',
              ),
              para(
                'Do not touch lists what you locked: it is never suggested '
                'and cannot be removed.',
              ),
              para(
                'In Performance, choose Processes, Applications or System. '
                'Click a compact row to expand it and its heading to return '
                'to the compact graph. By core shows each logical CPU on a '
                '0–100% scale. Hover for its load. Click an expanded CPU row '
                'to see process usage when Windows provides it. '
                'Hover to compare readings across graphs. Press Space to '
                'hold the reading while scrolling. Press Space again to resume. '
                'Scroll to move through the list. Hold Ctrl and scroll over '
                'any graph to zoom around the pointer. Live jumps to the latest sample. '
                'In Processes, many processes of one program, such as the '
                'compiler jobs of a build, share one band and one entry in Other.',
              ),
              para(
                'Click a process name or its color in an expanded graph to '
                'see file and clipboard actions. You can also right-click '
                'a process in a compact graph. Follow process highlights the same '
                'process across graphs. Usage details shows averages, peaks and '
                'totals for the selected period. '
                'On macOS, Windows and Linux, End process asks for confirmation. '
                'Unsaved work may be lost.',
              ),
              heading('Removing'),
              para(
                hasTrash
                    ? 'Tick items, then Move to $trashName (you can restore '
                          'them) or Delete permanently (cannot be undone).'
                    : 'Tick items, then Delete. This cannot be undone.',
              ),
              if (Platform.isMacOS)
                para(
                  'Without Full Disk Access, macOS keeps Desktop, Documents '
                  'and similar folders out of the scan.',
                ),
              heading('Keyboard'),
              Table(
                columnWidths: const {0: IntrinsicColumnWidth()},
                children: [
                  for (final (k, what) in keys)
                    TableRow(
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 16, bottom: 4),
                          child: Text(
                            k,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(what, style: theme.textTheme.bodyMedium),
                        ),
                      ],
                    ),
                ],
              ),
              heading('About'),
              para(
                'SpaceMan is free and open source, made by Ontola. '
                'Found a bug or have an idea? Let us know.',
              ),
              if (canOpenUrl)
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    _Link(
                      icon: Icons.code,
                      label: 'Source code',
                      url: websiteUrl,
                    ),
                    _Link(
                      icon: Icons.feedback_outlined,
                      label: 'Send feedback',
                      url: feedbackUrl,
                    ),
                    _Link(
                      icon: Icons.business_outlined,
                      label: 'Made by Ontola',
                      url: ontolaUrl,
                    ),
                  ],
                )
              else
                para('$websiteUrl\nFeedback: $feedbackUrl'),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

class _Link extends StatelessWidget {
  const _Link({required this.icon, required this.label, required this.url});

  final IconData icon;
  final String label;
  final String url;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: url,
    child: TextButton.icon(
      onPressed: () => openUrl(url),
      icon: Icon(icon, size: 18),
      label: Text(label),
    ),
  );
}
