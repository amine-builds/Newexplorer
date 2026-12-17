; NewExplorer Companion for Windows: one setup file with the window (NewExplorerCompanion.exe, Tauri 2 on
; WebView2) and the engine, newexplorer-companion.exe. Since build 57 it installs in
; C:\Program Files\NewExplorer Companion, so setup asks for administrator rights. An older copy installed
; for the user (AppData\Local\Programs) is closed and uninstalled first. Settings stay in
; %APPDATA%\NewExplorer. The Companion itself always runs as the user, never as administrator.
; Windows 11 already has WebView2; on a PC without it, setup installs it first with Microsoft's
; WebView2 installer. Built by CI with Inno Setup 6.

#define AppVersion "2.0.75"
#define Root "..\.."

[Setup]
AppId={{5B7E2A91-3C4D-4F6E-9A1B-2C8D7E6F5A40}
AppName=NewExplorer Companion
AppVersion={#AppVersion}
AppVerName=NewExplorer Companion {#AppVersion}
AppPublisher=NewExplorer
VersionInfoVersion={#AppVersion}.0
DefaultDirName={autopf}\NewExplorer Companion
DefaultGroupName=NewExplorer Companion
DisableProgramGroupPage=yes
DisableDirPage=yes
PrivilegesRequired=admin
; Start with Windows is set for the person installing (HKCU), on purpose.
UsedUserAreasWarning=no
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
WizardStyle=modern
SetupIconFile={#Root}\Companion\assets\newexplorer.ico
UninstallDisplayIcon={app}\NewExplorerCompanion.exe
UninstallDisplayName=NewExplorer Companion
OutputDir={#Root}\output-companion
OutputBaseFilename=NewExplorer-Companion-Setup
Compression=lzma2/ultra64
SolidCompression=yes
CloseApplications=yes
RestartApplications=no

[Tasks]
Name: "startup"; Description: "Start with Windows (runs quietly in the tray, so your iPhone connects as soon as you plug it in)"; GroupDescription: "Options:"
Name: "desktopicon"; Description: "Add a desktop shortcut"; GroupDescription: "Options:"; Flags: unchecked

[Files]
Source: "{#Root}\build\windows-app\NewExplorerCompanion.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#Root}\build\windows-app\MicrosoftEdgeWebview2Setup.exe"; DestDir: "{tmp}"; Flags: deleteafterinstall; Check: NeedsWebView2
Source: "{#Root}\output-companion\newexplorer-companion.exe"; DestDir: "{app}"; Flags: ignoreversion
; Build 64: the STEP and IGES reader for the 3D view, and Open CASCADE's licence.
Source: "{#Root}\build\windows-app\nx-cad.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#Root}\build\windows-app\LICENSE_LGPL_21.txt"; DestDir: "{app}\licenses\occt"; Flags: ignoreversion
Source: "{#Root}\build\windows-app\OCCT_LGPL_EXCEPTION.txt"; DestDir: "{app}\licenses\occt"; Flags: ignoreversion
; Build 66: the OpenSCAD reader's mesh libraries and their licences.
Source: "{#Root}\build\windows-app\LICENSE_Manifold.txt"; DestDir: "{app}\licenses\manifold"; Flags: ignoreversion
Source: "{#Root}\build\windows-app\LICENSE_Clipper2.txt"; DestDir: "{app}\licenses\clipper2"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\NewExplorer Companion"; Filename: "{app}\NewExplorerCompanion.exe"
Name: "{autodesktop}\NewExplorer Companion"; Filename: "{app}\NewExplorerCompanion.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "NewExplorerCompanion"; ValueData: """{app}\newexplorer-companion.exe"" --background"; Tasks: startup

[Run]
Filename: "{tmp}\MicrosoftEdgeWebview2Setup.exe"; Parameters: "/silent /install"; StatusMsg: "Installing Microsoft Edge WebView2…"; Flags: waituntilterminated; Check: NeedsWebView2
; runasoriginaluser: the Companion opens as the person, not as administrator (dragging files in
; from File Explorer doesn't work into a window that runs as administrator).
Filename: "{app}\NewExplorerCompanion.exe"; Description: "Open NewExplorer Companion"; Flags: nowait postinstall skipifsilent runasoriginaluser

[InstallDelete]
; What an update from the iPhone may leave beside the engine.
Type: files; Name: "{app}\newexplorer-companion.exe.old*"
Type: files; Name: "{app}\newexplorer-companion.exe.update-*.tmp"

[UninstallDelete]
Type: files; Name: "{app}\newexplorer-companion.exe.old*"
Type: files; Name: "{app}\newexplorer-companion.exe.update-*.tmp"

[UninstallRun]
Filename: "{sys}\taskkill.exe"; Parameters: "/F /IM NewExplorerCompanion.exe"; Flags: runhidden; RunOnceId: "StopWindow"
Filename: "{sys}\taskkill.exe"; Parameters: "/F /IM newexplorer-companion.exe"; Flags: runhidden; RunOnceId: "StopEngine"

[Code]
// WebView2 counts as installed when its version is registered for the machine or for this user.
function WebView2Version(Root: Integer; Key: String): String;
begin
  if not RegQueryStringValue(Root, Key, 'pv', Result) then Result := '';
end;

function NeedsWebView2: Boolean;
var
  V: String;
begin
  V := WebView2Version(HKLM, 'SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}');
  if (V = '') or (V = '0.0.0.0') then
    V := WebView2Version(HKCU, 'Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}');
  Result := (V = '') or (V = '0.0.0.0');
end;

const
  UninstallKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{5B7E2A91-3C4D-4F6E-9A1B-2C8D7E6F5A40}_is1';
  RunKey = 'Software\Microsoft\Windows\CurrentVersion\Run';

// Build 57: the version already installed, in Program Files or (builds up to 56) for the user only.
function InstalledVersion: String;
begin
  if not RegQueryStringValue(HKLM64, UninstallKey, 'DisplayVersion', Result) then
    if not RegQueryStringValue(HKCU, UninstallKey, 'DisplayVersion', Result) then
      Result := '';
end;

function UpdateLine: String;
var
  Old: String;
begin
  Old := InstalledVersion;
  if Old = '' then
    Result := ''
  else if Old = '{#AppVersion}' then
    Result := 'Reinstalling NewExplorer Companion {#AppVersion}.'
  else
    Result := 'Updating NewExplorer Companion from ' + Old + ' to {#AppVersion}.';
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  if (CurPageID = wpReady) and (UpdateLine <> '') then
  begin
    WizardForm.PageNameLabel.Caption := 'Ready to update';
    WizardForm.PageDescriptionLabel.Caption := UpdateLine + ' Your settings and shared folder stay as they are.';
    WizardForm.NextButton.Caption := 'Update';
  end;
end;

function UpdateReadyMemo(Space, NewLine, MemoUserInfoInfo, MemoDirInfo, MemoTypeInfo,
  MemoComponentsInfo, MemoGroupInfo, MemoTasksInfo: String): String;
begin
  Result := '';
  if UpdateLine <> '' then
    Result := UpdateLine + NewLine + 'Your settings, PIN pairing and shared folder stay as they are.' + NewLine + NewLine;
  if MemoDirInfo <> '' then Result := Result + MemoDirInfo + NewLine + NewLine;
  if MemoTasksInfo <> '' then Result := Result + MemoTasksInfo;
end;

function SameFolder(A, B: String): Boolean;
begin
  Result := CompareText(RemoveBackslashUnlessRoot(A), RemoveBackslashUnlessRoot(B)) = 0;
end;

// Builds up to 56 installed for the user in AppData\Local\Programs. Uninstall that copy (it also
// removes the files of the older window app from builds 50 to 54), then remove its folder if
// anything is left. Settings live in %APPDATA%\NewExplorer and are kept.
procedure RemoveUserInstall;
var
  Uninstaller, Folder, OldFolder: String;
  Code, I: Integer;
begin
  OldFolder := ExpandConstant('{localappdata}\Programs\NewExplorer Companion');
  if not RegQueryStringValue(HKCU, UninstallKey, 'InstallLocation', Folder) then Folder := '';
  if RegQueryStringValue(HKCU, UninstallKey, 'UninstallString', Uninstaller) then
  begin
    Uninstaller := RemoveQuotes(Uninstaller);
    Log('Uninstalling the copy installed for the user: ' + Uninstaller);
    if FileExists(Uninstaller) then
    begin
      Exec(Uninstaller, '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART', '', SW_HIDE, ewWaitUntilTerminated, Code);
      // The uninstaller hands over to a copy of itself and returns at once; wait until it's done.
      I := 0;
      while (I < 60) and (RegKeyExists(HKCU, UninstallKey) or FileExists(Uninstaller)) do
      begin
        Sleep(500);
        I := I + 1;
      end;
    end;
    RegDeleteKeyIncludingSubkeys(HKCU, UninstallKey);
  end;
  if (Folder = '') or SameFolder(Folder, OldFolder) then
    if DirExists(OldFolder) then
    begin
      Log('Removing what is left in ' + OldFolder);
      DelTree(OldFolder, True, True, True);
    end;
end;

// An older Companion (installed or the portable .exe) may be running in the tray; stop it so its files
// can be replaced and the new one owns the USB connection. Then remove the copy installed for the user.
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Code: Integer;
begin
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM NewExplorerCompanion.exe', '', SW_HIDE, ewWaitUntilTerminated, Code);
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM newexplorer-companion.exe', '', SW_HIDE, ewWaitUntilTerminated, Code);
  RemoveUserInstall;
  Result := '';
end;

// Start with Windows unticked: remove the entry, so no older copy starts at sign-in. Ticked, the
// [Registry] line above points it to the engine in Program Files.
procedure CurStepChanged(CurStep: TSetupStep);
begin
  if (CurStep = ssPostInstall) and not WizardIsTaskSelected('startup') then
    RegDeleteValue(HKEY_CURRENT_USER, RunKey, 'NewExplorerCompanion');
end;

// Settings can switch Start with Windows on later; uninstalling removes it either way.
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
    RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'NewExplorerCompanion');
end;
