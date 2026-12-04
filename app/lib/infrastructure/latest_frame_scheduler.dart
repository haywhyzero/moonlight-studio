import 'dart:async';
import 'dart:collection';

/// Serializes expensive frame processing while retaining only the freshest
/// frame received during an in-flight operation.
class LatestFrameScheduler<T> {
  LatestFrameScheduler({
    required this.process,
    required this.onError,
    required this.onDrop,
  });

  final Future<void> Function(T frame) process;
  final void Function(Object error, StackTrace stackTrace) onError;
  final void Function() onDrop;

  final Queue<T> _pendingFrames = Queue<T>();
  bool _busy = false;
  bool _closed = false;
  int _droppedFrames = 0;
  Future<void>? _activeDrain;

  int get droppedFrames => _droppedFrames;

  void add(T frame) {
    if (_closed) return;
    if (_busy) {
      if (_pendingFrames.isNotEmpty) {
        _pendingFrames.removeFirst();
        _droppedFrames++;
        onDrop();
      }
      _pendingFrames.addLast(frame);
      return;
    }

    _busy = true;
    _activeDrain = _drain(frame);
    unawaited(_activeDrain);
  }

  Future<void> _drain(T firstFrame) async {
    var frame = firstFrame;
    try {
      while (!_closed) {
        try {
          await process(frame);
        } catch (error, stackTrace) {
          onError(error, stackTrace);
        }

        if (_pendingFrames.isEmpty) break;
        frame = _pendingFrames.removeFirst();
      }
    } finally {
      _busy = false;
      _activeDrain = null;
    }
  }

  Future<void> close() async {
    _closed = true;
    _pendingFrames.clear();
    await _activeDrain;
  }
}
