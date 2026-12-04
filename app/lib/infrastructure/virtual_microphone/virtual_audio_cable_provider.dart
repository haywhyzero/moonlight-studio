// The public win32 barrel exports a very large API surface. Import only the
// COM interfaces used here to keep Windows analysis and builds lightweight.
// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:win32/src/com/iaudioclient.dart';
import 'package:win32/src/com/iaudiorenderclient.dart';
import 'package:win32/src/com/immdevice.dart';
import 'package:win32/src/com/immdevicecollection.dart';
import 'package:win32/src/com/immdeviceenumerator.dart';
import 'package:win32/src/com/ipropertystore.dart';
import 'package:win32/src/com/iunknown.dart';
import 'package:win32/src/combase.dart' show COMObject, convertToIID;
import 'package:win32/src/constants.dart'
    show
        AUDCLNT_BUFFERFLAGS_SILENT,
        AUDCLNT_SHAREMODE_SHARED,
        CLSCTX_ALL,
        COINIT_MULTITHREADED,
        STGM_READ,
        VT_LPWSTR;
import 'package:win32/src/constants_nodoc.dart'
    show
        DEVICE_STATE_ACTIVE,
        eRender,
        RPC_E_CHANGED_MODE,
        WAVE_FORMAT_EXTENSIBLE,
        WAVE_FORMAT_IEEE_FLOAT,
        WAVE_FORMAT_PCM;
import 'package:win32/src/exceptions.dart';
import 'package:win32/src/guid.dart' show Guid;
import 'package:win32/src/macros.dart' show FAILED, SUCCEEDED;
import 'package:win32/src/propertykey.dart' show PROPERTYKEY;
import 'package:win32/src/structs.g.dart'
    show WAVEFORMATEX, WAVEFORMATEXTENSIBLE;
import 'package:win32/src/variant.dart';
import 'package:win32/src/win32/ole32.g.dart'
    show CoInitializeEx, CoTaskMemFree, CoUninitialize, PropVariantClear;

import '../../domain/interfaces/virtual_microphone_provider.dart';
import '../../domain/models/audio_frame.dart';

class VirtualAudioCableProvider implements VirtualMicrophoneProvider {
  VirtualAudioCableProvider({
    this.deviceNameContains = 'CABLE Input',
  });

  final String deviceNameContains;
  final List<_AudioBlock> _queuedBlocks = [];

  String? get endpointName => _deviceName;

  IMMDeviceEnumerator? _enumerator;
  IMMDevice? _device;
  IAudioClient? _audioClient;
  IAudioRenderClient? _renderClient;
  Pointer<WAVEFORMATEX>? _mixFormat;
  Timer? _pumpTimer;
  Object? _pumpError;
  String? _deviceName;
  var _ownsComInitialization = false;
  var _started = false;
  var _channels = 0;
  var _sampleRate = 0;
  var _bitsPerSample = 0;
  var _isFloat = false;
  var _bufferFrames = 0;
  var _queuedFrames = 0;
  var _overflowReported = false;

  @override
  String get id => 'virtual_audio_cable';

  @override
  Future<void> initialize() async {
    if (!Platform.isWindows) {
      throw UnsupportedError(
        'The virtual audio cable provider is only available on Windows.',
      );
    }
    if (_audioClient != null) return;

    final comResult = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(comResult) && comResult != RPC_E_CHANGED_MODE) {
      throw WindowsException(comResult);
    }
    _ownsComInitialization = SUCCEEDED(comResult);

