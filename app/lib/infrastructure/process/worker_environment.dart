import 'dart:convert';

import '../../domain/models/engine_config.dart';

/// Environment overrides that select the ONNX Runtime provider policy for a
/// Python worker. The keys and values mirror `python/common/onnx_session.py`.
///
/// Settings read from [config] (all optional):
/// * `onnxProvider` — `auto` (default), `dml`, or `cpu`.
/// * `onnxModelProviders` — `Map<String, String>` of model file/stem to
///   `auto`/`dml`/`cpu`, e.g. `{'spade_generator': 'cpu'}`.
/// * `onnxThreads` — positive int for intra-op threads; omitted uses the
///   runtime default.
Map<String, String> onnxWorkerEnvironment(EngineConfig config) {
  final environment = <String, String>{};

  final provider = config.getOr<String>('onnxProvider', 'auto');
  if (provider != 'auto') {
    environment['MOONLIGHT_ORT_PROVIDER'] = provider;
  }

  final modelProviders = config.get<Map>('onnxModelProviders');
  if (modelProviders != null && modelProviders.isNotEmpty) {
    environment['MOONLIGHT_ORT_MODEL_PROVIDERS'] = jsonEncode(modelProviders);
  }

  final threads = config.get<int>('onnxThreads');
  if (threads != null && threads > 0) {
    environment['MOONLIGHT_ORT_INTRA_OP_THREADS'] = '$threads';
  }

  return environment;
}
