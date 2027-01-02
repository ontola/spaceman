import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';

import '../history_axis.dart';
import '../history_chart_data.dart';

/// Drawing and hit testing use the same interpolation and isolated markers.
extension HistoryChartGeometry on HistoryChartData {
  static const markerRadius = 1.5;
  static final _cache =
      Expando<({Size size, HistorySpan span, List<Path> paths})>();

  /// The outlines for [span]. Once built for a chart, they are reused for a
  /// moving axis: [placement] then maps them onto the current span.
  ({HistorySpan span, List<Path> paths}) paths(Size size, [HistorySpan? span]) {
    final cached = _cache[this];
    if (cached != null &&
        cached.size == size &&
        (span == null ||
            cached.span == span ||
            (cached.span.spanMs > 0 && span.spanMs > 0))) {
      return (span: cached.span, paths: cached.paths);
    }
    final axis = span ?? frames.dataSpan;
    final n = frames.length;
    final xs = List.generate(
      n,
      (i) => axis.position(frames.timeMs(i)) * size.width,
    );
    final bottoms = List<double>.filled(n, 0);
    double y(double value) => size.height * (1 - value / ceiling);

    Path series(double? Function(int) reading, {bool fill = false}) {
      final path = Path();
      double upper(int i) => y(reading(i)! + (fill ? bottoms[i] : 0));
      // Linear x controls and horizontal end tangents produce smoothstep in
      // time. Every stack boundary uses the same bounded interpolation.
      void curve(int a, int b, double Function(int) edge) {
        final dx = (xs[b] - xs[a]) / 3;
        path.cubicTo(xs[a] + dx, edge(a), xs[b] - dx, edge(b), xs[b], edge(b));
      }

      var i = 0;
      while (i < n) {
        if (reading(i) == null) {
          i++;
          continue;
        }
        final first = i;
        path.moveTo(xs[i], upper(i));
        while (i + 1 < n &&
            !frames[i + 1].gapBefore &&
            reading(i + 1) != null) {
          curve(i, i + 1, upper);
          i++;
        }
        if (i == first) {
          if (fill) {
            path.addRect(
              Rect.fromLTRB(
                xs[i] - markerRadius,
                upper(i),
                xs[i] + markerRadius,
                y(bottoms[i]),
              ),
            );
          } else {
            path.moveTo(xs[i] - markerRadius, upper(i));
            path.lineTo(xs[i] + markerRadius, upper(i));
          }
        } else if (fill) {
          double lower(int j) => y(bottoms[j]);
          path.lineTo(xs[i], lower(i));
          for (var j = i; j > first; j--) {
            curve(j, j - 1, lower);
          }
          path.close();
        }
        i++;
      }
      if (fill) {
        for (var j = 0; j < n; j++) {
          bottoms[j] += reading(j) ?? 0;
        }
      }
      return path;
    }

    final paths = [
      for (var b = 0; b < bands.length; b++)
        series((i) => rows[i][b], fill: !overlay),
      if (showInterfaceTotal) series((i) => totals[i]),
    ];
    _cache[this] = (size: size, span: axis, paths: paths);
    return (span: axis, paths: paths);
  }

  bool _isolated(int i, int b) =>
      (i == 0 || frames[i].gapBefore || rows[i - 1][b] == null) &&
      (i + 1 == frames.length ||
          frames[i + 1].gapBefore ||
          rows[i + 1][b] == null);

  int? bandAt(int i, int target, double fraction, double toleranceMs) {
    final height = (1 - fraction) * ceiling;
    final delta = target - frames.timeMs(i);
    final j = delta < 0 ? i - 1 : i + 1;
    final connected =
        j >= 0 && j < frames.length && !frames[math.max(i, j)].gapBefore;
    final t = connected && frames.timeMs(i) != frames.timeMs(j)
        ? delta / (frames.timeMs(j) - frames.timeMs(i))
        : 0.0;
    final weight = t * t * (3 - 2 * t);
    var bottom = 0.0, neighborBottom = 0.0;
    var closest = .04 * ceiling;
    int? hit;
    for (final (b, value) in rows[i].indexed) {
      final neighbor = connected ? rows[j][b] : null;
      final marker =
          value != null && delta.abs() <= toleranceMs && _isolated(i, b);
      if (value != null && (delta == 0 || marker || neighbor != null)) {
        final w = marker ? 0.0 : weight;
        final v = value + ((neighbor ?? value) - value) * w;
        if (overlay) {
          final distance = (height - v).abs();
          if (distance <= closest) {
            closest = distance;
            hit = b;
          }
        } else {
          final base = bottom + (neighborBottom - bottom) * w;
          if (v > 0 && height >= base && height <= base + v) hit = b;
        }
      }
      bottom += value ?? 0;
      neighborBottom += neighbor ?? 0;
    }
    return hit;
  }
}

/// The filled bands of one chart as an image in physical pixels.
///
/// While the axis glides, each display frame only moves this image. Filling
/// the outlines again would make the CPU rebuild and tessellate every curve
/// each frame. The owning widget disposes it.
class HistoryPlotImage {
  ui.Image? _image;
  List<Object?>? _key;

  ui.Image? _lookup(List<Object?> key) => listEquals(key, _key) ? _image : null;

  ui.Image _store(List<Object?> key, ui.Image image) {
    _image?.dispose();
    _key = key;
    return _image = image;
  }

  void dispose() {
    _image?.dispose();
    _image = null;
    _key = null;
  }
}

