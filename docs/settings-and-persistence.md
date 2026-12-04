# Settings and persistence

Moonlight Studio stores user preferences as one JSON document. This document
describes where it lives, what is saved, what is deliberately not saved, and
how settings reach a running pipeline.

---

## 1. File location

* Directory: the platform application-support directory returned by
  `path_provider`'s `getApplicationSupportDirectory()`.
  * Windows: under `%APPDATA%` (the exact folder depends on the executable's
    organization/product metadata).
  * macOS: under `~/Library/Application Support/`.
  * Linux: under `$XDG_DATA_HOME` / `~/.local/share`.
* File name: `settings.json`.
* Settings → About shows the exact resolved path, or "In-memory only" when
  persistence is unavailable.

`SettingsStore.open()` runs before the first frame in `main()`. The loaded
values are injected through `settingsStoreProvider`, so the UI never renders
defaults and then visibly flips to persisted values.

## 2. Write behaviour

* Writes are queued, so rapid slider/toggle changes cannot interleave.
* Each write goes to `settings.json.tmp`, is flushed, then renamed over
  `settings.json`.
* A failed write (read-only directory, disk full) is logged and the session
  keeps running with in-memory values; the app does not crash and does not
  pretend the value was saved.
* A corrupt `settings.json` is copied to `settings.json.corrupt-<timestamp>`
  and the app falls back to defaults instead of silently deleting the file.
* If the support directory cannot be created at all, the app uses an
  in-memory store for that run.

Schema version is `1` (`AppSettings.schemaVersion`). Unknown/missing fields
fall back to defaults; the current reader does not migrate older schemas, it
coerces safely.

## 3. What is persisted

### General

| Key | Meaning |
| --- | --- |
| `restoreLastSession` | Preselect the camera/microphone used in the previous session (the session itself still starts idle). |
| `confirmCloudStart` | Show the cloud-consent dialog before sending frames (default on). |
| `showPerformanceStats` | Show FPS/latency/CPU/RAM under the preview. |
| `reduceMotion` | Reduce non-essential UI animation. |

### Video

| Key | Meaning |
| --- | --- |
| `cameraId` | Last selected camera. |
| `avatarEngineId` | `liveportrait`, `joyai_cloud`, `mock_avatar`, etc. |
| `referenceImagePath` | Local avatar/reference image. Never uploaded except as JoyAI `start.ref_image`. |
| `targetWidth`, `targetHeight`, `targetFps` | Capture/preview target. |

### Audio

| Key | Meaning |
| --- | --- |
| `microphoneId` | Last selected microphone. |
| `virtualMicrophoneProviderId` | `virtual_audio_cable` (VB-CABLE) by default. |

### Cloud (JoyAI)

`serverUrl`, `wsPath`, `connectTimeoutSeconds`, `autoReconnect`,
`maxReconnectAttempts`, `reconnectDelaySeconds`, `width`, `height`, `fps`,
`outputQuality`, `detectionMode`, `promptEnhancement`, `maxInFlightFrames`,
`mockMode`, `prompt`.

`serverUrl` is a debug-only override. Release builds resolve the service origin
from the compiled `MOONLIGHT_CLOUD_URL` default (`kDefaultCloudServerUrl`) and
ignore the stored value.

### Voice

`mode` (`original` / `seedVc` / `meanVc2` / `beatrice` / `effects`), `profileId`,
`referenceAudioPath`, `inputDeviceId`, `effect`, `enabled`, and the Seed-VC
runtime fields: `diffusionSteps`, `blockTimeMs`, `seedvcRepoPath`,
`pythonExecutable`, `device`, `fp16`.

MeanVC2 adds `meanvc2RepoPath`, `meanvc2PythonExecutable`, and `meanvc2Model`.
Beatrice 2 adds `beatriceVstPath`, `beatriceModelPath`,
`beatricePythonExecutable`, `beatriceVoice`, `beatriceSourcePitch`,
`beatriceFormantShift`, `beatricePitchOffset`, and `beatriceOutputGainDb`.
Beatrice uses a prepared model pack, so it does not read
`referenceAudioPath`.

### Voice profiles

A list of `{id, name, referencePath, createdAt}` records. Profiles reference
local files by path; they do not copy audio into the settings file.

## 4. What is deliberately not persisted

* **`CloudSettings.authToken`.** The bearer token is held in memory only.
  `toJson()` omits it, so it cannot leak through a backup, a support bundle,
  or a synced settings folder. Settings → About reports whether a token is set
  for this run. Re-enter it after restarting the app.
* **Camera frames, audio, reference file contents, or logs of them.**
* **Transient session state** (engine status, queue position, frame counts).

JoyAI mock mode is persisted as a normal preference, but it is visibly
labelled in the UI and performs no inference.

## 5. How settings reach the pipeline

`pipelineConfigFromSettings(base, settings)` merges persisted values into a
`PipelineConfig` immediately before Start:

* `video.avatarEngineId` selects the avatar engine.
* `voice.mode` maps to `passthrough`, `seed_vc`, `meanvc2`, `beatrice`, or
  `realtime_effects`.
* Cloud settings become `JoyAiConfig` engine settings, plus
  `frameRateCap = cloud.fps` so the session drops frames the cloud cannot use.
* Voice settings become the selected engine's settings (Seed-VC, MeanVC2, or
  Beatrice) and the DSP effect name.
* The virtual microphone provider comes from `audio`.

This means **settings changes apply on the next Start**, which is honest:
engines are initialized once per session, and a mid-run change cannot silently
do nothing. The UI states this where it matters.

## 6. Resetting

There is no destructive "reset everything" button. To reset manually, close
the app and delete `settings.json` from the path shown in Settings → About.
Deleting the file does not touch voice recordings or reference images, which
live wherever the user saved them.
