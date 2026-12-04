import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/domain/models/engine_config.dart';
import 'package:moonlight_studio/infrastructure/process/worker_manager.dart';

void main() {
  test('parses worker lifecycle lines without matching incidental text', () {
    expect(
      WorkerStateParser.fromStdout(
        'LOADING_MODEL weights',
        WorkerState.starting,
      ),
      WorkerState.loadingModel,
    );
    expect(
      WorkerStateParser.fromStdout('READY', WorkerState.loadingModel),
      WorkerState.ready,
    );
    expect(
      WorkerStateParser.fromStdout('NOT_READY', WorkerState.loadingModel),
      isNull,
    );
  });

  test('does not revive terminal worker states from later stdout', () {
    expect(
      WorkerStateParser.fromStdout(
        'DEGRADED model missing',
        WorkerState.starting,
      ),
      WorkerState.degraded,
    );
    for (final terminalState in [
      WorkerState.degraded,
      WorkerState.error,
      WorkerState.stopped,
    ]) {
      expect(
        WorkerStateParser.fromStdout('READY', terminalState),
        isNull,
      );
      expect(
        WorkerStateParser.fromStdout('PROCESSING', terminalState),
        isNull,
      );
    }
  });

  test('reports fatal worker errors from stderr', () {
    expect(
        WorkerStateParser.fromStderr('FATAL model failed'), WorkerState.error);
    expect(
      WorkerStateParser.fromStderr('Traceback (most recent call last)'),
      WorkerState.error,
    );
    expect(WorkerStateParser.fromStderr('normal log line'), isNull);
  });
}
