import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../../core/logging/session_log.dart';
import '../../../domain/interfaces/avatar_engine.dart';
import '../../../domain/models/audio_frame.dart';
import '../../../domain/models/avatar.dart';
import '../../../domain/models/engine_capabilities.dart';
import '../../../domain/models/engine_config.dart';
import '../../../domain/models/joyai_config.dart';
import '../../../domain/models/joyai_state.dart';
import '../../../domain/models/motion_data.dart';
import '../../../domain/models/video_frame.dart';
import '../../../infrastructure/joyai/joyai_frame_codec.dart';
import '../../../infrastructure/joyai/joyai_frame_processor.dart';
import '../../../infrastructure/joyai/joyai_h264_codec.dart';
import '../../../infrastructure/joyai/joyai_transport.dart';

/// JoyAI-Video-Edit 1.1 as a cloud transformation engine.
///
/// The official protocol is a single WebSocket at `/ws`:
///   queue_position -> session_granted -> start(JSON) -> started
///   -> [frame_meta(JSON) + JPEG bytes] -> [output_frame(JSON) + JPEG bytes]
///   -> chunk_done (with frames_in for backpressure) -> ack/ping
///
/// Frames are sent directly from this engine to the cloud server. They never
/// pass through Supabase or a request/response API.
///
/// Failure isolation: a socket error only changes this engine's state and
/// keeps returning the last transformed frame (or the raw camera frame while
/// waiting). It never throws into StudioSession's per-frame path, so local
/// audio and the rest of the UI keep running.
class JoyAiAvatarEngine implements AvatarEngine {
  JoyAiAvatarEngine({
    JoyAiTransport Function()? transportFactory,
    bool mirror = false,
  })  : _transportFactory = transportFactory ?? WebSocketJoyAiTransport.new,
        _mirrorMode = mirror;

  static const String engineId = 'joyai_cloud';

  /// Instant Mirror (StreamDiffusionV2): the same wire protocol on the
  /// same endpoint; the server runs one engine at a time.
  static const String mirrorEngineId = 'instant_mirror';

  final bool _mirrorMode;

  final JoyAiTransport Function() _transportFactory;
  final StreamController<JoyAiStatus> _statusController =
      StreamController<JoyAiStatus>.broadcast();

  JoyAiConfig? _config;
  JoyAiTransport? _transport;
  JoyAiFrameProcessor? _processor;
  StreamSubscription<JoyAiIncoming>? _incoming;

  JoyAiStatus _status = JoyAiStatus.initial;
  Timer? _pingTimer;
  Timer? _reconnectTimer;
  Timer? _startTimeoutTimer;
  Completer<void>? _startCompleter;

  String _prompt = '';
  Uint8List? _referenceBytes;
  String _referenceMime = 'image/png';
  VideoFrame? _lastOutput;
  Map<String, dynamic>? _pendingOutputMeta;

  bool _started = false;
  bool _startSent = false;
  bool _stopping = false;
  bool _disposed = false;
  bool _encodeInFlight = false;
  bool _decodeInFlight = false;
  int _receivedFrames = 0;
  int _serverDropped = 0;
  int _reconnectAttempt = 0;
  int _generation = 0;
  bool _mock = false;
  int _chunkDoneCount = 0;
  int _binaryWithoutMeta = 0;
  final Set<String> _loggedSessionMismatch = <String>{};

  /// Codecs negotiated in `started` (what the server actually echoes
  /// back); they drive the encode/decode paths below.
  String _inputCodec = 'mjpeg';
  String _outputCodec = 'mjpeg';

  /// True when the server reports the Instant Mirror engine (started).
  bool _mirror = false;
  int _sessionWidth = 0;
  int _sessionHeight = 0;
  JoyAiH264Encoder? _h264Encoder;
  JoyAiH264Decoder? _h264Decoder;
  bool _h264WaitKey = false;
  Future<void> _h264DecodeChain = Future<void>.value();

  /// Adaptive output quality (server maps the value to its CRF).
  int _qualityCeiling = 0;
  int _qualityValue = 0;
  DateTime? _qualityChangedAt;
  int _lastSeenServerDropped = 0;

  /// Throttled drop-reason logging (<=1 line/sec).
  DateTime? _lastDropLogAt;
  int _dropsSinceLog = 0;

  /// Last face-gate reason. Must stick: server sends waiting_face/
  /// no_person then chunk_done ack; chunk_done publish used to erase
  /// hint in ms. Cleared on accepted/output.
  String? _gateMessage;

  @override
  String get id => _mirrorMode ? mirrorEngineId : engineId;

  @override
  String get name =>
      _mirrorMode ? 'Instant Mirror' : 'JoyAI-Video-Edit 1.1 (Cloud)';

