#if Arch == "x64"
#define TargetArch "x64compatible"
#elif Arch == "arm64"
#define TargetArch "arm64"
#else
#error Unsupported target architecture
#endif

[Setup]
AppId={{55885F8C-09DF-403D-8C01-3C581A3D3DFA}
AppName=筝序 · Kiteclef
AppPublisher=Kiteclef
SetupIconFile=..\..\assets\brand\exports\windows\kiteclef.ico
AppVersion={#ProductVersion}
VersionInfoVersion={#ProductVersion}
VersionInfoProductName=筝序 · Kiteclef
VersionInfoProductVersion={#ProductVersion}
DefaultDirName={localappdata}\Programs\Kiteclef
DefaultGroupName=筝序 · Kiteclef
UninstallDisplayIcon={app}\Kiteclef.ico
PrivilegesRequired=lowest
ArchitecturesAllowed={#TargetArch}
ArchitecturesInstallIn64BitMode={#TargetArch}
MinVersion=10.0.17763
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\筝序 · Kiteclef"; Filename: "{app}\remote_desktop.exe"; IconFilename: "{app}\Kiteclef.ico"

[Run]
Filename: "{app}\remote_desktop.exe"; Description: "打开筝序 · Kiteclef"; Flags: postinstall nowait skipifsilent unchecked
