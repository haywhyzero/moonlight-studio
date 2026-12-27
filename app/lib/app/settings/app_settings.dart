/// Typed application settings persisted as JSON.
///
/// This file is deliberately Flutter-free so it can be unit-tested without a
/// binding. File I/O lives in `settings_store.dart`.
///
/// Secrets: [CloudSettings.authToken] is a runtime-only field. It is never
/// written to disk (`toJson` omits it) so a bearer token cannot leak through
/// a settings backup or a support bundle.
library;

/// Which voice path the user configured in Voice Studio.
enum VoiceMode {
  /// Raw microphone passthrough.
  original,

  /// Zero-shot conversion through the local Seed-VC realtime worker.
  seedVc,

  /// Zero-shot conversion through the user's local MeanVC2 checkout on CPU.
  meanVc2,

  /// The official Beatrice 2 VST3, hosted locally with a prepared model pack.
  beatrice,

  /// Lightweight DSP effects. Never presented as voice cloning.
  effects,
}

VoiceMode voiceModeFromName(String? name) {
  return VoiceMode.values.firstWhere(
    (mode) => mode.name == name,
    orElse: () => VoiceMode.original,
  );
}

/// The engine id that implements a voice mode in the pipeline.
String voiceEngineIdFor(VoiceMode mode) => switch (mode) {
      VoiceMode.original => 'passthrough',
      VoiceMode.seedVc => 'seed_vc',
      VoiceMode.meanVc2 => 'meanvc2',
      VoiceMode.beatrice => 'beatrice',
      VoiceMode.effects => 'realtime_effects',
    };

VoiceMode voiceModeForEngine(String engineId) => switch (engineId) {
      'seed_vc' => VoiceMode.seedVc,
      'meanvc2' => VoiceMode.meanVc2,
      'beatrice' => VoiceMode.beatrice,
      'realtime_effects' => VoiceMode.effects,
      _ => VoiceMode.original,
    };

class GeneralSettings {
  final bool restoreLastSession;
  final bool confirmCloudStart;
  final bool showPerformanceStats;
  final bool reduceMotion;

  /// Closing the window hides it to the system tray instead of exiting.
  final bool minimizeToTray;

  const GeneralSettings({
    this.restoreLastSession = true,
    this.confirmCloudStart = true,
    this.showPerformanceStats = true,
    this.reduceMotion = false,
    this.minimizeToTray = false,
  });

  GeneralSettings copyWith({
    bool? restoreLastSession,
    bool? confirmCloudStart,
    bool? showPerformanceStats,
    bool? reduceMotion,
    bool? minimizeToTray,
  }) =>
      GeneralSettings(
        restoreLastSession: restoreLastSession ?? this.restoreLastSession,
        confirmCloudStart: confirmCloudStart ?? this.confirmCloudStart,
        showPerformanceStats: showPerformanceStats ?? this.showPerformanceStats,
        reduceMotion: reduceMotion ?? this.reduceMotion,
        minimizeToTray: minimizeToTray ?? this.minimizeToTray,
      );

  Map<String, dynamic> toJson() => {
        'restoreLastSession': restoreLastSession,
        'confirmCloudStart': confirmCloudStart,
        'showPerformanceStats': showPerformanceStats,
        'reduceMotion': reduceMotion,
        'minimizeToTray': minimizeToTray,
      };

  factory GeneralSettings.fromJson(Map<String, dynamic> json) =>
      GeneralSettings(
        restoreLastSession: _bool(json['restoreLastSession'], true),
        confirmCloudStart: _bool(json['confirmCloudStart'], true),
        showPerformanceStats: _bool(json['showPerformanceStats'], true),
        reduceMotion: _bool(json['reduceMotion'], false),
        minimizeToTray: _bool(json['minimizeToTray'], false),
      );
}

class VideoSettings {
  final String? cameraId;
  final String? avatarEngineId;
  final String? referenceImagePath;
  final int targetWidth;
  final int targetHeight;
  final int targetFps;

