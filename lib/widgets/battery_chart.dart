import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../battery_history.dart';

String _time(int minute) {
  final date = DateTime.fromMillisecondsSinceEpoch(minute * 60000);
  return '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
}

String _duration(int minutes) {
  if (minutes < 60) return '$minutes min';
  final hours = '${minutes ~/ 60} h';
  return minutes % 60 == 0 ? hours : '$hours ${minutes % 60} min';
}

const _dialogWidth = 440.0;

Future<void> showBatteryHistory(
  BuildContext context,
  BatteryHistory history,
  String name,
) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(name),
    scrollable: true,
    content: SizedBox(
      width: _dialogWidth,
      child: ListenableBuilder(
        listenable: history,
        builder: (context, _) {
          final theme = Theme.of(context);
          final colors = theme.colorScheme;
          final start = history.chartStart(name);
          final now = history.end;
          final span = now - start;
          final points = history.points(name);
          final battery = history.levels
              .where((b) => b.name == name)
              .firstOrNull;
          final forecast = battery == null
              ? null
              : batteryForecast(battery, points);
          // Fit the estimated endpoint when possible without squeezing
          // measured history into less than half the chart.
          final future = forecast == null
              ? 0
              : forecast.minutes.clamp((span / 2).ceil(), span);
          final axis = theme.textTheme.labelSmall;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('Battery level · Last ${_duration(span)}'),
                  if (battery != null)
                    Text(
                      '${battery.percent}%',
                      style: theme.textTheme.titleMedium,
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    height: 168,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        for (final value in ['100%', '50%', '0%'])
                          Text(value, style: axis),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          child: SizedBox(
                            height: 148,
                            child: CustomPaint(
                              painter: _BatteryPainter(
                                points,
                                start,
                                now + future,
                                colors.primary,
                                detail: colors,
                                now: now,
                                forecast: forecast,
                              ),
                            ),
                          ),
                        ),
                        _TimeAxis(start: start, now: now, end: now + future),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (forecast != null)
                Row(
                  children: [
                    CustomPaint(
                      size: const Size(24, 2),
                      painter: _DashSample(colors.tertiary),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Estimated ${forecast.target == 100 ? 'full' : 'empty'} at ${_time(now + forecast.minutes)} · ${_duration(forecast.minutes).replaceAll(' ', '\u00a0')}\u00a0left',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.tertiary,
                        ),
                      ),
                    ),
                  ],
                )
              else
                Text(
                  battery == null
                      ? 'No current reading'
                      : battery.percent == 100
                      ? 'Fully charged'
                      : 'Forecast unavailable until a trend is measured.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
            ],
          );
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Close'),
      ),
    ],
  ),
);

class _TimeAxis extends StatelessWidget {
  const _TimeAxis({required this.start, required this.now, required this.end});

