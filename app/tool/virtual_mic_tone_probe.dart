import 'dart:math';
import 'dart:typed_data';

// Manual hardware probe; see docs/virtual-devices.md.
// ignore_for_file: avoid_print

import 'package:moonlight_studio/domain/models/audio_frame.dart';
import 'package:moonlight_studio/infrastructure/virtual_microphone/virtual_audio_cable_provider.dart';

/// Manual probe: renders a 440 Hz tone to VB-CABLE's `CABLE Input` for 15 s.
/// Run from `app/` with: dart run tool/virtual_mic_tone_probe.dart
Future<void> main() async {
  final provider = VirtualAudioCableProvider();
  await provider.initialize();
  print('endpoint=${provider.endpointName}');
  await provider.start();

  const sampleRate = 48000;
  const chunkFrames = 2400; // 50 ms
  final started = DateTime.now();
  var phase = 0.0;

  while (DateTime.now().difference(started) < const Duration(seconds: 15)) {
    final samples = Float32List(chunkFrames);
    for (var i = 0; i < chunkFrames; i++) {
      samples[i] = 0.15 * sin(phase);
      phase += 2 * pi * 440 / sampleRate;
    }
    await provider.pushAudio(
      AudioFrame(
        samples: samples,
        sampleRate: sampleRate,
        channels: 1,
        timestamp: DateTime.now(),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  await provider.stop();
  await provider.dispose();
  print('done');
}
