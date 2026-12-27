import '../../app/settings/app_settings.dart';

/// Immutable, validated configuration for the JoyAI cloud engine.
///
/// The official server exposes:
///   * `GET /health` for readiness
///   * `WS /ws` for the streaming session
///
/// The origin comes from [CloudSettings.resolvedServerUrl]: a compile-time
/// default in release builds, with a debug-only local override. Users never
/// type a server address.
class JoyAiConfig {
  final String serverUrl;
  final String wsPath;
  final String authToken;
  final Duration connectTimeout;
  final bool autoReconnect;
  final int maxReconnectAttempts;
  final Duration reconnectDelay;
  final int width;
  final int height;
  final int fps;
  final int outputQuality;
  final String detectionMode;
  final bool promptEnhancement;
  final int maxInFlightFrames;
  final bool mockMode;
  final bool useH264;
  /// Instant Mirror (StreamDiffusionV2) instead of JoyAI; same protocol.
  final bool useMirror;

  const JoyAiConfig({
    this.serverUrl = '',
    this.wsPath = '/ws',
    this.authToken = '',
    this.connectTimeout = const Duration(seconds: 15),
    this.autoReconnect = true,
    this.maxReconnectAttempts = 5,
    this.reconnectDelay = const Duration(seconds: 3),
    this.width = 640,
    this.height = 360,
    this.fps = 15,
    this.outputQuality = 50,
    this.detectionMode = 'near',
    this.promptEnhancement = false,
    this.maxInFlightFrames = 40,
    this.mockMode = false,
    this.useH264 = true,
    this.useMirror = false,
  });

  bool get isConfigured => serverUrl.trim().isNotEmpty;

  factory JoyAiConfig.fromCloudSettings(
    CloudSettings settings, {
    String? authToken,
  }) =>
      JoyAiConfig(
        serverUrl: settings.resolvedServerUrl,
        wsPath: _normalizePath(settings.wsPath),
        authToken: (authToken ?? settings.authToken).trim(),
        connectTimeout: Duration(seconds: settings.connectTimeoutSeconds),
        autoReconnect: settings.autoReconnect,
        maxReconnectAttempts: settings.maxReconnectAttempts,
        reconnectDelay: Duration(seconds: settings.reconnectDelaySeconds),
        width: settings.width,
        height: settings.height,
        fps: settings.fps,
        outputQuality: settings.outputQuality,
        detectionMode: settings.detectionMode,
        promptEnhancement: settings.promptEnhancement,
        maxInFlightFrames: settings.maxInFlightFrames,
        mockMode: settings.mockMode,
        // Mirror mode is an engine choice (instant_mirror), not a cloud
        // setting; JoyAiConfig.fromCloudSettings is always JoyAI.
        useMirror: false,
      );

  factory JoyAiConfig.fromEngineSettings(Map<String, dynamic> values) =>
      JoyAiConfig(
        serverUrl: _string(values['serverUrl']) ?? '',
        wsPath: _normalizePath(_string(values['wsPath']) ?? '/ws'),
        authToken: _string(values['authToken']) ?? '',
        connectTimeout:
            Duration(milliseconds: _int(values['connectTimeoutMs'], 15000)),
        autoReconnect: _bool(values['autoReconnect'], true),
        maxReconnectAttempts: _int(values['maxReconnectAttempts'], 5),
        reconnectDelay:
            Duration(milliseconds: _int(values['reconnectDelayMs'], 3000)),
        width: _int(values['width'], 640),
        height: _int(values['height'], 360),
        fps: _int(values['fps'], 15),
        outputQuality: _int(values['outputQuality'], 50),
        detectionMode: _string(values['detectionMode']) ?? 'near',
        promptEnhancement: _bool(values['promptEnhancement'], false),
        maxInFlightFrames: _int(values['maxInFlightFrames'], 40),
        mockMode: _bool(values['mockMode'], false),
      useH264: _bool(values['useH264'], true),
      useMirror: _bool(values['useMirror'], false),
      );

  Map<String, dynamic> toEngineSettings() => {
        'serverUrl': serverUrl,
        'wsPath': wsPath,
        'authToken': authToken,
        'connectTimeoutMs': connectTimeout.inMilliseconds,
        'autoReconnect': autoReconnect,
        'maxReconnectAttempts': maxReconnectAttempts,
        'reconnectDelayMs': reconnectDelay.inMilliseconds,
        'width': width,
        'height': height,
        'fps': fps,
        'outputQuality': outputQuality,
        'detectionMode': detectionMode,
        'promptEnhancement': promptEnhancement,
        'maxInFlightFrames': maxInFlightFrames,
        'mockMode': mockMode,
      'useH264': useH264,
      'useMirror': useMirror,
      };

  /// A normalized base URI, or null when no endpoint is configured.
  ///
  /// Accepts `http(s)://`, `ws(s)://`, with or without a trailing path. A
  /// bare `host:port` is treated as `https://host:port`.
  Uri? get baseUri {
    final raw = serverUrl.trim();
    if (raw.isEmpty) return null;
    final withScheme = raw.contains('://') ? raw : 'https://$raw';
    final parsed = Uri.tryParse(withScheme);
    if (parsed == null || parsed.host.isEmpty) return null;
    return parsed;
  }

  Uri? get websocketUri {
    final base = baseUri;
    if (base == null) return null;
    final path = _normalizePath(wsPath);
    if (base.scheme == 'ws' || base.scheme == 'wss') {
      // An explicit ws(s) URL is already the stream endpoint. Only fill in a
      // path when the user supplied a bare origin.
      final current = base.path;
      if (current.isEmpty || current == '/') {
        return base.replace(path: path);
      }
      return base;
    }
    if (base.scheme != 'http' && base.scheme != 'https') return null;
    final scheme = base.scheme == 'https' ? 'wss' : 'ws';
    return Uri(
      scheme: scheme,
      host: base.host,
      port: base.hasPort ? base.port : null,
      path: _joinPaths(base.path, path),
      query: base.hasQuery ? base.query : null,
    );
  }

