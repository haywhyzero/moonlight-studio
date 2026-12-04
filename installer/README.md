# Windows installer

Builds `MoonlightStudio-<version>-setup.exe`: the Flutter Windows release, the
Python worker scripts, the x64 DirectShow virtual camera, and the uninstall
prompt that asks before deleting downloaded models.

## What the installer does

- Installs machine-wide to `{autopf}\Moonlight Studio` (normally
  `C:\Program Files\Moonlight Studio`) and requires administrator rights,
  because the virtual camera is registered for all users.
- Registers `moonlight-vcam.dll` with `regsvr32` so other apps can pick
  "Moonlight Studio Camera" under their camera settings.
- Adds Start Menu (and optional desktop) shortcuts.
- Optionally runs `redist\VC_redist.x64.exe` if that file is present.
- Keeps user data out of `Program Files`:
  - settings and activation: `%APPDATA%\Aerovyx\Moonlight Studio`
  - downloaded models, portable Python, FFmpeg, and the per-engine Python
    environments:
    `%LOCALAPPDATA%\Moonlight Studio\engines`

On uninstall the app, shortcuts, and camera registration are removed. A
prompt then asks separately whether to delete:

- the engines folder (`%LOCALAPPDATA%\Moonlight Studio\engines`, containing
  models, the portable Python runtime, FFmpeg, and each engine's `.venv`), and
- settings plus activation (`%APPDATA%\Aerovyx\Moonlight Studio`).

Neither is selected by default beyond the engines checkbox, which is
pre-ticked only when that folder exists. A **silent** uninstall (`/SILENT` or
`/VERYSILENT`) never deletes either: the prompt is skipped so an automated
deploy cannot destroy a user's multi-gigabyte downloads.

## Prerequisites

1. Flutter SDK with Windows desktop support.
2. Visual Studio Build Tools (C++ workload) + Windows SDK for the virtual
   camera and `signtool.exe`.
3. Inno Setup 6.6 or newer (6.x or 7.x):

   ```powershell
   winget install --id JRSoftware.InnoSetup -e
   ```

   `build-installer.ps1` looks for 6.x and 7.x installs under `Program Files`
   and `%LOCALAPPDATA%\Programs`; pass `-InnoCompiler` to point at another
   `ISCC.exe`.

## Build

```powershell
# Full build: vcam, Flutter release, stage, compile
powershell -ExecutionPolicy Bypass -File installer\build-installer.ps1

# Reuse an existing build/DLL (faster while iterating on installer.iss)
powershell -ExecutionPolicy Bypass -File installer\build-installer.ps1 `
    -SkipFlutterBuild -SkipVcamBuild

# Explicit version (defaults to the version in app/pubspec.yaml)
powershell -ExecutionPolicy Bypass -File installer\build-installer.ps1 `
    -Version 1.0.0
```

Output: `installer\dist\MoonlightStudio-<version>-setup.exe`.
`installer\stage` and `installer\dist` are git-ignored.

The script:

1. Builds `native\moonlight-vcam` unless the DLL already exists.
2. Runs `flutter build windows --release`.
3. Copies the release bundle plus `moonlight-vcam.dll` into
   `installer\stage`, and fails if `stage\data` is missing.
4. Stages the Python worker code from `python\` into `stage\python`, skipping
   `__pycache__`, tests, and the multi-gigabyte model weights.
5. Signs the app payload when a certificate is configured (see below).
6. Compiles `installer\moonlight-studio.iss` with ISCC.

The script prints the staged executable's product/company metadata and the
staged Python size so a missing `Runner.rc` change or an accidentally huge
`stage\python` is obvious before packaging.

### What the setup includes

| Included in the setup | Installed later by the model manager |
|---|---|
| Flutter app (`data/`, plugin DLLs, assets) | Model weights and checkouts |
| `moonlight-vcam.dll` | Portable Python fallback (`python-runtime`) |
| Python worker scripts (`python\`) | FFmpeg (`ffmpeg`) |
| `LICENSE`, optional VC++ redist | InSwapper / Beatrice vendor packs |
|  | VB-CABLE audio driver (download + UAC + reboot) |
|  | Per-engine `.venv` packages (`pythonRequirements`) |

`python\` is staged next to the exe so every worker's relative
`python/workers/<engine>/main.py` path resolves from the installed shortcut's
working directory (`{app}`). The optional portable Python fallback, FFmpeg, and
weights are downloaded from the **Models** tab into
`%LOCALAPPDATA%\Moonlight Studio\engines\<id>` (or installed from a local
archive with **Install from file**). A compatible system Python is used first;
the portable runtime is only needed when the PC has no Python 3.10–3.12, or for
the Wav2Lip/MuseTalk 3.11 pins. MeanVC2, Wav2Lip, LivePortrait, and both
Beatrice 2 packages install their files with one button: the catalog pins their
checkpoints, and MeanVC2 also uses a 1.3 KB WavLM config staged under
`assets/models/meanvc2/`. Wav2Lip's per-frame streaming adapter is still
unfinished, so installing its checkpoint does not make that engine ready yet.
The **VB-CABLE** entry downloads the official driver pack, verifies it, and
opens the signed vendor setup through UAC; the app detects the `CABLE` device
after the required reboot. The app bundle does **not** include the
multi-gigabyte weights in the setup.

After the engine files are installed, **Set up Python** in Models creates
`engines\<installDir>\.venv` and pip-installs the engine's
`python/requirements/<stem>.txt`. Each engine gets its own environment because
their pins conflict (Wav2Lip's numpy 1.17 vs LivePortrait's 1.26). The
environment lives inside the engine folder, so **Delete** and the uninstaller
remove it with the model; **Remove Python** deletes it alone.

At runtime the app resolves, in order:

1. An explicitly configured path (engine settings, or `-Python` in dev).
2. The engine's managed environment
   (`engines\<installDir>\.venv\Scripts\python.exe`) when Models created it.
3. The repository `.venv` found above the working directory (dev only).
4. `%LOCALAPPDATA%\Moonlight Studio\engines\python-runtime\python.exe`.
5. `{app}\runtime\python\python.exe` when a build bundles its own runtime.
6. Bare `python` on `PATH`.

FFmpeg follows the same idea: `{app}\runtime\ffmpeg\bin\ffmpeg.exe`, then
`%LOCALAPPDATA%\Moonlight Studio\engines\ffmpeg\bin\ffmpeg.exe`, then `ffmpeg`
on `PATH`. So a developer machine keeps using its own environment, a clean
machine can install everything from the Models tab, and an admin can still
ship a fully bundled build later without code changes.

### Bundling the Visual C++ runtime

The setup can install the Microsoft Visual C++ 2015–2022 x64 runtime first.
Download it once from <https://aka.ms/vs/17/release/vc_redist.x64.exe> and save
it as:

```
installer\redist\VC_redist.x64.exe
```

`installer\redist` is git-ignored. The `[Files]` entry is optional
(`skipifsourcedoesntexist`), so builds still compile without it and assume the
runtime is already present. On a clean Windows 10/11 image, bundling it avoids
a missing `VCRUNTIME140.dll`/`MSVCP140.dll` startup failure.

## Code signing

Signing is optional and controlled entirely by environment variables:

| Variable | Purpose |
|---|---|
| `MOONLIGHT_SIGN_PFX` | Path to a `.pfx` certificate |
| `MOONLIGHT_SIGN_PFX_PASSWORD` | Password for that `.pfx` |
| `MOONLIGHT_SIGN_SUBJECT` | Alternatively, a subject name from the certificate store |
| `MOONLIGHT_SIGN_TIMESTAMP` | RFC 3161 timestamp URL (defaults to DigiCert; `none` skips timestamping) |

```powershell
$env:MOONLIGHT_SIGN_PFX = 'C:\certs\aerovyx.pfx'
$env:MOONLIGHT_SIGN_PFX_PASSWORD = '...'
powershell -ExecutionPolicy Bypass -File installer\build-installer.ps1
```

When either `MOONLIGHT_SIGN_PFX` or `MOONLIGHT_SIGN_SUBJECT` is set, the app
executable, the camera DLL, the setup, and the uninstaller are signed with
`signtool.exe`. `installer\sign-file.ps1` also works standalone:

```powershell
powershell -ExecutionPolicy Bypass -File installer\sign-file.ps1 -File path\to\file.exe
```

### Self-signed certificates (free, local builds)

If you do not have a CA-issued certificate yet, ask the build to make one:

```powershell
powershell -ExecutionPolicy Bypass -File installer\build-installer.ps1 -SelfSign
```

This creates `installer\certs\self-signed.pfx` (password `moonlight-dev`,
git-ignored) on first use and reuses it afterwards. The certificate is
generated into `Cert:\CurrentUser\My` with the code-signing EKU and can be
regenerated explicitly:

```powershell
powershell -ExecutionPolicy Bypass -File installer\create-self-signed-cert.ps1 -Force
```

A self-signed signature proves the files were not modified after signing, but
**Windows does not trust it by default**, so SmartScreen still warns and the
publisher shows as unknown. That is enough for verifying the installer flow on
your own machines, not for shipping to customers.

To silence the warning on a test machine, trust the certificate once (admin):

```powershell
Import-Certificate -FilePath installer\certs\self-signed.cer `
    -CertStoreLocation Cert:\LocalMachine\Root
```

### Free options for public releases

- **SignPath.io** signs open-source projects for free through their OSS
  program; it is the usual route for a free, publicly trusted signature.
- **Azure Trusted Signing** is inexpensive but still requires an Azure
  subscription, a verified identity, and a three-year history for the
  publisher.
- Some CAs sell a discounted "open source developer" certificate, but there is
  no zero-cost CA-issued code-signing certificate.

Without a trusted certificate Windows SmartScreen will warn until the app
builds reputation.

## Installer script notes

- `MinVersion=10.0.19045` (Windows 10 22H2) matches
  `docs/hardware-requirements.md`.
- `ArchitecturesAllowed=x64compatible` deliberately excludes 32-bit Windows;
  x64 apps run on x64 and (via emulation) Arm64 Windows 11. The camera filter
  and the Flutter engine are x64-only, so true x64 Windows remains the
  supported target.
- `CreateCustomForm` changed in Inno Setup 6.6 (the client size is now a
  constructor argument and read-only). The script branches on `PREPROCVER` (the
  encoded compiler version), so it compiles with both API shapes.
- `VersionInfoVersion` needs four numeric parts, so `build-installer.ps1`
  converts `1.0.0` to `1.0.0.0`.

## Models and the download manager

The app's **Models** tab installs local engines under
`%LOCALAPPDATA%\Moonlight Studio\engines\<model-id>`. `app\assets\models\catalog.json`
lists each entry, the files required to consider it installed, and the
settings field its path is written to.

The published catalog fills **Download** URLs for the runtime entries
(FFmpeg and the optional portable Python fallback), Seed-VC, MeanVC2, Wav2Lip,
the ONNX face tracker, InSwapper, LivePortrait, both Beatrice 2 packages, and
VB-CABLE. Each URL is pinned to a version and verified by SHA-256. An entry can
list several `download` items, which is how MeanVC2, the face tracker,
InSwapper, and LivePortrait combine separate files; each item may set `into` to
place its files in a subfolder (for example `models/buffalo_l`), and an item may
use `asset` to copy a small file from the app bundle instead of the network.
Vendor-gated downloads can set `referer` so the request carries the vendor page,
which is required by Beatrice 2's storage host.

A driver entry adds an `installer` block (`executable`, `elevated`, `reboot`)
and a `detect` block (`kind: soundDevice`, `match: CABLE`). The manager
downloads and verifies the package, extracts it to a temporary staging folder,
runs the vendor executable, deletes the staging files, and reports the entry as
installed when the matching Windows device appears. VB-CABLE is the first entry
that uses this path; it cannot be installed silently because Windows requires
UAC and a reboot for a kernel audio driver.

**Python runtime** is detected rather than forced. If the PC already has a
compatible Python (3.10–3.12), engine setup uses it and never downloads the
portable archive. The portable 3.11 build is only a fallback, and it remains
required for Wav2Lip and MuseTalk, whose pins stop at 3.11. **MuseTalk** is the
only remaining entry with no working one-click inference path, so it still
shows **Install from file** and a **Get files** link.

To publish or update a bundle:

1. Host the archive or file and compute its SHA-256.
2. Fill in `url`, `sha256`, `format` (`zip`, `tar.gz`, or `file`), and
   `fileName` (single files only) in `catalog.json`. Add `into` when the files
   belong in a subfolder. Use an array for several downloads.
3. Rebuild the app. SHA-256 mismatches abort before anything is extracted.

Entries that need packages also declare `pythonRequirements` (the stem of
`python/requirements/<stem>.txt`) and `pythonSizeMb` for the button label. The
app installs those packages into `engines\<installDir>\.venv` through
**Set up Python**, then launches the worker with that interpreter. The worker
scripts themselves are staged by the setup, so an engine only needs its model
files and its environment.

Installs are staged in `engines\.staging` and completed by an atomic rename;
a single wrapper folder in the archive is flattened so engine paths point at
the checkout root. Deleting a model from the Models tab removes its folder
and clears the matching path in Settings if it pointed inside that folder.

The `liveportrait` entry downloads the public ONNX exports and the InsightFace
detector, and verifies the files the worker actually loads. The app points it
at the managed folder through `MOONLIGHT_LIVEPORTRAIT_WEIGHTS`. The worker
discovers each graph's input and output names at load time, so the public
mirror's names (`img`, `feature_3d`, `kp_source`, `kp_driving`, `879`) and a
locally exported set (`image`, `feature`, `source_keypoints`, `warped_feature`)
both work. Wav2Lip now downloads `wav2lip_gan.pth` through the catalog; the app
passes `MOONLIGHT_WAV2LIP_CHECKPOINT`, and the worker prefers that copy with a
bundled fallback. Its per-frame streaming pre/post-processing is still
unfinished, so the engine continues to report that it is not ready.

The default ONNX face tracker uses the separate `face-tracker` entry, which
installs only `models/buffalo_l/det_10g.onnx` and `2d106det.onnx` (~21 MB) and
passes the folder as `MOONLIGHT_FACE_TRACKER_WEIGHTS`. Installing the larger
`liveportrait` pack satisfies the tracker too, because the app falls back to
its `insightface/` folder.
