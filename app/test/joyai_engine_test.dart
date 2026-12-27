import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonlight_studio/domain/models/joyai_config.dart';
import 'package:moonlight_studio/domain/models/joyai_state.dart';
import 'package:moonlight_studio/domain/models/engine_config.dart';
import 'package:moonlight_studio/domain/models/motion_data.dart';
import 'package:moonlight_studio/domain/models/video_frame.dart';
import 'package:moonlight_studio/engines/avatar/joyai/joyai_avatar_engine.dart';
import 'package:moonlight_studio/infrastructure/joyai/joyai_frame_processor.dart';
import 'package:moonlight_studio/infrastructure/joyai/joyai_transport.dart';

class FakeTransport implements JoyAiTransport {
  final _controller = StreamController<JoyAiIncoming>.broadcast();
  final List<Map<String, dynamic>> jsonMessages = [];
  final List<Uint8List> binaryMessages = [];
  bool closed = false;

  @override
  Stream<JoyAiIncoming> get incoming => _controller.stream;

  @override
  Future<void> connect(
    Uri uri, {
    Duration timeout = const Duration(seconds: 15),
    String? authToken,
  }) async {}

  @override
  void sendJson(Map<String, dynamic> message) => jsonMessages.add(message);

  @override
  void sendBinary(Uint8List bytes) => binaryMessages.add(bytes);

  @override
  Future<void> close() async {
    closed = true;
    await _controller.close();
  }

  void emitText(Map<String, dynamic> message) =>
      _controller.add(JoyAiText(message));

  void emitClosed(String reason) => _controller.add(JoyAiClosed(reason));
}

VideoFrame _frame() => VideoFrame(
      bytes: Uint8List(16),
      width: 2,
      height: 2,
      format: VideoPixelFormat.bgra8888,
      timestamp: DateTime.utc(2026, 1, 1),
    );

final _noMotion = MotionData.empty(DateTime.utc(2026, 1, 1));

