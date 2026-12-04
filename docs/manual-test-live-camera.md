# Manual live-camera test — M1–M5 handoff

Purpose: verify the live pipeline and both output devices on real hardware, and
record what the user actually experiences. Run this before packaging (M8);
leave code unchanged during a run and write down raw observations.

## Before each run

- Close other GPU/CPU-heavy apps (video tabs, OBS, other Python workers).
- Use the same camera, resolution (640×360 is selected automatically when the
  camera advertises it), and lighting for all runs.
- Watch the status strip: `FPS / Capture fps/age/queue / Latency / Dropped /
  CPU / RAM`. `Capture` is the device side (before engine pacing); `FPS` is the
  processed output rate. The preview's "Last frame Ns ago" badge appears after
  3 s without a frame.
- Keep the health banner visible. It is the only place asynchronous problems
  (camera buffer overrun, missing virtual-camera device) are reported. Every
  run also writes `%LOCALAPPDATA%\MoonlightStudio\logs\session-*.log` with
  worker output, FFmpeg capture messages, health changes and per-frame engine
  timings; "Copy diagnostics" saves the banner text next to it.
- Close browser tabs, OBS, and any other app using the virtual camera before
  rebuilding the filter, otherwise the DLL stays mapped and cannot be
  replaced.

## Run 0 — virtual camera setup

1. Build and register the filter once per machine. `-File` resolves relative
   paths against the current directory, so run this from the repository root
   (or set `$repo` to its absolute path):

   ```powershell
   $repo = (Get-Location).Path
   powershell -ExecutionPolicy Bypass -File "$repo\native\moonlight-vcam\build.ps1"
   regsvr32 /s "$repo\native\moonlight-vcam\build\moonlight-vcam.dll"
   ```

   The DLL is already up to date if
   `native\moonlight-vcam\build\moonlight-vcam.dll` is newer than the files in
   `native\moonlight-vcam\src`; re-register only after a rebuild.

2. Start the studio with the mock avatar. In Chrome (`getUserMedia` test page),
   Zoom, and Discord, confirm **Moonlight Studio Camera** appears and shows the
   live feed.
3. Note for each app: device visible (yes/no), preview live (yes/no), and the
   first-frame delay.
4. While running, open a second consumer. Both should be able to read the same
   camera; the producer writes once.
5. Stop the studio. The camera should fall back to a static placeholder in the
   consuming app, not disappear or crash it.
6. Check the degraded path: rename the registered DLL (or unregister it with
   `regsvr32 /u /s <dll>`), start the studio, and confirm preview still runs
   while the banner explains that the camera device is not installed. Register
   it again afterwards.

Success criterion: live processed feed in at least Chrome, with OBS closed. If
an app only lists Media Foundation cameras, record that app and version — it is
the trigger for the MF follow-up.

## Run 1 — baseline (no engine)

1. Select the mock/passthrough avatar and start the studio.
2. Confirm the preview is live and the status strip shows plausible `Capture`
   and `FPS` values.
3. Note after 30 s: Capture fps/age/queue, FPS, latency, CPU, RAM, dropped.
4. Confirm queue depth stays small (0–2). A steadily growing queue means
   capture outruns the pipeline; also check for a camera-buffer-overrun banner.
5. Stop.

## Run 2 — InSwapper

1. Select the face-swap engine, choose an identity image with one clear face.
2. Start. Expect: "Loading local face-swap models..." then "Preparing identity
   reference...", then the first swapped frame. First run after a reboot can
   take several minutes on this laptop; the preview says "Waiting for the first
   frame" meanwhile.
3. After the first frame, watch for 60 s and note:
   - FPS and latency in the status strip,
   - whether the preview advances steadily or freezes between frames,
   - how often the "Last frame Ns ago" badge appears,
   - whether the swapped face stays aligned when you move your head.
4. Stop and note how long Stop takes.
5. Confirm the virtual camera shows the same swapped feed in the consumer app.

Measured worker baseline on this laptop: 10.47 s/frame (~0.10 fps) with the
`auto` provider, 56.58 s with `CPU only`. Treat the benchmark JSON as the
baseline and compare the UI numbers against it.

### Run 2b — provider and frame-cap A/B (M3)

1. With InSwapper selected, set **ONNX provider** to `CPU only`, start, and note
   the first-frame time and FPS after two frames. Stop.
2. Set it back to `Auto (DirectML, CPU fallback)` and set **Frame rate cap** to
   `Unlimited`; compare with the default `Auto (15 fps)`. The cap drops early
   frames (visible as Dropped); it does not make inference faster.
3. Per-model policy is stored under `onnxModelProviders` but has no dropdown
   yet; use the bench script for that experiment.
4. Repeat the provider A/B for the motion tracker, then for LivePortrait.
   Record which provider was fastest and by how much — the benchmark JSON must
   name the provider it measured.

## Run 3 — LivePortrait

1. Select the LivePortrait engine (labelled experimental) and choose the source
   portrait.
2. Start. Prepare took ~85 s in the worker probe; first frame ~50 s after that.
3. Watch for 60–120 s. Note the same fields, plus whether the preview ever
   looks like a frozen frame rather than a slow animation.
4. Confirm the background of the output is your real room (the generated face
   is composited onto the camera frame), not the uploaded portrait's
   background and not black. Transparent PNG avatars are composited over white
   instead of black. Set `MOONLIGHT_LIVEPORTRAIT_PASTE_TARGET=avatar` before
   starting Studio to keep the portrait's own background instead.
5. Stop. LivePortrait at ~0.02 fps on this laptop is a labelled limitation, not
   a failure of this test.

## Run 4 — failure checks (2–5 minutes)

- Start a second Studio instance while the first runs: the second must report
  that the camera mapping is in use, not corrupt the first feed.
- Unplug the camera while running: expect a health banner naming "camera
  capture" (or an FFmpeg error), not only a console message.
- On a machine without VB-CABLE, start the studio: preview must still run and
  the banner must say "virtual microphone" rather than the app failing or
  crashing. No processed audio is expected in that state.
- Occupy the worker port or kill a worker mid-run: expect a banner and a
  recoverable Stop.
- Click "Copy diagnostics" on a banner and keep the text with your notes.

## Record the result

Fill in `docs/perf/<date>-hd515-live.json` (copy the structure from
`docs/perf/2026-11-16-hd515.json`) with:

- engine, capture mode selected by the probe, measured Capture/FPS/latency
  after 30 s and 60 s,
- startup time to the first frame,
- which apps saw and captured "Moonlight Studio Camera", with versions,
- subjective smoothness (1–5), visible artifacts, and any banner text,
- whether preview stayed responsive while the engine was slow.

These observations decide what remains for M6 and what must be fixed before the
installer ships.
