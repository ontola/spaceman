import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/history_chart_data.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('GPU memory is a system graph where processes do not report it', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    expect(HistoryMetric.gpuMemory.systemOnly, isTrue);
    expect(HistoryMetric.gpu.systemOnly, isFalse);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(HistoryMetric.gpuMemory.systemOnly, isFalse);
    expect(HistoryMetric.diskActive.systemOnly, isTrue);
  });
}