  final int start;
  final int now;
  final int end;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.labelSmall!;
    final bold = style.copyWith(fontWeight: FontWeight.bold);
    final sample = TextPainter(
      text: TextSpan(text: '00:00', style: bold),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = sample.width.ceilToDouble() + 2;
    final height = sample.height.ceilToDouble();
    sample.dispose();

    return SizedBox(
      width: _dialogWidth,
      height: 2 * height + 6,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final space = constraints.maxWidth;
          final span = end - start;
          double x(int minute) => space * (minute - start) / span;
          final last = math.max(0.0, space - width);
          final current = (x(now) - width / 2).clamp(0.0, last);
          final gap = width + 10;

          // Reserve Now first, then the endpoints. Align the rest to round
          // local clock times so labels stay on the same clock intervals.
          final labels = <int, double>{now: current};
          if (current >= gap) labels[start] = 0;
          if (last - current >= gap) labels[end] = last;
          const steps = [
            1,
            2,
            5,
            10,
            15,
            30,
            60,
            120,
            180,
            240,
            360,
            480,
            720,
            1440,
          ];
          final step = steps.where((m) => space * m >= span * gap).firstOrNull;
          if (step != null) {
            final date = DateTime.fromMillisecondsSinceEpoch(start * 60000);
            final offset = (date.hour * 60 + date.minute) % step;
            for (var t = start + step - offset; t < end; t += step) {
              final left = x(t) - width / 2;
              if (left < 0 || left > last) continue;
              if (labels.values.every((other) => (left - other).abs() >= gap)) {
                labels[t] = left;
              }
            }
          }
          return Stack(
            children: [
              for (final t in labels.keys.toList()..sort())
                Positioned(
                  left: labels[t],
                  width: width,
                  child: Column(
                    crossAxisAlignment: t == start
                        ? CrossAxisAlignment.start
                        : t == end
                        ? CrossAxisAlignment.end
                        : CrossAxisAlignment.center,
                    children: [
                      Text(
                        _time(t),
                        style: t == now ? bold : style,
                        maxLines: 1,
                      ),
                      if (t == now)
                        Text(
                          'Now',
                          style: bold.copyWith(
                            color: theme.colorScheme.primary,
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class BatteryChart extends StatelessWidget {
  const BatteryChart({super.key, required this.history, required this.name});

  final BatteryHistory history;
  final String name;

  @override
  Widget build(BuildContext context) {
    final points = history.points(name);
    return CustomPaint(
      size: Size.infinite,
      painter: _BatteryPainter(
        points,
        points.length > 1 ? points.first.minute : history.chartStart(name),
        history.end,
        Theme.of(context).colorScheme.primary,
      ),
    );
  }
}

void _dashes(Canvas canvas, Offset from, Offset to, Color color) {
  final length = (to - from).distance;
  final paint = Paint()
    ..color = color
    ..strokeWidth = 2;
  for (var d = 0.0; d < length; d += 9) {
    canvas.drawLine(
      Offset.lerp(from, to, d / length)!,
      Offset.lerp(from, to, math.min(1, (d + 5) / length))!,
      paint,
    );
  }
}

class _DashSample extends CustomPainter {
  const _DashSample(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) =>
      _dashes(canvas, Offset.zero, Offset(size.width, 0), color);
  @override
  bool shouldRepaint(_DashSample old) => color != old.color;
}

class _BatteryPainter extends CustomPainter {
  _BatteryPainter(
    this.points,
    this.start,
    this.end,
    this.color, {
    this.detail,
    this.now,
    this.forecast,
  });
  final List<BatteryPoint> points;
  final int start;
  final int end;
  final Color color;
  final ColorScheme? detail;
  final int? now;
  final BatteryForecast? forecast;

  @override
  void paint(Canvas canvas, Size size) {
    double x(int minute) => size.width * (minute - start) / (end - start);
    double y(num percent) => size.height * (1 - percent / 100);
    if (detail case final colors?) {
      final rule = Paint()..color = colors.outlineVariant;
      for (final level in [0, 50, 100]) {
        canvas.drawLine(
          Offset(0, y(level)),
          Offset(size.width, y(level)),
          rule,
        );
      }
      final marker = x(now!);
      canvas.drawRect(
        Rect.fromLTRB(marker, 0, size.width, size.height),
        Paint()..color = colors.tertiary.withValues(alpha: .07),
      );
      canvas.drawLine(
        Offset(marker, -4),
        Offset(marker, size.height + 5),
        Paint()
          ..color = colors.onSurface
          ..strokeWidth = 1.5,
      );
    }
    final paint = Paint()
      ..color = color
      ..strokeWidth = detail == null ? 1.5 : 2;
    Offset? previous;
    int? last;
    for (final point in points) {
      final pos = Offset(x(point.minute), y(point.percent));
      if (previous != null && last != null && point.minute - last == 1) {
        canvas.drawLine(previous, pos, paint);
      } else {
        canvas.drawCircle(pos, 1.5, paint);
      }
      previous = pos;
      last = point.minute;
    }
    if (previous == null) return;
    if (forecast case final estimate?) {
      final t = math.min(end - now!, estimate.minutes);
      final current = points.last.percent;
      final level =
          current + (estimate.target - current) * t / estimate.minutes;
      final to = Offset(x(now! + t), y(level));
      _dashes(canvas, previous, to, detail!.tertiary);
      if (t == estimate.minutes) {
        canvas.drawCircle(to, 3, Paint()..color = detail!.tertiary);
      }
    }
    if (detail case final colors?) {
      canvas.drawCircle(previous, 5, Paint()..color = colors.surface);
    }
    canvas.drawCircle(previous, detail == null ? 2 : 3.5, paint);
  }

  @override
  bool shouldRepaint(_BatteryPainter old) => true;
}