class HistoryChartPainter extends CustomPainter {
  HistoryChartPainter(
    this.chart,
    this.colors,
    this.grid,
    this.ink,
    this.cursor,
    this.active,
    this.pin, {
    this.followed,
    this.axis,
    this.cursorFraction,
    this.plotImage,
    this.devicePixelRatio = 1,
  }) : super(repaint: axis);
  final HistoryChartData chart;
  final List<Color> colors;
  final Color grid, ink;
  final int? cursor, active;
  final HistorySeriesKey? pin, followed;

  /// The moving time axis. Without one, the samples fill the chart.
  final HistoryAxis? axis;

  /// A hovered position stays under the pointer while the axis moves.
  final double? cursorFraction;

  /// Where a gliding axis keeps the drawn bands, and at what resolution.
  final HistoryPlotImage? plotImage;
  final double devicePixelRatio;

  HistorySpan get _span => axis?.spanOf(chart.frames) ?? chart.frames.dataSpan;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    if (w <= 0 || h <= 0) return;
    final paint = Paint()..color = grid;
    for (var i = 0; i <= 4; i++) {
      final y = h * i / 4;
      canvas.drawLine(Offset(0, y), Offset(w, y), paint);
    }
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    final span = _span;
    final (span: built, :paths) = chart.paths(size, span);
    final cache = plotImage;
    if (cache != null && axis?.gliding == true && _aligned(built, span, w)) {
      _drawImage(canvas, cache, size, built, span, paths);
    } else {
      canvas.save();
      placement(canvas, built, span, w);
      _drawBands(canvas, paths);
    }
    canvas.restore();
    final x = cursorFraction != null
        ? cursorFraction! * w
        : cursor != null
        ? span.position(cursor!) * w
        : null;
    if (x != null) {
      canvas.drawLine(
        Offset(x, 0),
        Offset(x, h),
        paint
          ..color = ink
          ..strokeWidth = 1,
      );
    }
    canvas.restore();
  }

  void _drawBands(Canvas canvas, List<Path> paths) {
    final paint = Paint();
    final tracking = followed != null && chart.bands.contains(followed);
    for (var b = 0; b < chart.bands.length; b++) {
      final highlighted =
          active == b ||
          (pin != null && chart.bands[b] == pin) ||
          (tracking && chart.bands[b] == followed);
      final fade = (active != null || tracking) && !highlighted;
      paint
        ..style = chart.overlay ? PaintingStyle.stroke : PaintingStyle.fill
        ..strokeWidth = highlighted ? 3 : 2
        ..color = colors[b].withValues(alpha: fade ? .45 : .95);
      canvas.drawPath(paths[b], paint);
    }
    if (chart.showInterfaceTotal) {
      canvas.drawPath(
        paths.last,
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = ink,
      );
    }
  }

  /// An image can only move without blurring: while the chart still
  /// stretches, as for a recording shorter than the range, it stays within
  /// a pixel of the outlines' own width.
  static bool _aligned(HistorySpan built, HistorySpan current, double width) =>
      built.spanMs > 0 &&
      current.spanMs > 0 &&
      (built.spanMs / current.spanMs - 1).abs() * width < 1;

  void _drawImage(
    Canvas canvas,
    HistoryPlotImage cache,
    Size size,
    HistorySpan built,
    HistorySpan current,
    List<Path> paths,
  ) {
    final ratio = devicePixelRatio;
    final key = [
      chart,
      size,
      built,
      ratio,
      active,
      pin,
      followed,
      ink,
      ...colors,
    ];
    final image =
        cache._lookup(key) ??
        cache._store(key, () {
          // The newest sample lies beyond the right edge until the axis
          // reaches it, so the image extends to it.
          final lastMs = chart.frames.timeMs(chart.frames.length - 1);
          final ahead = (lastMs - built.startMs - built.spanMs) / built.spanMs;
          final width = size.width * (1 + math.max(0.0, ahead));
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder)..scale(ratio);
          _drawBands(canvas, paths);
          final picture = recorder.endRecording();
          final image = picture.toImageSync(
            (width * ratio).ceil(),
            (size.height * ratio).ceil(),
          );
          picture.dispose();
          return image;
        }());
    // Whole physical pixels keep the strokes as sharp as the outlines.
    final dx =
        ((built.startMs - current.startMs) /
                current.spanMs *
                size.width *
                ratio)
            .roundToDouble();
    canvas.save();
    canvas.scale(1 / ratio);
    canvas.drawImage(image, Offset(dx, 0), Paint());
  }

  /// Maps geometry laid out for [built] onto [current] with one transform,
  /// so a gliding axis needs no new outlines.
  static void placement(
    Canvas canvas,
    HistorySpan built,
    HistorySpan current,
    double width,
  ) {
    if (built == current || built.spanMs == 0 || current.spanMs == 0) return;
    canvas.translate(
      (built.startMs - current.startMs) / current.spanMs * width,
      0,
    );
    canvas.scale(built.spanMs / current.spanMs, 1);
  }

  @override
  bool shouldRepaint(HistoryChartPainter old) =>
      chart != old.chart ||
      grid != old.grid ||
      ink != old.ink ||
      !listEquals(colors, old.colors) ||
      cursor != old.cursor ||
      cursorFraction != old.cursorFraction ||
      axis != old.axis ||
      active != old.active ||
      pin != old.pin ||
      followed != old.followed ||
      plotImage != old.plotImage ||
      devicePixelRatio != old.devicePixelRatio;
}
