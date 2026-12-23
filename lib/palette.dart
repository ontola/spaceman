import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// The colours SpaceMan is built from. The treemap, the app theme, the logo
/// and the generated app icons all read from here, so changing a value
/// changes them together (rerun `flutter test tool/generate_icons.dart` to
/// refresh the icons).

/// Seed for the Material colour scheme.
const seedColor = Color(0xFF3B6FE0);

/// Hue of the [index]-th top-level item: calm hues spread around the wheel.
double tileHue(int index) => (index * 47.0 + 215) % 360;

/// Spread siblings to either side of their parent. Narrow the hue range
/// at each level so deeper descendants stay in the same colour family.
double childHue(double parent, int index, int depth) {
  final spread = 60 + (index ~/ 2 * 47) % 89;
  final shift = spread * math.pow(0.6, depth - 1);
  return (parent + (index.isEven ? shift : -shift)) % 360;
}

/// Fill of a tile with a hue in degrees.
Color tileColor(
  double hue, {
  int depth = 0,
  bool isFile = false,
  required bool dark,
}) {
  final light = dark
      ? 0.30 - depth * 0.06 - (isFile ? 0.05 : 0)
      : 0.72 + depth * 0.07 + (isFile ? 0.05 : 0);
  return HSLColor.fromAHSL(
    1,
    hue,
    isFile ? 0.25 : 0.45,
    light.clamp(0.12, 0.92),
  ).toColor();
}