  const VideoSettings({
    this.cameraId,
    this.avatarEngineId,
    this.referenceImagePath,
    this.targetWidth = 640,
    this.targetHeight = 360,
    this.targetFps = 24,
  });

  VideoSettings copyWith({
    String? cameraId,
    bool clearCamera = false,
    String? avatarEngineId,
    String? referenceImagePath,
    bool clearReferenceImage = false,
    int? targetWidth,
    int? targetHeight,
    int? targetFps,
  }) =>
      VideoSettings(
        cameraId: clearCamera ? null : (cameraId ?? this.cameraId),
        avatarEngineId: avatarEngineId ?? this.avatarEngineId,
        referenceImagePath: clearReferenceImage
            ? null
            : (referenceImagePath ?? this.referenceImagePath),
        targetWidth: targetWidth ?? this.targetWidth,
        targetHeight: targetHeight ?? this.targetHeight,
        targetFps: targetFps ?? this.targetFps,
      );

  Map<String, dynamic> toJson() => {
        'cameraId': cameraId,
        'avatarEngineId': avatarEngineId,
        'referenceImagePath': referenceImagePath,
        'targetWidth': targetWidth,
        'targetHeight': targetHeight,
        'targetFps': targetFps,
      };

  factory VideoSettings.fromJson(Map<String, dynamic> json) => VideoSettings(
        cameraId: _string(json['cameraId']),
        avatarEngineId: _string(json['avatarEngineId']),
        referenceImagePath: _string(json['referenceImagePath']),
        targetWidth: _int(json['targetWidth'], 640),
        targetHeight: _int(json['targetHeight'], 360),
        targetFps: _int(json['targetFps'], 24),
      );
}

class AudioSettings {
  final String? microphoneId;
  final String virtualMicrophoneProviderId;

  const AudioSettings({
    this.microphoneId,
    this.virtualMicrophoneProviderId = 'virtual_audio_cable',
  });

  AudioSettings copyWith({
    String? microphoneId,
    bool clearMicrophone = false,
    String? virtualMicrophoneProviderId,
  }) =>
      AudioSettings(
        microphoneId:
            clearMicrophone ? null : (microphoneId ?? this.microphoneId),
        virtualMicrophoneProviderId:
            virtualMicrophoneProviderId ?? this.virtualMicrophoneProviderId,
      );

  Map<String, dynamic> toJson() => {
        'microphoneId': microphoneId,
        'virtualMicrophoneProviderId': virtualMicrophoneProviderId,
      };

  factory AudioSettings.fromJson(Map<String, dynamic> json) => AudioSettings(
        microphoneId: _string(json['microphoneId']),
        virtualMicrophoneProviderId:
            _string(json['virtualMicrophoneProviderId']) ??
                'virtual_audio_cable',
      );
}

/// Settings for the JoyAI-Video-Edit cloud engine.
///
/// The service origin is built into the app at compile time
/// (`MOONLIGHT_CLOUD_URL`, defaulting to the license origin). Users never type
/// a server address; debug builds may keep a local override for development.
class CloudSettings {
  final String serverUrl;
  final String wsPath;
  final String authToken;
  final int connectTimeoutSeconds;
  final bool autoReconnect;
  final int maxReconnectAttempts;
  final int reconnectDelaySeconds;
  final int width;
  final int height;
  final int fps;
  final int outputQuality;
  final String detectionMode;
  final bool promptEnhancement;
  final int maxInFlightFrames;
  final bool mockMode;
  final String prompt;

  /// The Instant Mirror engine's own prompt (Inspector-managed). Kept
  /// separate from [prompt] so switching engines never carries a prompt
  /// across. See docs/mirror-integration.md.
  final String mirrorPrompt;