    try {
      _enumerator = MMDeviceEnumerator.createInstance();
      _device = _findCableRenderDevice();
      _deviceName = _friendlyName(_device!);
      _activateAudioClient();
      _configureMixFormat();
    } catch (_) {
      _releaseNativeResources();
      rethrow;
    }
  }

  @override
  Future<void> start() async {
    if (_audioClient == null || _renderClient == null) {
      throw StateError(
          'Initialize the virtual audio cable before starting it.');
    }
    if (_started) return;

    _checkHresult(_audioClient!.start(), 'Starting the WASAPI render stream');
    _started = true;
    _pumpError = null;
    _pumpTimer = Timer.periodic(
      const Duration(milliseconds: 5),
      (_) => _pumpSafely(),
    );
  }

  @override
  Future<void> pushAudio(AudioFrame frame) async {
    if (!_started) {
      throw StateError('The virtual audio cable render stream is not running.');
    }
    if (_pumpError case final error?) {
      throw StateError('WASAPI audio rendering failed: $error');
    }
    if (frame.sampleRate <= 0 ||
        frame.channels <= 0 ||
        frame.samples.length % frame.channels != 0) {
      throw ArgumentError('Audio frame has invalid PCM format metadata.');
    }

    final sourceFrames = frame.samples.length ~/ frame.channels;
    if (sourceFrames == 0) return;

    final outputFrames = math
        .max(1, (sourceFrames * _sampleRate / frame.sampleRate).round())
        .toInt();
    final samples = Float32List(outputFrames * _channels);
    for (var outputFrame = 0; outputFrame < outputFrames; outputFrame++) {
      final sourcePosition = outputFrame * frame.sampleRate / _sampleRate;
      final firstSourceFrame =
          sourcePosition.floor().clamp(0, sourceFrames - 1).toInt();
      final secondSourceFrame =
          math.min(firstSourceFrame + 1, sourceFrames - 1);
      final fraction = sourcePosition - firstSourceFrame;

      for (var channel = 0; channel < _channels; channel++) {
        final sourceChannel = math.min(channel, frame.channels - 1);
        final first =
            frame.samples[firstSourceFrame * frame.channels + sourceChannel];
        final second =
            frame.samples[secondSourceFrame * frame.channels + sourceChannel];
        final interpolated = first + (second - first) * fraction;
        samples[outputFrame * _channels + channel] = interpolated.isFinite
            ? interpolated.clamp(-1.0, 1.0).toDouble()
            : 0.0;
      }
    }

    final maximumQueuedFrames = math.max(1, _sampleRate ~/ 4);
    final framesToKeep = math.min(outputFrames, maximumQueuedFrames);
    if (_queuedFrames + framesToKeep > maximumQueuedFrames) {
      _dropOldestFrames(_queuedFrames + framesToKeep - maximumQueuedFrames);
      if (!_overflowReported) {
        _overflowReported = true;
        print(
          '[VirtualAudioCableProvider] Audio backlog exceeded 250 ms; '
          'dropping stale samples.',
        );
      }
    }
    final firstFrameToKeep = outputFrames - framesToKeep;
    _queuedBlocks.add(
      _AudioBlock(
          Float32List.sublistView(samples, firstFrameToKeep * _channels)),
    );
    _queuedFrames += framesToKeep;
  }

  @override
  Future<void> stop() async {
    _pumpTimer?.cancel();
    _pumpTimer = null;
    _queuedBlocks.clear();
    _queuedFrames = 0;
    _overflowReported = false;

    if (_started) {
      _checkHresult(_audioClient!.stop(), 'Stopping the WASAPI render stream');
      _started = false;
    }
  }

  @override
  Future<void> dispose() async {
    try {
      await stop();
    } finally {
      _releaseNativeResources();
    }
  }

  IMMDevice _findCableRenderDevice() {
    final devicesCell = _comOutCell();
    late final IMMDeviceCollection devices;
    try {
      _checkHresult(
        _enumerator!.enumAudioEndpoints(
          eRender,
          DEVICE_STATE_ACTIVE,
          devicesCell.cast<Pointer<COMObject>>(),
        ),
        'Enumerating active Windows playback devices',
      );
      devices = IMMDeviceCollection(devicesCell);
    } catch (_) {
      calloc.free(devicesCell);
      rethrow;
    }

    try {
      final countPointer = calloc<Uint32>();
      try {
        _checkHresult(devices.getCount(countPointer), 'Counting audio devices');
        for (var index = 0; index < countPointer.value; index++) {
          final deviceCell = _comOutCell();
          late final IMMDevice device;
          try {
            _checkHresult(
              devices.item(
                index,
                deviceCell.cast<Pointer<COMObject>>(),
              ),
              'Reading audio device $index',
            );
            device = IMMDevice(deviceCell);
          } catch (_) {
            calloc.free(deviceCell);
            rethrow;
          }
          var keepDevice = false;
          try {
            if (_friendlyName(device)
                .toLowerCase()
                .contains(deviceNameContains.toLowerCase())) {
              keepDevice = true;
              return device;
            }
          } finally {
            if (!keepDevice) _releaseComObject(device);
          }
        }
      } finally {
        calloc.free(countPointer);
      }
    } finally {
      _releaseComObject(devices);
    }

    throw StateError(
      'Could not find an active Windows playback device containing '
      '"$deviceNameContains". Install and enable a virtual audio cable, '
      'then select its playback endpoint (usually "CABLE Input").',
    );
  }

  String _friendlyName(IMMDevice device) {
    final storeCell = _comOutCell();
    late final IPropertyStore store;
    try {
      _checkHresult(
        device.openPropertyStore(
          STGM_READ,
          storeCell.cast<Pointer<COMObject>>(),
        ),
        'Opening Windows audio device properties',
      );
      store = IPropertyStore(storeCell);
    } catch (_) {
      calloc.free(storeCell);
      rethrow;
    }

    try {
      final key = PROPERTYKEY.Device_FriendlyName();
      final value = calloc<PROPVARIANT>();
      try {
        _checkHresult(
          store.getValue(key, value),
          'Reading Windows audio device name',
        );
        final friendlyName = value.ref.Anonymous.Anonymous.Anonymous.pwszVal;
        if (value.ref.vt != VT_LPWSTR || friendlyName.address == 0) {
          throw StateError('Windows audio device has no friendly name.');
        }
        return friendlyName.toDartString();
      } finally {
        PropVariantClear(value);
        calloc.free(value);
        calloc.free(key);
      }
    } finally {
      _releaseComObject(store);
    }
  }

  void _activateAudioClient() {
    final interfaceId = convertToIID(IID_IAudioClient);
    final clientCell = _comOutCell();
    try {
      _checkHresult(
        _device!.activate(
          interfaceId,
          CLSCTX_ALL,
          nullptr,
          clientCell.cast<Pointer>(),
        ),
        'Opening the virtual audio cable playback endpoint',
      );
      _audioClient = IAudioClient(clientCell);
    } catch (_) {
      calloc.free(clientCell);
      rethrow;
    } finally {
      calloc.free(interfaceId);
    }
  }

  void _configureMixFormat() {
    final formatPointer = calloc<Pointer<WAVEFORMATEX>>();
    try {
      _checkHresult(
        _audioClient!.getMixFormat(formatPointer),
        'Reading the virtual audio cable format',
      );
      _mixFormat = formatPointer.value;
      final format = _mixFormat!.ref;
      _channels = format.nChannels;
      _sampleRate = format.nSamplesPerSec;
      _bitsPerSample = format.wBitsPerSample;
      if (_channels < 1 ||
          _channels > 8 ||
          _sampleRate <= 0 ||
          ![16, 24, 32].contains(_bitsPerSample)) {
        throw UnsupportedError(
          'Unsupported virtual audio cable format: '
          '${_sampleRate}Hz, $_channels channels, $_bitsPerSample-bit.',
        );
      }

      final formatTag = format.wFormatTag;
      if (formatTag == WAVE_FORMAT_IEEE_FLOAT) {
        _isFloat = true;
      } else if (formatTag == WAVE_FORMAT_PCM) {
        _isFloat = false;
      } else if (formatTag == WAVE_FORMAT_EXTENSIBLE) {
        final extensible = _mixFormat!.cast<WAVEFORMATEXTENSIBLE>().ref;
        final subFormat = extensible.SubFormat.toString().toLowerCase();
        if (subFormat ==
            Guid.parse(
              '{00000003-0000-0010-8000-00AA00389B71}',
            ).toString().toLowerCase()) {
          _isFloat = true;
        } else if (subFormat ==
            Guid.parse(
              '{00000001-0000-0010-8000-00AA00389B71}',
            ).toString().toLowerCase()) {
          _isFloat = false;
        } else {
          throw UnsupportedError(
            'Unsupported virtual audio cable subtype: $subFormat.',
          );
        }
      } else {
        throw UnsupportedError(
          'Unsupported virtual audio cable format tag: $formatTag.',
        );
      }
      if (_isFloat && _bitsPerSample != 32) {
        throw UnsupportedError(
          'Only 32-bit floating-point playback is supported.',
        );
      }

      final renderCell = _comOutCell();
      final renderInterfaceId = convertToIID(IID_IAudioRenderClient);
      try {
        _checkHresult(
          _audioClient!.initialize(
            AUDCLNT_SHAREMODE_SHARED,
            0,
            200000,
            0,
            _mixFormat!,
            nullptr,
          ),
          'Initializing the shared-mode WASAPI render stream',
        );
        final bufferFrames = calloc<Uint32>();
        try {
          _checkHresult(
            _audioClient!.getBufferSize(bufferFrames),
            'Reading the WASAPI render buffer size',
          );
          _bufferFrames = bufferFrames.value;
        } finally {
          calloc.free(bufferFrames);
        }
        _checkHresult(
          _audioClient!.getService(
            renderInterfaceId,
            renderCell.cast<Pointer>(),
          ),
          'Opening the WASAPI render buffer',
        );
        _renderClient = IAudioRenderClient(renderCell);
      } catch (_) {
        calloc.free(renderCell);
        rethrow;
      } finally {
        calloc.free(renderInterfaceId);
      }
    } finally {
      calloc.free(formatPointer);
    }
  }

  void _pumpSafely() {
    try {
      _pump();
    } catch (error) {
      _pumpError = error;
      _pumpTimer?.cancel();
      _pumpTimer = null;
      print('[VirtualAudioCableProvider] WASAPI render failed: $error');
    }
  }

  void _pump() {
    final padding = calloc<Uint32>();
    final outputPointer = calloc<Pointer<Uint8>>();
    var bufferAcquired = false;
    var framesToWrite = 0;
    try {
      _checkHresult(
        _audioClient!.getCurrentPadding(padding),
        'Reading the WASAPI render buffer padding',
      );
      framesToWrite = _bufferFrames - padding.value;
      if (framesToWrite <= 0) return;

      _checkHresult(
        _renderClient!.getBuffer(framesToWrite, outputPointer),
        'Acquiring the WASAPI render buffer',
      );
      bufferAcquired = true;

      if (_queuedFrames == 0) {
        final hresult = _renderClient!.releaseBuffer(
          framesToWrite,
          AUDCLNT_BUFFERFLAGS_SILENT,
        );
        bufferAcquired = false;
        _checkHresult(hresult, 'Releasing a silent WASAPI buffer');
        return;
      }

      final data = ByteData.view(
        outputPointer.value
            .asTypedList(
              framesToWrite * _channels * (_bitsPerSample ~/ 8),
            )
            .buffer,
      );
      for (var frame = 0; frame < framesToWrite; frame++) {
        for (var channel = 0; channel < _channels; channel++) {
          final sample = _takeNextSample();
          _writeSample(
            data,
            (frame * _channels + channel) * (_bitsPerSample ~/ 8),
            sample,
          );
        }
      }
      final hresult = _renderClient!.releaseBuffer(framesToWrite, 0);
      bufferAcquired = false;
      _checkHresult(hresult, 'Releasing the WASAPI render buffer');
    } finally {
      if (bufferAcquired) {
        _renderClient!.releaseBuffer(
          framesToWrite,
          AUDCLNT_BUFFERFLAGS_SILENT,
        );
      }
      calloc.free(outputPointer);
      calloc.free(padding);
    }
  }

  double _takeNextSample() {
    while (_queuedBlocks.isNotEmpty) {
      final block = _queuedBlocks.first;
      if (block.sampleOffset >= block.samples.length) {
        _queuedBlocks.removeAt(0);
        continue;
      }
      final sample = block.samples[block.sampleOffset++];
      if (block.sampleOffset % _channels == 0) _queuedFrames--;
      if (block.sampleOffset == block.samples.length) {
        _queuedBlocks.removeAt(0);
      }
      return sample;
    }
    return 0;
  }

  void _dropOldestFrames(int framesToDrop) {
    while (framesToDrop > 0 && _queuedBlocks.isNotEmpty) {
      final block = _queuedBlocks.first;
      final blockFrames =
          (block.samples.length - block.sampleOffset) ~/ _channels;
      final dropped = math.min(framesToDrop, blockFrames);
      block.sampleOffset += dropped * _channels;
      _queuedFrames -= dropped;
      framesToDrop -= dropped;
      if (block.sampleOffset == block.samples.length) {
        _queuedBlocks.removeAt(0);
      }
    }
  }

  void _writeSample(ByteData data, int offset, double sample) {
    if (_isFloat) {
      data.setFloat32(offset, sample, Endian.little);
    } else {
      switch (_bitsPerSample) {
        case 16:
          data.setInt16(
            offset,
            (sample * 32767).round().clamp(-32768, 32767).toInt(),
            Endian.little,
          );
        case 24:
          final value =
              (sample * 8388607).round().clamp(-8388608, 8388607).toInt();
          data.setUint8(offset, value & 0xFF);
          data.setUint8(offset + 1, (value >> 8) & 0xFF);
          data.setUint8(offset + 2, (value >> 16) & 0xFF);
        case 32:
          data.setInt32(
            offset,
            (sample * 2147483647)
                .round()
                .clamp(-2147483648, 2147483647)
                .toInt(),
            Endian.little,
          );
      }
    }
  }

  void _checkHresult(int hresult, String operation) {
    if (FAILED(hresult)) {
      throw WindowsException(hresult, message: operation);
    }
  }

  void _releaseNativeResources() {
    _releaseComObject(_renderClient);
    _renderClient = null;
    _releaseComObject(_audioClient);
    _audioClient = null;
    _releaseComObject(_device);
    _device = null;
    _releaseComObject(_enumerator);
    _enumerator = null;
    if (_mixFormat != null) {
      CoTaskMemFree(_mixFormat!.cast());
      _mixFormat = null;
    }
    if (_ownsComInitialization) {
      CoUninitialize();
      _ownsComInitialization = false;
    }
    _deviceName = null;
  }
}

class _AudioBlock {
  _AudioBlock(this.samples);

  final Float32List samples;
  var sampleOffset = 0;
}

/// Allocates the out-parameter cell that the `win32` COM wrappers expect.
///
/// The generated wrappers treat the `Pointer<COMObject>` they are constructed
/// with as a heap cell holding the interface pointer, and their finalizer both
/// releases the interface and frees that cell. A COM out-parameter therefore
/// has to be handed to the wrapper as the cell itself. Passing `.value` hands
/// over the raw interface pointer instead, which makes every vtable lookup read
/// garbage and crash the process on the first method call.
Pointer<COMObject> _comOutCell() => calloc<COMObject>();

void _releaseComObject(IUnknown? object) {
  if (object == null) return;
  final pointer = object.ptr;
  object.detach();
  object.release();
  calloc.free(pointer);
}
