# Windows 虚拟显示与物理屏恢复

Windows Host 使用 VirtualDrivers 的 MIT Virtual Display Driver。仓库提供用户态 `rd-platform.exe` 和安装、卸载脚本。脚本固定使用官方发布 **25.7.23** 中的 Driver Only ZIP。该标签指向提交 `d437ebc9b44a14ce6e5cc9c8b7f6beb08d6faf77`。[官方发布](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23) · [MIT 许可证](https://github.com/VirtualDrivers/Virtual-Display-Driver/blob/d437ebc9b44a14ce6e5cc9c8b7f6beb08d6faf77/LICENSE) · [源 INF 模板](https://github.com/VirtualDrivers/Virtual-Display-Driver/blob/d437ebc9b44a14ce6e5cc9c8b7f6beb08d6faf77/Virtual%20Display%20Driver%20(HDR)/MttVDD/MttVDD.inf)

| Windows 架构 | 上游 ZIP | 实际 INF 模型与 DriverVer | ZIP SHA-256 |
| --- | --- | --- | --- |
| x64 | [VirtualDisplayDriver-x86.Driver.Only.zip](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/download/25.7.23/VirtualDisplayDriver-x86.Driver.Only.zip) | NTamd64 · 12/24/2024,11.30.4.434 | `e24210692b442b39af763536330ce78b423f19342b7a7792c26de3944e418b3a` |
| ARM64 | [VirtualDisplayDriver-ARM64.Driver.Only.zip](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/download/25.7.23/VirtualDisplayDriver-ARM64.Driver.Only.zip) | NTARM64 · 10/16/2024,23.36.44.587 | `dcd487161469c726bab60f174a7e7f70ee02afd437cad0d5c0e6755953de5a25` |

两个下载文件均与 GitHub 发布接口的 SHA-256 一致。文件名带 `x86` 的 ZIP 内，DLL 为 AMD64（`0x8664`），另一份为 ARM64（`0xaa64`）。两份 INF 的 Provider 为 `MikeTheTech`，CatalogFile 为 `MttVDD.cat`。每个 ZIP 含 INF、CAT、UMDF DLL 和配置 XML，各文件摘要见 `vdd-common.ps1`。CAT 与 DLL 均需通过本机 Authenticode 验证，并匹配签名者 SignPath Foundation 的证书指纹 `3CF8CF26D8BA266C3A483AB7D26D4A818E317D76`。Windows 在加入驱动存储时执行系统的驱动包信任检查。[发布资产元数据](https://api.github.com/repos/VirtualDrivers/Virtual-Display-Driver/releases/tags/25.7.23) · [Windows 驱动包签名](https://learn.microsoft.com/en-us/windows-hardware/drivers/install/digital-signatures)

## 在 Windows 主机安装

在 Windows 10 2004（19041）或更高版本、Windows 11 上使用系统原生架构的 Windows PowerShell 5.1。将两个入口、`vdd-common.ps1` 与 `MttVddSetup.cs` 保存在同一目录。运行计划命令会下载并核验固定 ZIP，也可用 `-PackagePath` 指定原始 ZIP。确认计划后，在本机提升权限的 PowerShell 中运行安装。

```powershell
.\install-vdd.ps1 -PlanOnly
.\install-vdd.ps1
# 使用已下载的原始 ARM64 发行包验包和查看计划
.\install-vdd.ps1 -PackagePath .\VirtualDisplayDriver-ARM64.Driver.Only.zip -PlanOnly
```

脚本将 INF 加入驱动存储，用 SetupAPI 为一个新建的 `Root\MttVDD` 设备绑定经过核验的 INF。相同且运行正常的设备可以重复执行安装。多实例、其他版本或绑定不同包的同硬件 ID 设备会给出诊断。首次安装在 `C:\VirtualDisplayDriver` 建立上游 XML。已有配置会保留；若配置目录已存在但缺少 XML，或注册表已有自定义路径，请将相应原始 ZIP 的 `vdd_settings.xml` 放入提示的位置再重试。Host 用户需要配置目录的写权限。需要重启时脚本会提示。[设备安装 API](https://learn.microsoft.com/en-us/windows/win32/api/newdev/nf-newdev-diinstalldevice)

## 卸载

先关闭隐私模式并恢复物理屏。在本机查看卸载计划。脚本按 Display 类、硬件 ID、绑定的 `oemNN.inf` 及驱动存储内 INF/CAT/DLL 的固定摘要与签名筛选。多实例时需要逐个选择完整实例 ID。最后一个匹配实例移除后，PnPUtil 尝试删除已确认的包；Windows 会拒绝删除仍在使用的包。卸载保留配置 XML。两个入口也支持 `-WhatIf`。[PnPUtil 命令](https://learn.microsoft.com/en-us/windows-hardware/drivers/devtest/pnputil-command-syntax)

```powershell
.\uninstall-vdd.ps1 -PlanOnly
.\uninstall-vdd.ps1
# 多实例时使用脚本报告的完整 ID
.\uninstall-vdd.ps1 -InstanceId 'ROOT\MTTVDD\0000' -PlanOnly
```

## 安装后使用

1. 打开本机「设置 → 系统 → 屏幕」，确认出现虚拟屏。运行下面的只读命令检查驱动状态、已配置的数量和系统可用显示器。
2. 在 Host 的会话显示设置中填写虚拟屏分辨率与刷新率，创建后选中新屏的设备路径。无头主机可在离开设备前预先安装并启用一个虚拟屏。超宽屏可通过虚拟屏配置使用所需尺寸，实际支持值由驱动与 Windows 校验。
3. 在已经选中 MIT VDD 虚拟屏的 Host 上打开隐私开关，Windows 暂时只保留该虚拟输出。关闭开关或退出会话后，独立守护进程通过已保存的显示路径恢复原来的输出。物理屏掉线导致原路径失效时，守护进程使用 Windows 已保存的显示配置恢复当前可用屏幕。

```powershell
.\rd-platform.exe --virtual-list
.\rd-platform.exe --displays
```

硬件 ID 通过 Configuration Manager 查询，接受 `ROOT\MttVDD` 或 `MttVDD`。显示器设备路径的 PnP 祖先还需匹配该 ID 才能用于隐私切换。配置位置取自 `HKLM\SOFTWARE\MikeTheTech\VirtualDisplayDriver\VDDPATH`，缺省路径为 `C:\VirtualDisplayDriver\vdd_settings.xml`。Host 需要目录写权限与 `MTTVirtualDisplayPipe` 的访问权限。上游驱动管道与 XML 格式见 [驱动实现](https://github.com/VirtualDrivers/Virtual-Display-Driver/blob/d7244969b2aa8bb38e76d79505eda217996cefea/Virtual%20Display%20Driver%20(HDR)/MttVDD/Driver.cpp)。

创建操作更新数量及支持模式，通知驱动重载，等待 Windows 报告新增的设备路径，再对这一个输出验证并应用所选分辨率与刷新率。返回成功前会回读实际模式。减少操作使用上游支持的数量修改，并返回实际消失的 ID；界面应将该操作显示为“移除最后一块虚拟屏”。用户确认创建或减少后，数量与模式持久保留。写入前，独立事务进程保存原 XML、拟写 XML 和原输出拓扑；驱动未确认、操作进程退出或等待超时会触发回滚。如果事务进程本身也异常退出，配置目录的 `vdd_settings.rd-transaction.json` 保留原件；下次明确申请修改时先恢复，随后需刷新列表。提交成功但确认消息丢失时，请先查询现有数量与显示器，再选择是否重试。若管理员期间已另行修改 XML，界面报告冲突并保留日志。处于隐私模式时先解除隐私再调整虚拟屏数量。机器上只剩一个活动输出时，会保留该输出。

## Windows 采集、音频与输入

- 将 `rd-platform.exe` 放在 `rd-host.exe` 同目录，或用 `RD_SCREEN_HELPER` 指定。需要带 Windows GPU 编码器的 FFmpeg 可执行文件，可通过 `RD_FFMPEG` 指定完整路径。按 GPU 与已安装的编解码器尝试 NVENC、QSV、AMF 和强制硬件编码的 Media Foundation 后端。视频的 GPU BGRA 纹理目前经过 staging texture、CPU 读回及 FFmpeg，再经 Annex B 送入内置 WebRTC。
- `--preflight` 打开目标采集后端。加入 `--width 3840 --height 2160 --fps 144 --codec hevc --bitrate 108000000` 按该档运行一次硬件试编码；默认 codec 为 h264。`--probe` 先测试常用的 60 Hz 组合，其余返回 `probe_status:"on_demand"`、`hardware:null`。硬件和驱动必须支持所选 codec，持续吞吐以串流时实际测得的帧率为准。
- 默认优先 DXGI Desktop Duplication，初始化失败时尝试 WGC。将 `RD_WINDOWS_CAPTURE` 设为 `wgc` 或 `dxgi` 可指定后端。在 Windows 本机实际切换分辨率、改变旋转或锁屏再解锁，可检查采集器重建与首帧恢复。[Desktop Duplication](https://learn.microsoft.com/en-us/windows/win32/direct3ddxgi/desktop-dup-api)
- WASAPI Loopback 读取当前默认呈现端点，向节点交付 48 kHz 单声道有符号 16 位 PCM。本机静音由端点音量 API 操作，在持有私有管道期间保留原始静音状态。退出会话后恢复该端点。
- OS 输入需要当前交互会话和普通桌面，遵守同等或更低完整性级别的输入限制。Host 默认 echo。显式启动 `--input-backend os` 后，已批准 input 权限的会话可使用 SendInput。禁用本机输入仅允许本机 Host 请求，单次最长 15 秒。Windows 安全注意序列 Ctrl+Alt+Del 可解除阻止，控制进程退出也会释放输入。[SendInput](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput) · [BlockInput](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-blockinput)

## 验证

Windows 11 Pro ARM64（10.0.26300.9974）的 Windows PowerShell 5.1 已解析两个入口和共用脚本，并编译 SetupAPI 辅助代码。两套原始 ZIP 的 CAT 和 DLL 共四份签名状态均为 `Valid`。原生 ARM64 的在线下载验包、离线安装计划、`-WhatIf` 和空卸载计划通过。损坏 ZIP、异架构包、伪造 CAT、实际 Parallels 显示适配器实例 ID 和通配符均被拒绝。另用六组内存夹具覆盖单实例、多实例共用一个包、仅暂存包以及不同绑定包的选择逻辑。验证前后，Windows 的 Display 实例及状态、全部已发布 OEM INF 的 SHA-256 和默认配置目录的存在状态一致。此次验收范围为只读计划。驱动安装、设备启动、卸载和真实屏幕恢复需在允许更改显示配置的 Windows 主机验证。

下载上表两份 ZIP 后，可在原生 Windows PowerShell 中复跑验包、拒绝和计划测试。

```powershell
.\tests\plans.ps1 -X64Zip .\VirtualDisplayDriver-x86.Driver.Only.zip -Arm64Zip .\VirtualDisplayDriver-ARM64.Driver.Only.zip
```

```sh
cargo test -p rd-platform
cargo check --target x86_64-pc-windows-msvc -p rd-platform
cargo clippy --target x86_64-pc-windows-msvc -p rd-platform --all-targets -- -D warnings
```

本仓库在 Apple Silicon 完成了 Windows MSVC 目标的类型检查，以及来宾原生 ARM64 与仿真 x64 上的 VDD 配置回滚和缺驱动分支。另已验证 H.264 与 HEVC 的 MPEG-TS 访问单元边界。Windows 实机验收应记录操作系统、显卡驱动、VDD 发行版本、FFmpeg 版本、实际选中显示器及协商档位，并观测屏幕切换、虚拟屏创建/减少、Host 意外退出后的物理屏恢复、WASAPI 音频和真实输入释放。