  const CloudSettings({
    this.serverUrl = '',
    this.wsPath = '/ws',
    this.authToken = '',
    this.connectTimeoutSeconds = 15,
    this.autoReconnect = true,
    this.maxReconnectAttempts = 5,
    this.reconnectDelaySeconds = 3,
    this.width = 640,
    this.height = 360,
    this.fps = 15,
    this.outputQuality = 50,
    this.detectionMode = 'near',
    this.promptEnhancement = false,
    this.maxInFlightFrames = 40,
    this.mockMode = false,
    this.prompt = '',
    this.mirrorPrompt = '',
  });

  bool get isConfigured => resolvedServerUrl.trim().isNotEmpty;

  /// The origin the cloud engine actually uses.
  ///
  /// Release builds ignore the persisted [serverUrl] so editing settings.json
  /// cannot point the app at an arbitrary host. Debug builds retain the
  /// override for local work; leaving it empty selects the built-in default.
  String get resolvedServerUrl {
    if (kProductBuild) return kDefaultCloudServerUrl;
    final trimmed = serverUrl.trim();
    return trimmed.isEmpty ? kDefaultCloudServerUrl : trimmed;
  }

  CloudSettings copyWith({
    String? serverUrl,
    String? wsPath,
    String? authToken,
    bool clearToken = false,
    int? connectTimeoutSeconds,
    bool? autoReconnect,
    int? maxReconnectAttempts,
    int? reconnectDelaySeconds,
    int? width,
    int? height,
    int? fps,
    int? outputQuality,
    String? detectionMode,
    bool? promptEnhancement,
    int? maxInFlightFrames,
    bool? mockMode,
    String? prompt,
    String? mirrorPrompt,
  }) =>
      CloudSettings(
        serverUrl: serverUrl ?? this.serverUrl,
        wsPath: wsPath ?? this.wsPath,
        authToken: clearToken ? '' : (authToken ?? this.authToken),
        connectTimeoutSeconds:
            connectTimeoutSeconds ?? this.connectTimeoutSeconds,
        autoReconnect: autoReconnect ?? this.autoReconnect,
        maxReconnectAttempts: maxReconnectAttempts ?? this.maxReconnectAttempts,
        reconnectDelaySeconds:
            reconnectDelaySeconds ?? this.reconnectDelaySeconds,
        width: width ?? this.width,
        height: height ?? this.height,
        fps: fps ?? this.fps,
        outputQuality: outputQuality ?? this.outputQuality,
        detectionMode: detectionMode ?? this.detectionMode,
        promptEnhancement: promptEnhancement ?? this.promptEnhancement,
        maxInFlightFrames: maxInFlightFrames ?? this.maxInFlightFrames,
        mockMode: mockMode ?? this.mockMode,
        prompt: prompt ?? this.prompt,
        mirrorPrompt: mirrorPrompt ?? this.mirrorPrompt,
      );

  /// The token is intentionally absent. See the class comment.
  Map<String, dynamic> toJson() => {
        'serverUrl': serverUrl,
        'wsPath': wsPath,
        'connectTimeoutSeconds': connectTimeoutSeconds,
        'autoReconnect': autoReconnect,
        'maxReconnectAttempts': maxReconnectAttempts,
        'reconnectDelaySeconds': reconnectDelaySeconds,
        'width': width,
        'height': height,
        'fps': fps,
        'outputQuality': outputQuality,
        'detectionMode': detectionMode,
        'promptEnhancement': promptEnhancement,
        'maxInFlightFrames': maxInFlightFrames,
        'mockMode': mockMode,
        'prompt': prompt,
        'mirrorPrompt': mirrorPrompt,
      };

