import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/logging/session_log.dart';
import '../../domain/models/joyai_config.dart';
import 'joyai_transport.dart';

/// Why [JoyAiFrameProcessor.canSend] refused a frame. Logged (summarized)
/// so a `frames_in=0` session is diagnosable from the session log alone:
/// the server only sees silence, never the app-side reason.
enum DropReason {
  /// No session begun yet (`beginSession` not called / already reset).
  noSession,

  /// Frame older than [JoyAiFrameProcessor.maxFrameAgeMs] at decision time.
  stale,

  /// In-flight window full (`sent - serverFramesIn >= maxInFlightFrames`).
  backpressure,

  /// Pacing interval since the previous send has not elapsed.
  pacing,
}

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

  /// Per-reason drop counters + last seen frame age, for diagnostics.
  final Map<DropReason, int> _dropCounts = {for (final r in DropReason.values) r: 0};
  int _lastFrameAgeMs = -1;
  Timer? _dropLogTimer;

  JoyAiFrameProcessor({
    required this.transport,
    required this.config,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  String get sessionId => _sessionId;
  int get sentFrames => _sent;
  int get droppedFrames => _dropped;
  int get inFlight => math.max(0, _sent - _serverFramesIn);

  /// Snapshot of per-reason drop counts (diagnostics/tests).
  Map<DropReason, int> get dropCounts => Map.unmodifiable(_dropCounts);

  /// Age (ms) of the most recently evaluated frame, or -1 if none.
  int get lastFrameAgeMs => _lastFrameAgeMs;

  void beginSession(String sessionId) {
    _sessionId = sessionId;
    _nextSeq = 1;
    _sent = 0;
    _serverFramesIn = 0;
    _dropped = 0;
    _lastSentAt = null;
    for (final r in DropReason.values) {
      _dropCounts[r] = 0;
    }
    _lastFrameAgeMs = -1;
    _dropLogTimer?.cancel();
    _dropLogTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_dropped > 0) {
        SessionLog.write(
          'joyai',
          'frame drops: sent=$_sent dropped=$_dropped '
          'inFlight=$inFlight serverIn=$_serverFramesIn '
          'lastAge=${_lastFrameAgeMs}ms '
          'reasons=${_dropCounts.entries.map((e) => '${e.key.name}=${e.value}').join(' ')}',
        );
      }
    });
  }

  void _recordDrop(DropReason reason) {
    _dropped++;
    _dropCounts[reason] = (_dropCounts[reason] ?? 0) + 1;
  }

  /// Max age of a captured frame before it is dropped as stale (500 ms).
  ///
  /// History: at 150 ms every frame was dropped on a loaded machine —
  /// capture → motion tracking → avatar process already exceeds 150 ms
  /// before the send decision, and minutes of `frames_in=0` followed.
  /// 300 ms still dropped most frames because the ONNX motion tracker
  /// (Python IPC) adds 200–400 ms; 500 ms lets frames through while still
  /// shedding truly stale video (>½ second old).
  static const maxFrameAgeMs = 500;

  /// Why a send would be refused right now, or null if it may proceed.
  /// [captureMs] is the capture wall-clock (ms since epoch).
  DropReason? blockedReason({int? captureMs}) {
    if (_sessionId.isEmpty) return DropReason.noSession;
    if (captureMs != null) {
      final age = _clock().millisecondsSinceEpoch - captureMs;
      _lastFrameAgeMs = age;
      if (age > maxFrameAgeMs) return DropReason.stale;
    }
    if (inFlight >= config.maxInFlightFrames) {
      return DropReason.backpressure;
    }
    final last = _lastSentAt;
    if (last == null) return null;
    final interval = Duration(microseconds: (1000000 / config.fps).round());
    return _clock().difference(last) >= interval ? null : DropReason.pacing;
  }

  /// True when pacing, staleness, and the in-flight budget allow a send.
  bool canSend({int? captureMs}) => blockedReason(captureMs: captureMs) == null;

  /// Sends `frame_meta` + JPEG bytes. Returns false when the frame was dropped
  /// by pacing/backpressure.
  bool submit(Uint8List jpeg, {required int captureMs}) {
    final blocked = blockedReason(captureMs: captureMs);
    if (blocked != null) {
      _recordDrop(blocked);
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
      'use_pe': config.useMirror ? false : config.promptEnhancement,
      'detection_mode': config.useMirror ? 'off' : config.detectionMode,
      'seed': 42,
      'kv_reset_frames': 0,
      'output_quality': config.outputQuality,
      'fps': config.fps,
      'output_codec': outputCodec,
      'input_codec': inputCodec,
      'freeze_kv_on_static': false,
      'profile_timings': false,
    };
    // The mirror ignores ref_image; never send identity conditioning.
    if (!config.useMirror &&
        referenceImageDataUrl != null &&
        referenceImageDataUrl.isNotEmpty) {
      payload['ref_image'] = referenceImageDataUrl;
    }
    return payload;
  }

  void reset() {
    _dropLogTimer?.cancel();
    _dropLogTimer = null;
    _sessionId = '';
    _nextSeq = 1;
    _sent = 0;
    _serverFramesIn = 0;
    _dropped = 0;
    _lastSentAt = null;
    for (final r in DropReason.values) {
      _dropCounts[r] = 0;
    }
    _lastFrameAgeMs = -1;
  }
}
