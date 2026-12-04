import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'license_models.dart';

/// HTTP failure returned by the license service or the network.
class LicenseApiException implements Exception {
  final String message;
  final String? code;
  final int? statusCode;

  const LicenseApiException(this.message, {this.code, this.statusCode});

  @override
  String toString() => message;
}

/// Small JSON client for the activation, refresh, and usage endpoints.
///
/// Uses `dart:io` directly so the desktop app does not need another package.
/// The service base URL is configurable in Settings → Account → Advanced.
class LicenseApi {
  final String baseUrl;
  final Duration timeout;

  LicenseApi(String baseUrl, {this.timeout = const Duration(seconds: 15)})
      : baseUrl = _normalize(baseUrl);

  static String _normalize(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return 'http://127.0.0.1:8787';
    return trimmed.endsWith('/')
        ? trimmed.substring(0, trimmed.length - 1)
        : trimmed;
  }

  Future<Map<String, dynamic>> health() => _send('GET', '/api/v1/health');

  Future<LicenseActivation> activate({
    required String code,
    required String deviceId,
    required String deviceName,
  }) async {
    final body = await _send('POST', '/api/v1/activate', {
      'code': code,
      'deviceId': deviceId,
      'deviceName': deviceName,
    });
    try {
      return LicenseActivation.fromJson(body);
    } on FormatException catch (error) {
      throw LicenseApiException(error.message);
    }
  }

  Future<LicenseActivation> refresh({
    required String token,
    required String deviceId,
  }) async {
    final body = await _send('POST', '/api/v1/refresh', {
      'token': token,
      'deviceId': deviceId,
    });
    try {
      return LicenseActivation.fromJson(body);
    } on FormatException catch (error) {
      throw LicenseApiException(error.message);
    }
  }

  Future<UsageSnapshot> recordUsage({
    required String token,
    required String deviceId,
    required String eventId,
    required int seconds,
  }) async {
    final body = await _send('POST', '/api/v1/usage', {
      'token': token,
      'deviceId': deviceId,
      'eventId': eventId,
      'seconds': seconds,
    });
    if (body['usage'] is Map) {
      return UsageSnapshot.fromJson(
        (body['usage'] as Map).cast<String, dynamic>(),
      );
    }
    // Some deployments return the usage object at the top level.
    return UsageSnapshot.fromJson(body);
  }

  /// Frees this device's slot on the subscription.
  Future<void> deactivate({
    required String token,
    required String deviceId,
  }) async {
    await _send('POST', '/api/v1/deactivate', {
      'token': token,
      'deviceId': deviceId,
    });
  }

  Future<Map<String, dynamic>> _send(
    String method,
    String path, [
    Map<String, dynamic>? payload,
  ]) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await client
          .openUrl(method, Uri.parse('$baseUrl$path'))
          .timeout(timeout);
      request.headers.contentType = ContentType.json;
      request.headers.set('Accept', 'application/json');
      if (payload != null) request.write(jsonEncode(payload));
      final response = await request.close().timeout(timeout);
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);
      Map<String, dynamic> body = const {};
      if (text.trim().isNotEmpty) {
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          body = decoded.cast<String, dynamic>();
        }
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final detail = body['detail'];
        throw LicenseApiException(
          detail is String && detail.isNotEmpty
              ? detail
              : 'The license service returned ${response.statusCode}.',
          code: body['code'] is String ? body['code'] as String : null,
          statusCode: response.statusCode,
        );
      }
      return body;
    } on LicenseApiException {
      rethrow;
    } on SocketException catch (error) {
      throw LicenseApiException(
        'Could not reach the activation server at $baseUrl. '
        'Check your connection and try again.',
        code: 'network',
        statusCode: error.osError?.errorCode,
      );
    } on TimeoutException {
      throw LicenseApiException(
        'The activation server at $baseUrl did not respond in time.',
        code: 'timeout',
      );
    } on HandshakeException {
      throw const LicenseApiException(
        'The activation server certificate could not be verified.',
        code: 'tls',
      );
    } on FormatException {
      throw const LicenseApiException(
        'The activation server returned an unreadable response.',
        code: 'bad_response',
      );
    } finally {
      client.close(force: true);
    }
  }
}
