; Inno Setup script — builds a per-user Windows installer around dist\CanvasArchive.exe
;   iscc packaging\windows\CanvasArchive.iss /DAppVersion=0.1.0
#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif

[Setup]
AppId={{6D7B9A52-2F0B-4C0F-9C1E-5B7F6E0A1C11}
AppName=CanvasArchive
AppVersion={#AppVersion}
AppPublisher=CanvasArchive
DefaultDirName={autopf}\CanvasArchive
DefaultGroupName=CanvasArchive
PrivilegesRequired=lowest
OutputDir=..\..\dist
OutputBaseFilename=CanvasArchive-{#AppVersion}-windows-setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayIcon={app}\CanvasArchive.exe
SetupIconFile=..\..\build\icons\app.ico

[Files]
Source: "..\..\dist\CanvasArchive.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\docs\GUIDE.md"; DestDir: "{app}"; DestName: "Guide.md"; Flags: ignoreversion

[Icons]
Name: "{group}\CanvasArchive"; Filename: "{app}\CanvasArchive.exe"
Name: "{autodesktop}\CanvasArchive"; Filename: "{app}\CanvasArchive.exe"; Tasks: desktopicon

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"

[Run]
Filename: "{app}\CanvasArchive.exe"; Description: "Open CanvasArchive"; Flags: nowait postinstall skipifsilent