  factory CloudSettings.fromJson(Map<String, dynamic> json) => CloudSettings(
        serverUrl: _string(json['serverUrl']) ?? '',
        wsPath: _string(json['wsPath']) ?? '/ws',
        authToken: _string(json['authToken']) ?? '',
        connectTimeoutSeconds: _int(json['connectTimeoutSeconds'], 15),
        autoReconnect: _bool(json['autoReconnect'], true),
        maxReconnectAttempts: _int(json['maxReconnectAttempts'], 5),
        reconnectDelaySeconds: _int(json['reconnectDelaySeconds'], 3),
        width: _int(json['width'], 640),
        height: _int(json['height'], 360),
        fps: _int(json['fps'], 15),
        outputQuality: _int(json['outputQuality'], 50),
        detectionMode: _string(json['detectionMode']) ?? 'near',
        promptEnhancement: _bool(json['promptEnhancement'], false),
        maxInFlightFrames: _int(json['maxInFlightFrames'], 40),
        mockMode: _bool(json['mockMode'], false),
        prompt: _string(json['prompt']) ?? '',
        mirrorPrompt: _string(json['mirrorPrompt']) ?? '',
      );
}

class VoiceSettings {
  final VoiceMode mode;
  final String? profileId;
  final String? referenceAudioPath;
  final String? inputDeviceId;
  final String effect;

  /// Seed-VC realtime controls that the worker actually implements.
  final int diffusionSteps;
  final int blockTimeMs;
  final bool enabled;

  /// Where the Seed-VC checkout lives, and which interpreter has its
  /// dependencies. Empty means "use the default python on PATH and fail
  /// honestly if the modules are missing".
  final String seedvcRepoPath;
  final String pythonExecutable;
  final String device;
  final bool fp16;

  /// MeanVC2 is a separate checkout+environment because it pins a different
  /// Torch stack. It is CPU-only.
  final String meanvc2RepoPath;
  final String meanvc2PythonExecutable;
  final String meanvc2Model;

  /// Beatrice 2 uses the official VST3 and a prepared model pack. It does not
  /// need a reference recording, so these are the only inputs it reads.
  final String beatriceVstPath;
  final String beatriceModelPath;
  final String beatricePythonExecutable;
  final int beatriceVoice;
  final double beatriceSourcePitch;
  final double beatriceFormantShift;
  final double beatricePitchOffset;
  final double beatriceOutputGainDb;

  const VoiceSettings({
    this.mode = VoiceMode.original,
    this.profileId,
    this.referenceAudioPath,
    this.inputDeviceId,
    this.effect = 'none',
    this.diffusionSteps = 10,
    this.blockTimeMs = 500,
    this.enabled = true,
    this.seedvcRepoPath = '',
    this.pythonExecutable = 'python',
    this.device = 'auto',
    this.fp16 = true,
    this.meanvc2RepoPath = '',
    this.meanvc2PythonExecutable = 'python',
    this.meanvc2Model = '120ms',
    this.beatriceVstPath = '',
    this.beatriceModelPath = '',
    this.beatricePythonExecutable = 'python',
    this.beatriceVoice = 0,
    this.beatriceSourcePitch = 52.0,
    this.beatriceFormantShift = 0.0,
    this.beatricePitchOffset = 0.0,
    this.beatriceOutputGainDb = 0.0,
  });

