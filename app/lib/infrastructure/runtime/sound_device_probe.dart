import 'dart:convert';
import 'dart:io';

/// Returns the name of the first Windows sound device that contains [match].
///
/// VB-CABLE is detected by its device name (`CABLE Input`, `CABLE Output`).
/// The probe is read-only and returns null when PowerShell is unavailable,
/// times out, or finds no matching device.
Future<String?> findSoundDeviceName(String match) async {
  final wanted = match.trim();
  if (wanted.isEmpty || !Platform.isWindows) return null;
  final pattern = "'*${wanted.replaceAll("'", "''")}*'";
  final script = "\$d = Get-CimInstance Win32_SoundDevice "
      "-ErrorAction SilentlyContinue | "
      "Where-Object { \$_.Name -like $pattern } | "
      "Select-Object -First 1 -ExpandProperty Name; if (\$d) { \$d }";
  try {
    final result = await Process.run(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-Command', script],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(const Duration(seconds: 20));
    if (result.exitCode != 0) return null;
    final name = result.stdout.toString().trim();
    return name.isEmpty ? null : name;
  } catch (_) {
    return null;
  }
}
