import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../infrastructure/runtime/runtime_paths.dart';
import '../../infrastructure/runtime/sound_device_probe.dart';
import '../../infrastructure/runtime/system_python.dart';

/// What the onboarding check found for one prerequisite.
enum RequirementStatus { checking, ready, missing, failed }

enum RequirementActionType { runCommand, openUrl, installVbCable }

class RequirementAction {
  final String label;
  final RequirementActionType type;
  final String command;
  final String? url;

  const RequirementAction.command(this.label, this.command)
      : type = RequirementActionType.runCommand,
        url = null;

  const RequirementAction.openPage(this.label, this.url)
      : type = RequirementActionType.openUrl,
        command = '';

  const RequirementAction.vbCable(this.label)
      : type = RequirementActionType.installVbCable,
        command = '',
        url = null;
}

class RequirementItem {
  final String id;
  final String title;
  final String description;
  final bool required;
  final RequirementStatus status;
  final String detail;
  final RequirementAction? action;
  final RequirementAction? alternateAction;

  const RequirementItem({
    required this.id,
    required this.title,
    required this.description,
    required this.required,
    required this.status,
    this.detail = '',
    this.action,
    this.alternateAction,
  });

  RequirementItem copyWith({
    RequirementStatus? status,
    String? detail,
    RequirementAction? action,
    RequirementAction? alternateAction,
  }) =>
      RequirementItem(
        id: id,
        title: title,
        description: description,
        required: required,
        status: status ?? this.status,
        detail: detail ?? this.detail,
        action: action ?? this.action,
        alternateAction: alternateAction ?? this.alternateAction,
      );

  bool get isReady => status == RequirementStatus.ready;
}

/// A snapshot of the machine's hardware, read once per run.
class _HardwareProfile {
  final String osCaption;
  final int osBuild;
  final String cpuName;
  final int physicalCores;
  final int logicalCores;
  final double ramGb;
  final double freeDiskGb;
  final List<String> gpus;

  const _HardwareProfile({
    required this.osCaption,
    required this.osBuild,
    required this.cpuName,
    required this.physicalCores,
    required this.logicalCores,
    required this.ramGb,
    required this.freeDiskGb,
    required this.gpus,
  });
}

/// Detects and launches installers for the pieces Moonlight Studio does not
/// bundle. Detection is read-only; installation opens a visible PowerShell
/// window (winget) or the vendor's download page so the user stays in control.
///
/// The checks never change the machine on their own. Actions download or open
/// an installer only after the user presses the matching button. After an
/// installer finishes the dialog re-runs the checks.
class RequirementsService {
  const RequirementsService();

  static const ffmpegPage = 'https://www.gyan.dev/ffmpeg/builds/';
  static const pythonPage = 'https://www.python.org/downloads/windows/';
  static const vbCablePage = 'https://vb-audio.com/Cable/';
  static const vbCablePackage =
      'https://download.vb-audio.com/Download_CABLE/VBCABLE_Driver_Pack46.zip';
  static const requirementsPage = 'https://moonlight.aerovyx.net/requirements';

  /// Hardware does not change while the app is running, so probe it once even
  /// though the dialog re-checks the installable prerequisites every few
  /// seconds.
  static _HardwareProfile? _hardwareCache;

  Future<List<RequirementItem>> checkAll() async {
    final hardware = await _probeHardware();
    final results = await Future.wait([
      _checkFfmpeg(),
      _checkPython(),
      _checkVbCable(),
    ]);
    return [..._hardwareItems(hardware), ...results];
  }

  static const _hardwareScript = r'''
$ErrorActionPreference = 'SilentlyContinue'
$os = Get-CimInstance Win32_OperatingSystem
$cs = Get-CimInstance Win32_ComputerSystem
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$gpus = @(Get-CimInstance Win32_VideoController | ForEach-Object { $_.Name } | Where-Object { $_ })
$drive = $env:SystemDrive
if (-not $drive) { $drive = 'C:' }
$free = 0.0
try {
  $disk = [System.IO.DriveInfo]::new($drive)
  $free = [math]::Round($disk.AvailableFreeSpace / 1GB, 1)
} catch {}
$ram = 0.0
if ($cs -and $cs.TotalPhysicalMemory) { $ram = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1) }
[pscustomobject]@{
  caption = [string]$os.Caption
  build = [int]$os.BuildNumber
  cpuName = [string]$cpu.Name
  physicalCores = [int]$cpu.NumberOfCores
  logicalCores = [int]$cpu.NumberOfLogicalProcessors
  ramGb = [double]$ram
  freeDiskGb = [double]$free
  gpus = $gpus
} | ConvertTo-Json -Compress
''';