  VoiceSettings copyWith({
    VoiceMode? mode,
    String? profileId,
    bool clearProfile = false,
    String? referenceAudioPath,
    bool clearReferenceAudio = false,
    String? inputDeviceId,
    bool clearInputDevice = false,
    String? effect,
    int? diffusionSteps,
    int? blockTimeMs,
    bool? enabled,
    String? seedvcRepoPath,
    String? pythonExecutable,
    String? device,
    bool? fp16,
    String? meanvc2RepoPath,
    String? meanvc2PythonExecutable,
    String? meanvc2Model,
    String? beatriceVstPath,
    String? beatriceModelPath,
    String? beatricePythonExecutable,
    int? beatriceVoice,
    double? beatriceSourcePitch,
    double? beatriceFormantShift,
    double? beatricePitchOffset,
    double? beatriceOutputGainDb,
  }) =>
      VoiceSettings(
        mode: mode ?? this.mode,
        profileId: clearProfile ? null : (profileId ?? this.profileId),
        referenceAudioPath: clearReferenceAudio
            ? null
            : (referenceAudioPath ?? this.referenceAudioPath),
        inputDeviceId:
            clearInputDevice ? null : (inputDeviceId ?? this.inputDeviceId),
        effect: effect ?? this.effect,
        diffusionSteps: diffusionSteps ?? this.diffusionSteps,
        blockTimeMs: blockTimeMs ?? this.blockTimeMs,
        enabled: enabled ?? this.enabled,
        seedvcRepoPath: seedvcRepoPath ?? this.seedvcRepoPath,
        pythonExecutable: pythonExecutable ?? this.pythonExecutable,
        device: device ?? this.device,
        fp16: fp16 ?? this.fp16,
        meanvc2RepoPath: meanvc2RepoPath ?? this.meanvc2RepoPath,
        meanvc2PythonExecutable:
            meanvc2PythonExecutable ?? this.meanvc2PythonExecutable,
        meanvc2Model: meanvc2Model ?? this.meanvc2Model,
        beatriceVstPath: beatriceVstPath ?? this.beatriceVstPath,
        beatriceModelPath: beatriceModelPath ?? this.beatriceModelPath,
        beatricePythonExecutable:
            beatricePythonExecutable ?? this.beatricePythonExecutable,
        beatriceVoice: beatriceVoice ?? this.beatriceVoice,
        beatriceSourcePitch: beatriceSourcePitch ?? this.beatriceSourcePitch,
        beatriceFormantShift: beatriceFormantShift ?? this.beatriceFormantShift,
        beatricePitchOffset: beatricePitchOffset ?? this.beatricePitchOffset,
        beatriceOutputGainDb: beatriceOutputGainDb ?? this.beatriceOutputGainDb,
      );

  Map<String, dynamic> toJson() => {
        'mode': mode.name,
        'profileId': profileId,
        'referenceAudioPath': referenceAudioPath,
        'inputDeviceId': inputDeviceId,
        'effect': effect,
        'diffusionSteps': diffusionSteps,
        'blockTimeMs': blockTimeMs,
        'enabled': enabled,
        'seedvcRepoPath': seedvcRepoPath,
        'pythonExecutable': pythonExecutable,
        'device': device,
        'fp16': fp16,
        'meanvc2RepoPath': meanvc2RepoPath,
        'meanvc2PythonExecutable': meanvc2PythonExecutable,
        'meanvc2Model': meanvc2Model,
        'beatriceVstPath': beatriceVstPath,
        'beatriceModelPath': beatriceModelPath,
        'beatricePythonExecutable': beatricePythonExecutable,
        'beatriceVoice': beatriceVoice,
        'beatriceSourcePitch': beatriceSourcePitch,
        'beatriceFormantShift': beatriceFormantShift,
        'beatricePitchOffset': beatricePitchOffset,
        'beatriceOutputGainDb': beatriceOutputGainDb,
      };

  factory VoiceSettings.fromJson(Map<String, dynamic> json) => VoiceSettings(
        mode: voiceModeFromName(_string(json['mode'])),
        profileId: _string(json['profileId']),
        referenceAudioPath: _string(json['referenceAudioPath']),
        inputDeviceId: _string(json['inputDeviceId']),
        effect: _string(json['effect']) ?? 'none',
        diffusionSteps: _int(json['diffusionSteps'], 10),
        blockTimeMs: _int(json['blockTimeMs'], 500),
        enabled: _bool(json['enabled'], true),
        seedvcRepoPath: _string(json['seedvcRepoPath']) ?? '',
        pythonExecutable: _string(json['pythonExecutable']) ?? 'python',
        device: _string(json['device']) ?? 'auto',
        fp16: _bool(json['fp16'], true),
        meanvc2RepoPath: _string(json['meanvc2RepoPath']) ?? '',
        meanvc2PythonExecutable:
            _string(json['meanvc2PythonExecutable']) ?? 'python',
        meanvc2Model:
            _string(json['meanvc2Model']) == '40ms' ? '40ms' : '120ms',
        beatriceVstPath: _string(json['beatriceVstPath']) ?? '',
        beatriceModelPath: _string(json['beatriceModelPath']) ?? '',
        beatricePythonExecutable:
            _string(json['beatricePythonExecutable']) ?? 'python',
        beatriceVoice: _int(json['beatriceVoice'], 0),
        beatriceSourcePitch: _double(json['beatriceSourcePitch'], 52.0),
        beatriceFormantShift: _double(json['beatriceFormantShift'], 0.0),
        beatricePitchOffset: _double(json['beatricePitchOffset'], 0.0),
        beatriceOutputGainDb: _double(json['beatriceOutputGainDb'], 0.0),
      );
}

