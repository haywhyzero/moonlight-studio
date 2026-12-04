/// Explicit state machine for the cloud engine. These map 1:1 to the states
/// the Studio UI renders; no stringly-typed statuses leak into widgets.
enum JoyAiState {
  /// No endpoint configured. The app is fully usable in this state.
  unconfigured,

  /// Configured but not connected.
  idle,

  /// Reading config / preparing the reference image.
  initializing,

  /// Connected and session started; waiting for the first chunk.
  ready,

  /// WebSocket handshake, queue wait, or `start` acknowledgement in progress.
  connecting,

  /// Session started and frames are flowing.
  processing,

  /// Sending `stop` and releasing sockets.
  stopping,

  /// Socket closed cleanly.
  disconnected,

  /// Connection or protocol failure. Detail is user-safe (no token).
  error,

  /// Mock mode: UI/state testing only. No inference, no frames sent.
  mock,
}

extension JoyAiStateLabel on JoyAiState {
  String get label => switch (this) {
        JoyAiState.unconfigured => 'Not configured',
        JoyAiState.idle => 'Idle',
        JoyAiState.initializing => 'Initializing',
        JoyAiState.ready => 'Ready',
        JoyAiState.connecting => 'Connecting',
        JoyAiState.processing => 'Processing',
        JoyAiState.stopping => 'Stopping',
        JoyAiState.disconnected => 'Disconnected',
        JoyAiState.error => 'Error',
        JoyAiState.mock => 'Mock mode',
      };

  bool get isActive =>
      this == JoyAiState.ready ||
      this == JoyAiState.processing ||
      this == JoyAiState.connecting ||
      this == JoyAiState.initializing;
}

class JoyAiStatus {
  final JoyAiState state;
  final String message;
  final String? detail;
  final int queueDepth;
  final int sentFrames;
  final int receivedFrames;
  final int droppedFrames;
  final int reconnectAttempt;
  final DateTime? lastOutputAt;
  final int? sessionWidth;
  final int? sessionHeight;
  final int? roundTripMs;
  final int? latencyMs;

  const JoyAiStatus({
    required this.state,
    this.message = '',
    this.detail,
    this.queueDepth = 0,
    this.sentFrames = 0,
    this.receivedFrames = 0,
    this.droppedFrames = 0,
    this.reconnectAttempt = 0,
    this.lastOutputAt,
    this.sessionWidth,
    this.sessionHeight,
    this.roundTripMs,
    this.latencyMs,
  });

  static const initial = JoyAiStatus(
    state: JoyAiState.unconfigured,
    message: 'No JoyAI server configured.',
  );

  bool get isStreaming => state == JoyAiState.processing;
  bool get hasError => state == JoyAiState.error;

  JoyAiStatus copyWith({
    JoyAiState? state,
    String? message,
    String? detail,
    bool clearDetail = false,
    int? queueDepth,
    int? sentFrames,
    int? receivedFrames,
    int? droppedFrames,
    int? reconnectAttempt,
    DateTime? lastOutputAt,
    bool clearLastOutput = false,
    int? sessionWidth,
    int? sessionHeight,
    int? roundTripMs,
    bool clearRoundTrip = false,
    int? latencyMs,
    bool clearLatency = false,
  }) =>
      JoyAiStatus(
        state: state ?? this.state,
        message: message ?? this.message,
        detail: clearDetail ? null : (detail ?? this.detail),
        queueDepth: queueDepth ?? this.queueDepth,
        sentFrames: sentFrames ?? this.sentFrames,
        receivedFrames: receivedFrames ?? this.receivedFrames,
        droppedFrames: droppedFrames ?? this.droppedFrames,
        reconnectAttempt: reconnectAttempt ?? this.reconnectAttempt,
        lastOutputAt:
            clearLastOutput ? null : (lastOutputAt ?? this.lastOutputAt),
        sessionWidth: sessionWidth ?? this.sessionWidth,
        sessionHeight: sessionHeight ?? this.sessionHeight,
        roundTripMs: clearRoundTrip ? null : (roundTripMs ?? this.roundTripMs),
        latencyMs: clearLatency ? null : (latencyMs ?? this.latencyMs),
      );
}

class JoyAiHealthResult {
  final bool reachable;
  final bool ready;
  final String summary;
  final String? detail;
  final int? statusCode;
  final String? device;

  const JoyAiHealthResult({
    required this.reachable,
    required this.ready,
    required this.summary,
    this.detail,
    this.statusCode,
    this.device,
  });

  factory JoyAiHealthResult.failure(String summary, {String? detail}) =>
      JoyAiHealthResult(
        reachable: false,
        ready: false,
        summary: summary,
        detail: detail,
      );
}
