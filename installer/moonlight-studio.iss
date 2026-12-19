; Moonlight Studio installer (Inno Setup 6.6+ or 7).
;
; Build with installer\build-installer.ps1 so the Flutter bundle, the native
; virtual camera DLL, and the optional code-signing certificate are staged and
; passed in. Running ISCC directly works only if #StageDir already exists.

#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif
#ifndef AppVersionQuad
  #define AppVersionQuad "1.0.0.0"
#endif
#ifndef StageDir
  #define StageDir "stage"
#endif

#define AppName "Moonlight Studio"
#define AppPublisher "Aerovyx"
#define AppUrl "https://moonlight.aerovyx.net"
#define AppExeName "moonlight_studio.exe"
#define AppProcessName "moonlight_studio"
#define VcamDll "moonlight-vcam.dll"

[Setup]
AppId={{8F3D2A64-7C1B-4E9A-9C2F-3B7E5D1A6C48}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher={#AppPublisher}
AppPublisherURL={#AppUrl}
AppSupportURL={#AppUrl}/requirements
AppUpdatesURL={#AppUrl}/pricing
VersionInfoVersion={#AppVersionQuad}
VersionInfoCompany={#AppPublisher}
VersionInfoDescription={#AppName} Setup
VersionInfoProductName={#AppName}
VersionInfoProductVersion={#AppVersionQuad}
VersionInfoCopyright=Copyright 2026 Aerovyx
DefaultDirName={autopf}\Moonlight Studio
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
OutputDir=dist
OutputBaseFilename=MoonlightStudio-{#AppVersion}-setup
SetupIconFile=..\app\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExeName}
UninstallDisplayName={#AppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=admin
CloseApplications=yes
RestartApplications=no
MinVersion=10.0.19045

#ifdef SignToolName
SignTool={#SignToolName}
SignedUninstaller=yes
#endif

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional shortcuts:"; Flags: unchecked

[Files]
Source: "{#StageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
; Optional Microsoft Visual C++ redistributable. Drop VC_redist.x64.exe into
; installer\redist to bundle it; the setup is idempotent when it is present.
Source: "redist\VC_redist.x64.exe"; DestDir: "{tmp}"; Flags: deleteafterinstall skipifsourcedoesntexist

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExeName}"; WorkingDir: "{app}"
Name: "{commondesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{tmp}\VC_redist.x64.exe"; Parameters: "/install /quiet /norestart"; StatusMsg: "Installing the Microsoft Visual C++ runtime..."; Flags: waituntilterminated; Check: FileExists(ExpandConstant('{tmp}\VC_redist.x64.exe'))
Filename: "{sys}\regsvr32.exe"; Parameters: "/s ""{app}\{#VcamDll}"""; StatusMsg: "Registering the Moonlight virtual camera..."; Flags: runhidden waituntilterminated; Check: FileExists(ExpandConstant('{app}\{#VcamDll}'))
Filename: "{app}\{#AppExeName}"; Description: "Launch {#AppName}"; WorkingDir: "{app}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{sys}\regsvr32.exe"; Parameters: "/u /s ""{app}\{#VcamDll}"""; Flags: runhidden waituntilterminated skipifdoesntexist; RunOnceId: "UnregisterMoonlightVcam"

[UninstallDelete]
Type: filesandordirs; Name: "{app}\logs"
Type: files; Name: "{app}\*.log"

[Code]
var
  DeleteModels: Boolean;
  DeleteSettings: Boolean;
  RestartRequested: Boolean;
  UninstallLogPath: String;
  UninstallLogDir: String;

// Append one timestamped line to a debug log written during install and
// UNINSTALL. If an uninstall ever misbehaves on a user machine (wizard
// never appears, Error 32), this file shows exactly which step ran last,
// so the failure can be diagnosed without a remote session. Lives next to
// the settings when that folder exists, otherwise in {tmp}.
// Never let logging abort the setup: LoadFromFile raises on a missing
// file, and SaveToFile raises when the folder is gone, so both are
// guarded by existence checks.
procedure LogUninstall(const Msg: String);
var
  SL: TStringList;
begin
  if UninstallLogPath = '' then begin
    UninstallLogDir :=
      ExpandConstant('{userappdata}\Aerovyx\Moonlight Studio');
    if not DirExists(UninstallLogDir) then
      UninstallLogDir := ExpandConstant('{tmp}');
    UninstallLogPath := UninstallLogDir + '\moonlight-uninstall.log';
  end;
  if not DirExists(UninstallLogDir) then
    Exit;
  SL := TStringList.Create();
  try
    if FileExists(UninstallLogPath) then
      SL.LoadFromFile(UninstallLogPath);
    SL.Add(GetDateTimeString('yyyy-mm-dd hh:nn:ss', '-', ':') + ' ' + Msg);
    SL.SaveToFile(UninstallLogPath);
  finally
    SL.Free();
  end;
end;

// Fresh-install settings reset: delete settings.json only, keep
// license.json. Runs during install (CurStepChanged ssPostInstall) so an
// upgrade/reinstall picks up new code defaults instead of stale persisted
// values (e.g. old cloud width/fps/maxInFlightFrames). Silent installs and
// upgrades alike: the user's activation is untouched either way.
procedure DeleteSettingsFileOnly();
var
  Dirs: array[0..1] of String;
  I: Integer;
begin
  Dirs[0] := ExpandConstant('{userappdata}\Aerovyx\Moonlight Studio');
  Dirs[1] := ExpandConstant('{userappdata}\com.example\moonlight_studio');
  for I := 0 to 1 do
    if DirExists(Dirs[I]) then
      DeleteFile(Dirs[I] + '\settings.json');
end;

// Ask (once) to restart Windows so any background Moonlight processes
// (orphaned Python workers, FFmpeg captures, the virtual camera driver
// registration) are fully torn down. Shown at the end of UNINSTALL only:
// a fresh install has nothing running to tear down, and an upgrade is
// already handled by CloseApplications + PrepareToInstall. Declining is
// fine: PrepareToInstall already killed the tree.
function AskRestartWindows(): Boolean;
var
  Answer: Integer;
  ResultCode: Integer;
begin
  Answer := MsgBox(
    '{#AppName} recommends restarting Windows now to make sure no ' +
    'background process is left running (voice workers, capture ' +
    'helpers, or the virtual camera).' + #13#10#13#10 +
    'Restart now?',
    mbConfirmation, MB_YESNO);
  Result := Answer = IDYES;
  RestartRequested := Result;
  if Result then
 // Actually restart. The previous version only recorded the answer and
 // never acted on it, so clicking "Yes" did nothing. The delay lets
 // uninstaller finish its post-uninstall cleanup (shortcut/registry
 // removal, self-deletion) before Windows starts shutting down; 5s
 // was not enough on slower disks and could interrupt the cleanup.
    Exec(ExpandConstant('{sys}\shutdown.exe'),
      '/r /t 20 /c "Moonlight Studio"', '', SW_HIDE, ewNoWait, ResultCode);
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
  begin
    DeleteSettingsFileOnly();
  end;
end;

// The uninstall is administrative: it must stop everything Moonlight
// spawned before any file is removed. Without this, an orphaned Python
// voice worker or FFmpeg capture keeps running after the uninstall (and
// can hold locks on files being deleted). PrepareToInstall runs before
// the uninstall starts, for both interactive and silent uninstalls.
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ResultCode: Integer;
begin
  LogUninstall('PrepareToInstall: start');

  // Kill the app and its whole process tree (FFmpeg children included).
  Exec(ExpandConstant('{cmd}'),
    '/C taskkill /F /IM {#AppExeName} /T', '', SW_HIDE,
    ewWaitUntilTerminated, ResultCode);
  LogUninstall('PrepareToInstall: taskkill rc=' + IntToStr(ResultCode));

  // taskkill returns while the tree is still dying; a process that has
  // not exited yet keeps its executable and DLL handles open, and the
  // file deletion then fails with "Error 32: the process cannot access
  // the file because it is being used by another process". Wait,
  // bounded, until the app is really gone before deleting anything.
  Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
    '-NoProfile -NonInteractive -Command "Wait-Process -Name {#AppProcessName} -Timeout 15 -ErrorAction SilentlyContinue"',
    '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  LogUninstall('PrepareToInstall: wait rc=' + IntToStr(ResultCode));

  // Kill Python workers and portable-runtime processes whose command line
  // or executable path belongs to Moonlight, wherever they run from:
  // staged workers under {app}\python\workers, user-checkout venvs running
  // those scripts, and anything under {localappdata}\Moonlight Studio\engines.
  // -OperationTimeout bounds the WMI enumeration: on machines with a stuck
  // WMI service an unbounded Get-CimInstance hangs forever, and since
  // PrepareToInstall runs before the uninstall wizard is shown, the user
  // sees only the UAC prompt and then nothing at all.
  Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
    '-NoProfile -NonInteractive -Command "Get-CimInstance Win32_Process -OperationTimeout 10 | '
    + 'Where-Object { $_.ExecutablePath -like ''*Moonlight Studio\engines*'' '
    + '-or ($_.Name -like ''python*'' -and ( '
    + '$_.CommandLine -like ''*python\workers*'' '
    + '-or $_.CommandLine -like ''*python/workers*'' )) } | '
    + 'ForEach-Object { Stop-Process -Id $_.ProcessId -Force '
    + '-ErrorAction SilentlyContinue }"', '', SW_HIDE,
    ewWaitUntilTerminated, ResultCode);
  LogUninstall('PrepareToInstall: worker kill rc=' + IntToStr(ResultCode));

  Result := '';
  LogUninstall('PrepareToInstall: end');
end;


function DirectorySizeBytes(const Folder: String): Int64;
var
  FindRec: TFindRec;
  Child: String;
  FileBytes: Int64;
begin
  Result := 0;
  if not FindFirst(Folder + '\*', FindRec) then
    Exit;
  try
    repeat
      if (FindRec.Name <> '.') and (FindRec.Name <> '..') then
      begin
        Child := Folder + '\' + FindRec.Name;
        if (FindRec.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
          Result := Result + DirectorySizeBytes(Child)
        else if FileSize64(Child, FileBytes) then
          Result := Result + FileBytes;
      end;
    until not FindNext(FindRec);
  finally
    FindClose(FindRec);
  end;
end;

function HumanSize(Bytes: Int64): String;
begin
  if Bytes >= Int64(1024) * 1024 * 1024 then
    Result := Format('%.1f GB', [Bytes / (1024.0 * 1024.0 * 1024.0)])
  else if Bytes >= Int64(1024) * 1024 then
    Result := Format('%.0f MB', [Bytes / (1024.0 * 1024.0)])
  else
    Result := Format('%d KB', [Bytes div 1024]);
end;

function InitializeUninstall(): Boolean;
var
  Form: TSetupForm;
  Info: TNewStaticText;
  ModelsCheck: TNewCheckBox;
  SettingsCheck: TNewCheckBox;
  OkButton: TNewButton;
  CancelButton: TNewButton;
  ModelsPath: String;
  SettingsPath: String;
  LegacySettingsPath: String;
  ModelsBytes: Int64;
  HaveSettings: Boolean;
begin
  Result := True;
  DeleteModels := False;
  DeleteSettings := False;

  // Silent uninstalls must never delete user models or activation data.
  if UninstallSilent() then
    Exit;

  ModelsPath := ExpandConstant('{localappdata}\Moonlight Studio\engines');
  SettingsPath := ExpandConstant('{userappdata}\Aerovyx\Moonlight Studio');
  LegacySettingsPath := ExpandConstant('{userappdata}\com.example\moonlight_studio');
  LogUninstall('InitializeUninstall: models walk start');
  ModelsBytes := DirectorySizeBytes(ModelsPath);
  LogUninstall('InitializeUninstall: models walk done');
  HaveSettings := DirExists(SettingsPath) or DirExists(LegacySettingsPath);

  // Nothing user-specific to ask about: let the normal uninstaller run.
  if (ModelsBytes = 0) and not HaveSettings then
    Exit;

  // Inno Setup 6.6 made the client size a constructor argument (and read-only
  // afterwards); older versions require assigning ClientWidth/ClientHeight.
  // PREPROCVER is the 32-bit encoded Inno Setup version (docs: Predefined
  // Variables), so this compiles against both API shapes.
#if PREPROCVER >= EncodeVer(6,6,0)
  Form := CreateCustomForm(520, 200, False, False);
#else
  Form := CreateCustomForm();
  Form.ClientWidth := ScaleX(520);
  Form.ClientHeight := ScaleY(200);
#endif
  try
    Form.Caption := 'Uninstall ' + '{#AppName}';
    Form.BorderStyle := bsDialog;
    Form.Position := poScreenCenter;

    Info := TNewStaticText.Create(Form);
    Info.Parent := Form;
    Info.Left := ScaleX(16);
    Info.Top := ScaleY(14);
    Info.Width := ScaleX(488);
    Info.Height := ScaleY(70);
    Info.AutoSize := False;
    Info.WordWrap := True;
    Info.Caption :=
      'The app, the virtual camera registration, and the Start Menu shortcut ' +
      'will be removed.' + #13#10#13#10 +
      'Downloaded models, runtimes (Python, FFmpeg), and settings are stored ' +
      'in your user profile and are kept unless you select them below.';

    ModelsCheck := TNewCheckBox.Create(Form);
    ModelsCheck.Parent := Form;
    ModelsCheck.Left := ScaleX(16);
    ModelsCheck.Top := ScaleY(94);
    ModelsCheck.Width := ScaleX(488);
    ModelsCheck.Height := ScaleY(24);
    ModelsCheck.Caption :=
      'Delete downloaded models, runtimes, and caches (' + HumanSize(ModelsBytes) + ')';
    ModelsCheck.Checked := ModelsBytes > 0;
    ModelsCheck.Enabled := ModelsBytes > 0;

    SettingsCheck := TNewCheckBox.Create(Form);
    SettingsCheck.Parent := Form;
    SettingsCheck.Left := ScaleX(16);
    SettingsCheck.Top := ScaleY(124);
    SettingsCheck.Width := ScaleX(488);
    SettingsCheck.Height := ScaleY(24);
    SettingsCheck.Caption :=
      'Delete settings, including activation (this PC must be activated again). Reinstalls delete settings.json automatically but never license.json';
    SettingsCheck.Checked := False;
    SettingsCheck.Enabled := HaveSettings;

    OkButton := TNewButton.Create(Form);
    OkButton.Parent := Form;
    OkButton.Caption := 'Uninstall';
    OkButton.ModalResult := mrOk;
    OkButton.Default := True;
    OkButton.Left := Form.ClientWidth - ScaleX(190);
    OkButton.Top := Form.ClientHeight - ScaleY(40);
    OkButton.Width := ScaleX(84);
    OkButton.Height := ScaleY(26);

    CancelButton := TNewButton.Create(Form);
    CancelButton.Parent := Form;
    CancelButton.Caption := 'Cancel';
    CancelButton.ModalResult := mrCancel;
    CancelButton.Cancel := True;
    CancelButton.Left := Form.ClientWidth - ScaleX(98);
    CancelButton.Top := Form.ClientHeight - ScaleY(40);
    CancelButton.Width := ScaleX(84);
    CancelButton.Height := ScaleY(26);

    Form.ActiveControl := OkButton;
    if Form.ShowModal() <> mrOk then
    begin
      Result := False;
      Exit;
    end;
    DeleteModels := ModelsCheck.Checked;
    DeleteSettings := SettingsCheck.Checked;
  finally
    Form.Free();
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Root: String;
begin
  if CurUninstallStep = usPostUninstall then
  begin
    // Even if the user kept their settings folder, the old settings.json
    // is stale by definition: uninstall + reinstall should start clean.
    // license.json is deliberately left behind (activation survives).
    DeleteSettingsFileOnly();
  end;

  if CurUninstallStep <> usPostUninstall then
    Exit;

  if DeleteModels then
  begin
    Root := ExpandConstant('{localappdata}\Moonlight Studio');
    DelTree(Root + '\engines', True, True, True);
    DelTree(Root + '\models', True, True, True);
    DelTree(Root + '\cache', True, True, True);
    RemoveDir(Root);
  end;

  if DeleteSettings then
  begin
    DelTree(ExpandConstant('{userappdata}\Aerovyx\Moonlight Studio'), True,
      True, True);
    DelTree(ExpandConstant('{userappdata}\com.example\moonlight_studio'), True,
      True, True);
  end;

  // Ask last, after the files are gone, so the prompt is the final step.
  if not UninstallSilent() then
    AskRestartWindows();
end;
