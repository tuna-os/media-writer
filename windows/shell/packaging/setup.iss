#ifndef SourceDir
  #error SourceDir is required
#endif
#ifndef OutputDir
  #error OutputDir is required
#endif
#ifndef BrandId
  #error BrandId is required
#endif
#ifndef ProductName
  #error ProductName is required
#endif
#ifndef Publisher
  #error Publisher is required
#endif
#ifndef BuildId
  #error BuildId is required
#endif
#ifndef Version
  #error Version is required
#endif
#ifndef OutputBaseName
  #error OutputBaseName is required
#endif

; The "Write a USB installer" mode runs the media helper beside
; Wootc.Shell.exe, and the helper runs its image engine (ISO builds) from
; beside itself. The package job copies both into SourceDir before the
; manifest is written, so it records them like every other file.
; tunaos-media-write-medium.exe (cell links) has no pinned build source until
; tuna-os/tacklebox#512 merges: the [Files] wildcard ships it when the package
; holds it, and without it a cell link fails with the helper's own message.
#if !FileExists(AddBackslash(SourceDir) + "tunaos-media-helper.exe")
  #error SourceDir lacks tunaos-media-helper.exe
#endif
#if !FileExists(AddBackslash(SourceDir) + "tunaos-media-engine.exe")
  #error SourceDir lacks tunaos-media-engine.exe
#endif

[Setup]
AppId=wootc-native-{#BrandId}
AppName={#ProductName}
AppVersion={#Version}
AppPublisher={#Publisher}
DefaultDirName={autopf}\wootc Native\{#BrandId}
DefaultGroupName={#ProductName}
DisableDirPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
OutputDir={#OutputDir}
OutputBaseFilename={#OutputBaseName}
Compression=lzma2
SolidCompression=yes
CloseApplications=no
RestartApplications=no
UninstallDisplayIcon={app}\bundle\Wootc.Shell.exe
UninstallDisplayName={#ProductName}

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}\bundle"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#ProductName}"; Filename: "{app}\bundle\Wootc.Shell.exe"

; tunaos-media-writer://build?target=… links from the website open the
; writer (helper/PROTOCOL.md "Opening the app on a target"). HKLM because
; setup is per-machine; uninstall removes the key while it still names
; this package's shell.
[Registry]
Root: HKLM; Subkey: "Software\Classes\tunaos-media-writer"; ValueType: string; ValueName: ""; ValueData: "URL:Escape Hatch"
Root: HKLM; Subkey: "Software\Classes\tunaos-media-writer"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKLM; Subkey: "Software\Classes\tunaos-media-writer\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: """{app}\bundle\Wootc.Shell.exe"",0"
Root: HKLM; Subkey: "Software\Classes\tunaos-media-writer\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\bundle\Wootc.Shell.exe"" ""%1"""

; A setup package owns only its protected shell bundle and the link scheme
; above. Linux state lives in
; C:\wootc and is removed by the shell's explicit uninstall flow, not by this
; Windows package removal.

[Code]
function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  Result := '';
  if DirExists(ExpandConstant('{app}')) then
    Result := '{#ProductName} is already installed. Uninstall it in Settings > Apps > Installed apps, then run this setup again.';
end;

const
  UrlProtocolKey = 'Software\Classes\tunaos-media-writer';

// Another brand's setup may have registered the scheme since; its key stays.
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Command: String;
begin
  if CurUninstallStep = usUninstall then
    if RegQueryStringValue(HKLM, UrlProtocolKey + '\shell\open\command', '', Command) and
       (CompareText(Command, '"' + ExpandConstant('{app}') + '\bundle\Wootc.Shell.exe" "%1"') = 0) then
      RegDeleteKeyIncludingSubkeys(HKLM, UrlProtocolKey);
end;
