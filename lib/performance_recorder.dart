import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/widgets.dart';

import 'process_history.dart';
import 'src/rust/api/performance.dart';
import 'src/rust/core/performance.dart';

class PerformanceRecorder extends ChangeNotifier with WidgetsBindingObserver {
  PerformanceRecorder({
    this.openMonitor = createPerformanceMonitor,
    this.openArchive = ProcessHistoryArchive.open,
    bool? recordWhenHidden,
    this.now = DateTime.now,
  }) : recordWhenHidden =
           recordWhenHidden ?? !(Platform.isAndroid || Platform.isIOS);

  final Future<PerformanceMonitor> Function() openMonitor;
  final Future<ProcessHistoryArchive> Function()? openArchive;
  final bool recordWhenHidden;
  final DateTime Function() now;

  final frames = <ProcessHistoryFrame>[];
  final recent = <PerformanceSnapshot>[];
  bool failed = false;
  bool _started = false;
  bool _active = false;
  bool _disposed = false;
  bool _gap = true;
  int _session = 0;
  Timer? _timer;
  final _pending = <Future<void>>{};
  PerformanceMonitor? _idle;
  ProcessHistoryArchive? _archive;
  Future<void>? _restoring;

  void start() {
    if (_started || _disposed) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    _restoring = _openHistory();
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || _canRecord(state)) _resume();
  }

  Future<void> _openHistory() async {
    if (openArchive == null) return;
    try {
      final archive = await openArchive!();
      if (_disposed) return;
      final restored = await archive.restore(now());
      if (_disposed) return;
      _archive = archive;
      frames.addAll(restored);
      _trim(now());
      notifyListeners();
    } on Exception {
      // The live chart also works when the cache directory is unavailable.
    }
  }

  void _trim(DateTime time) {
    final oldest = time.subtract(historyRetention);
    frames.removeWhere((f) => f.time.isBefore(oldest) || f.time.isAfter(time));
    // Bound memory if two app instances recorded the same interval.
    if (frames.length > 451) frames.removeRange(0, frames.length - 451);
  }

  bool _canRecord(AppLifecycleState state) =>
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive ||
      (state == AppLifecycleState.hidden && recordWhenHidden);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_canRecord(state)) {
      if (!_active) _resume();
    } else if (_active) {
      _stop();
    }
  }

  void retry() {
    _stop();
    _resume();
    notifyListeners();
  }

  void _resume() {
    _active = true;
    _gap = true;
    failed = false;
    recent.clear();
    _runPoll(++_session);
  }

  void _stop() {
    _active = false;
    _session++;
    _timer?.cancel();
    _idle?.dispose();
    _idle = null;
  }

  void _runPoll(int session) {
    final poll = _poll(session);
    _pending.add(poll);
    unawaited(poll.whenComplete(() => _pending.remove(poll)));
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    // Let an active native call release the OS counters before desktop exit.
    _stop();
    await Future.wait(_pending.toList());
    return AppExitResponse.exit;
  }

  Future<void> _poll(int session) async {
    final watch = Stopwatch()..start();
    var monitor = _idle;
    _idle = null;
    try {
      await _restoring;
      if (session != _session) return;
      if (monitor != null && frames.isNotEmpty) {
        final sinceLast = now().difference(frames.last.time);
        if (sinceLast.isNegative || sinceLast > const Duration(seconds: 10)) {
          // A desktop may sleep without sending a Flutter lifecycle event.
          monitor.dispose();
          monitor = null;
          _gap = true;
        }
      }
      monitor ??= await openMonitor();
      if (session != _session) return;
      final sample = await monitor.sample();
      if (session != _session) return;
      final time = now();
      final interrupted =
          _gap ||
          (frames.isNotEmpty &&
              (time.isBefore(frames.last.time) ||
                  time.difference(frames.last.time) >
                      const Duration(seconds: 10)));
      _trim(time);
      if (interrupted) recent.clear();
      _gap = false;
      final frame = ProcessHistoryFrame(
        time: time,
        gapBefore: interrupted,
        processes: sample.processes,
        cpuPercent: sample.cpuPercent,
        busiestCorePercent: sample.busiestCorePercent,
        corePercents: sample.corePercents ?? const [],
        memoryPercent: sample.memoryPercent,
        gpus: sample.gpus,
        disks: sample.disks,
        receiveBytesPerSecond: sample.receiveBytesPerSecond,
        sendBytesPerSecond: sample.sendBytesPerSecond,
      );
      frames.add(frame);
      recent.add(sample);
      if (recent.length > 30) recent.removeAt(0);
      notifyListeners();
      try {
        await _archive?.append(frame);
      } on Exception {
        // A temporary cache write failure leaves the in-memory sample intact.
      }
      if (session != _session) return;
      _idle = monitor;
      monitor = null;
      final delay = const Duration(seconds: 2) - watch.elapsed;
      _timer = Timer(
        delay.isNegative ? const Duration(seconds: 2) : delay,
        () => _runPoll(session),
      );
    } catch (_) {
      if (session == _session) {
        failed = true;
        notifyListeners();
      }
    } finally {
      // A discarded in-flight call keeps its native handle until it completes.
      monitor?.dispose();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_started) WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }
}
