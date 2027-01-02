import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:sentry/sentry.dart';

/// Feedback and, only when the user opts in, crash reports, both to project 11
/// on Ontola's own GlitchTip server (monitor.ontola.io, Hetzner, Germany),
/// through the Sentry SDK. Nothing is sent
/// until the user presses Send or a crash happens with crash reports on.
/// Paths never leave the device: they are replaced by `<path>` before an
/// error report is sent.
class Diagnostics {
  Diagnostics({
    required this.version,
    required this.crashReports,
    @visibleForTesting this.configure,
  });

  static const _dsn =
      'https://a0bae12a9e2d4884853827ed8138da9d@monitor.ontola.io/11';

  final String version;

  /// Read for every error, so the setting applies right away.
  bool Function() crashReports;

  /// Lets tests catch what would be sent.
  final void Function(SentryOptions options)? configure;
  bool _started = false;

  Future<void> start() async {
    if (_started) return;
    await Sentry.init((options) {
      options
        ..dsn = _dsn
        ..release = 'spaceman@$version'
        ..environment = kReleaseMode ? 'production' : 'development'
        ..sendDefaultPii = false
        // Breadcrumbs could hold paths or process names.
        ..maxBreadcrumbs = 0
        // Feedback is a normal event too, and goes out whatever the crash
        // reports setting says, with only what the form shows.
        ..beforeSend = ((event, hint) {
          if (isFeedback(event)) return stripContexts(event);
          return crashReports() ? scrub(event) : null;
        });
      configure?.call(options);
    });
    _started = true;
    final flutterOnError = FlutterError.onError;
    FlutterError.onError = (details) {
      flutterOnError?.call(details);
      if (crashReports()) {
        unawaited(
          Sentry.captureException(details.exception, stackTrace: details.stack),
        );
      }
    };
    final platformOnError = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (error, stack) {
      if (crashReports()) {
        unawaited(Sentry.captureException(error, stackTrace: stack));
      }
      return platformOnError?.call(error, stack) ?? false;
    };
  }

  /// Reports a failed update check, download or install, so failures that
  /// only show as a banner are reported too. Like crashes, only with crash
  /// reports on; [scrub] removes paths.
  void reportUpdateFailure(
    Object error,
    StackTrace stack, {
    required String step,
  }) {
    if (!_started || !crashReports()) return;
    unawaited(
      Sentry.captureException(
        error,
        stackTrace: stack,
        withScope: (scope) async {
          scope.level = SentryLevel.warning;
          await scope.setTag('area', 'update');
          await scope.setTag('update.step', step);
        },
      ),
    );
  }

  /// Sends what the user wrote, plus the context shown in the dialog.
  /// GlitchTip stores but never shows Sentry's own feedback items, so this is
  /// a normal info event tagged `soort=feedback`. Its title names only the
  /// screen: titles go into alert emails, the text and contact do not.
  Future<void> sendFeedback({
    required String message,
    String? contact,
    required Map<String, String> context,
  }) async {
    if (!_started) await start();
    final email = contact != null && contact.contains('@') ? contact : null;
    final other = email == null && contact != null && contact.isNotEmpty
        ? contact
        : null;
    final id = await Sentry.captureMessage(
      'Feedback (${context['screen'] ?? 'unknown'})',
      level: SentryLevel.info,
      withScope: (scope) async {
        await scope.setTag(_kind, _feedback);
        // Its own issue each, even for the same screen.
        scope.fingerprint = [_feedback, SentryId.newId().toString()];
        for (final MapEntry(:key, :value) in context.entries) {
          await scope.setTag(key, value);
        }
        await scope.setContexts(feedbackContextKey, {
          'message': message,
          'email': ?email,
          'contact': ?other,
        });
      },
    );
    if (id == SentryId.empty()) throw const FeedbackNotSent();
  }
}

/// The event context that holds the feedback text and contact details.
const feedbackContextKey = 'feedback_form';

const _kind = 'soort';
const _feedback = 'feedback';

/// Whether [event] is feedback from [Diagnostics.sendFeedback].
bool isFeedback(SentryEvent event) => event.tags?[_kind] == _feedback;

class FeedbackNotSent implements Exception {
  const FeedbackNotSent();
}

/// The context that goes along with feedback: what the dialog shows.
Map<String, String> feedbackContext({
  required String version,
  required String screen,
}) => {
  'version': version,
  'platform': Platform.operatingSystem,
  'screen': screen,
};

// An absolute Unix or Windows path, a file URL or a home-relative path. File
// names can hold spaces and quotes, so there is no safe end to look for: the
// rest of the line goes too, except the system error Dart adds. URLs such as
// https://… and package:… URIs are left alone.
final _path = RegExp(
  r"""(?:file:|(?<![\w:/.\\~-])(?:[A-Za-z]:[\\/]|\\\\|/|~[\\/])).*?(?=['"`]?\s*(?:\(OS Error|$))""",
);

/// Removes file paths from [text], which can name the user and their files.
/// Only the first line is kept: later lines can quote data, such as the
/// source of a [FormatException].
String scrubText(String text) =>
    text.split('\n').first.trimRight().replaceAll(_path, '<path>');

/// The SDK adds details about the device, language and time zone. Feedback
/// only carries what the form shows.
SentryEvent stripContexts(SentryEvent event, {bool keepSystem = false}) {
  final contexts = event.contexts;
  event.serverName = null;
  event.contexts = Contexts(
    trace: contexts.trace,
    operatingSystem: keepSystem ? contexts.operatingSystem : null,
    runtimes: keepSystem ? contexts.runtimes : null,
  );
  if (isFeedback(event) && contexts[feedbackContextKey] != null) {
    event.contexts[feedbackContextKey] = contexts[feedbackContextKey];
  }
  return event;
}

SentryEvent scrub(SentryEvent event) {
  stripContexts(event, keepSystem: true);
  final message = event.message;
  if (message != null) {
    event.message = SentryMessage(scrubText(message.formatted));
  }
  for (final exception in event.exceptions ?? const <SentryException>[]) {
    if (exception.value case final value?) exception.value = scrubText(value);
    for (final frame in exception.stackTrace?.frames ?? const []) {
      _scrubFrame(frame);
    }
  }
  for (final thread in event.threads ?? const <SentryThread>[]) {
    for (final frame in thread.stacktrace?.frames ?? const []) {
      _scrubFrame(frame);
    }
  }
  return event;
}

// Dart frames name package: and dart: URIs. Anything else keeps only its
// file name.
void _scrubFrame(SentryStackFrame frame) {
  String? name(String? path) {
    if (path == null ||
        path.startsWith('package:') ||
        path.startsWith('dart:')) {
      return path;
    }
    return path.split(RegExp(r'[\\/]')).last;
  }

  frame.absPath = name(frame.absPath);
  frame.fileName = name(frame.fileName);
  frame.contextLine = null;
}
