# Virtual Camera & Microphone

## Moonlight Studio Camera (default)

`MoonlightVirtualCameraProvider` publishes processed frames to our own
user-mode DirectShow filter, so Discord, Zoom, Meet, Chrome, and OBS see
"Moonlight Studio Camera" exactly like a physical webcam — with no OBS in the
path. There is no kernel driver: the filter is an x64 in-proc COM DLL
(`native/moonlight-vcam/`) that reads frames from a named shared-memory
section written by the Dart app via FFI.

### How frames move

```
StudioSession → MoonlightCameraWriter (Dart FFI)
              → Local\MoonlightStudioCamera  (40-byte header + 3 slots)
              → moonlight-vcam.dll           (DirectShow source filter)
              → Chrome / Zoom / Discord / OBS
```

- Each frame is copied once into the next of three slots. A per-slot sequence
  number goes odd before the pixels are touched and even afterwards, so the
  reader never publishes a torn frame.
- The filter offers 160×120, 320×240, 640×360, 640×480, and 1280×720 in RGB32,
  RGB24, and YUY2 at 30/15/5 fps. The writer publishes BGRA (1920×1080 max);
  the filter converts to whatever the consumer negotiated.
- When Studio is not running, or has not produced a frame yet, the filter
  shows a generated placeholder instead of going black, and reconnects to the
  section automatically when Studio starts.
- One Studio session owns the section. A second session reports a degraded
  warning rather than corrupting the first session's frame sequence.

### Setup

1. Build the filter with absolute paths — the `-File` argument resolves
   relative paths against the current directory, and `regsvr32` must run in a
   shell that expands the path:

   ```powershell
   powershell -ExecutionPolicy Bypass -File "C:\path\to\moonlight-studio\native\moonlight-vcam\build.ps1"
   regsvr32 /s "C:\path\to\moonlight-studio\native\moonlight-vcam\build\moonlight-vcam.dll"
   ```

   Close browsers, OBS, and Studio itself before rebuilding: a consumer that
   has the DirectShow filter loaded keeps the DLL mapped, and Windows refuses
   to replace it. `build.ps1` reports the holding processes if that happens.
   Re-registration is only needed when the DLL path changes.
2. Register it once (the second command above). No admin is required for the
   per-user development path. Removing it uses the same command with `/u`. An
   elevated registration still works and installs for all users through
   `IFilterMapper2`.
3. Start Studio and select "Moonlight Studio Camera" in the other app.

If the DLL is not registered, Studio still runs and previews normally, but the
pipeline health banner explains that the camera device is missing and cannot
be selected by other apps. Register it (or run the installer), then restart the
Studio session.

### Verification status

Verified on the development machine (Windows 10 22H2, x64): the filter
enumerates and streams through DirectShow, ffmpeg captures 640×480 and
1280×720 in RGB32 and YUY2, a Dart-written red/blue test pattern arrives with
the correct colour order, and steady-state pacing is ~26–30 fps. Chrome, Zoom,
and Discord enumeration on Windows 11 has not been verified yet — use the
manual checklist in `docs/implementation-plan.md` (M6).

### Code signing

The DLL is unsigned during development. Windows SmartScreen and some managed
machines will warn or block an unsigned camera filter, so production builds
must sign the DLL and installer.

## OBS fallback

`ObsVirtualCameraProvider` remains selectable (`obs_virtual_camera`) for
machines where the filter is not installed. OBS already ships a
widely-compatible virtual camera, so this path needs no code signing.

Video reaches OBS via **Window Capture** — you add this app's window as a
source in OBS, the same way you'd add any other application window. This is
standard practice for VTuber-style software (VTube Studio, Animaze, etc.) and
is hardware-accelerated on OBS's side with zero extra encode/decode work from
this app.

An earlier version instead ran a local MJPEG HTTP server and had OBS
re-capture that as a Browser Source. That meant every frame was decoded
once by this app, re-encoded to JPEG, sent over HTTP, decoded again by
OBS, then re-encoded again for OBS's own virtual camera output — three
codec passes for one frame, all competing for a single CPU thread. That
was a real, significant contributor to this app's early performance
problems and has been removed. `ObsVirtualCameraProvider` now only
talks to obs-websocket as a control-plane connection (starting/stopping
OBS's virtual camera) — no pixel data crosses it.

### Setup (OBS fallback)
1. Install OBS Studio + obs-websocket (bundled in recent OBS versions;
   enable it under Tools > WebSocket Server Settings and note the
   port/password if you set one — needed only for the automatic
   Start/Stop Virtual Camera behavior below, not for video itself).
2. In OBS, add this app's window as a **Window Capture** source.
3. In the calling app (Discord, Zoom, Twitch's OBS-based flow, etc.),
   select "OBS Virtual Camera" as the camera device; Moonlight Studio
   calls `StartVirtualCam`/`StopVirtualCam` over obs-websocket
   automatically when you press Start/Stop Studio if that connection
   succeeded (falls back to toggling it manually in OBS otherwise — see
   the log line `ObsVirtualCameraProvider` prints in that case).

### Choosing a provider

`PipelineConfig.developmentDefault()` uses `moonlight_studio_camera`.
Switch to `obs_virtual_camera` only when the filter is not installed. Both
implement `VirtualCameraProvider`, so nothing else in the pipeline changes —
see `docs/adding-an-engine.md` (the same pattern applies to providers).

## Virtual microphone

`VirtualAudioCableProvider` uses Win32 COM interop through Dart FFI to
open a shared-mode WASAPI render stream on an active playback endpoint
whose name contains `CABLE Input`. Processed PCM is converted to the
endpoint's mix format and queued with a 250 ms maximum backlog. Calling
applications select the matching `CABLE Output` recording endpoint as
their microphone.

### Setup and limitations
1. Install VB-CABLE from its official source and verify the publisher and
   driver signature before running its installer. The **Models** tab (and the
   setup dialog) can download the official package and open the signed setup;
   installation requires administrator approval and a reboot. The manager
   detects the `CABLE` device afterwards.
2. Start Moonlight Studio. The provider requires an active `CABLE Input`
   playback endpoint.
3. In the calling application, select the matching `CABLE Output` recording
   endpoint as the microphone.

The WASAPI path is Windows-only and supports endpoint mix formats that are
PCM 16/24/32-bit or IEEE float32. The virtual microphone is optional: if the
endpoint is missing, removed, or reports an unsupported format, the session
keeps running video and shows a `virtual microphone` health banner instead of
failing startup.

On the development machine, VB-CABLE is installed and the full local loopback
has been verified: `CABLE Input (VB-Audio Virtual Cable)` is the render
endpoint, `CABLE Output (VB-Audio Virtual Cable)` is the capture endpoint, and
`app/tool/virtual_mic_tone_probe.dart` rendered a 440 Hz tone that was recorded
from `CABLE Output` at the expected amplitude. Reproduce it with:

```powershell
cd app
dart run tool/virtual_mic_tone_probe.dart
```

Then record from `CABLE Output` in any recorder. What still needs a manual
check is a *specific third-party application* selecting `CABLE Output` as its
microphone; the OS-level delivery itself is no longer unverified.

## For Twitch specifically

Twitch itself doesn't need a virtual camera if you're already using OBS
to stream — you can add Moonlight Studio's output directly as an OBS
source instead of round-tripping through "OBS Virtual Camera". The
virtual-camera path matters when you want the transformed feed inside a
*different* app (Discord call, Zoom, etc.) that isn't OBS itself.
