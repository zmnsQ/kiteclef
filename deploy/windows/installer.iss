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
Filename: "{app}\remote_desktop.exe"; Description: "打开筝序 · Kiteclef"; Flags: postinstall nowait skipifsilent unchecked; Check: UserSessionCanStartApp

[Code]
function GetCurrentProcessId(): LongWord;
  external 'GetCurrentProcessId@kernel32.dll stdcall';
function ProcessIdToSessionId(ProcessId: LongWord; var SessionId: LongWord): Boolean;
  external 'ProcessIdToSessionId@kernel32.dll stdcall';

function UserSessionCanStartApp(): Boolean;
var
  SessionId: LongWord;
begin
  { A per-user installation directory is writable by the desktop user. }
  Result := False;
  if IsAdmin then Exit;
  if not ProcessIdToSessionId(GetCurrentProcessId(), SessionId) then Exit;
  Result := SessionId <> 0;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  ResultCode: Integer;
  Feedback: String;
begin
  if CurStep <> ssPostInstall then Exit;
  if not UserSessionCanStartApp() then
  begin
    Log('Deferring gamepad driver setup until the app starts in a normal user session');
    Exit;
  end;

  WizardForm.StatusLabel.Caption := '正在检查接收远程手柄所需的驱动…';
  try
    if ExecAsOriginalUser(ExpandConstant('{app}\rd-gamepad-win.exe'),
         '--ensure-driver', ExpandConstant('{app}'), SW_HIDE,
         ewWaitUntilTerminated, ResultCode) then
    begin
      Log(Format('Gamepad driver helper exit code: %d', [ResultCode]));
      case ResultCode of
        0: Exit;
        2: Feedback := '未找到可用的驱动安装途径。请打开筝序的本机手柄设置，按提示手动安装官方 ViGEmBus。';
        3010: Feedback := 'Windows 需要重启以启用手柄驱动。请保存工作并自行重启，随后在筝序的本机手柄设置中重新检测。';
        1223: Feedback := '已取消手柄驱动安装。以后可以在筝序的本机手柄设置中启用。';
      else
        Feedback := '手柄驱动尚未就绪。请在筝序的本机手柄设置中重新检测或重试安装。';
      end;
    end
    else
    begin
      Log(Format('Could not launch gamepad driver helper: %d', [ResultCode]));
      Feedback := '手柄驱动助手未能启动。请在筝序的本机手柄设置中重试。';
    end;
  except
    Log('Gamepad driver helper dispatch failed');
    Feedback := '手柄驱动助手未能完成检查。请在筝序的本机手柄设置中重试。';
  end;
  if not WizardSilent then
    MsgBox('筝序已安装。' + #13#10#13#10 + Feedback, mbInformation, MB_OK);
end;
