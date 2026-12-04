import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/infrastructure/latest_frame_scheduler.dart';

void main() {
  test('processes the newest pending frame without building a queue', () async {
    final firstFrameGate = Completer<void>();
    final latestFrameProcessed = Completer<void>();
    final startedFrames = <int>[];
    var droppedCallbacks = 0;
    final scheduler = LatestFrameScheduler<int>(
      process: (frame) async {
        startedFrames.add(frame);
        if (frame == 1) await firstFrameGate.future;
        if (frame == 3) latestFrameProcessed.complete();
      },
      onError: (error, stackTrace) => fail('$error'),
      onDrop: () => droppedCallbacks++,
    );

    scheduler.add(1);
    scheduler.add(2);
    scheduler.add(3);

    expect(startedFrames, [1]);
    expect(scheduler.droppedFrames, 1);
    expect(droppedCallbacks, 1);

    firstFrameGate.complete();
    await latestFrameProcessed.future;

    expect(startedFrames, [1, 3]);
    await scheduler.close();
  });

  test('reports processing failures and continues with the newest frame',
      () async {
    final firstFrameGate = Completer<void>();
    final secondFrameProcessed = Completer<void>();
    final startedFrames = <int>[];
    final errors = <Object>[];
    var droppedCallbacks = 0;
    final scheduler = LatestFrameScheduler<int>(
      process: (frame) async {
        startedFrames.add(frame);
        if (frame == 1) {
          await firstFrameGate.future;
          throw StateError('frame failed');
        }
        if (frame == 2) secondFrameProcessed.complete();
      },
      onError: (error, stackTrace) => errors.add(error),
      onDrop: () => droppedCallbacks++,
    );

    scheduler.add(1);
    scheduler.add(2);
    firstFrameGate.complete();
    await secondFrameProcessed.future;

    expect(startedFrames, [1, 2]);
    expect(errors, hasLength(1));
    await scheduler.close();
  });
}
