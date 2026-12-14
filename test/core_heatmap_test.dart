import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/process_history.dart';
import 'package:spaceman/widgets/core_heatmap.dart';

ProcessHistoryFrame _frame(
  int seconds,
  List<double?> readings, {
  bool gap = false,
}) => ProcessHistoryFrame(
  time: DateTime(2026).add(Duration(seconds: seconds)),
  processes: const [],
  corePercents: readings,
  gapBefore: gap,
);

Future<Color Function(int x, int y)> _draw(
  CoreHeatmapPainter painter, {
  int width = 200,
}) async {
  final recorder = ui.PictureRecorder();
  painter.paint(Canvas(recorder), Size(width.toDouble(), 40));
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, 40);
  final pixels = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  image.dispose();
  picture.dispose();
  return (x, y) {
    final i = (y * width + x) * 4;
    return Color.fromARGB(
      pixels.getUint8(i + 3),
      pixels.getUint8(i),
      pixels.getUint8(i + 1),
      pixels.getUint8(i + 2),
    );
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final colors = ColorScheme.fromSeed(seedColor: Colors.blue);
  test(
    'core lanes follow timestamps with gaps, missing readings and idle CPUs',
    () async {
      final pixel = await _draw(
        CoreHeatmapPainter(
          colors: colors,
          coreCount: 2,
          frames: [
            _frame(0, [0, null]),
            _frame(2, [100, 75]),
            _frame(6, [0]),
            _frame(10, [50, 70], gap: true),
          ],
        ),
      );
      int color(double value) =>
          CoreHeatmapPainter.colorFor(colors, value).toARGB32();
      expect(pixel(5, 10).toARGB32(), color(0));
      expect(pixel(5, 30).a, 0);
      expect(pixel(21, 10).toARGB32(), color(100));
      expect(pixel(79, 30).toARGB32(), color(75));
      expect(pixel(81, 10).toARGB32(), color(0));
      expect(pixel(81, 30).a, 0);
      expect(pixel(160, 10).a, 0);
      expect(pixel(199, 10).toARGB32(), color(50));
      expect(pixel(199, 30).toARGB32(), color(70));
    },
  );

  test('low utilization fills only the base of its CPU lane', () async {
    final pixel = await _draw(
      CoreHeatmapPainter(
        colors: colors,
        coreCount: 1,
        frames: [
          _frame(0, [25]),
          _frame(2, [25]),
        ],
      ),
    );
    expect(
      pixel(60, 12).toARGB32(),
      CoreHeatmapPainter.colorFor(colors, 0).toARGB32(),
    );
    expect(
      pixel(60, 36).toARGB32(),
      CoreHeatmapPainter.colorFor(colors, 25).toARGB32(),
    );
  });

  test(
    'a narrow plot retains spikes and highlights only the inspected lane',
    () async {
      final frames = [
        for (var i = 0; i <= 100; i++) _frame(i, [i == 52 ? 100 : 0, 0]),
      ];
      CoreHeatmapPainter painter({int? active, double? cursor}) =>
          CoreHeatmapPainter(
            colors: colors,
            coreCount: 2,
            frames: frames,
            activeCore: active,
            cursorFraction: cursor,
          );
      final pixel = await _draw(painter(), width: 10);
      final selected = await _draw(painter(active: 1, cursor: .25), width: 10);
      expect(
        pixel(5, 10).toARGB32(),
        CoreHeatmapPainter.colorFor(colors, 100).toARGB32(),
      );
      expect(selected(5, 10), pixel(5, 10));
      expect(selected(5, 30), isNot(pixel(5, 30)));
      expect(selected(2, 10), isNot(pixel(2, 10)));
      expect(painter().shouldRepaint(painter()), isFalse);
      expect(painter(active: 1).shouldRepaint(painter()), isTrue);
    },
  );

  test(
    'an isolated reading stays centered and stands out in both themes',
    () async {
      final frames = [
        _frame(0, [0, 100]),
      ];
      for (final brightness in Brightness.values) {
        final scheme = ColorScheme.fromSeed(
          seedColor: Colors.blue,
          brightness: brightness,
        );
        final pixel = await _draw(
          CoreHeatmapPainter(colors: scheme, coreCount: 2, frames: frames),
        );
        expect(pixel(0, 10).a, 0);
        expect(pixel(100, 10).a, 1);
        expect(pixel(100, 10), isNot(pixel(100, 30)));
        expect(pixel(100, 10), isNot(scheme.surface));
        expect(pixel(199, 30).a, 0);
      }
    },
  );
}
