import 'dart:math' as math;
import 'dart:typed_data';

import '../../domain/models/joyai_config.dart';
import 'joyai_transport.dart';

/// Owns frame sequencing, pacing, and backpressure for one JoyAI session.
///
/// The official client refuses to send while
/// `sentFrames - backendAckedFrames >= MAX_BACKEND_PENDING_FRAMES`. We use the
/// server's `chunk_done.frames_in` as the acknowledgement, which is the count
/// the server has actually consumed. Frames above the limit are dropped, never
/// queued without bound.
class JoyAiFrameProcessor {
  final JoyAiTransport transport;
  final JoyAiConfig config;

  /// Injectable so pacing tests don't depend on wall-clock scheduling.
  final DateTime Function() _clock;

  int _nextSeq = 1;
  int _sent = 0;
  int _serverFramesIn = 0;
  int _dropped = 0;
  DateTime? _lastSentAt;
  String _sessionId = '';

  JoyAiFrameProcessor({
    required this.transport,
    required this.config,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  String get sessionId => _sessionId;
  int get sentFrames => _sent;
  int get droppedFrames => _dropped;
  int get inFlight => math.max(0, _sent - _serverFramesIn);

  void beginSession(String sessionId) {
    _sessionId = sessionId;
    _nextSeq = 1;
    _sent = 0;
    _serverFramesIn = 0;
    _dropped = 0;
    _lastSentAt = null;
  }

  /// Max age of a captured frame before it is dropped as stale (150 ms).
  static const maxFrameAgeMs = 150;

  /// True when pacing and the server's in-flight budget both allow a send.
  /// [captureMs] is the capture wall-clock (ms since epoch); frames older
  /// than [maxFrameAgeMs] are expired so the wire never carries stale video
  /// that would only add latency.
  bool canSend({int? captureMs}) {
    if (_sessionId.isEmpty) return false;
    if (captureMs != null) {
      final age = _clock().millisecondsSinceEpoch - captureMs;
      if (age > maxFrameAgeMs) return false;
    }
    if (inFlight >= config.maxInFlightFrames) return false;
    final last = _lastSentAt;
    if (last == null) return true;
    final interval = Duration(microseconds: (1000000 / config.fps).round());
    return _clock().difference(last) >= interval;
  }

  /// Sends `frame_meta` + JPEG bytes. Returns false when the frame was dropped
  /// by pacing/backpressure.
  bool submit(Uint8List jpeg, {required int captureMs}) {
    if (!canSend(captureMs: captureMs)) {
      _dropped++;
      return false;
    }
    final seq = _nextSeq++;
    _lastSentAt = _clock();
    transport.sendJson({
      'type': 'frame_meta',
      'session_id': _sessionId,
      'seq': seq,
      't_capture_ms': captureMs,
    });
    transport.sendBinary(jpeg);
    _sent++;
    return true;
  }

  /// Called for every inbound `chunk_done`. `frames_in` is cumulative.
  void onChunkDone(Map<String, dynamic> message) {
    final framesIn = message['frames_in'];
    if (framesIn is num) {
      _serverFramesIn = math.max(_serverFramesIn, framesIn.toInt());
    }
  }

  /// Acknowledgements and pings use the client's received-frame count.
  void sendAck(int receivedFrames) {
    if (_sessionId.isEmpty) return;
    transport.sendJson({
      'type': 'ack',
      'session_id': _sessionId,
      'recv': receivedFrames,
    });
  }

  void sendPing({required int receivedFrames, required int roundTripMs}) {
    if (_sessionId.isEmpty) return;
    transport.sendJson({
      'type': 'ping',
      'session_id': _sessionId,
      't': DateTime.now().millisecondsSinceEpoch,
      'recv': receivedFrames,
      'rtt': roundTripMs,
    });
  }

  Map<String, dynamic> startPayload({
    required String prompt,
    String? referenceImageDataUrl,
    required String inputCodec,
    required String outputCodec,
  }) {
    final payload = <String, dynamic>{
      'type': 'start',
      'session_id': _sessionId,
      'prompt': prompt,
      'width': config.width,
      'height': config.height,
      'use_pe': config.promptEnhancement,
      'detection_mode': config.detectionMode,
      'seed': 42,
      'kv_reset_frames': 0,
      'output_quality': config.outputQuality,
      'fps': config.fps,
      'output_codec': outputCodec,
      'input_codec': inputCodec,
      'freeze_kv_on_static': false,
      'profile_timings': false,
    };
    if (referenceImageDataUrl != null && referenceImageDataUrl.isNotEmpty) {
      payload['ref_image'] = referenceImageDataUrl;
    }
    return payload;
  }

  void reset() {
    _sessionId = '';
    _nextSeq = 1;
    _sent = 0;
    _serverFramesIn = 0;
    _dropped = 0;
    _lastSentAt = null;
  }
}
