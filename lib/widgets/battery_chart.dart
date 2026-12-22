import 'package:material_ui/material_ui.dart';

import '../battery_history.dart';

String _time(int minute) {
  final date = DateTime.fromMillisecondsSinceEpoch(minute * 60000);
  return '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
}

Future<void> showBatteryHistory(
  BuildContext context,
  BatteryHistory history,
  String name,
) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(name),
    content: SizedBox(
      width: 440,
      child: ListenableBuilder(
        listenable: history,
        builder: (context, _) {
          final start = history.chartStart(name);
          final span = history.end - start;
          final duration = span % 60 == 0 ? '${span ~/ 60} h' : '$span min';
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Battery level · Last $duration'),
              const SizedBox(height: 16),
              SizedBox(
                height: 168,
                child: Row(
                  children: [
                    const Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [Text('100%'), Text('50%'), Text('0%')],
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: BatteryChart(
                          history: history,
                          name: name,
                          detail: true,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(left: 44),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(_time(start)),
                    Text(_time(start + span ~/ 2)),
                    Text(_time(history.end)),
                  ],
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

class BatteryChart extends StatelessWidget {
  const BatteryChart({
    super.key,
    required this.history,
    required this.name,
    this.detail = false,
  });

  final BatteryHistory history;
  final String name;
  final bool detail;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final points = history.points(name);
    return CustomPaint(
      size: Size.infinite,
      painter: _BatteryPainter(
        points,
        !detail && points.length > 1
            ? points.first.minute
            : history.chartStart(name),
        history.end,
        colors.primary,
        detail ? colors.outlineVariant : null,
      ),
    );
  }
}

class _BatteryPainter extends CustomPainter {
  _BatteryPainter(this.points, this.start, this.end, this.color, this.grid);
  final List<BatteryPoint> points;
  final int start;
  final int end;
  final Color color;
  final Color? grid;

  @override
  void paint(Canvas canvas, Size size) {
    if (grid case final gridColor?) {
      final rule = Paint()..color = gridColor;
      for (final y in [0.0, size.height / 2, size.height]) {
        canvas.drawLine(Offset(0, y), Offset(size.width, y), rule);
      }
    }
    final paint = Paint()
      ..color = color
      ..strokeWidth = grid == null ? 1.5 : 2;
    Offset? previous;
    int? last;
    for (final point in points) {
      final pos = Offset(
        size.width * (point.minute - start) / (end - start),
        size.height * (1 - point.percent / 100),
      );
      // Leave gaps across sleep and disconnections.
      if (previous != null && last != null && point.minute - last == 1) {
        canvas.drawLine(previous, pos, paint);
      } else {
        canvas.drawCircle(pos, 1.5, paint);
      }
      previous = pos;
      last = point.minute;
    }
    if (previous != null) {
      canvas.drawCircle(previous, grid == null ? 2 : 3, paint);
    }
  }

  @override
  bool shouldRepaint(_BatteryPainter old) => true;
}