  @override
  AvatarEngineCapabilities get capabilities => AvatarEngineCapabilities(
        supportsGpu: true,
        supportsCpu: false,
        supportsMotionTransfer: false,
        supportsIdentitySwap: false,
        supportsAudioDrivenLipSync: false,
        supportsRealtime: true,
        motionInput: MotionInput.none,
        recommendedWidth: _mirrorMode ? 832 : 840,
        recommendedHeight: 480,
        recommendedFps: _mirrorMode ? 16 : 24,
        minimumMemoryMb: 0,
      );

  JoyAiStatus get status => _status;
  Stream<JoyAiStatus> get statusChanges => _statusController.stream;
  JoyAiConfig? get config => _config;
  bool get isMock => _mock;

  @override
  Future<void> initialize(EngineConfig config) async {
    _config = JoyAiConfig.fromEngineSettings(config.values);
    _prompt = config.getOr<String>('prompt', '');
    _mock = _config!.mockMode;
    if (_mirrorMode) {
      // Force the mirror contract regardless of what the settings map says.
      _config = _config!.copyWith(
        useMirror: true,
        detectionMode: 'off',
        promptEnhancement: false,
        width: 832,
        height: 480,
        maxInFlightFrames: 12,
      );
    }
    _mirror = _mirrorMode;
    _referenceBytes = null;
    _referenceMime = 'image/png';
    _lastOutput = null;
    _pendingOutputMeta = null;
    _receivedFrames = 0;
    _serverDropped = 0;
    _reconnectAttempt = 0;
    _started = false;
    _startSent = false;
    _stopping = false;
    _disposed = false;
    _processor = null;

    if (_mock) {
      _setStatus(const JoyAiStatus(
        state: JoyAiState.mock,
        message:
            'Mock mode: handshake and UI states only. No frames are sent and '
            'no inference is performed.',
      ));
    } else if (!_config!.isConfigured) {
      _setStatus(const JoyAiStatus(
        state: JoyAiState.unconfigured,
        message:
            'No JoyAI server configured. Add the endpoint in Settings → Cloud '
            'to enable cloud transformation.',
      ));
    } else {
      _setStatus(JoyAiStatus(
        state: JoyAiState.idle,
        message: 'Ready to connect to ${_config!.baseUri?.host ?? 'server'}.',
      ));
    }
  }

  @override
  Future<AvatarPreparationResult> prepareAvatar(AvatarSource source) async {
    if (_mirrorMode) {
      // Instant Mirror ignores ref_image entirely; no identity conditioning.
      _referenceBytes = null;
      return AvatarPreparationResult(success: true, engineId: id);
    }
    final path = source.imagePath;
    if (path.isEmpty) {
      _referenceBytes = null;
      return AvatarPreparationResult(success: true, engineId: id);
    }
    final file = File(path);
    if (!await file.exists()) {
      return AvatarPreparationResult(
        success: false,
        engineId: id,
        errorMessage: 'Reference image not found: $path',
      );
    }
    try {
      final length = await file.length();
      if (length > 25 * 1024 * 1024) {
        return AvatarPreparationResult(
          success: false,
          engineId: id,
          errorMessage: 'Reference image is larger than 25 MB.',
        );
      }
      final bytes = await file.readAsBytes();
      if (img.decodeImage(bytes) == null) {
        return AvatarPreparationResult(
          success: false,
          engineId: id,
          errorMessage: 'The selected reference file is not a supported image '
              '(PNG/JPEG/WebP).',
        );
      }
      _referenceBytes = bytes;
      _referenceMime = _mimeFor(path);
      return AvatarPreparationResult(
        success: true,
        engineId: id,
        cacheData: {'referenceBytes': bytes.length, 'mime': _referenceMime},
      );
    } catch (error) {
      return AvatarPreparationResult(
        success: false,
        engineId: id,
        errorMessage: 'Could not read the reference image: $error',
      );
    }
  }

