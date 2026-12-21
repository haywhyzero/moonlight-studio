import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Release manifest published next to the Windows installer on R2.
class AppUpdateManifest {
  const AppUpdateManifest({
    required this.version,
    required this.url,
    required this.sha256,
    this.sizeBytes = 0,
    this.notes = '',
    this.releasedAt = '',
  });

  final String version;
  final String url;
  final String sha256;
  final int sizeBytes;
  final String notes;
  final String releasedAt;

  factory AppUpdateManifest.fromJson(Map<String, dynamic> json) =>
      AppUpdateManifest(
        version: json['version'] as String? ?? '',
        url: json['url'] as String? ?? '',
        sha256: json['sha256'] as String? ?? '',
        sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
        notes: json['notes'] as String? ?? '',
        releasedAt: json['releasedAt'] as String? ?? '',
      );
}

/// Thrown when a download or verification fails, with a user-facing message.
class UpdateException implements Exception {
  const UpdateException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Compares dotted numeric versions ("1.1.9" vs "1.1.10"); pre-release
/// suffixes after '-' are ignored. Positive when [a] is newer.
int compareVersions(String a, String b) {
  List<int> parts(String v) => v
      .split('-')
      .first
      .split('.')
      .map((p) => int.tryParse(p.replaceAll(RegExp(r'\D'), '')) ?? 0)
      .toList();
  final pa = parts(a);
  final pb = parts(b);
  for (var i = 0; i < 8; i++) {
    final va = i < pa.length ? pa[i] : 0;
    final vb = i < pb.length ? pb[i] : 0;
    if (va != vb) return va - vb;
  }
  return 0;
}

class UpdateService {
  /// Latest-release manifest for the Windows installer. Edge-cached, so the
  /// app fetches it with a cache-buster query.
  static const String manifestUrl =
      'https://moonlight-download.aerovyx.net/windows/latest.json';

  /// Fetches the manifest, or null when the network/parse fails. The caller
  /// decides what a failed check means; silent failures keep the app quiet.
  Future<AppUpdateManifest?> fetchLatest() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final uri = Uri.parse(
        '$manifestUrl?v=${DateTime.now().millisecondsSinceEpoch}',
      );
      final request = await client.getUrl(uri);
      final response = await request.close();
      if (response.statusCode != 200) return null;
      final body = await response.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is! Map) return null;
      final manifest =
          AppUpdateManifest.fromJson(decoded.cast<String, dynamic>());
      if (manifest.version.isEmpty || !manifest.url.startsWith('https://')) {
        return null;
      }
      return manifest;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  /// Streams the installer into a temp file with progress, then verifies its
  /// SHA-256 against the manifest. Throws [UpdateException] on any failure.
  Future<File> downloadInstaller(
    AppUpdateManifest manifest, {
    void Function(double progress)? onProgress,
    bool Function()? cancelled,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      // The download host sits behind an edge cache that keeps serving the
      // previous installer after an update lands; the version query busts it
      // (the manifest itself is already fetched with a cache-buster).
      final uri = Uri.parse(
        '${manifest.url}${manifest.url.contains('?') ? '&' : '?'}'
        'v=${Uri.encodeComponent(manifest.version)}',
      );
      final request = await client.getUrl(uri);
      final response = await request.close();
      if (response.statusCode != 200) {
        throw UpdateException(
          'The update server returned HTTP ${response.statusCode}.',
        );
      }
      final total = response.contentLength > 0
          ? response.contentLength
          : manifest.sizeBytes;
      final dir = await Directory.systemTemp.createTemp('moonlight-update');
      final file = File('${dir.path}\\MoonlightStudio-setup.exe');
      final sink = file.openWrite();
      var received = 0;
      try {
        await for (final chunk in response) {
          if (cancelled != null && cancelled()) {
            throw const UpdateException('Update cancelled.');
          }
          sink.add(chunk);
          received += chunk.length;
          if (onProgress != null && total > 0) {
            onProgress(received / total);
          }
        }
      } finally {
        await sink.flush();
        await sink.close();
      }
      if (manifest.sha256.isNotEmpty) {
        final digest = await sha256.bind(file.openRead()).first;
        if (digest.toString() != manifest.sha256.toLowerCase()) {
          await file.delete();
          throw const UpdateException(
            'The downloaded installer failed its integrity check. '
            'Please try again.',
          );
        }
      }
      return file;
    } on UpdateException {
      rethrow;
    } catch (error) {
      throw UpdateException('Could not download the update: $error');
    } finally {
      client.close();
    }
  }

  /// Runs the installer silently and exits the app so the files can be
  /// replaced. The installer is built with CloseApplications, and it will
  /// restart the app afterwards.
  Future<void> launchInstaller(String installerPath) async {
    await Process.start(
      installerPath,
      const ['/SILENT', '/CLOSEAPPLICATIONS', '/RESTARTAPPLICATIONS'],
      mode: ProcessStartMode.detached,
    );
    // Give the installer a moment to take over before this process dies.
    await Future<void>.delayed(const Duration(seconds: 2));
    exit(0);
  }
}