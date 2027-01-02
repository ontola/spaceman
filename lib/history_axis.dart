import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'process_history.dart';

/// The interval a chart shows, in milliseconds since the epoch.
typedef HistorySpan = ({double startMs, double spanMs});

/// The time axis that every chart on the Performance screen shares.
///
/// Live charts glide towards the newest sample at the speed of the clock
/// instead of jumping a whole sampling interval at a time. The newest sample
/// therefore enters from the right edge over the following interval. Only the
/// painters listen, so a moving axis repaints the plots without rebuilding.
class HistoryAxis extends ChangeNotifier {
  // A ticker would ask for a frame at every vsync, and Flutter composites and
  // rasterises the whole window for each, whether or not anything moved. At
  // 144 Hz that cost most of a core for a chart that moves a pixel every few
  // frames. The axis therefore asks for a frame only when it has moved
  // [minStepMs].
  Timer? _timer;
  int? _frameCallback;
  bool _gliding = false;

  /// The longest interval to show.
  int durationMs = const Duration(minutes: 5).inMilliseconds;

  /// Repaint only after the axis has moved this far, such as one physical
  /// pixel. Zero repaints at every frame.
  double minStepMs = 0;

  /// Off for reduced motion, or while the window is in the background: the
  /// axis then jumps to each sample, one repaint per sample instead of one
  /// per step.
  bool get animate => _animate;
  bool _animate = true;
  set animate(bool value) {
    if (_animate == value) return;
    _animate = value;
    // Finish a glide in progress at once, so that nothing stays scheduled.
    if (!value && _gliding) hold(_to.round());
  }

  /// Whether the axis is moving towards a sample right now.
  bool get gliding => _gliding;

  double? _end;
  double _from = 0, _to = 0;
  Duration? _startedAt;
  Duration _last = Duration.zero;
  double? _painted;

  /// A gap this long, such as after sleep, is not animated.
  static const _maxGlideMs = 6000.0;

  /// Moves the right edge to the newest sample at [latestMs].
  void follow(int latestMs) {
    final target = latestMs.toDouble();
    final end = _end;
    if (end == null ||
        !_animate ||
        target < end ||
        target - end > _maxGlideMs) {
      hold(latestMs);
      return;
    }
    if (target == _to && _gliding) return;
    if (target == end) return;
    _from = end;
    _to = target;
    // A glide under way continues from its latest frame.
    _startedAt = _gliding ? _last : null;
    if (!_gliding) {
      _gliding = true;
      _requestFrame();
    }
  }

  /// Fixes the right edge, as for an earlier period.
  void hold(int endMs) {
    _cancel();
    _from = _to = endMs.toDouble();
    if (_end == _to) return;
    _end = _to;
    _painted = _end;
    notifyListeners();
  }

  void _cancel() {
    _gliding = false;
    _timer?.cancel();
    _timer = null;
    final id = _frameCallback;
    if (id != null) SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    _frameCallback = null;
  }

  void _requestFrame() {
    _timer = null;
    _frameCallback = SchedulerBinding.instance.scheduleFrameCallback(_tick);
  }

  void _tick(Duration timeStamp) {
    _frameCallback = null;
    if (!_gliding) return;
    _last = timeStamp;
    final startedAt = _startedAt ??= timeStamp;
    final duration = _to - _from;
    final t = duration <= 0
        ? 1.0
        : (timeStamp - startedAt).inMicroseconds / 1000 / duration;
    final done = t >= 1;
    _end = done ? _to : _from + duration * t;
    final painted = _painted;
    if (done || painted == null || (_end! - painted).abs() >= minStepMs) {
      _painted = _end;
      notifyListeners();
    }
    if (done) {
      _gliding = false;
      return;
    }
    // The axis moves at the speed of the clock: the next step is due after
    // the time it shows to have advanced by one step.
    final due = (_painted! + minStepMs - _end!).clamp(0.0, _to - _end!);
    if (due < 1000 / 120) {
      _requestFrame();
    } else {
      _timer = Timer(
        Duration(microseconds: (due * 1000).round()),
        _requestFrame,
      );
    }
  }

  /// The shown interval for [frames]: [durationMs] before the right edge,
  /// but never earlier than the first sample, so a short recording fills
  /// the chart.
  HistorySpan? spanOf(List<ProcessHistoryFrame> frames) {
    if (frames.isEmpty) return null;
    final first = frames.first.time.millisecondsSinceEpoch.toDouble();
    final last = frames.last.time.millisecondsSinceEpoch.toDouble();
    final end = math.max(first, math.min(_end ?? last, last));
    final start = math.max(first, end - durationMs);
    return (startMs: start, spanMs: end - start);
  }

  @override
  void dispose() {
    _cancel();
    super.dispose();
  }
}

extension HistorySpanPosition on HistorySpan {
  /// The horizontal fraction of the chart at [ms]. A single sample is centred.
  double position(num ms) => spanMs == 0 ? .5 : (ms - startMs) / spanMs;
}

extension HistoryDataSpan on List<ProcessHistoryFrame> {
  /// From the first to the last sample, for charts outside the screen axis.
  HistorySpan get dataSpan {
    if (isEmpty) return (startMs: 0, spanMs: 0);
    final start = first.time.millisecondsSinceEpoch.toDouble();
    return (startMs: start, spanMs: last.time.millisecondsSinceEpoch - start);
  }
}