/// A saved pointer to a local reference recording, or a saved Beatrice
/// tuning preset.
///
/// The recording itself is never copied or uploaded; only its path is
/// persisted so the user can reuse it from their own disk. Beatrice profiles
/// store the engine tuning (voice, formant, offset, gain, pack) instead.
class VoiceProfileRecord {
  final String id;
  final String name;
  final String referencePath;
  final DateTime createdAt;

  /// Which engine this profile configures: 'reference' (Seed-VC/MeanVC2
  /// recordings) or 'beatrice'.
  final String engine;
  final String? beatriceModelPath;
  final int? beatriceVoice;
  final double? beatriceFormantShift;
  final double? beatricePitchOffset;
  final double? beatriceOutputGainDb;

  const VoiceProfileRecord({
    required this.id,
    required this.name,
    required this.referencePath,
    required this.createdAt,
    this.engine = 'reference',
    this.beatriceModelPath,
    this.beatriceVoice,
    this.beatriceFormantShift,
    this.beatricePitchOffset,
    this.beatriceOutputGainDb,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'referencePath': referencePath,
        'createdAt': createdAt.toIso8601String(),
        'engine': engine,
        if (beatriceModelPath != null) 'beatriceModelPath': beatriceModelPath,
        if (beatriceVoice != null) 'beatriceVoice': beatriceVoice,
        if (beatriceFormantShift != null)
          'beatriceFormantShift': beatriceFormantShift,
        if (beatricePitchOffset != null)
          'beatricePitchOffset': beatricePitchOffset,
        if (beatriceOutputGainDb != null)
          'beatriceOutputGainDb': beatriceOutputGainDb,
      };

  factory VoiceProfileRecord.fromJson(Map<String, dynamic> json) =>
      VoiceProfileRecord(
        id: _string(json['id']) ?? '',
        name: _string(json['name']) ?? 'Voice profile',
        referencePath: _string(json['referencePath']) ?? '',
        createdAt: DateTime.tryParse(_string(json['createdAt']) ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        engine: _string(json['engine']) ?? 'reference',
        beatriceModelPath: _string(json['beatriceModelPath']),
        beatriceVoice: (json['beatriceVoice'] as num?)?.toInt(),
        beatriceFormantShift:
            (json['beatriceFormantShift'] as num?)?.toDouble(),
        beatricePitchOffset: (json['beatricePitchOffset'] as num?)?.toDouble(),
        beatriceOutputGainDb:
            (json['beatriceOutputGainDb'] as num?)?.toDouble(),
      );
}

/// Account and activation settings.
///
/// The signed entitlement itself is stored in a separate `license.json` via
/// `LicenseStore`; this section only holds preferences that can live with the
/// rest of the user's settings.
class AccountSettings {
  /// Debug-only override for the compile-time license service URL.
  ///
  /// Release builds ignore it entirely; users never see or edit it.
  final String serverUrl;

  /// Blocks Start Studio until a device-bound entitlement is active.
  final bool enforceLicense;

  /// How long a cached entitlement may be used without reaching the service.
  final int offlineGraceDays;

  /// Set after the one-time requirements dialog is completed.
  final bool onboardingComplete;

  const AccountSettings({
    this.serverUrl = '',
    this.enforceLicense = true,
    this.offlineGraceDays = 7,
    this.onboardingComplete = false,
  });

  String get resolvedServerUrl {
    // A release build ignores a persisted override. Tests and debug builds
    // can still point the app at a local or staging service.
    if (kProductBuild) return kDefaultLicenseServerUrl;
    final trimmed = serverUrl.trim();
    return trimmed.isEmpty ? kDefaultLicenseServerUrl : trimmed;
  }

  AccountSettings copyWith({
    String? serverUrl,
    bool? enforceLicense,
    int? offlineGraceDays,
    bool? onboardingComplete,
  }) =>
      AccountSettings(
        serverUrl: serverUrl ?? this.serverUrl,
        enforceLicense: enforceLicense ?? this.enforceLicense,
        offlineGraceDays: offlineGraceDays ?? this.offlineGraceDays,
        onboardingComplete: onboardingComplete ?? this.onboardingComplete,
      );

  Map<String, dynamic> toJson() => {
        'serverUrl': serverUrl,
        'enforceLicense': enforceLicense,
        'offlineGraceDays': offlineGraceDays,
        'onboardingComplete': onboardingComplete,
      };

  factory AccountSettings.fromJson(Map<String, dynamic> json) =>
      AccountSettings(
        serverUrl: _string(json['serverUrl']) ?? '',
        enforceLicense: _bool(json['enforceLicense'], true),
        offlineGraceDays:
            _int(json['offlineGraceDays'], 7).clamp(0, kMaxOfflineGraceDays),
        onboardingComplete: _bool(json['onboardingComplete'], false),
      );
}

/// True in an AOT release build. Kept here (rather than importing Flutter's
/// `foundation`) so this file stays unit-testable without a widget binding.
///
/// Release builds pin the license origin and keep enforcement on, so editing
/// `settings.json` cannot point the app at a fake activation server or turn
/// the subscription check off.
const bool kProductBuild = bool.fromEnvironment('dart.vm.product');

/// Upper bound for `offlineGraceDays` parsed from `settings.json` (M15).
///
/// The value is user-editable and untrusted, so a hand-edited file cannot
/// stretch the offline window indefinitely; 14 days is the intended ceiling.
const int kMaxOfflineGraceDays = 14;

/// Default service origin. Override at build time with
/// `--dart-define=MOONLIGHT_LICENSE_URL=https://...`.
const kDefaultLicenseServerUrl = String.fromEnvironment(
  'MOONLIGHT_LICENSE_URL',
  defaultValue: 'https://moonlight.aerovyx.net',
);

/// Default JoyAI cloud origin. Release builds always use the authenticated
/// gateway hostname; a debug build may override it with
/// `--dart-define=MOONLIGHT_CLOUD_URL=https://...`.
const kDefaultCloudServerUrl = String.fromEnvironment(
  'MOONLIGHT_CLOUD_URL',
  defaultValue: 'https://moonlightapi.aerovyx.net',
);

class UpdateSettings {
  /// Poll the release manifest on startup.
  final bool autoCheck;

  /// Version whose update notice the user dismissed; null never dismissed.
  final String? dismissedVersion;

  const UpdateSettings({this.autoCheck = true, this.dismissedVersion});

  UpdateSettings copyWith({
    bool? autoCheck,
    String? dismissedVersion,
    bool clearDismissed = false,
  }) =>
      UpdateSettings(
        autoCheck: autoCheck ?? this.autoCheck,
        dismissedVersion:
            clearDismissed ? null : dismissedVersion ?? this.dismissedVersion,
      );

  Map<String, dynamic> toJson() => {
        'autoCheck': autoCheck,
        if (dismissedVersion != null) 'dismissedVersion': dismissedVersion,
      };

  factory UpdateSettings.fromJson(Map<String, dynamic> json) => UpdateSettings(
        autoCheck: json['autoCheck'] is bool ? json['autoCheck'] as bool : true,
        dismissedVersion: json['dismissedVersion'] is String
            ? json['dismissedVersion']
            : null,
      );
}

class AppSettings {
  static const int schemaVersion = 1;

  final GeneralSettings general;
  final VideoSettings video;
  final AudioSettings audio;
  final CloudSettings cloud;
  final VoiceSettings voice;
  final AccountSettings account;
  final UpdateSettings update;
  final List<VoiceProfileRecord> voiceProfiles;

  const AppSettings({
    this.general = const GeneralSettings(),
    this.video = const VideoSettings(),
    this.audio = const AudioSettings(),
    this.cloud = const CloudSettings(),
    this.voice = const VoiceSettings(),
    this.account = const AccountSettings(),
    this.update = const UpdateSettings(),
    this.voiceProfiles = const [],
  });

  AppSettings copyWith({
    GeneralSettings? general,
    VideoSettings? video,
    AudioSettings? audio,
    CloudSettings? cloud,
    VoiceSettings? voice,
    AccountSettings? account,
    UpdateSettings? update,
    List<VoiceProfileRecord>? voiceProfiles,
  }) =>
      AppSettings(
        general: general ?? this.general,
        video: video ?? this.video,
        audio: audio ?? this.audio,
        cloud: cloud ?? this.cloud,
        voice: voice ?? this.voice,
        account: account ?? this.account,
        update: update ?? this.update,
        voiceProfiles: voiceProfiles ?? this.voiceProfiles,
      );

  Map<String, dynamic> toJson() => {
        'schemaVersion': schemaVersion,
        'general': general.toJson(),
        'video': video.toJson(),
        'audio': audio.toJson(),
        'cloud': cloud.toJson(),
        'voice': voice.toJson(),
        'account': account.toJson(),
        'update': update.toJson(),
        'voiceProfiles': [for (final p in voiceProfiles) p.toJson()],
      };

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    // One-time migration: 1.2.3 persisted cloud.useMirror to
    // select the Instant Mirror engine. Honour it once, then
    // stop writing the flag (toJson no longer emits it).
    var video = _map(json['video']) == null
        ? const VideoSettings()
        : VideoSettings.fromJson(_map(json['video'])!);
    if (_bool(_map(json['cloud'])?['useMirror'], false) &&
        video.avatarEngineId != 'instant_mirror') {
      video = video.copyWith(avatarEngineId: 'instant_mirror');
    }
    return AppSettings(
      general: _map(json['general']) == null
          ? const GeneralSettings()
          : GeneralSettings.fromJson(_map(json['general'])!),
      video: video,
      audio: _map(json['audio']) == null
          ? const AudioSettings()
          : AudioSettings.fromJson(_map(json['audio'])!),
      cloud: _map(json['cloud']) == null
          ? const CloudSettings()
          : CloudSettings.fromJson(_map(json['cloud'])!),
      voice: _map(json['voice']) == null
          ? const VoiceSettings()
          : VoiceSettings.fromJson(_map(json['voice'])!),
      account: _map(json['account']) == null
          ? const AccountSettings()
          : AccountSettings.fromJson(_map(json['account'])!),
      update: _map(json['update']) == null
          ? const UpdateSettings()
          : UpdateSettings.fromJson(_map(json['update'])!),
      voiceProfiles: [
        for (final raw in (json['voiceProfiles'] as List? ?? const []))
          if (raw is Map)
            VoiceProfileRecord.fromJson(raw.cast<String, dynamic>()),
      ],
    );
  }
}

Map<String, dynamic>? _map(Object? value) =>
    value is Map ? value.cast<String, dynamic>() : null;

String? _string(Object? value) => value is String ? value : null;

bool _bool(Object? value, bool fallback) => value is bool ? value : fallback;

int _int(Object? value, int fallback) =>
    value is num ? value.toInt() : fallback;

double _double(Object? value, double fallback) =>
    value is num ? value.toDouble() : fallback;