  Future<_HardwareProfile?> _probeHardware() async {
    final cached = _hardwareCache;
    if (cached != null) return cached;
    if (!Platform.isWindows) return null;
    final result = await _run(
      'powershell.exe',
      const ['-NoProfile', '-NonInteractive', '-Command', _hardwareScript],
      timeout: const Duration(seconds: 25),
    );
    if (result == null || result.exitCode != 0) return null;
    final raw = result.stdout.toString().trim();
    if (raw.isEmpty) return null;
    Map<String, dynamic>? data;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) data = decoded;
    } catch (_) {
      return null;
    }
    if (data == null) return null;
    final rawGpus = data['gpus'];
    final gpus = rawGpus is List
        ? rawGpus
            .whereType<String>()
            .map((gpu) => gpu.trim())
            .where((gpu) => gpu.isNotEmpty)
            .toList()
        : <String>[];
    final profile = _HardwareProfile(
      osCaption: _asString(data['caption']),
      osBuild: _asInt(data['build']),
      cpuName: _asString(data['cpuName']),
      physicalCores: _asInt(data['physicalCores']),
      logicalCores: _asInt(data['logicalCores']),
      ramGb: _asDouble(data['ramGb']),
      freeDiskGb: _asDouble(data['freeDiskGb']),
      gpus: gpus,
    );
    _hardwareCache = profile;
    return profile;
  }

  List<RequirementItem> _hardwareItems(_HardwareProfile? hardware) => [
        _osItem(hardware),
        _cpuItem(hardware),
        _ramItem(hardware),
        _diskItem(hardware),
        _gpuItem(hardware),
      ];

  RequirementItem _osItem(_HardwareProfile? hardware) {
    const id = 'os';
    const title = 'Windows version';
    const description = 'Windows 10 22H2 or Windows 11, 64-bit';
    if (!Platform.isWindows) {
      return const RequirementItem(
        id: id,
        title: title,
        description: description,
        required: true,
        status: RequirementStatus.failed,
        detail: 'Moonlight Studio currently targets Windows.',
      );
    }
    if (hardware == null || hardware.osCaption.isEmpty) {
      return _unknownHardwareItem(id, title, description);
    }
    final label = '${hardware.osCaption} (build ${hardware.osBuild})';
    final isWindows11 = hardware.osCaption.toLowerCase().contains('windows 11');
    final supported = isWindows11 || hardware.osBuild >= 19045;
    return RequirementItem(
      id: id,
      title: title,
      description: description,
      required: true,
      status: supported ? RequirementStatus.ready : RequirementStatus.missing,
      detail: supported
          ? label
          : '$label - Windows 10 22H2 (build 19045) or Windows 11 is '
              'required.',
      action: supported
          ? null
          : const RequirementAction.openPage(
              'See requirements',
              requirementsPage,
            ),
    );
  }

  RequirementItem _cpuItem(_HardwareProfile? hardware) {
    const id = 'cpu';
    const title = 'Processor';
    const description =
        '2 cores / 4 threads minimum; 4+ cores recommended for local models';
    final logical = (hardware?.logicalCores ?? 0) > 0
        ? hardware!.logicalCores
        : Platform.numberOfProcessors;
    final physical = hardware?.physicalCores ?? 0;
    final name = hardware?.cpuName ?? '';
    final label = physical > 0
        ? '$physical cores / $logical threads'
        : '$logical threads';
    final detail = name.isEmpty ? '$label detected.' : '$label - $name';
    if (logical >= 4) {
      return RequirementItem(
        id: id,
        title: title,
        description: description,
        required: true,
        status: RequirementStatus.ready,
        detail: detail,
      );
    }
    return RequirementItem(
      id: id,
      title: title,
      description: description,
      required: true,
      status: RequirementStatus.missing,
      detail: '$detail. 2 cores / 4 threads is the minimum; local voice '
          'models prefer 4+ cores.',
      action: const RequirementAction.openPage(
        'See requirements',
        requirementsPage,
      ),
    );
  }

  RequirementItem _ramItem(_HardwareProfile? hardware) {
    const id = 'ram';
    const title = 'Memory';
    const description = '8 GB minimum; 16 GB recommended for local models';
    final ram = hardware?.ramGb ?? 0;
    if (ram <= 0) {
      return _unknownHardwareItem(id, title, description);
    }
    final ok = ram >= 7.5;
    return RequirementItem(
      id: id,
      title: title,
      description: description,
      required: true,
      status: ok ? RequirementStatus.ready : RequirementStatus.missing,
      detail: '${ram.toStringAsFixed(1)} GB installed - 8 GB minimum, '
          '16 GB recommended for local models.',
      action: ok
          ? null
          : const RequirementAction.openPage(
              'See requirements',
              requirementsPage,
            ),
    );
  }

  RequirementItem _diskItem(_HardwareProfile? hardware) {
    const id = 'disk';
    const title = 'Free disk space';
    const description =
        '4 GB minimum for the app; 20+ GB for local model checkouts and weights';
    final free = hardware?.freeDiskGb ?? 0;
    if (free <= 0) {
      return _unknownHardwareItem(id, title, description);
    }
    final ok = free >= 4;
    return RequirementItem(
      id: id,
      title: title,
      description: description,
      required: true,
      status: ok ? RequirementStatus.ready : RequirementStatus.missing,
      detail: '${free.toStringAsFixed(1)} GB free on the system drive - '
          '4 GB minimum for the app, 20+ GB for local models.',
      action: ok
          ? null
          : const RequirementAction.openPage(
              'See requirements',
              requirementsPage,
            ),
    );
  }

  RequirementItem _gpuItem(_HardwareProfile? hardware) {
    const id = 'gpu';
    const title = 'Graphics';
    const description =
        'DirectX 12 GPU recommended for avatar and Seed-VC models';
    if (hardware == null) {
      return _unknownHardwareItem(id, title, description);
    }
    final gpus = hardware.gpus;
    if (gpus.isEmpty) {
      return const RequirementItem(
        id: id,
        title: title,
        description: description,
        required: false,
        status: RequirementStatus.missing,
        detail: 'No GPU detected. DSP effects and MeanVC2 still run on CPU; '
            'cloud JoyAI needs no local GPU.',
        action: RequirementAction.openPage(
          'See requirements',
          requirementsPage,
        ),
      );
    }
    final hasNvidia = gpus.any((gpu) => gpu.toLowerCase().contains('nvidia'));
    return RequirementItem(
      id: id,
      title: title,
      description: description,
      required: false,
      status: RequirementStatus.ready,
      detail: '${gpus.join(', ')}. '
          '${hasNvidia ? 'NVIDIA GPU detected - CUDA-capable for Seed-VC.' : 'DirectML-capable; an NVIDIA CUDA GPU is recommended for Seed-VC real-time.'}',
    );
  }

  RequirementItem _unknownHardwareItem(
    String id,
    String title,
    String description,
  ) =>
      RequirementItem(
        id: id,
        title: title,
        description: description,
        required: false,
        status: RequirementStatus.missing,
        detail: 'Could not detect this automatically. Open the requirements '
            'page to check it manually.',
        action: const RequirementAction.openPage(
          'See requirements',
          requirementsPage,
        ),
      );

  static String _asString(Object? value) =>
      value is String ? value.trim() : (value?.toString().trim() ?? '');

  static int _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  static double _asDouble(Object? value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }

  Future<RequirementItem> _checkFfmpeg() async {
    if (!Platform.isWindows) {
      return const RequirementItem(
        id: 'ffmpeg',
        title: 'FFmpeg',
        description: 'Camera and microphone capture',
        required: true,
        status: RequirementStatus.failed,
        detail: 'The desktop app currently targets Windows.',
      );
    }
    final path = await _where('ffmpeg');
    if (path != null) {
      return RequirementItem(
        id: 'ffmpeg',
        title: 'FFmpeg',
        description: 'Camera and microphone capture',
        required: true,
        status: RequirementStatus.ready,
        detail: path,
      );
    }
    // Winget installs into a versioned package folder that the current process
    // PATH does not pick up. Find it so a re-check can succeed without a
    // restart, but tell the user a restart may still be needed.
    final winget = _findWingetFfmpeg();
    if (winget != null) {
      return RequirementItem(
        id: 'ffmpeg',
        title: 'FFmpeg',
        description: 'Camera and microphone capture',
        required: true,
        status: RequirementStatus.ready,
        detail: '$winget (restart the app if capture still fails)',
        action: null,
      );
    }
    return const RequirementItem(
      id: 'ffmpeg',
      title: 'FFmpeg',
      description: 'Camera and microphone capture',
      required: true,
      status: RequirementStatus.missing,
      detail: 'Not found on PATH. Install it, then press Re-check.',
      action: RequirementAction.command(
        'Install with winget',
        'winget install --id=Gyan.FFmpeg -e '
            '--accept-source-agreements --accept-package-agreements',
      ),
      alternateAction: RequirementAction.openPage(
        'Open download page',
        ffmpegPage,
      ),
    );
  }

  Future<RequirementItem> _checkPython() async {
    if (!Platform.isWindows) {
      return const RequirementItem(
        id: 'python',
        title: 'Python worker runtime',
        description: 'Optional ONNX, voice, and avatar workers',
        required: false,
        status: RequirementStatus.failed,
        detail: 'Only used on Windows builds.',
      );
    }
    final candidates = await _pythonCandidates();
    if (candidates.isEmpty) {
      return const RequirementItem(
        id: 'python',
        title: 'Python worker runtime',
        description: 'Optional ONNX, voice, and avatar workers',
        required: false,
        status: RequirementStatus.missing,
        detail: 'No Python found. Install Python 3.11 (or 3.12), or install '
            'the portable runtime from the Models tab. The app still runs '
            'with passthrough and live DSP effects.',
        action: RequirementAction.command(
          'Install Python 3.11',
          'winget install --id=Python.Python.3.11 -e '
              '--accept-source-agreements --accept-package-agreements',
        ),
        alternateAction: RequirementAction.openPage(
          'Open python.org',
          pythonPage,
        ),
      );
    }
    for (final interpreter in candidates) {
      final imports = await _run(
        interpreter,
        const ['-c', 'import websockets, numpy'],
        timeout: const Duration(seconds: 12),
      );
      if (imports != null && imports.exitCode == 0) {
        return RequirementItem(
          id: 'python',
          title: 'Python worker runtime',
          description: 'Optional ONNX, voice, and avatar workers',
          required: false,
          status: RequirementStatus.ready,
          detail: interpreter,
        );
      }
    }
    // Python itself may be present even when no engine environment has its
    // packages yet. Say so instead of reporting that Python is missing.
    for (final interpreter in candidates) {
      final version = await _pythonVersion(interpreter);
      if (version == null) continue;
      return RequirementItem(
        id: 'python',
        title: 'Python worker runtime',
        description: 'Optional ONNX, voice, and avatar workers',
        required: false,
        status: RequirementStatus.ready,
        detail: 'Python $version found at $interpreter. Engine packages are '
            'installed per engine from the Models tab.',
      );
    }
    final repo = _findRepoRoot();
    return RequirementItem(
      id: 'python',
      title: 'Python worker runtime',
      description: 'Optional ONNX, voice, and avatar workers',
      required: false,
      status: RequirementStatus.missing,
      detail: 'No usable Python interpreter responded. Install Python 3.11 '
          '(or 3.12), or install the portable runtime from the Models tab.',
      action: repo == null
          ? const RequirementAction.command(
              'Install Python 3.11',
              'winget install --id=Python.Python.3.11 -e '
                  '--accept-source-agreements --accept-package-agreements',
            )
          : RequirementAction.command(
              'Set up worker packages',
              "Set-Location -LiteralPath '${_escapePowerShell(repo)}'; "
                  "& '.\\setup_env.ps1'",
            ),
      alternateAction: repo == null
          ? const RequirementAction.openPage('Open python.org', pythonPage)
          : null,
    );
  }

  Future<String?> _pythonVersion(String interpreter) async {
    final result = await _run(
      interpreter,
      const [
        '-c',
        'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}")',
      ],
      timeout: const Duration(seconds: 12),
    );
    if (result == null || result.exitCode != 0) return null;
    final version = result.stdout.toString().trim();
    return version.isEmpty ? null : version;
  }

  Future<RequirementItem> _checkVbCable() async {
    if (!Platform.isWindows) {
      return const RequirementItem(
        id: 'vbcable',
        title: 'VB-CABLE virtual microphone',
        description: 'Lets Discord, Zoom, and OBS select Moonlight audio',
        required: false,
        status: RequirementStatus.failed,
        detail: 'Only used on Windows builds.',
      );
    }
    final name = await findSoundDeviceName('CABLE') ?? '';
    if (name.isNotEmpty) {
      return RequirementItem(
        id: 'vbcable',
        title: 'VB-CABLE virtual microphone',
        description: 'Lets Discord, Zoom, and OBS select Moonlight audio',
        required: false,
        status: RequirementStatus.ready,
        detail: name,
      );
    }
    return const RequirementItem(
      id: 'vbcable',
      title: 'VB-CABLE virtual microphone',
      description: 'Lets Discord, Zoom, and OBS select Moonlight audio',
      required: false,
      status: RequirementStatus.missing,
      detail:
          'Not detected. The app can download the official driver and open its '
          'installer. Approve the UAC prompt, finish setup, then reboot. Audio '
          'still works through your normal device until then.',
      action: RequirementAction.vbCable('Install VB-CABLE'),
      alternateAction: RequirementAction.openPage(
        'Open VB-Audio download',
        vbCablePage,
      ),
    );
  }

  /// Runs an installer in a new console window so the user sees progress and
  /// can approve UAC prompts. Returns false if the process could not start.
  Future<bool> runAction(RequirementAction action) async {
    if (action.type == RequirementActionType.openUrl) {
      final url = action.url;
      if (url == null || url.isEmpty) return false;
      return _openUrl(url);
    }
    try {
      if (action.type == RequirementActionType.installVbCable) {
        return await _runVbCableInstaller();
      }
      await Process.start(
        'cmd.exe',
        [
          '/c',
          'start',
          '',
          'powershell.exe',
          '-NoExit',
          '-ExecutionPolicy',
          'Bypass',
          '-Command',
          action.command,
        ],
        mode: ProcessStartMode.detached,
      );
      return true;
    } catch (error) {
      // ignore: avoid_print
      print('[requirements] could not start installer: $error');
      return false;
    }
  }

  /// Writes the VB-CABLE script to a temp .ps1 file and opens it in a new
  /// PowerShell window.
  ///
  /// Passing the script inline through `cmd /c start ... -Command <script>`
  /// corrupts it: cmd re-parses the argument list, the single-quoted
  /// paths/URLs lose their quoting, and PowerShell ends up running nothing
  /// (an empty terminal window). A file avoids every layer of quoting.
  Future<bool> _runVbCableInstaller() async {
    final scriptFile = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      'moonlight-vbcable-install.ps1',
    );
    await scriptFile.writeAsString(_vbCableScript, flush: true);
    await Process.start(
      'powershell.exe',
      [
        '-NoExit',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        scriptFile.path,
      ],
      mode: ProcessStartMode.detached,
    );
    return true;
  }

  /// Downloads the official VB-CABLE package and opens its elevated setup.
  ///
  /// The driver cannot be installed silently: it registers a kernel audio
  /// device and needs UAC plus a reboot, so the user finishes the vendor
  /// installer in its own window.
  static const _vbCableScript = r'''
$ErrorActionPreference = 'Stop'
$zip = Join-Path $env:TEMP 'VBCABLE_Driver_Pack46.zip'
$dir = Join-Path $env:TEMP 'VBCABLE_Driver_Pack46'
# Pinned SHA-256 of the official package (M16). The installer runs elevated, so
# an unverified download is arbitrary code execution as admin.
$expectedZip = 'bc44e8974191a5a2427d6c979e2dab08dbb09925f3f435dfa2f0ba3e45b6eb90'
Write-Host 'Downloading the official VB-CABLE package...'
Invoke-WebRequest -Uri 'https://download.vb-audio.com/Download_CABLE/VBCABLE_Driver_Pack46.zip' -OutFile $zip -UseBasicParsing
$actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actual -ne $expectedZip) {
 Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
 throw "VB-CABLE package hash mismatch. Expected $expectedZip but got $actual. Refusing to run the installer."
}
if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force
$setup = Get-ChildItem -LiteralPath $dir -Recurse -Filter 'VBCABLE_Setup_x64.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $setup) { $setup = Get-ChildItem -LiteralPath $dir -Recurse -Filter 'VBCABLE_Setup.exe' -ErrorAction SilentlyContinue | Select-Object -First 1 }
if (-not $setup) { throw 'The VB-CABLE package did not contain its setup program.' }
# Require a valid Authenticode signature before elevating (M16).
$signature = Get-AuthenticodeSignature -LiteralPath $setup.FullName
if ($signature.Status -ne 'Valid') {
 throw "VB-CABLE setup is not signed by a trusted certificate (status: $($signature.Status)). Refusing to run it."
}
Write-Host 'Opening the VB-CABLE installer. Approve the UAC prompt, finish setup, then reboot Windows.'
Start-Process -FilePath $setup.FullName -Verb RunAs -Wait
''';

  Future<bool> _openUrl(String url) async {
    try {
      await Process.start(
        'cmd.exe',
        ['/c', 'start', '', url],
        mode: ProcessStartMode.detached,
      );
      return true;
    } catch (error) {
      // ignore: avoid_print
      print('[requirements] could not open $url: $error');
      return false;
    }
  }

  Future<String?> _where(String executable) async {
    final result = await _run(
      'where.exe',
      [executable],
      timeout: const Duration(seconds: 6),
    );
    if (result == null || result.exitCode != 0) return null;
    final first = result.stdout
        .toString()
        .split(RegExp(r'\r?\n'))
        .map((line) => line.trim())
        .firstWhere((line) => line.isNotEmpty, orElse: () => '');
    return first.isEmpty ? null : first;
  }

  /// Every interpreter the app might use for workers, most specific first.
  ///
  /// Engine environments are checked before the shared runtime because only a
  /// per-engine environment is guaranteed to have that worker's packages. A
  /// system Python is added last so its presence is still detected.
  Future<List<String>> _pythonCandidates() async {
    final seen = <String>{};
    final candidates = <String>[];
    void add(String? path) {
      final value = path?.trim() ?? '';
      if (value.isEmpty) return;
      if (seen.add(value)) candidates.add(value);
    }

    final override = Platform.environment['MOONLIGHT_PYTHON'];
    if (override != null && File(override).existsSync()) add(override);
    for (final installDir in const [
      'seed-vc',
      'meanvc2',
      'beatrice-vst3',
      'liveportrait',
      'inswapper',
      'musetalk',
      'wav2lip',
      'face-tracker',
    ]) {
      add(managedEnginePython(installDir));
    }
    add(managedPythonForCommand('python'));
    add(findBundledPythonExecutable());

    final repo = _findRepoRoot();
    if (repo != null) {
      final venv = File(
        '$repo${Platform.pathSeparator}.venv'
        '${Platform.pathSeparator}Scripts${Platform.pathSeparator}python.exe',
      );
      if (venv.existsSync()) add(venv.path);
    }

    final local = File(
      '${Directory.current.path}${Platform.pathSeparator}.venv'
      '${Platform.pathSeparator}Scripts${Platform.pathSeparator}python.exe',
    );
    if (local.existsSync()) add(local.path);
    for (final python in await SystemPythonFinder().discover()) {
      add(python.executable);
    }
    return candidates;
  }

  String? _findWingetFfmpeg() {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData == null) return null;
    final packages = Directory(
      '$localAppData${Platform.pathSeparator}Microsoft'
      '${Platform.pathSeparator}WinGet${Platform.pathSeparator}Packages',
    );
    if (!packages.existsSync()) return null;
    try {
      for (final entry in packages.listSync(followLinks: false)) {
        if (entry is! Directory) continue;
        final name = entry.path.split(Platform.pathSeparator).last;
        if (!name.toLowerCase().contains('ffmpeg')) continue;
        final found = _firstFileNamed(entry, 'ffmpeg.exe', depth: 4);
        if (found != null) return found;
      }
    } catch (_) {
      // A locked package folder just means "not ready yet".
    }
    return null;
  }

  String? _firstFileNamed(Directory root, String fileName, {int depth = 3}) {
    if (depth < 0) return null;
    try {
      for (final entry in root.listSync(followLinks: false)) {
        if (entry is File && entry.uri.pathSegments.last == fileName) {
          return entry.path;
        }
        if (entry is Directory) {
          final found = _firstFileNamed(entry, fileName, depth: depth - 1);
          if (found != null) return found;
        }
      }
    } catch (_) {}
    return null;
  }

  String? _findRepoRoot() {
    var dir = Directory.current;
    for (var i = 0; i < 6; i++) {
      final script = File('${dir.path}${Platform.pathSeparator}setup_env.ps1');
      final requirements = Directory(
        '${dir.path}${Platform.pathSeparator}python'
        '${Platform.pathSeparator}requirements',
      );
      if (script.existsSync() && requirements.existsSync()) return dir.path;
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return null;
  }

  Future<ProcessResult?> _run(
    String executable,
    List<String> arguments, {
    Duration timeout = const Duration(seconds: 12),
  }) async {
    try {
      return await Process.run(
        executable,
        arguments,
        stdoutEncoding: const SystemEncoding(),
        stderrEncoding: const SystemEncoding(),
      ).timeout(timeout);
    } on TimeoutException {
      return null;
    } catch (_) {
      return null;
    }
  }

  String _escapePowerShell(String value) => value.replaceAll("'", "''");
}