  Uri? get healthUri {
    final base = baseUri;
    if (base == null) return null;
    final scheme = switch (base.scheme) {
      'ws' => 'http',
      'wss' => 'https',
      _ => base.scheme,
    };
    if (scheme != 'http' && scheme != 'https') return null;
    if (base.scheme == 'ws' || base.scheme == 'wss') {
      // The explicit ws(s) URL describes the stream endpoint, not a prefix:
      // health always lives at the origin.
      return Uri(
        scheme: scheme,
        host: base.host,
        port: base.hasPort ? base.port : null,
        path: '/health',
      );
    }
    return Uri(
      scheme: scheme,
      host: base.host,
      port: base.hasPort ? base.port : null,
      path: _joinPaths(base.path, '/health'),
    );
  }

  /// Human-readable validation problems. Empty means usable.
  List<String> validate() {
    final problems = <String>[];
    if (!isConfigured) return problems; // disconnected is valid
    final base = baseUri;
    if (base == null) {
      problems.add('The JoyAI server URL is not a valid http(s)/ws(s) URL.');
      return problems;
    }
    if (!const {'http', 'https', 'ws', 'wss'}.contains(base.scheme)) {
      problems.add('Use http, https, ws, or wss (found "${base.scheme}").');
    }
    if (width <= 0 || height <= 0) {
      problems.add('Resolution must be positive.');
    }
    if (width % 8 != 0 || height % 8 != 0) {
      problems.add(
        'JoyAI aligns dimensions to multiples of 8; $width×$height will be '
        'adjusted by the server.',
      );
    }
    if (fps < 1 || fps > 60) {
      problems.add('Frame rate must be between 1 and 60.');
    }
    if (outputQuality < 1 || outputQuality > 100) {
      problems.add('Output quality must be between 1 and 100.');
    }
    if (maxInFlightFrames < 1 || maxInFlightFrames > 64) {
      problems.add('In-flight frame limit must be between 1 and 64.');
    }
    if (!const {'off', 'near', 'full'}.contains(detectionMode)) {
      problems.add('Detection mode must be off, near, or full.');
    }
    if (base.scheme == 'http' || base.scheme == 'ws') {
      // Not fatal for LAN testing, but must be surfaced.
      problems.add(
        'This endpoint is not encrypted. Use https/wss or a TLS tunnel before '
        'sending camera frames over the internet.',
      );
    }
    return problems;
  }

  /// Problems that make the engine unusable (as opposed to warnings).
  List<String> get blockingProblems => validate()
      .where((problem) =>
          !problem.startsWith('This endpoint is not encrypted') &&
          !problem.startsWith('JoyAI aligns dimensions'))
      .toList();

  JoyAiConfig copyWith({
    String? serverUrl,
    String? wsPath,
    String? authToken,
    Duration? connectTimeout,
    bool? autoReconnect,
    int? maxReconnectAttempts,
    Duration? reconnectDelay,
    int? width,
    int? height,
    int? fps,
    int? outputQuality,
    String? detectionMode,
    bool? promptEnhancement,
    int? maxInFlightFrames,
    bool? mockMode,
    bool? useMirror,
  }) =>
      JoyAiConfig(
        serverUrl: serverUrl ?? this.serverUrl,
        wsPath: wsPath ?? this.wsPath,
        authToken: authToken ?? this.authToken,
        connectTimeout: connectTimeout ?? this.connectTimeout,
        autoReconnect: autoReconnect ?? this.autoReconnect,
        maxReconnectAttempts: maxReconnectAttempts ?? this.maxReconnectAttempts,
        reconnectDelay: reconnectDelay ?? this.reconnectDelay,
        width: width ?? this.width,
        height: height ?? this.height,
        fps: fps ?? this.fps,
        outputQuality: outputQuality ?? this.outputQuality,
        detectionMode: detectionMode ?? this.detectionMode,
        promptEnhancement: promptEnhancement ?? this.promptEnhancement,
        maxInFlightFrames: maxInFlightFrames ?? this.maxInFlightFrames,
        mockMode: mockMode ?? this.mockMode,
        useMirror: useMirror ?? this.useMirror,
      );
}

String _normalizePath(String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) return '/ws';
  // The field is a path, but users (and older saved settings) sometimes paste
  // the whole stream URL into it. Keeping the scheme and host would build a
  // request like `/wss://host/ws`, which the gateway answers with 404. Reduce
  // an absolute URL to its path so the endpoint still resolves correctly.
  final parsed = Uri.tryParse(trimmed);
  if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
    final parsedPath = parsed.path;
    if (parsedPath.isEmpty || parsedPath == '/') return '/ws';
    return parsedPath.startsWith('/') ? parsedPath : '/$parsedPath';
  }
  return trimmed.startsWith('/') ? trimmed : '/$trimmed';
}

/// Joins a base path prefix with an endpoint path, collapsing duplicate
/// separators. `/joyai` + `/stream` -> `/joyai/stream`.
String _joinPaths(String prefix, String path) {
  final head = prefix == '/' ? '' : prefix.replaceFirst(RegExp(r'/+$'), '');
  final tail = path.startsWith('/') ? path : '/$path';
  return '$head$tail';
}

String? _string(Object? value) => value is String ? value : null;

int _int(Object? value, int fallback) =>
    value is num ? value.toInt() : fallback;

bool _bool(Object? value, bool fallback) => value is bool ? value : fallback;
