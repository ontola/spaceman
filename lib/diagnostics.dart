import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:sentry/sentry.dart';

/// Feedback and, only when the user opts in, crash reports, both to the
/// Sentry project `ontola/spaceman`. Nothing is sent until the user presses
/// Send or a crash happens with crash reports on. Paths never leave the
/// device: they are replaced by `<path>` before an error report is sent.
class Diagnostics {
  Diagnostics({required this.version, required this.crashReports});

  static const _dsn =
      'https://25a024c307a3383a1e1e34483a87f784@o1378995.ingest.us.sentry.io/4512617547431936';

  final String version;

  /// Read for every error, so the setting applies right away.
  bool Function() crashReports;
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
        ..beforeSend = (event, hint) => crashReports() ? scrub(event) : null;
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

  /// Sends what the user wrote, plus the context shown in the dialog.
  Future<void> sendFeedback({
    required String message,
    String? contact,
    required Map<String, String> context,
  }) async {
    if (!_started) await start();
    final email = contact != null && contact.contains('@') ? contact : null;
    final id = await Sentry.captureFeedback(
      SentryFeedback(
        message: email == null && contact != null && contact.isNotEmpty
            ? '$message\n\nContact: $contact'
            : message,
        contactEmail: email,
      ),
      withScope: (scope) async {
        for (final MapEntry(:key, :value) in context.entries) {
          await scope.setTag(key, value);
        }
      },
    );
    if (id == SentryId.empty()) throw const FeedbackNotSent();
  }
}

class FeedbackNotSent implements Exception {
  const FeedbackNotSent();
}

/// The context that goes along with feedback: what the dialog shows.
Map<String, String> feedbackContext({
  required String version,
  required String screen,
}) => {
  'app.version': version,
  'os': Platform.operatingSystem,
  'screen': screen,
};

final _home =
    Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];

// Absolute Unix or Windows paths, file URLs and home-relative paths. URLs
// such as https://… and package:… URIs are left alone.
final _path = RegExp(
  r'''(file://)?(?<![\w:/.\\~-])(?:[A-Za-z]:[\\/]|\\\\|/|~[\\/])[^\s'"`,;()\[\]{}]*''',
);

final _quotedPath = RegExp(
  r'''(['"`])(?:file://)?(?:[A-Za-z]:[\\/]|\\\\|/|~[\\/])[^'"`\n]*\1''',
);

/// Replaces file paths in [text], which can name the user and their files.
String scrubText(String text) {
  var result = text;
  final home = _home;
  if (home != null && home.length > 1) result = result.replaceAll(home, '~');
  // Quoted paths, as in FileSystemException, may contain spaces.
  result = result.replaceAllMapped(_quotedPath, (m) => '${m[1]}<path>${m[1]}');
  return result.replaceAll(_path, '<path>');
}

SentryEvent scrub(SentryEvent event) {
  event.serverName = null;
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
