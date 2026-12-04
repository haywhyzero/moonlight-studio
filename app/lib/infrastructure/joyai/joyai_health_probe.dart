import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../domain/models/joyai_config.dart';
import '../../domain/models/joyai_state.dart';
import 'joyai_transport.dart';

/// Tests a configured JoyAI server without starting a video session.
///
/// Two independent checks:
///  1. `GET /health` — proves the HTTP service and model runtime are up.
///  2. WebSocket handshake on `/ws` — proves the streaming endpoint accepts
///     upgrades (the official server has no auth; a reverse proxy may add it).
class JoyAiConnectionProbe {
  final JoyAiTransport Function() transportFactory;

  JoyAiConnectionProbe({
    JoyAiTransport Function()? transportFactory,
  }) : transportFactory = transportFactory ?? WebSocketJoyAiTransport.new;

  Future<JoyAiHealthResult> test(JoyAiConfig config) async {
    if (!config.isConfigured) {
      return JoyAiHealthResult.failure(
        'No JoyAI server configured.',
        detail: 'This build has no built-in cloud service origin.',
      );
    }
    final blocking = config.blockingProblems;
    if (blocking.isNotEmpty) {
      return JoyAiHealthResult.failure(blocking.first);
    }

    final health = await _checkHealth(config);
    if (!health.reachable) return health;
    if (!health.ready) return health;

    final ws = await _checkWebSocket(config);
    if (!ws.reachable) {
      return JoyAiHealthResult(
        reachable: true,
        ready: false,
        summary: ws.summary,
        detail: ws.detail,
        statusCode: health.statusCode,
        device: health.device,
      );
    }
    return JoyAiHealthResult(
      reachable: true,
      ready: true,
      summary: 'Server ready${health.device == null ? '' : ' on ${health.device}'}. '
          'WebSocket endpoint accepted the connection.',
      detail: health.detail,
      statusCode: health.statusCode,
      device: health.device,
    );
  }

  Future<JoyAiHealthResult> _checkHealth(JoyAiConfig config) async {
    final uri = config.healthUri;
    if (uri == null) {
      return JoyAiHealthResult.failure(
        'The built-in service origin is not a valid URL.',
      );
    }
    final client = HttpClient()
      ..connectionTimeout = config.connectTimeout
      ..idleTimeout = const Duration(seconds: 5);
    try {
      final request = await client.getUrl(uri).timeout(config.connectTimeout);
      if (config.authToken.trim().isNotEmpty) {
        request.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer ${config.authToken.trim()}',
        );
      }
      final response = await request.close().timeout(config.connectTimeout);
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(config.connectTimeout);
      Map<String, dynamic>? json;
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map) json = decoded.cast<String, dynamic>();
      } catch (_) {
        // Some proxies return HTML; only a 2xx can still be considered
        // reachable, but the payload cannot be verified.
      }
      final code = json?['code']?.toString();
      final detail = json?['detail']?.toString();
      if (response.statusCode == 401 ||
          response.statusCode == 402 ||
          response.statusCode == 403) {
        return JoyAiHealthResult(
          reachable: true,
          ready: false,
          summary: _credentialMessage(code, response.statusCode),
          detail: detail ?? 'The cloud gateway rejected this device\'s '
              'activation credential.',
          statusCode: response.statusCode,
        );
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return JoyAiHealthResult(
          reachable: true,
          ready: false,
          summary: 'GET /health returned HTTP ${response.statusCode}.',
          detail: detail ?? _truncate(body),
          statusCode: response.statusCode,
        );
      }
      if (json == null) {
        return JoyAiHealthResult(
          reachable: true,
          ready: true,
          summary:
              'Endpoint responded, but /health was not JSON. Verify this is a '
              'JoyAI-Video-Edit server.',
          detail: _truncate(body),
          statusCode: response.statusCode,
        );
      }
      final ok = json['ok'] == true;
      final loaded = json['runtime_loaded'] == true;
      final runtimeError = json['error'];
      final device = json['device']?.toString();
      if (!ok || !loaded) {
        return JoyAiHealthResult(
          reachable: true,
          ready: false,
          summary: 'Server is reachable but the model runtime is not ready.',
          detail: runtimeError?.toString() ??
              'runtime_loaded=$loaded. The server may still be loading weights.',
          statusCode: response.statusCode,
          device: device,
        );
      }
      return JoyAiHealthResult(
        reachable: true,
        ready: true,
        summary: 'Health check passed${device == null ? '' : ' ($device)'}.',
        detail: 'runtime_loaded=true',
        statusCode: response.statusCode,
        device: device,
      );
    } on TimeoutException {
      return JoyAiHealthResult.failure(
        'Timed out after ${config.connectTimeout.inSeconds}s talking to '
        '${uri.host}:${uri.port}.',
      );
    } on HandshakeException {
      return JoyAiHealthResult.failure(
        'TLS certificate verification failed for ${uri.host}.',
      );
    } on SocketException catch (error) {
      return JoyAiHealthResult.failure(
        'Could not reach ${uri.host}:${uri.port}.',
        detail: error.osError?.message ?? error.message,
      );
    } catch (error) {
      return JoyAiHealthResult.failure(
        'Health check failed.',
        detail: error.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<JoyAiHealthResult> _checkWebSocket(JoyAiConfig config) async {
    final uri = config.websocketUri;
    if (uri == null) {
      return JoyAiHealthResult.failure('The WebSocket endpoint is not valid.');
    }
    final transport = transportFactory();
    try {
      await transport.connect(
        uri,
        timeout: config.connectTimeout,
        authToken: config.authToken,
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));
      return const JoyAiHealthResult(
        reachable: true,
        ready: true,
        summary: 'WebSocket handshake passed.',
      );
    } on TimeoutException {
      return JoyAiHealthResult.failure(
        'WebSocket handshake timed out for ${uri.host}:${uri.port}.',
      );
    } catch (error) {
      return JoyAiHealthResult.failure(
        'WebSocket handshake failed.',
        detail: error.toString(),
      );
    } finally {
      await transport.close();
    }
  }

  static String _credentialMessage(String? code, int statusCode) {
    switch (code) {
      case 'cloud_not_included':
        return 'This plan does not include cloud GPU minutes.';
      case 'cloud_exhausted':
        return 'Cloud GPU minutes are exhausted for this billing period.';
      case 'revoked':
        return 'This subscription has been revoked.';
      case 'expired':
        return 'This subscription has expired.';
      case 'device_mismatch':
        return 'This activation belongs to a different device.';
      case 'missing_token':
      case 'invalid_token':
        return 'This device is not activated. Activate Moonlight in Account, '
            'then test again.';
    }
    return 'The cloud gateway rejected the request (HTTP $statusCode).';
  }

  static String _truncate(String text) {
    final trimmed = text.trim();
    if (trimmed.length <= 300) return trimmed;
    return '${trimmed.substring(0, 300)}…';
  }
}
