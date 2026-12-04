# 筝序 · Kiteclef Windows 发布包

同一个版本为 Windows x64 和 ARM64 各生成便携 ZIP、当前用户 Inno 安装程序和 MSIX。Windows 11 on Arm 优先安装文件名含 `arm64` 的版本，Intel / AMD 64 位系统选 `x64`。

## 从源码构建

在 Windows PowerShell 5.1 或 PowerShell 7 中从仓库根目录运行。使用 Flutter 3.50.1、Rust 1.94.0 MSVC、带 Desktop development with C++ 工作负载的 Visual Studio、对应架构的 VC++ Redistributable、Windows 10/11 SDK、CMake 和 Inno Setup 6.3 或更新的 6.x。x64 构建还需 NASM。把 Flutter、Cargo、CMake 和需要的 NASM 加入 PATH。

```powershell
rustup target add x86_64-pc-windows-msvc aarch64-pc-windows-msvc
.\deploy\windows\package.ps1 -Arch All -Format All -Version 0.1.0.1
```

在 x64 Windows 上构建 ARM64 时，Visual Studio Installer 还需安装“MSVC C++ ARM64 build tools”组件（`Microsoft.VisualStudio.Component.VC.Tools.ARM64`）。构建脚本先用 Flutter 生成插件和项目配置，再用 `flutter precache --windows --host-arch=arm64` 下载同一引擎版本的产物，最后以 `-A ARM64 -DFLUTTER_TARGET_PLATFORM=windows-arm64` 配置 CMake 并构建 Release 的 INSTALL 目标。Flutter 的 CMake 后端随后调用针对 ARM64 的 assemble；该版本 ARM64 Release 引擎中的 `gen_snapshot.exe` 可在 x64 主机上执行。原生构建使用 `flutter build windows --release`。[Flutter 3.50.1 Windows 构建命令](https://github.com/flutter/flutter/blob/3.50.1/packages/flutter_tools/lib/src/commands/build_windows.dart) · [precache 选项](https://github.com/flutter/flutter/blob/3.50.1/packages/flutter_tools/lib/src/commands/precache.dart)

默认 `-Arch x64 -Format Portable`，输出到 `deploy/windows/build/`。版本使用四段数字。脚本按架构读取 `apps/client/build/windows/<arch>/runner/Release/`，打印每个产物的 SHA-256，同版本同架构同格式的文件已经存在时停止。六种组合均完成后才发布双架构整套包。

```powershell
# 打包单个已有 Release，支持一次选择多种格式。
.\deploy\windows\package.ps1 -Arch arm64 -Format Portable,Inno -Version 0.1.0.2 `
    -BundleDir C:\release\arm64 -VCRedistDir C:\crt\arm64 -OutputDir C:\packages

# 同时打包两个已有 Release。C:\release 和 C:\crt 各包含 x64 与 arm64 子目录。
.\deploy\windows\package.ps1 -Arch All -Format All -BundleDir C:\release -VCRedistDir C:\crt
```

每个 Release 包含入口程序 `remote_desktop.exe`、`rd-host.exe`、`rd-viewer.exe`、`rd-platform.exe`、`rd-gamepad-win.exe`、`rd-seamless-window.exe`、Flutter DLL、`data/icudtl.dat`、Dart AOT 快照和非空 Flutter 资源目录。脚本遍历子目录中的每个 EXE 和 DLL，验证 PE Machine 为 AMD64（`0x8664`）或 ARM64（`0xAA64`），再检查 `data/app.so` 的 ELF 架构。ZIP、Inno EXE、MSIX 的名称依次为 `Kiteclef-<版本>-<arch>.zip`、`.exe`、`.msix`。

- ZIP 解压后运行 `remote_desktop.exe`。目录中随附 DLL、五个辅助程序、data、许可证和 `Kiteclef.ico`。
- Inno 安装到 `%LOCALAPPDATA%\Programs\Kiteclef`，开始菜单入口为「筝序 · Kiteclef」。x64 包使用 Inno 的 `x64compatible`，允许支持 x64 仿真的 ARM64 Windows 安装。ARM64 包使用 `arm64`。普通用户新装或升级时，安装器会自动检查接收远程手柄所需的驱动。若需要安装，Windows 会要求管理员授权。静默安装同样执行检查，筝序安装器不显示结果对话框。以管理员身份或在系统服务会话中运行安装器时，检查推迟至本机用户正常启动应用。[Inno 架构标识](https://jrsoftware.org/ishelp/topic_architecturesallowed.htm)
- MSIX 清单写入实际的 `ProcessorArchitecture`。在 ARM64 Windows 11 上优先运行与目标对应的 SDK 工具；x64 宿主交叉打包使用可执行的 x64 MakeAppx/SignTool。可用 `-WindowsSdkBinDir` 指定含 `x64`、`arm64` 子目录的 SDK 版本目录。默认 MSIX 未签名。
- CRT 优先使用已有完整的 app-local 载荷，缺少必需 DLL 时按架构从 Visual Studio 的 `VC/Redist/MSVC/<版本>/<arch>/Microsoft.VC*.CRT` 查找。微软 14.44 的 ARM64 CRT 目录同时包含供仿真使用的 AMD64 `vcruntime140_1.dll`，脚本仅在打包 x64 CRT 时复制该文件。任何已经混入 Release 的错误架构文件都会触发失败。
- 可选的 `-FFmpeg` 接受可再分发的目标架构单文件 EXE。双架构时使用父目录，其中分别放置 `x64/ffmpeg.exe` 和 `arm64/ffmpeg.exe`。被控端依次查找 RD_FFMPEG、应用目录和 PATH。

## 手动 CI

在 GitHub Actions 中运行 **Kiteclef CI → Run workflow**。两个 Windows 作业默认均使用 `windows-latest`，分别上传 `Kiteclef-windows-x64` 和 `Kiteclef-windows-arm64`。每个 artifact 内含对应架构的 ZIP、Inno 安装程序和未签名 MSIX。Flutter 测试和 Rust 测试在宿主架构上运行，x64 交叉任务另外编译 ARM64 测试程序并检查 Clippy。分配了原生 ARM64 runner 的仓库可将 `windows_arm_runner` 设为 `windows-11-arm` 直接执行该架构的测试。该版本的 Windows Flutter SDK 归档列表只提供 x64；原生任务从相同框架提交引导 ARM64 Dart SDK。[Flutter Windows 发布清单](https://storage.googleapis.com/flutter_infra_release/releases/releases_windows.json)

## 品牌和升级

安装程序自身以及三个发布包使用仓库内同一份[正式 ICO](../../assets/brand/exports/windows/kiteclef.ico)。MSIX 的 StoreLogo、Square44 和 Square150 分别为 50、44 和 150 像素，来自[正式应用图标](../../assets/brand/icon/kiteclef_app_icon_1024.png)。Flutter 构建产物的入口文件名为 `remote_desktop.exe`。

Inno 沿用既有 AppId。已有用户安装新版时，安装器可以沿用先前选定的安装目录和菜单组，旧版创建的快捷方式也可能保留。早期 MSIX 使用标识 `RemoteDesktop.Client`，新身份 `Kiteclef` 在 Windows 上形成独立的包族。今后发布更新时保持该名称及发布者一致，并递增版本。[Microsoft 包身份说明](https://learn.microsoft.com/en-us/windows/apps/desktop/modernize/package-identity-overview)

## 签名与解包检查

默认 Publisher 为 `CN=Kiteclef`。对外分发 MSIX 时请传入与实际签名证书主题完全一致的 `-Publisher`。SignTool 从当前用户的 My 证书存储中按指纹选择证书，签名后脚本校验签名。可用 `-TimestampUrl` 指定 RFC 3161 时间戳服务。

```powershell
.\deploy\windows\package.ps1 -Format MSIX -Version 0.1.0.2 -Publisher $certificateSubject -SigningThumbprint $thumbprint
Add-AppxPackage -Path .\deploy\windows\build\Kiteclef-0.1.0.2-x64.msix
```

使用目标系统已信任的发布证书安装。检查包内容时可用 SDK 的解包命令，在新目录中读取 `AppxManifest.xml` 和 `Assets`。

```powershell
MakeAppx.exe unpack /p .\deploy\windows\build\Kiteclef-0.1.0.1-x64.msix /d .\deploy\windows\build\msix-inspect
```

## 外设与驱动

- 麦克风用 Windows 默认录音端点。先在 Windows 隐私设置中允许桌面应用使用麦克风，在经用户授权的会话开启时才启动 `rd-platform.exe --microphone --watch-stdin`。标准输出前四字节为 `RDA1`，随后是 48 kHz 单声道 S16LE PCM。调用方保持 stdin 打开，关闭后采集退出。已有 `--audio` 仍采集系统回放。协议消费者使用 960 样本组成一个 20 ms 帧。
- Inno 安装器和应用首次启动均调用随包的 `rd-gamepad-win.exe --ensure-driver`。助手先检查已有总线，按用户和构建版本协调自动安装尝试，重复运行同一版本不会反复提示。用户也可以在本机手柄设置中通过 `--install-driver` 手动重试。缺少驱动时，助手下载原项目适配 x86、x64、ARM64 的 ViGEmBus 1.22.0 官方安装包，校验固定 SHA-256 和 Authenticode 签名后才交给 Windows 安装。驱动安装需要 Windows 管理员授权，应用仍安装在当前用户目录。助手以实际连接总线成功为就绪条件。自动检查返回 0 也可能表示此版本已经尝试过。取消、缺少安装途径、安装失败或需要重启时，应用仍可正常打开，可在本机手柄设置中检查状态。`rd-gamepad-win.exe --probe` 可单独读取 JSON 的 `available` 字段。该驱动项目已归档，手动安装请使用原项目发布件。[Microsoft WinGet 清单](https://github.com/microsoft/winget-pkgs/blob/master/manifests/v/ViGEm/ViGEmBus/1.22.0/ViGEm.ViGEmBus.installer.yaml) · [ViGEmBus 官方发布](https://github.com/nefarius/ViGEmBus/releases/tag/v1.22.0)
- USB 导出可安装 usbipd-win。默认安装位置为 Program Files 下的 usbipd-win。运行 `rd-platform.exe --usbip-state` 可读取总线 ID、描述、已分享/在线/已附加状态。管理员按具体设备选择是否绑定。导入到 Windows 需要支持该版本协议的签名 Windows VHCI 客户端，usbip-win2 提供相关驱动。安装前核验目标系统版本、架构与官方签名。导出与导入的命令适配器在 crates/usbip。 [usbipd-win](https://github.com/dorssel/usbipd-win) · [usbip-win2](https://github.com/vadimgrn/usbip-win2)
- 可选的虚拟显示器驱动安装见仓库的 drivers/vdd/README.md。安装包将驱动安装和设备绑定留给管理员逐项处理。

## Windows 接口验收

`rd-gamepad-win.exe` 每个进程对应一个会话。stdin 输入每行一个 JSON 命令。在每次驱动成功处理后 stdout 返回带 slot 的 ack，反向震动通过 rumble 事件返回 left、right、duration_ms。关闭 stdin 会使所有已附加槽位归零并移除。下面示例创建和移除一个虚拟手柄，可在已安装驱动的测试机运行。

```powershell
@(
  '{"op":"attach","slot":0}'
  '{"op":"report","slot":0,"buttons":4096,"dpad":0,"sticks":[0,0,0,0],"triggers":[0,32]}'
  '{"op":"detach","slot":0}'
) | .\rd-gamepad-win.exe
```

Flutter Runner 的平台通道名为 `dev.remotedesktop/windows-texture`。open 返回 texture ID，submitBgra 接受 texture_id、width、height、stride 和 BGRA 字节。stats 返回提交次数和引擎取帧次数，dispose 注销纹理。GPU 表面位于 Flutter 所在的 DXGI 适配器。Windows 播放器需将已解码帧接入此接口，才能在桌面会话中使用原生纹理。Windows 图形会话内运行以下测试入口可验证注册、取帧、坏 stride 拒绝和注销。重新执行普通 Release 构建即可打包产品入口。

```powershell
Push-Location apps/client
try {
    flutter build windows --debug --target windows/test/texture_smoke.dart
    if ($LASTEXITCODE) { throw 'Flutter build failed' }
    $run = Start-Process .\build\windows\x64\runner\Debug\remote_desktop.exe -PassThru -Wait
    if ($run.ExitCode -ne 0) { throw 'GPU texture smoke test failed' }
} finally { Pop-Location }
```

`rd-platform.exe --displays` 返回显示器分辨率与刷新率，`--capture-probe` 采一帧并只输出尺寸和 BGRA 字节数。`--audio-devices` 枚举活动 WASAPI 输入及输出端点，并标记默认设备。两类探测均可直接读取 JSON。在 Windows 服务的 Session 0 中运行 `--permissions` 与在登录用户桌面运行该命令，其屏幕和输入结果可以不同。

### 已验证的 Windows 环境

Win11 ARM64 上已用两套架构夹具分别生成并解包 ZIP、Inno EXE 和 MSIX。每种架构的 15 个共同文件逐一通过 SHA-256 比对，安装器的架构限制和四层主图标、MSIX 架构和三张品牌 PNG 均已核对。混入另一架构的 DLL 或 EXE、缺少融合窗口程序、双架构批次中途失败四项均被拦截，输出目录没有部分成品。[双架构验包记录](build/t038-dual-arch-verification.json)

Windows 11 ARM64（26300.9974，Parallels WDDM）实际执行了 x64 程序。交互会话报告 2894×1578、60 Hz，采集得到 18,266,928 字节 BGRA。Flutter 3.50.1 测试窗口完成了 DXGI 纹理提交、引擎取帧与注销。SendInput 测试窗口收到 F23 按下和松开，Session 0 运行同一辅助程序时，采集与输入均被拒绝。

在同一 Windows 11 虚拟机中，PowerShell 5.1、Inno Setup 6.7.4 和 MakeAppx 10.0.26100.9457 将 x64 PE 夹具打成版本 `0.1.0.27` 的三种品牌包。ZIP、安装程序和解包的 MSIX 中，14 个共有文件的 SHA-256 全部一致。

- 从 Inno 安装程序的 PE 版本资源读到产品名「筝序 · Kiteclef」和版本 `0.1.0.27`。其主图标的 16、32、48、256 像素图层与正式 ICO 的对应图层逐字节一致。解包后核对了默认安装目录、开始菜单快捷方式的名称、目标程序和图标路径。
- 用 MakeAppx 解包 MSIX，核对 `Identity.Name=Kiteclef`、`Publisher=CN=Kiteclef`、x64 架构、包与应用显示名、执行入口，并按尺寸和 SHA-256 比对三张 PNG。品牌打包验收使用未签名 MSIX。完整产品发布另需 Flutter Release 包和受信任的签名证书。

USB/IP 环回使用协议设备模拟器。此虚拟机可枚举 USB 与 WASAPI 设备，未安装 USB/IP 和 ViGEm 驱动，实体 USB 挂载及手柄震动仍需驱动和设备联验。
