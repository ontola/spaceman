import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show PointMode;

import 'package:material_ui/material_ui.dart';

import '../history_axis.dart';
import '../process_history.dart';
import 'history_chart_painter.dart';

/// Each lane corresponds to a logical processor's index in the recorded sample.
class CoreHeatmapPainter extends CustomPainter {
  CoreHeatmapPainter({
    required this.frames,
    required this.coreCount,
    required this.colors,
    this.cursorFraction,
    this.cursorMs,
    this.activeCore,
    this.axis,
  }) : super(repaint: axis);

  final List<ProcessHistoryFrame> frames;
  final int coreCount;
  final ColorScheme colors;
  final double? cursorFraction;

  /// A held reading, which moves with [axis].
  final int? cursorMs;
  final int? activeCore;

  /// The moving time axis. Without one, the samples fill the chart.
  final HistoryAxis? axis;

  // A chart's frame list is immutable for the lifetime of a time window.
  // Pointer movement changes only the guide and highlight. Release the geometry
  // with the window instead of retaining a cache of past process snapshots.
  static final _geometry = Expando<_HeatmapGeometry>();

  static Color colorFor(ColorScheme colors, double percent) {
    final idle = Color.alphaBlend(
      colors.primary.withValues(alpha: .045),
      colors.surface,
    );
    final peak = Color.lerp(colors.primary, colors.onSurface, .44)!;
    final t = percent.clamp(0, 100) / 100;
    return t <= .65
        ? Color.lerp(idle, colors.primary, t / .65)!
        : Color.lerp(colors.primary, peak, (t - .65) / .35)!;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || frames.isEmpty || coreCount <= 0) return;
    var geometry = _geometry[frames];
    if (geometry == null ||
        geometry.size != size ||
        geometry.coreCount != coreCount) {
      geometry = _HeatmapGeometry(frames, coreCount, size);
      _geometry[frames] = geometry;
    }
    final lane = size.height / coreCount;
    final height = lane >= 4 ? lane - 1 : lane * .95;
    final stroke = Paint()..isAntiAlias = false;
    final span = axis?.spanOf(frames) ?? frames.dataSpan;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.save();
    HistoryChartPainter.placement(canvas, frames.dataSpan, span, size.width);
    // Keep an idle track distinct from missing data. Height shows actual
    // utilization in each lane, so a light load never looks like a full bar.
    stroke
      ..strokeWidth = height
      ..color = colorFor(colors, 0);
    for (final (_, points) in geometry.segments) {
      canvas.drawRawPoints(PointMode.lines, points, stroke);
    }
    for (final (percent, points) in geometry.segments) {
      if (percent == 0) continue;
      final fill = math.min(height, math.max(1.0, height * percent / 100));
      stroke
        ..strokeWidth = fill
        ..color = colorFor(colors, percent.toDouble());
      canvas.save();
      canvas.translate(0, (height - fill) / 2);
      canvas.drawRawPoints(PointMode.lines, points, stroke);
      canvas.restore();
    }
    canvas.restore();
    final core = activeCore;
    if (core != null && core >= 0 && core < coreCount) {
      canvas.drawRect(
        Rect.fromLTWH(0, lane * core, size.width, lane),
        Paint()..color = colors.onSurface.withValues(alpha: .14),
      );
    }
    final fraction =
        cursorFraction ?? (cursorMs == null ? null : span.position(cursorMs!));
    if (fraction != null) {
      final x = size.width * fraction.clamp(0.0, 1.0);
      canvas.drawLine(
        Offset(x, 0),
        Offset(x, size.height),
        Paint()
          ..color = colors.onSurface
          ..strokeWidth = 1,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(CoreHeatmapPainter oldDelegate) =>
      frames != oldDelegate.frames ||
      coreCount != oldDelegate.coreCount ||
      colors != oldDelegate.colors ||
      cursorFraction != oldDelegate.cursorFraction ||
      cursorMs != oldDelegate.cursorMs ||
      axis != oldDelegate.axis ||
      activeCore != oldDelegate.activeCore;
}

class _HeatmapGeometry {
  _HeatmapGeometry(
    List<ProcessHistoryFrame> frames,
    this.coreCount,
    this.size,
  ) {
    final start = frames.first.time.millisecondsSinceEpoch;
    final span = frames.last.time.millisecondsSinceEpoch - start;
    final xs = [
      for (final frame in frames)
        span == 0
            ? size.width / 2
            : size.width * (frame.time.millisecondsSinceEpoch - start) / span,
    ];
    final bins = List.generate(101, (_) => <double>[]);
    for (final (i, frame) in frames.indexed) {
      final x = xs[i];
      // The midpoint boundaries match the cursor's nearest-sample lookup.
      // End a run at the edge of a recording gap, retaining isolated markers.
      var left = i == 0 || frame.gapBefore ? x - 1.5 : (xs[i - 1] + x) / 2;
      var right = i + 1 == frames.length || frames[i + 1].gapBefore
          ? x + 1.5
          : (x + xs[i + 1]) / 2;
      if (right - left < 1) {
        left = x - .5;
        right = x + .5;
      }
      final values = frame.corePercents;
      for (var c = 0; c < math.min(coreCount, values.length); c++) {
        final value = values[c];
        if (value == null || !value.isFinite) continue;
        final y = (c + .5) * size.height / coreCount;
        bins[value.clamp(0, 100).round()]
          ..add(left)
          ..add(y)
          ..add(right)
          ..add(y);
      }
    }
    // One draw call per occupied intensity. Draw peaks last so subpixel
    // readings remain visible even on narrow, long-range plots.
    for (final (percent, bin) in bins.indexed) {
      if (bin.isNotEmpty) segments.add((percent, Float32List.fromList(bin)));
    }
  }

  final Size size;
  final int coreCount;
  final segments = <(int, Float32List)>[];
}
