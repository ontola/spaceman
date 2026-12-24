import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/src/rust/core/startup.dart';
import 'package:spaceman/startup_impact.dart';

void main() {
  test('rates like Task Manager', () {
    expect(StartupImpact.of(cpuMs: 1500, ioBytes: 0), StartupImpact.high);
    expect(StartupImpact.of(cpuMs: 0, ioBytes: 4000000), StartupImpact.high);
    expect(StartupImpact.of(cpuMs: 500, ioBytes: 0), StartupImpact.medium);
    expect(StartupImpact.of(cpuMs: 100, ioBytes: 1000), StartupImpact.low);
  });

  test('measures a fresh login once and remembers it', () async {
    final dir = await Directory.systemTemp.createTemp('impact');
    addTearDown(() => dir.delete(recursive: true));
    const login = 1700000000;
    var measured = 0;
    StartupImpacts make(int secondsSinceLogin) => StartupImpacts(
      measureAfter: const Duration(seconds: 120),
      loginAt: () async => login,
      now: () => DateTime.fromMillisecondsSinceEpoch(
        (login + secondsSinceLogin) * 1000,
      ),
      measure: () async {
        measured++;
        return LoginImpact(
          loginAt: login,
          windowSecs: 130,
          items: [
            ItemImpact(
              id: 'a',
              cpuMs: BigInt.from(800),
              ioBytes: BigInt.from(10),
              startedAfterSecs: 4,
            ),
          ],
        );
      },
    );

    final first = make(130);
    await first.start(dir.path);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(measured, 1);
    expect(first.pendingAt, isNull);
    expect(first.costOf('a')!.impact, StartupImpact.medium);
    expect(first.costOf('b'), isNull);

    // Started again during the same session: read back, not measured again.
    final second = make(200);
    await second.start(dir.path);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(measured, 1);
    expect(second.costOf('a')!.cpuMs, 800);

    // Opened long after logging in: nothing to measure.
    await File('${dir.path}/startup_impact.json').delete();
    final late = make(3600);
    await late.start(dir.path);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(measured, 1);
    expect(late.pendingAt, isNull);
  });

  test('waits until two minutes after login', () async {
    final dir = await Directory.systemTemp.createTemp('impact');
    addTearDown(() => dir.delete(recursive: true));
    final impacts = StartupImpacts(
      loginAt: () async => 1000,
      now: () => DateTime.fromMillisecondsSinceEpoch(1030 * 1000),
      measure: () => throw StateError('too early'),
    );
    addTearDown(impacts.dispose);
    await impacts.start(dir.path);
    expect(impacts.pendingAt, DateTime.fromMillisecondsSinceEpoch(1120 * 1000));
  });
}
