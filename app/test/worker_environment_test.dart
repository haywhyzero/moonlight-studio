import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/domain/models/engine_config.dart';
import 'package:moonlight_studio/infrastructure/process/worker_environment.dart';

void main() {
  test('auto provider sends no environment override', () {
    expect(onnxWorkerEnvironment(const EngineConfig()), isEmpty);
  });

  test('an explicit provider becomes MOONLIGHT_ORT_PROVIDER', () {
    final environment = onnxWorkerEnvironment(
      const EngineConfig({'onnxProvider': 'cpu'}),
    );

    expect(environment['MOONLIGHT_ORT_PROVIDER'], 'cpu');
  });

  test('per-model policies are JSON-encoded for the worker', () {
    final environment = onnxWorkerEnvironment(
      const EngineConfig({
        'onnxModelProviders': {
          'spade_generator': 'cpu',
          'det_10g': 'dml',
        },
      }),
    );

    expect(
      jsonDecode(environment['MOONLIGHT_ORT_MODEL_PROVIDERS']!),
      {'spade_generator': 'cpu', 'det_10g': 'dml'},
    );
  });

  test('thread count is only sent when positive', () {
    expect(
      onnxWorkerEnvironment(const EngineConfig({'onnxThreads': 0}))[
          'MOONLIGHT_ORT_INTRA_OP_THREADS'],
      isNull,
    );
    expect(
      onnxWorkerEnvironment(const EngineConfig({'onnxThreads': 2}))[
          'MOONLIGHT_ORT_INTRA_OP_THREADS'],
      '2',
    );
  });
}