void main() {
  group('JoyAiFrameProcessor', () {
    test('paces frames, enforces in-flight backpressure, and pairs metadata',
        () {
      final transport = FakeTransport();
      var now = DateTime.utc(2026, 1, 1);
      const config = JoyAiConfig(
        serverUrl: 'https://example.test',
        fps: 60,
        maxInFlightFrames: 2,
      );
      final processor = JoyAiFrameProcessor(
        transport: transport,
        config: config,
        clock: () => now,
      )..beginSession('session-1');

      expect(
          processor.submit(Uint8List(4), captureMs: now.millisecondsSinceEpoch),
          isTrue);

      // 60 fps means a 16.7 ms interval; 5 ms later the frame is dropped.
      now = now.add(const Duration(milliseconds: 5));
      expect(
          processor.submit(Uint8List(4), captureMs: now.millisecondsSinceEpoch),
          isFalse);
      expect(processor.droppedFrames, 1);

      now = now.add(const Duration(milliseconds: 20));
      expect(
          processor.submit(Uint8List(4), captureMs: now.millisecondsSinceEpoch),
          isTrue);
      expect(processor.inFlight, 2);
      expect(processor.canSend(), isFalse);
      expect(
          processor.submit(Uint8List(4), captureMs: now.millisecondsSinceEpoch),
          isFalse);

      // The server consumed both frames.
      processor.onChunkDone({'frames_in': 2});
      expect(processor.inFlight, 0);

      now = now.add(const Duration(milliseconds: 20));
      expect(
          processor.submit(Uint8List(4), captureMs: now.millisecondsSinceEpoch),
          isTrue);

      final sentFrames = transport.jsonMessages
          .where((message) => message['type'] == 'frame_meta')
          .toList();
      expect(sentFrames, hasLength(3));
      expect(sentFrames.first['session_id'], 'session-1');
      expect(sentFrames.first['seq'], 1);
      expect(sentFrames.last['seq'], 3);
      expect(transport.binaryMessages, hasLength(3));

      // Metadata always precedes its binary payload.
      expect(transport.jsonMessages.first['type'], 'frame_meta');
      expect(transport.jsonMessages[1], isA<Map<String, dynamic>>());
    });

    test('drops frames older than maxFrameAgeMs', () {
      final transport = FakeTransport();
      final now = DateTime.utc(2026, 1, 1);
      final processor = JoyAiFrameProcessor(
          transport: transport,
          config: const JoyAiConfig(serverUrl: 'https://example.test'),
          clock: () => now)
        ..beginSession('s');
      expect(
          processor.submit(Uint8List(4),
              captureMs: now.millisecondsSinceEpoch -
                  JoyAiFrameProcessor.maxFrameAgeMs -
                  1),
          isFalse);
      expect(
          processor.submit(Uint8List(4),
              captureMs: now.millisecondsSinceEpoch - 10),
          isTrue);
    });

    test('start payload carries the exact official fields', () {
      final processor = JoyAiFrameProcessor(
        transport: FakeTransport(),
        config: const JoyAiConfig(
          serverUrl: 'https://example.test',
          width: 640,
          height: 360,
          fps: 15,
          outputQuality: 90,
          detectionMode: 'off',
          promptEnhancement: true,
          maxInFlightFrames: 4,
        ),
      )..beginSession('abc');

      final payload = processor.startPayload(
        prompt: 'paint it blue',
        referenceImageDataUrl: 'data:image/png;base64,AAAA',
        inputCodec: 'mjpeg',
        outputCodec: 'mjpeg',
      );

      expect(payload['type'], 'start');
      expect(payload['session_id'], 'abc');
      expect(payload['prompt'], 'paint it blue');
      expect(payload['width'], 640);
      expect(payload['height'], 360);
      expect(payload['fps'], 15);
      expect(payload['output_quality'], 90);
      expect(payload['detection_mode'], 'off');
      expect(payload['use_pe'], isTrue);
      expect(payload['input_codec'], 'mjpeg');
      expect(payload['output_codec'], 'mjpeg');
      expect(payload['ref_image'], 'data:image/png;base64,AAAA');
    });

    test('mirror config drops ref_image, detection, and prompt enhancement',
        () {
      final processor = JoyAiFrameProcessor(
        transport: FakeTransport(),
        config: const JoyAiConfig(
          serverUrl: 'https://example.test',
          detectionMode: 'near',
          promptEnhancement: true,
          useMirror: true,
        ),
      )..beginSession('abc');

      final payload = processor.startPayload(
        prompt: 'oil painting style',
        referenceImageDataUrl: 'data:image/png;base64,AAAA',
        inputCodec: 'mjpeg',
        outputCodec: 'mjpeg',
      );

      expect(payload['detection_mode'], 'off');
      expect(payload['use_pe'], isFalse);
      expect(payload.containsKey('ref_image'), isFalse);
    });
  });

  group('MockJoyAiTransport', () {
    test('reproduces the handshake and never emits video', () async {
      final transport = MockJoyAiTransport();
      final seen = <Map<String, dynamic>>[];
      final subscription = transport.incoming.listen((event) {
        if (event is JoyAiText) seen.add(event.data);
      });

      await transport.connect(Uri.parse('wss://example.test/ws'));
      await _waitUntil(() => seen.length >= 2);
      expect(seen.map((m) => m['type']),
          containsAllInOrder(['queue_position', 'session_granted']));

      transport.sendJson({
        'type': 'start',
        'session_id': 'mock',
        'width': 840,
        'height': 480,
        'detection_mode': 'near',
        'ref_image': 'data:image/png;base64,AAAA',
      });
      transport.sendBinary(Uint8List.fromList([1, 2, 3]));
      await _waitUntil(() => seen.any((m) => m['type'] == 'started'));

      final started = seen.firstWhere((m) => m['type'] == 'started');
      expect(started['mock'], isTrue);
      expect(started['ref_image'], isTrue);
      expect(started['output_codec'], 'mjpeg');

    transport.sendJson({
      'type': 'start',
      'session_id': 'mock2',
      'width': 840,
      'height': 480,
      'input_codec': 'h264',
      'output_codec': 'h264',
    });
    await _waitUntil(
      () => seen.where((m) => m['type'] == 'started').length >= 2,
    );
    final started2 =
      seen.lastWhere((m) => m['type'] == 'started');
    expect(started2['input_codec'], 'h264');
    expect(started2['output_codec'], 'h264');
      expect(seen.any((m) => m['type'] == 'output_frame'), isFalse);

      await transport.close();
      await subscription.cancel();
    });
  });

  group('JoyAiAvatarEngine', () {
    test('unconfigured is a normal state, not an error', () async {
      final engine = JoyAiAvatarEngine(transportFactory: FakeTransport.new);
      await engine.initialize(const EngineConfig());

      expect(engine.status.state, JoyAiState.unconfigured);
      expect(engine.status.message, contains('Settings'));
      await engine.dispose();
    });

    test('start fails clearly without a server and keeps returning frames',
        () async {
      final engine = JoyAiAvatarEngine(transportFactory: FakeTransport.new);
      await engine.initialize(
        const EngineConfig({'prompt': 'anything'}),
      );

      await expectLater(
        engine.start(),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('not configured'),
          ),
        ),
      );
      expect(engine.status.state, JoyAiState.unconfigured);

      final source = _frame();
      final output = await engine.process(source, _noMotion, null);
      expect(identical(output, source), isTrue);
      await engine.dispose();
    });

    test('mock mode never opens a socket', () async {
      var transportCreated = false;
      final engine = JoyAiAvatarEngine(
        transportFactory: () {
          transportCreated = true;
          return FakeTransport();
        },
      );
      await engine.initialize(
        const EngineConfig({
          'serverUrl': 'https://example.test',
          'mockMode': true,
          'prompt': 'anything',
        }),
      );

      await engine.start();
      expect(transportCreated, isFalse);
      expect(engine.status.state, JoyAiState.mock);
      expect(engine.status.message, contains('No frames'));

      final source = _frame();
      final output = await engine.process(source, _noMotion, null);
      expect(identical(output, source), isTrue);
      await engine.dispose();
    });

    test('mirror handshake: started.mirror wins resolution, gates stay quiet',
        () async {
      final transport = FakeTransport();
      final engine = JoyAiAvatarEngine(transportFactory: () => transport);
      await engine.initialize(
        const EngineConfig({
          'serverUrl': 'wss://example.test/ws',
          'prompt': 'oil painting',
          'useMirror': true,
          'useH264': false,
          'maxInFlightFrames': 12,
        }),
      );

      final done = engine.start();
      // The engine subscribes a tick after start(); retry session_granted
      // (without session_id, which skips the echo check) until it lands.
      for (var attempt = 0;
          transport.jsonMessages.isEmpty && attempt < 40;
          attempt++) {
        transport.emitText({'type': 'session_granted'});
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(transport.jsonMessages, isNotEmpty);
      final start = transport.jsonMessages.last;
      expect(start['type'], 'start');
      expect(start['detection_mode'], 'off');
      expect(start['use_pe'], isFalse);
      expect(start.containsKey('ref_image'), isFalse);
      final sessionId = start['session_id'];

      transport.emitText({
        'type': 'started',
        'session_id': sessionId,
        'mirror': true,
        'engine': 'streamdiffusionv2',
        'width': 832,
        'height': 480,
        'detection_mode': 'off',
        'input_codec': 'mjpeg',
        'output_codec': 'mjpeg',
        'frames_per_next_chunk': 4,
      });
      await done;

      expect(engine.status.sessionWidth, 832);
      expect(engine.status.sessionHeight, 480);
      expect(engine.status.message, contains('Instant Mirror'));

      // JoyAI-only gate/PE hints must not surface on a mirror session.
      transport.emitText({'type': 'waiting_face', 'session_id': sessionId});
      transport.emitText({'type': 'pe_running', 'session_id': sessionId});
      await pumpEventQueue();
      expect(engine.status.message, isNot(contains('face')));
      expect(engine.status.message, isNot(contains('Enhancing')));

      await engine.dispose();
    });
  });
}

/// Polls [condition] instead of sleeping for a fixed time, so timer-driven mock
/// transports are not asserted against a tight deadline under test load.
Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out after $timeout waiting for the mock transport.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
