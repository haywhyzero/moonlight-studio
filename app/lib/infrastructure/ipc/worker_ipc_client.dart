import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'binary_frame_codec.dart';

/// Localhost-only WebSocket client for talking to a Python worker process.
/// Never connects beyond 127.0.0.1.
///
/// Two wire versions share the socket (see
/// `python/common/protocol/messages.py` and `docs/worker-protocol.md`):
///
/// * v1, text JSON — `{"type": "frame", "payload_b64": "..."}`.
/// * v2, binary — `[u32 headerLen][JSON header][raw payload]` via
///   [sendFrame]. Video payloads are raw BGRA, avoiding PNG/base64 work.
///
/// Inbound binary messages are surfaced as the decoded header map with an
/// extra `payload` entry ([Uint8List]), so engines can read
/// `message['payload']` without caring which version the worker used.
class WorkerIpcClient {
  final int port;
  WebSocketChannel? _channel;
  final _responses = StreamController<Map<String, dynamic>>.broadcast();

  WorkerIpcClient({required this.port});

  Stream<Map<String, dynamic>> get messages => _responses.stream;

  /// Connects with retries. A Python worker takes seconds to start
  /// listening while backend models initialize, so
  /// a single connection attempt right after spawning the process would
  /// just get refused. Retries until [timeout], but gives up early if
  /// [shouldAbort] reports the worker process already died — no point
  /// waiting on a process that crashed on import. Model initialization can
  /// take several minutes on first launch, so the default allows that warmup.
  Future<void> connect({
    Duration timeout = const Duration(minutes: 5),
    bool Function()? shouldAbort,
    String Function()? failureDetail,
  }) async {
    final deadline = DateTime.now().add(timeout);
    Object? lastError;

    while (DateTime.now().isBefore(deadline)) {
      if (shouldAbort?.call() ?? false) {
        throw StateError(
          'Worker process exited before accepting connections.\n'
          '${failureDetail?.call() ?? ''}',
        );
      }
      try {
        final channel =
            WebSocketChannel.connect(Uri.parse('ws://127.0.0.1:$port'));
        await channel.ready;
        _channel = channel;
        channel.stream.listen(
          (raw) {
            if (raw is String) {
              final decoded = jsonDecode(raw) as Map<String, dynamic>;
              _responses.add(decoded);
              return;
            }
            if (raw is List<int>) {
              final frame = BinaryFrameCodec.decode(raw);
              _responses.add({
                ...frame.header,
                'payload': frame.payload,
              });
              return;
            }
            _responses.addError(
              FormatException('Unexpected worker message type: ${raw.runtimeType}'),
            );
          },
          onError: (Object e) => _responses.addError(e),
          onDone: () {},
        );
        return;
      } catch (e) {
        lastError = e;
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
    throw TimeoutException(
      'Could not connect to worker on port $port within ${timeout.inSeconds}s '
      '(last error: $lastError).\n${failureDetail?.call() ?? ''}',
    );
  }

  /// Sends a complete text-JSON message (protocol v1 and control messages).
  void send(Map<String, dynamic> message) {
    _channel?.sink.add(jsonEncode(message));
  }

  /// Sends a v2 binary message with a raw payload.
  void sendFrame(Map<String, dynamic> header, Uint8List payload) {
    _channel?.sink.add(BinaryFrameCodec.encode(header, payload));
  }

  Future<void> close() async {
    await _channel?.sink.close();
    _channel = null;
  }
}