  @override
  Future<void> start() async {
    _stopping = false;
    _disposed = false;
    _generation++;
    _started = false;
    _startSent = false;
    _lastOutput = null;
    _pendingOutputMeta = null;
    _receivedFrames = 0;
    _serverDropped = 0;
    _reconnectAttempt = 0;

    final config = _config;
    if (config == null) {
      throw StateError('JoyAI engine was not initialized.');
    }

    if (config.mockMode) {
      _mock = true;
      _setStatus(const JoyAiStatus(
        state: JoyAiState.mock,
        message:
            'Mock mode active: the studio is running the local preview only. '
            'No frames are transmitted and no cloud inference occurs.',
      ));
      return;
    }

    if (!config.isConfigured) {
      _setStatus(const JoyAiStatus(
        state: JoyAiState.unconfigured,
        message: 'No JoyAI server configured.',
      ));
      throw StateError(
        'JoyAI is not configured in this build: no service origin. Switch to '
        'a local engine.',
      );
    }

    final blocking = config.blockingProblems;
    if (blocking.isNotEmpty) {
      _setStatus(JoyAiStatus(
        state: JoyAiState.error,
        message: blocking.first,
      ));
      throw StateError('JoyAI configuration problem: ${blocking.first}');
    }

    if (_prompt.trim().isEmpty) {
      throw StateError('Enter a transformation prompt before starting JoyAI.');
    }

    try {
      await _connectAndStart();
    } catch (error) {
      await _closeTransport();
      _setStatus(JoyAiStatus(
        state: JoyAiState.error,
        message: _safe(error),
        detail: 'Check the endpoint, TLS certificate, and access token.',
      ));
      rethrow;
    }

    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      final processor = _processor;
      if (processor == null || !_started) return;
      processor.sendPing(
        receivedFrames: _receivedFrames,
        roundTripMs: _status.roundTripMs ?? 0,
      );
    });
  }

  Future<void> _connectAndStart() async {
    final config = _config!;
    final uri = config.websocketUri;
    if (uri == null) {
      throw StateError('The JoyAI WebSocket endpoint is not valid.');
    }

    await _closeTransport();

    final transport = _transportFactory();
    _transport = transport;
    _incoming = transport.incoming.listen(
      _onIncoming,
      onError: (Object error) => _handleClosed(_safe(error)),
    );
    final processor = JoyAiFrameProcessor(transport: transport, config: config);
    _processor = processor;

    _publish(
      JoyAiState.connecting,
      'Connecting to ${uri.host}:${uri.port}${uri.path}…',
    );

    await transport.connect(
      uri,
      timeout: config.connectTimeout,
      authToken: config.authToken,
    );

    final sessionId = DateTime.now().microsecondsSinceEpoch.toString();
    processor.beginSession(sessionId);
    _loggedSessionMismatch.clear();
    _chunkDoneCount = 0;
    _binaryWithoutMeta = 0;
    _log('connecting session=$sessionId uri=$uri '
        'timeout=${config.connectTimeout.inSeconds}s');
    _startSent = false;
    final completer = Completer<void>();
    _startCompleter = completer;
    _startTimeoutTimer?.cancel();
    _startTimeoutTimer = Timer(const Duration(seconds: 90), () {
      if (!completer.isCompleted) {
        completer.completeError(
          TimeoutException(
            'JoyAI did not acknowledge the session start within 90 seconds.',
          ),
        );
      }
    });

    await completer.future;
  }

  void _onIncoming(JoyAiIncoming event) {
    if (_stopping) return;
    switch (event) {
      case JoyAiText(:final data):
        _handleText(data);
      case JoyAiBinary(:final bytes):
        unawaited(_handleBinary(bytes));
      case JoyAiClosed(:final reason):
        _handleClosed(reason ?? 'The cloud connection closed.');
    }
  }

  void _handleText(Map<String, dynamic> message) {
    final type = message['type'];
    final sessionId = message['session_id'];
    final isGateHint = type == 'waiting_face' || type == 'no_person';
    if (!isGateHint && sessionId != null && _processor != null) {
      final expected = _processor!.sessionId;
      if (sessionId.toString() != expected) {
        if (type is String && _loggedSessionMismatch.add(type)) {
          _log('ignoring $type: session_id=$sessionId expected=$expected');
        }
        return;
      }
    }

    switch (type) {
      case 'queue_position':
        final ahead = message['ahead'] ?? message['position'] ?? 0;
        _log('queue_position ahead=$ahead');
        _publish(
          JoyAiState.connecting,
          'Queued for the cloud GPU (${ahead ?? 0} ahead)…',
        );
      case 'session_granted':
        _log('session_granted');
        _sendStart();
      case 'started':
        _onStarted(message);
      case 'chunk_start':
        _publish(
          JoyAiState.processing,
          _gateMessage ??
              (_status.message.isEmpty
                  ? 'Cloud is processing frames…'
                  : _status.message),
        );
      case 'chunk_done':
        _processor?.onChunkDone(message);
        _processor?.sendAck(_receivedFrames);
        _chunkDoneCount++;
        if (_chunkDoneCount == 1 || _chunkDoneCount % 20 == 0) {
          _log('chunk_done frames_in=${message['frames_in']} '
              'frames_out=${message['frames_out']} '
              'next_chunk_needs=${message['next_chunk_needs']} '
              'sent=${_processor?.sentFrames ?? 0} '
              'received=$_receivedFrames');
        }
        _publish(
          JoyAiState.processing,
          _gateMessage ?? 'Cloud is processing frames…',
        );
      case 'output_frame':
        _pendingOutputMeta = message;
      case 'accepted':
        _log('accepted');
        _gateMessage = null;
        _publish(JoyAiState.processing, 'Cloud accepted the stream.');
      case 'waiting_face':
        // The mirror has no face gate and no prompt enhancement.
        if (_mirror) return;
        final reason = message['reason']?.toString() ?? 'no_face';
        _log('gate waiting_face reason=$reason '
            'sent=${_processor?.sentFrames ?? 0} received=$_receivedFrames');
        _gateMessage = _gateHint(reason);
        _publish(JoyAiState.processing, _gateMessage!);
      case 'no_person':
        // The mirror has no face gate and no prompt enhancement.
        if (_mirror) return;
        final reason = message['reason']?.toString() ?? 'no_person';
        _log(
            'gate no_person reason=$reason sent=${_processor?.sentFrames ?? 0} '
            'received=$_receivedFrames');
        _gateMessage = _gateHint(reason);
        _publish(JoyAiState.processing, _gateMessage!);
      case 'pe_running':
        // The mirror has no face gate and no prompt enhancement.
        if (_mirror) return;
        _publish(
          JoyAiState.processing,
          'Enhancing the prompt on the server…',
        );
      case 'prompt_enhanced':
        // The mirror never runs prompt enhancement.
        if (_mirror) return;
        _publish(
          JoyAiState.processing,
          'Server prompt enhancement applied.',
        );
      case 'session_reset':
        _log('session_reset reason=${message['reason']}');
        _publish(
          JoyAiState.processing,
          'Cloud session reset (${message['reason'] ?? 'scene change'}).',
        );
      case 'flow_drop':
        _serverDropped =
            (message['dropped_total'] as num?)?.toInt() ?? (_serverDropped + 1);
        _log('flow_drop dropped_total=$_serverDropped');
        if (_h264Decoder != null) {
          // The server resets its encoder after a drop: the next
          // frame is a keyframe; pre-keyframe packets are discarded
          // silently (they are not app-side decode errors).
          _h264WaitKey = true;
          final decoder = _h264Decoder!;
          _h264DecodeChain = _h264DecodeChain.then((_) => decoder.reset());
        }
        _publish(JoyAiState.processing, 'Cloud is dropping frames to keep up.');
      case 'pong':
        final t = message['t'];
        if (t is num) {
          final rtt = DateTime.now().millisecondsSinceEpoch - t.toInt();
          _status = _status.copyWith(roundTripMs: rtt.clamp(0, 120000));
          _statusController.add(_status);
          _adaptQuality(rtt.clamp(0, 120000));
        }
      case 'session_timeout':
        _log('session_timeout message=${message['message']} '
            'sent=${_processor?.sentFrames ?? 0} received=$_receivedFrames '
            'dropped=${(_processor?.droppedFrames ?? 0) + _serverDropped}');
        _streamingStopped();
        _scheduleReconnect(_safe(
          message['message']?.toString() ??
              'The server released the session after idling.',
        ));
      case 'recording_finalized':
        break;
      case 'error':
        final text =
            _safe(message['message']?.toString() ?? 'Unknown cloud error.');
        _log('server error: $text');
        _streamingStopped();
        final completer = _startCompleter;
        if (completer != null && !completer.isCompleted) {
          completer.completeError(StateError('JoyAI: $text'));
        }
        _setStatus(JoyAiStatus(
          state: JoyAiState.error,
          message: 'JoyAI: $text',
        ));
        _scheduleReconnect('JoyAI: $text');
      default:
        _log('unhandled message: $type');
    }
  }

  void _sendStart() {
    if (_startSent) return;
    final processor = _processor;
    final transport = _transport;
    if (processor == null || transport == null) return;
    _startSent = true;
    final codec = _requestedCodec();
    final useMirror = _config?.useMirror ?? false;
    final payload = processor.startPayload(
      prompt: _prompt,
      // The mirror ignores ref_image; the prompt is the style control.
      referenceImageDataUrl: useMirror ? null : _referenceDataUrl,
      inputCodec: codec,
      outputCodec: codec,
    );
    _log('start -> ${payload['width']}x${payload['height']} '
        '@${payload['fps']}fps detection=${payload['detection_mode']} '
        'engine=${useMirror ? 'streamdiffusionv2' : 'joyai'} '
        'ref=${_referenceBytes != null && !useMirror ? '${_referenceBytes!.length}B' : 'none'} '
        'prompt="$_prompt"');
    transport.sendJson(payload);
    _publish(
      JoyAiState.connecting,
      'Session granted. Loading the streaming pipeline…',
    );
  }

  void _onStarted(Map<String, dynamic> message) {
    _started = true;
    _reconnectAttempt = 0;
    _startTimeoutTimer?.cancel();
    final width = (message['width'] as num?)?.toInt();
    final height = (message['height'] as num?)?.toInt();
    final mock = message['mock'] == true || _mock;
    // The mirror announces itself here; same transport and protocol.
    _mirror =
        message['mirror'] == true || message['engine'] == 'streamdiffusionv2';
    _log('started ${width ?? _config?.width}x${height ?? _config?.height} '
        'detection=${message['detection_mode'] ?? _config?.detectionMode} '
        'input=${message['input_codec']} output=${message['output_codec']} '
        'fpc=${message['frames_per_next_chunk']} mirror=$_mirror mock=$mock');
    _sessionWidth = width ?? _config?.width ?? 0;
    _sessionHeight = height ?? _config?.height ?? 0;
    _inputCodec = message['input_codec']?.toString() ?? 'mjpeg';
    _outputCodec = message['output_codec']?.toString() ?? 'mjpeg';
    _qualityCeiling = _config?.outputQuality ?? 50;
    _qualityValue = _qualityCeiling;
    _qualityChangedAt = DateTime.now();
    _lastSeenServerDropped = _serverDropped;
    if (!mock) unawaited(_setupH264());
    _status = _status.copyWith(
      sessionWidth: width,
      sessionHeight: height,
    );
    _publish(
      mock ? JoyAiState.mock : JoyAiState.processing,
      mock
          ? 'Mock session started. No frames are sent and no inference runs.'
          : _mirror
              ? 'Instant Mirror session started: '
                  '${width ?? _config!.width}×${height ?? _config!.height} '
                  '@ ${_config!.fps} fps in, ~15-18 fps out.'
              : 'Cloud session started: ${width ?? _config!.width}×'
                  '${height ?? _config!.height} @ ${_config!.fps} fps.',
    );
    if (!mock && _mirrorMode != _mirror) {
      // The pod runs one engine at a time: name what is really running.
      final running = _mirror ? 'Instant Mirror (streamdiffusionv2)' : 'JoyAI';
      final selected = _mirrorMode ? 'Instant Mirror' : 'JoyAI';
      _log('engine mismatch: selected=$selected server=$running');
      _publish(
        JoyAiState.processing,
        'This server is currently running $running; ask the operator to '
        'switch it to $selected. The session continues on $running.',
      );
    }
    final completer = _startCompleter;
    if (completer != null && !completer.isCompleted) completer.complete();
  }

  Future<void> _handleBinary(Uint8List bytes) async {
    if (_stopping) return;
    final meta = _pendingOutputMeta;
    if (meta == null) {
      _binaryWithoutMeta++;
      _serverDropped++;
      if (_binaryWithoutMeta == 1 || _binaryWithoutMeta % 50 == 0) {
        _log('binary frame without output_frame meta '
            '(#$_binaryWithoutMeta, ${bytes.length} bytes)');
      }
      return;
    }
    _pendingOutputMeta = null;
    if (_outputCodec == 'h264') {
      final decoder = _h264Decoder;
      if (decoder == null) {
        // Negotiated h264 but the local pipeline failed to start.
        _serverDropped++;
        return;
      }
      final key = meta['key'] == true;
      if (_h264WaitKey && !key) return; // Pre-keyframe: discard.
      if (_h264WaitKey) {
        _h264WaitKey = false;
        _log('h264 downlink resynced on keyframe');
      }
      final generation = _generation;
      // P-frames depend on all prior packets: never drop while
      // decoding, feed every packet in order through one chain.
      _h264DecodeChain = _h264DecodeChain.then((_) async {
        if (_disposed || _stopping || generation != _generation) {
          return;
        }
        try {
          final frame = await decoder.decodePacket(bytes);
          if (frame == null) return;
          _renderOutput(frame, meta);
        } catch (error) {
          SessionLog.write('joyai', 'h264 decode failed: $error');
          _serverDropped++;
        }
      });
      return;
    }
    if (_decodeInFlight) {
      _serverDropped++;
      return;
    }
    _decodeInFlight = true;
    final generation = _generation;
    try {
      final frame = await JoyAiFrameCodec.decodeJpeg(
        bytes,
        timestamp: DateTime.now(),
      );
      if (_disposed || _stopping || generation != _generation) return;
      _renderOutput(frame, meta);
    } catch (error) {
      SessionLog.write('joyai', 'output decode failed: $error');
      _serverDropped++;
    } finally {
      _decodeInFlight = false;
    }
  }

  void _handleClosed(String reason) {
    if (_stopping || _disposed) return;
    _log('closed: $reason sent=${_processor?.sentFrames ?? 0} '
        'received=$_receivedFrames');
    _streamingStopped();
    _scheduleReconnect(_safe(reason));
  }

  void _streamingStopped() {
    _started = false;
    _startTimeoutTimer?.cancel();
    final completer = _startCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(
        StateError('The cloud connection closed before the session started.'),
      );
    }
  }

  void _scheduleReconnect(String reason) {
    final config = _config;
    if (_disposed || _stopping || config == null) return;
    _pingTimer?.cancel();
    if (config.mockMode) {
      _setStatus(JoyAiStatus(
        state: JoyAiState.mock,
        message: reason,
      ));
      return;
    }
    if (!config.autoReconnect) {
      _setStatus(JoyAiStatus(
        state: JoyAiState.disconnected,
        message: reason,
      ));
      return;
    }
    if (_reconnectAttempt >= config.maxReconnectAttempts) {
      _setStatus(JoyAiStatus(
        state: JoyAiState.error,
        message: '$reason Reconnection attempts exhausted '
            '(${config.maxReconnectAttempts}).',
      ));
      return;
    }
    _reconnectAttempt++;
    final delay = Duration(
      milliseconds: (config.reconnectDelay.inMilliseconds * _reconnectAttempt)
          .clamp(500, 30000),
    );
    _log('reconnect $_reconnectAttempt/${config.maxReconnectAttempts} '
        'in ${delay.inSeconds}s: $reason');
    _setStatus(JoyAiStatus(
      state: JoyAiState.connecting,
      message: '$reason Reconnecting $_reconnectAttempt/'
          '${config.maxReconnectAttempts} in ${delay.inSeconds}s…',
      reconnectAttempt: _reconnectAttempt,
      sentFrames: _processor?.sentFrames ?? 0,
      receivedFrames: _receivedFrames,
      droppedFrames: (_processor?.droppedFrames ?? 0) + _serverDropped,
    ));
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () async {
      if (_disposed || _stopping) return;
      try {
        await _connectAndStart();
        _pingTimer?.cancel();
        _pingTimer = Timer.periodic(const Duration(seconds: 5), (_) {
          _processor?.sendPing(
            receivedFrames: _receivedFrames,
            roundTripMs: _status.roundTripMs ?? 0,
          );
        });
      } catch (error) {
        _handleClosed(_safe(error));
      }
    });
  }

  @override
  Future<VideoFrame> process(
    VideoFrame sourceFrame,
    MotionData motion,
    AudioFrame? audio,
  ) async {
    final fallback = _lastOutput ?? sourceFrame;
    final config = _config;
    if (config == null || _mock) return fallback;
    if (!_started || _stopping || _disposed) return fallback;
    final processor = _processor;
    final transport = _transport;
    if (processor == null || transport == null) return fallback;
    final blocked = processor.blockedReason(
      captureMs: sourceFrame.timestamp.millisecondsSinceEpoch,
    );
    if (blocked != null) {
      _logDrop(blocked.name, processor);
      return fallback;
    }
    if (_encodeInFlight) {
      _logDrop('encode_busy', processor);
      return fallback;
    }

    _encodeInFlight = true;
    try {
      final encT0 = DateTime.now();
      final encoder = _inputCodec == 'h264' ? _h264Encoder : null;
      final Uint8List payload;
      if (encoder != null) {
        final bgra = await JoyAiH264Codec.prepareFrame(
          sourceFrame,
          targetWidth: _sessionWidth,
          targetHeight: _sessionHeight,
        );
        final au = await encoder.encodeFrame(bgra);
        if (au == null) {
          SessionLog.write(
            'joyai',
            'h264 uplink encode returned no access unit',
          );
          return fallback;
        }
        payload = au;
      } else {
        payload = await JoyAiFrameCodec.encodeJpeg(
          sourceFrame,
          targetWidth: config.width,
          targetHeight: config.height,
          quality: 50,
        );
      }
      final encMs = DateTime.now().difference(encT0).inMilliseconds;
      if (encoder != null ? encMs > 15 : encMs >= 100) {
        SessionLog.write(
          'joyai',
          'encode_ms=$encMs codec=$_inputCodec '
              'frame=${sourceFrame.width}x${sourceFrame.height}',
        );
      }
      if (_stopping || _disposed) return fallback;
      // Encode may have taken >150 ms on a slow uplink/CPU: drop stale.
      final blockedAfter = processor.blockedReason(
        captureMs: sourceFrame.timestamp.millisecondsSinceEpoch,
      );
      if (blockedAfter != null) {
        _logDrop('${blockedAfter.name}_post_encode', processor);
        return fallback;
      }
      processor.submit(
        payload,
        captureMs: sourceFrame.timestamp.millisecondsSinceEpoch,
      );
    } catch (error) {
      SessionLog.write('joyai', 'input encode failed: $error');
    } finally {
      _encodeInFlight = false;
    }
    return _lastOutput ?? sourceFrame;
  }

  /// Codec to request in `start`. H.264 when enabled and this machine
  /// has FFmpeg; the server may still downgrade, so the session is
  /// always driven by the codecs echoed in `started`.
  String _requestedCodec() {
    final config = _config;
    if (config != null && !config.useH264) return 'mjpeg';
    return JoyAiH264Codec.isSupported ? 'h264' : 'mjpeg';
  }

  /// Spawns the per-session H.264 encoder/decoder for the negotiated
  /// codecs. A local failure falls back to MJPEG (the server re-sniffs
  /// the uplink from the first binary frame).
  Future<void> _setupH264() async {
    final generation = _generation;
    await _teardownH264();
    if (_disposed || _stopping || generation != _generation) return;
    if (_inputCodec == 'h264') {
      try {
        final encoder = JoyAiH264Encoder(
          width: _sessionWidth,
          height: _sessionHeight,
          fps: _config?.fps ?? 15,
        );
        await encoder.start();
        _h264Encoder = encoder;
        _log('h264 uplink encoder ready $_sessionWidth x $_sessionHeight '
            '@${_config?.fps ?? 15}fps');
      } catch (error) {
        _h264Encoder = null;
        _inputCodec = 'mjpeg';
        _log('h264 uplink unavailable, falling back to mjpeg: $error');
      }
    }
    if (_outputCodec == 'h264') {
      try {
        final decoder = JoyAiH264Decoder(
          width: _sessionWidth,
          height: _sessionHeight,
        );
        await decoder.start();
        _h264Decoder = decoder;
        _h264WaitKey = true;
        _log('h264 downlink decoder ready, waiting for keyframe');
      } catch (error) {
        _h264Decoder = null;
        _outputCodec = 'mjpeg';
        _log('h264 downlink unavailable, falling back to mjpeg: $error');
      }
    }
  }

  Future<void> _teardownH264() async {
    final encoder = _h264Encoder;
    final decoder = _h264Decoder;
    _h264Encoder = null;
    _h264Decoder = null;
    _h264WaitKey = true;
    // Codec fields stay: every `started` re-reads them and the branches
    // below no-op while the codec objects are null.
    await encoder?.close();
    await decoder?.close();
  }

  /// Applies one decoded frame to the session state; shared by the
  /// JPEG and H.264 downlink paths.
  void _renderOutput(VideoFrame frame, Map<String, dynamic> meta) {
    _lastOutput = frame;
    _gateMessage = null;
    _receivedFrames++;
    final capture = meta['t_capture_ms'];
    final latency = capture is num
        ? DateTime.now().millisecondsSinceEpoch - capture.toInt()
        : null;
    _status = _status.copyWith(
      lastOutputAt: DateTime.now(),
      latencyMs: latency?.clamp(0, 120000),
    );
    _publish(
      _mock ? JoyAiState.mock : JoyAiState.processing,
      _mock
          ? 'Mock mode: preview is local; no cloud frames were produced.'
          : 'Cloud frames are flowing.',
    );
    if (_receivedFrames % 4 == 0) {
      _processor?.sendAck(_receivedFrames);
    }
  }

  /// Adaptive output quality: step down 10 points (floor 20) when RTT
  /// is high or server-side drops climb; recover toward the user's
  /// configured ceiling after 12 s of stability.
  void _adaptQuality(int rttMs) {
    final transport = _transport;
    final processor = _processor;
    if (transport == null || processor == null || _mock) return;
    if (_qualityCeiling <= 0) return;
    final now = DateTime.now();
    final changedAt = _qualityChangedAt ?? now;
    final droppedIncrease = _serverDropped > _lastSeenServerDropped;
    _lastSeenServerDropped = _serverDropped;
    final settled = now.difference(changedAt);
    var target = _qualityValue.clamp(20, _qualityCeiling);
    if ((rttMs > 250 || droppedIncrease) &&
        settled > const Duration(seconds: 2)) {
      target = (target - 10).clamp(20, _qualityCeiling);
    } else if (rttMs <= 150 &&
        !droppedIncrease &&
        target < _qualityCeiling &&
        settled > const Duration(seconds: 12)) {
      target = (target + 10).clamp(20, _qualityCeiling);
    }
    if (target == _qualityValue) return;
    _qualityValue = target;
    _qualityChangedAt = now;
    transport.sendJson({
      'type': 'set_output_quality',
      'session_id': processor.sessionId,
      'value': target,
    });
    _log('set_output_quality $target (rtt=${rttMs}ms, '
        'ceiling=$_qualityCeiling)');
  }

  String? get _referenceDataUrl {
    final bytes = _referenceBytes;
    if (bytes == null || bytes.isEmpty) return null;
    return 'data:$_referenceMime;base64,${base64Encode(bytes)}';
  }

  @override
  Future<void> stop() async {
    if (_stopping) return;
    _stopping = true;
    _generation++;
    _pingTimer?.cancel();
    _pingTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _startTimeoutTimer?.cancel();
    _startTimeoutTimer = null;

    final processor = _processor;
    final transport = _transport;
    if (transport != null &&
        processor != null &&
        processor.sessionId.isNotEmpty) {
      try {
        transport.sendJson({
          'type': 'stop',
          'session_id': processor.sessionId,
        });
      } catch (_) {}
    }
    _publish(
      JoyAiState.stopping,
      'Stopping the cloud session…',
    );
    await _closeTransport();
    _started = false;
    _lastOutput = null;
    _pendingOutputMeta = null;
    _setStatus(JoyAiStatus(
      state: _mock ? JoyAiState.mock : JoyAiState.disconnected,
      message: _mock ? 'Mock session stopped.' : 'Cloud session stopped.',
    ));
    _stopping = false;
  }

  Future<void> _closeTransport() async {
    _startTimeoutTimer?.cancel();
    _startTimeoutTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final incoming = _incoming;
    _incoming = null;
    await incoming?.cancel();
    final transport = _transport;
    _transport = null;
    try {
      await transport?.close();
    } catch (_) {}
    await _teardownH264();
    _processor?.reset();
    _processor = null;
    final completer = _startCompleter;
    _startCompleter = null;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(
        StateError('The cloud session was closed before it started.'),
      );
    }
  }

  @override
  Future<void> dispose() async {
    await stop();
    _disposed = true;
    await _statusController.close();
  }

  void _setStatus(JoyAiStatus status) {
    _status = status;
    if (!_statusController.isClosed) _statusController.add(status);
  }

  void _publish(JoyAiState state, String message, {String? detail}) {
    if (_disposed) return;
    final processor = _processor;
    _status = _status.copyWith(
      state: state,
      message: message,
      detail: detail,
      sentFrames: processor?.sentFrames ?? _status.sentFrames,
      receivedFrames: _receivedFrames,
      droppedFrames: (processor?.droppedFrames ?? 0) + _serverDropped,
      queueDepth: processor?.inFlight ?? 0,
      reconnectAttempt: _reconnectAttempt,
    );
    if (!_statusController.isClosed) _statusController.add(_status);
  }

  /// Cloud-session diagnostics. The status stream is user-facing and drops
  /// detail; the session log keeps the exact server events, gate reasons, and
  /// close codes needed to tell an upstream problem from a transport problem.

  /// Human-readable face-gate hint for a server reason code.
  String _gateHint(String reason) {
    switch (reason) {
      case 'no_face':
      case 'face_unavailable':
        return 'No face detected \u2014 look at the camera.';
      case 'too_close':
        return 'Too close \u2014 move back a little.';
      case 'off_center':
        return 'Centre your face in frame.';
      case 'settling':
        return 'Hold still… centring your face.';
      case 'no_person':
        return 'No person detected. Step back into frame.';
      case 'full_body_needed':
        return 'Show your upper body in frame.';
      case 'full_body_unavailable':
        return 'Waiting for a centred face.';
      default:
        return 'Waiting for a centred face ($reason).';
    }
  }

  /// Records a dropped frame with reason; <=1 summary line/sec.
  void _logDrop(String reason, JoyAiFrameProcessor processor) {
    _dropsSinceLog++;
    final now = DateTime.now();
    final last = _lastDropLogAt;
    if (last != null && now.difference(last) < const Duration(seconds: 1)) {
      return;
    }
    _lastDropLogAt = now;
    final since = _dropsSinceLog;
    _dropsSinceLog = 0;
    _log(
      'frame dropped reason=$reason (+${since - 1} more since last log) '
      'sent=${processor.sentFrames} dropped=${processor.droppedFrames} '
      'inFlight=${processor.inFlight} lastAge=${processor.lastFrameAgeMs}ms',
    );
  }

  void _log(String message) => SessionLog.write('joyai', message);

  static String _mimeFor(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
      return 'image/jpeg';
    }
    if (lower.endsWith('.webp')) return 'image/webp';
    return 'image/png';
  }

  static String _safe(Object error) {
    final text = error.toString();
    // Never leak an Authorization header or token even if an exception wraps
    // request details.
    return text.replaceAll(
        RegExp(r'Bearer\s+[A-Za-z0-9._~+/=-]+'), 'Bearer ***');
  }
}
