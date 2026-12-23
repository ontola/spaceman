import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/palette.dart';

void main() {
  test('hues spread around the wheel', () {
    final hues = [for (var i = 0; i < 8; i++) tileHue(i)];
    expect(hues.every((h) => h >= 0 && h < 360), isTrue);
    expect(hues.toSet(), hasLength(8));
  });

  test('nested siblings diverge strongly at first and converge with depth', () {
    double distance(double a, double b) => ((a - b + 180) % 360 - 180).abs();
    var parent = 350.0;
    var previous = 180.0;
    for (var depth = 1; depth <= 6; depth++) {
      final hues = [for (var i = 0; i < 40; i++) childHue(parent, i, depth)];
      expect(hues.every((h) => h >= 0 && h < 360), isTrue);
      expect(hues.toSet(), hasLength(40));
      final gap = distance(hues.first, hues[1]);
      expect(gap, lessThan(previous));
      if (depth <= 2) expect(gap, greaterThan(60));
      if (depth == 6) expect(gap, lessThan(12));
      previous = gap;
      parent = hues.first;
    }
  });

  test('tiles get lighter with depth, darker in dark mode', () {
    double light(Color c) => HSLColor.fromColor(c).lightness;
    expect(
      light(tileColor(0, depth: 1, dark: false)),
      greaterThan(light(tileColor(0, dark: false))),
    );
    expect(
      light(tileColor(0, depth: 1, dark: true)),
      lessThan(light(tileColor(0, dark: true))),
    );
    expect(
      light(tileColor(0, dark: true)),
      lessThan(light(tileColor(0, dark: false))),
    );
    // Very deep levels stop at a legible lightness (8-bit colour rounds).
    expect(light(tileColor(0, depth: 20, dark: false)), closeTo(0.92, 0.01));
    expect(light(tileColor(0, depth: 20, dark: true)), closeTo(0.12, 0.01));
  });
}
