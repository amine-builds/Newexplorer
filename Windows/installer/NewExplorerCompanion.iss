; NewExplorer Companion for Windows: one setup file with the window (NewExplorerCompanion.exe, Tauri 2 on
; WebView2) and the engine, newexplorer-companion.exe. Installs for the current user, so it needs no
; administrator rights. Windows 11 already has WebView2; on a PC without it, setup installs it first with
; Microsoft's WebView2 installer. Built by CI with Inno Setup 6.

#define AppVersion "1.0.56"
#define Root "..\.."

[Setup]
AppId={{5B7E2A91-3C4D-4F6E-9A1B-2C8D7E6F5A40}
AppName=NewExplorer Companion
AppVersion={#AppVersion}
AppVerName=NewExplorer Companion {#AppVersion}
AppPublisher=NewExplorer
VersionInfoVersion={#AppVersion}.0
DefaultDirName={localappdata}\Programs\NewExplorer Companion
DefaultGroupName=NewExplorer Companion
DisableProgramGroupPage=yes
DisableDirPage=auto
PrivilegesRequired=lowest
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

[Icons]
Name: "{autoprograms}\NewExplorer Companion"; Filename: "{app}\NewExplorerCompanion.exe"
Name: "{autodesktop}\NewExplorer Companion"; Filename: "{app}\NewExplorerCompanion.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "NewExplorerCompanion"; ValueData: """{app}\newexplorer-companion.exe"" --background"; Tasks: startup

[Run]
Filename: "{tmp}\MicrosoftEdgeWebview2Setup.exe"; Parameters: "/silent /install"; StatusMsg: "Installing Microsoft Edge WebView2…"; Flags: waituntilterminated; Check: NeedsWebView2
Filename: "{app}\NewExplorerCompanion.exe"; Description: "Open NewExplorer Companion"; Flags: nowait postinstall skipifsilent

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

// An older Companion (installed or the portable .exe) may be running in the tray; stop it so its files
// can be replaced and the new one owns the USB connection.
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Code: Integer;
begin
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM NewExplorerCompanion.exe', '', SW_HIDE, ewWaitUntilTerminated, Code);
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM newexplorer-companion.exe', '', SW_HIDE, ewWaitUntilTerminated, Code);
  Result := '';
end;

// Settings can switch Start with Windows on later; uninstalling removes it either way.
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
    RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'NewExplorerCompanion');
end;
