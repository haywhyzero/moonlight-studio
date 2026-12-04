import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/app/settings/app_settings.dart';
import 'package:moonlight_studio/domain/models/joyai_config.dart';

void main() {
  group('JoyAiConfig URIs', () {
    test('no server means no URIs and no blocking problems', () {
      const config = JoyAiConfig();
      expect(config.isConfigured, isFalse);
      expect(config.baseUri, isNull);
      expect(config.websocketUri, isNull);
      expect(config.healthUri, isNull);
      expect(config.validate(), isEmpty);
      expect(config.blockingProblems, isEmpty);
    });

    test('a bare host is treated as https and websocket-upgraded', () {
      const config = JoyAiConfig(serverUrl: 'gpu.example.test:8443');
      expect(config.baseUri.toString(), 'https://gpu.example.test:8443');
      expect(config.websocketUri.toString(), 'wss://gpu.example.test:8443/ws');
      expect(
          config.healthUri.toString(), 'https://gpu.example.test:8443/health');
    });

    test('an https path prefix is preserved for ws and health', () {
      const config = JoyAiConfig(
        serverUrl: 'https://example.test/joyai',
        wsPath: 'stream',
      );
      expect(config.websocketUri.toString(), 'wss://example.test/joyai/stream');
      expect(config.healthUri.toString(), 'https://example.test/joyai/health');
    });

    test('explicit ws/wss endpoints keep their own path', () {
      const config = JoyAiConfig(serverUrl: 'ws://127.0.0.1:8080/ws');
      expect(config.websocketUri.toString(), 'ws://127.0.0.1:8080/ws');
      expect(config.healthUri.toString(), 'http://127.0.0.1:8080/health');
    });

    test('a full stream URL pasted into wsPath keeps only its path', () {
      const config = JoyAiConfig(
        serverUrl: 'https://example.test',
        wsPath: 'wss://example.test/ws',
      );
      expect(config.websocketUri.toString(), 'wss://example.test/ws');
      expect(config.healthUri.toString(), 'https://example.test/health');
    });
  });

  group('JoyAiConfig validation', () {
    test('flags an invalid scheme as blocking', () {
      const config = JoyAiConfig(serverUrl: 'ftp://example.test');
      expect(config.blockingProblems, isNotEmpty);
      expect(
          config.blockingProblems.single, contains('http, https, ws, or wss'));
    });

    test('surfaces unencrypted endpoints without blocking LAN testing', () {
      const config = JoyAiConfig(serverUrl: 'http://192.168.1.10:8080');
      expect(config.validate().any((p) => p.contains('not encrypted')), isTrue);
      expect(config.blockingProblems, isEmpty);
    });

    test('rejects impossible streaming parameters', () {
      const config = JoyAiConfig(
        serverUrl: 'https://example.test',
        fps: 0,
        outputQuality: 300,
        maxInFlightFrames: 100,
        detectionMode: 'sometimes',
      );
      final problems = config.blockingProblems.join('\n');
      expect(problems, contains('Frame rate'));
      expect(problems, contains('Output quality'));
      expect(problems, contains('In-flight'));
      expect(problems, contains('Detection mode'));
    });

    test('dimension alignment is a warning, not a blocker', () {
      const config = JoyAiConfig(
        serverUrl: 'https://example.test',
        width: 841,
        height: 481,
      );
      expect(
          config.validate().any((p) => p.contains('multiples of 8')), isTrue);
      expect(config.blockingProblems, isEmpty);
    });
  });

  test('CloudSettings round-trips into an equivalent engine config', () {
    const cloud = CloudSettings(
      serverUrl: 'wss://example.test/ws',
      authToken: 'token',
      connectTimeoutSeconds: 9,
      maxReconnectAttempts: 3,
      reconnectDelaySeconds: 4,
      width: 640,
      height: 360,
      fps: 15,
      outputQuality: 90,
      detectionMode: 'off',
      maxInFlightFrames: 4,
      mockMode: true,
    );
    final config = JoyAiConfig.fromCloudSettings(cloud);

    expect(config.serverUrl, 'wss://example.test/ws');
    expect(config.connectTimeout, const Duration(seconds: 9));
    expect(config.reconnectDelay, const Duration(seconds: 4));
    expect(config.fps, 15);
    expect(config.outputQuality, 90);
    expect(config.detectionMode, 'off');
    expect(config.mockMode, isTrue);

    final roundTripped =
        JoyAiConfig.fromEngineSettings(config.toEngineSettings());
    expect(roundTripped.websocketUri, config.websocketUri);
    expect(roundTripped.maxInFlightFrames, 4);
    expect(roundTripped.authToken, 'token');
  });
}
