import 'package:material_ui/material_ui.dart';

/// Sends what the user wrote, with [context], or throws when it failed.
typedef SendFeedback = Future<void> Function({
  required String message,
  String? contact,
  required Map<String, String> context,
});

/// A free text field, optional contact details and the exact context that
/// goes along. Nothing else is sent: no paths, files or process names.
Future<void> showFeedback(
  BuildContext context, {
  required SendFeedback send,
  required Map<String, String> details,
}) => showDialog<void>(
  context: context,
  builder: (_) => _FeedbackDialog(send: send, details: details),
);

class _FeedbackDialog extends StatefulWidget {
  const _FeedbackDialog({required this.send, required this.details});
  final SendFeedback send;
  final Map<String, String> details;

  @override
  State<_FeedbackDialog> createState() => _FeedbackDialogState();
}

class _FeedbackDialogState extends State<_FeedbackDialog> {
  final _message = TextEditingController();
  final _contact = TextEditingController();
  bool _sending = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _message.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _message.dispose();
    _contact.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final contact = _contact.text.trim();
      await widget.send(
        message: _message.text.trim(),
        contact: contact.isEmpty ? null : contact,
        context: widget.details,
      );
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.pop(context);
      messenger?.showSnackBar(
        const SnackBar(content: Text('Thanks! Your feedback was sent.')),
      );
    } on Exception {
      if (mounted) {
        setState(() {
          _sending = false;
          _error = 'Could not send. Check your connection and try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final small = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final details = widget.details.entries
        .map((e) => '${e.key}: ${e.value}')
        .join(' · ');
    return AlertDialog(
      title: const Text('Send feedback'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _message,
              autofocus: true,
              minLines: 4,
              maxLines: 8,
              // The Sentry SDK cuts off messages over 4096 characters, and the
              // context is added to the message.
              maxLength: 3800,
              buildCounter: (
                _, {
                required currentLength,
                required isFocused,
                maxLength,
              }) => null,
              decoration: const InputDecoration(
                labelText: 'What went wrong, or what would help?',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _contact,
              maxLength: 254,
              buildCounter: (
                _, {
                required currentLength,
                required isFocused,
                maxLength,
              }) => null,
              decoration: const InputDecoration(
                labelText: 'Email (optional, if you want a reply)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            Text('Sent along: $details', style: small),
            if (_error case final error?) ...[
              const SizedBox(height: 8),
              Text(error, style: TextStyle(color: theme.colorScheme.error)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _sending || _message.text.trim().isEmpty ? null : _send,
          child: Text(_sending ? 'Sending…' : 'Send'),
        ),
      ],
    );
  }
}
