import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';

/// One inbound WebSocket event, preserving the order the server sent text and
/// binary frames. JoyAI sends an `output_frame` JSON immediately followed by
/// the encoded frame bytes, so collapsing the two streams would break pairing.
sealed class JoyAiIncoming {
  const JoyAiIncoming();
}

class JoyAiText extends JoyAiIncoming {
  final Map<String, dynamic> data;
  const JoyAiText(this.data);
}

class JoyAiBinary extends JoyAiIncoming {
  final Uint8List bytes;
  const JoyAiBinary(this.bytes);
}

class JoyAiClosed extends JoyAiIncoming {
  final String? reason;
  const JoyAiClosed(this.reason);
}

/// Transport abstraction so the protocol can be tested without networking and
/// so mock mode never accidentally opens a socket.
abstract class JoyAiTransport {
  Stream<JoyAiIncoming> get incoming;

  Future<void> connect(
    Uri uri, {
    Duration timeout = const Duration(seconds: 15),
    String? authToken,
  });

  void sendJson(Map<String, dynamic> message);
  void sendBinary(Uint8List bytes);
  Future<void> close();
}

class WebSocketJoyAiTransport implements JoyAiTransport {
  final _controller = StreamController<JoyAiIncoming>.broadcast();
  IOWebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  bool _closed = false;

  @override
  Stream<JoyAiIncoming> get incoming => _controller.stream;

  @override
  Future<void> connect(
    Uri uri, {
    Duration timeout = const Duration(seconds: 15),
    String? authToken,
  }) async {
    await close();
    _closed = false;
    final headers = <String, dynamic>{};
    if (authToken != null && authToken.trim().isNotEmpty) {
      headers['Authorization'] = 'Bearer ${authToken.trim()}';
    }

    final channel = IOWebSocketChannel.connect(
      uri,
      headers: headers.isEmpty ? null : headers,
      connectTimeout: timeout,
      pingInterval: const Duration(seconds: 20),
    );
    try {
      await channel.ready.timeout(timeout);
    } catch (error) {
      try {
        await channel.sink.close();
      } catch (_) {}
      throw JoyAiConnectionException(_humanize(error, uri));
    }
    _channel = channel;
    _subscription = channel.stream.listen(
      (raw) {
        if (_closed) return;
        if (raw is String) {
          try {
            final decoded = jsonDecode(raw);
            if (decoded is Map) {
              _controller.add(JoyAiText(decoded.cast<String, dynamic>()));
            } else {
              _controller.add(const JoyAiClosed('Unexpected JSON payload'));
            }
          } catch (error) {
            _controller.add(JoyAiClosed('Malformed JSON from server: $error'));
          }
        } else if (raw is List<int>) {
          _controller.add(JoyAiBinary(Uint8List.fromList(raw)));
        } else if (raw is Uint8List) {
          _controller.add(JoyAiBinary(raw));
        }
      },
      onError: (Object error) {
        if (_closed) return;
        _controller.add(JoyAiClosed(_humanize(error, uri)));
      },
      onDone: () {
        if (_closed) return;
        _controller.add(const JoyAiClosed('Server closed the connection.'));
      },
      cancelOnError: false,
    );
  }

  @override
  void sendJson(Map<String, dynamic> message) {
    _channel?.sink.add(jsonEncode(message));
  }

  @override
  void sendBinary(Uint8List bytes) {
    _channel?.sink.add(bytes);
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _subscription?.cancel();
    _subscription = null;
    final channel = _channel;
    _channel = null;
    if (channel != null) {
      try {
        await channel.sink.close();
      } catch (_) {}
    }
  }

  static String _humanize(Object error, Uri uri) {
    final text = error.toString();
    if (text.contains('HandshakeException') ||
        text.contains('CERTIFICATE_VERIFY_FAILED')) {
      return 'TLS certificate verification failed for ${uri.host}.';
    }
    if (text.contains('Connection refused')) {
      return 'Connection refused by ${uri.host}:${uri.port}. Is the JoyAI '
          'server running and reachable?';
    }
    if (error is TimeoutException) {
      return 'Timed out connecting to ${uri.host}:${uri.port}.';
    }
    if (error is JoyAiConnectionException) return error.message;
    return 'Could not connect to ${uri.host}:${uri.port}: $text';
  }
}

class JoyAiConnectionException implements Exception {
  final String message;
  const JoyAiConnectionException(this.message);
  @override
  String toString() => message;
}

/// Mock transport for frontend/state testing.
///
/// It reproduces the official handshake (`queue_position` →
/// `session_granted` → `started` → `session_timeout`) and discards frames.
/// It NEVER synthesizes transformed video, so the UI cannot mistake mock mode
/// for real inference.
class MockJoyAiTransport implements JoyAiTransport {
  final _controller = StreamController<JoyAiIncoming>.broadcast();
  bool _connected = false;
  final Set<Timer> _timers = {};

  @override
  Stream<JoyAiIncoming> get incoming => _controller.stream;

  @override
  Future<void> connect(
    Uri uri, {
    Duration timeout = const Duration(seconds: 15),
    String? authToken,
  }) async {
    _connected = true;
    _emit(const {'type': 'queue_position', 'position': 0, 'ahead': 0},
        const Duration(milliseconds: 80));
    _emit(const {'type': 'session_granted'},
        const Duration(milliseconds: 220));
  }

  @override
  void sendJson(Map<String, dynamic> message) {
    if (!_connected) return;
    if (message['type'] == 'start') {
      _emit({
        'type': 'started',
        'frames_per_next_chunk': 4,
        'width': message['width'],
        'height': message['height'],
      'output_codec': message['output_codec'] ?? 'mjpeg',
      'input_codec': message['input_codec'] ?? 'mjpeg',
        'ref_image': message['ref_image'] != null,
        'detection_mode': message['detection_mode'],
        'mock': true,
      }, const Duration(milliseconds: 120));
    } else if (message['type'] == 'stop') {
      _emit(const {'type': 'session_timeout', 'message': 'Mock session stopped.'},
          const Duration(milliseconds: 20));
    }
  }

  @override
  void sendBinary(Uint8List bytes) {
    // Deliberately discarded: mock mode performs no inference.
  }

  void _emit(Map<String, dynamic> payload, Duration delay) {
    late final Timer timer;
    timer = Timer(delay, () {
      _timers.remove(timer);
      if (!_connected) return;
      _controller.add(JoyAiText({...payload, 'mock': true}));
    });
    _timers.add(timer);
  }

  @override
  Future<void> close() async {
    _connected = false;
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
    _controller.add(const JoyAiClosed('Mock session closed.'));
  }
}
