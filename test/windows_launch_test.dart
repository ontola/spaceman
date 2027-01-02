import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/windows_launch.dart';

void main() {
  test('arguments are quoted only when needed', () {
    expect(quoteArgument('-NoProfile'), '-NoProfile');
    expect(quoteArgument(''), '""');
    expect(quoteArgument('two words'), '"two words"');
    expect(quoteArgument(r'C:\Program Files\x\'), r'"C:\Program Files\x\\"');
    expect(quoteArgument(r'say "hi"'), r'"say \"hi\""');
    expect(quoteArgument(r'a\"b c'), r'"a\\\"b c"');
  });

  test('a started helper gets its arguments and environment back intact', () async {
    final folder = Directory.systemTemp.createTempSync('launch-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final out = File('${folder.path}/out.txt');
    final shell =
        '${Platform.environment['SystemRoot']}/System32/WindowsPowerShell/v1.0/powershell.exe';
    const script = r'''
$ErrorActionPreference = 'Stop'
[IO.File]::WriteAllText($env:LAUNCH_OUT, $env:LAUNCH_VALUE + '|' + $args.Count)
''';
    startWithoutWindow(
      shell,
      ['-NoProfile', '-NonInteractive', '-Command', script],
      environment: {
        'LAUNCH_OUT': out.path,
        'LAUNCH_VALUE': r'with "quotes" and \ slashes',
      },
    );
    for (var i = 0; i < 200 && !out.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(out.readAsStringSync(), r'with "quotes" and \ slashes|0');
  }, skip: !Platform.isWindows);
}
