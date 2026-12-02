# Windows 虚拟显示与物理屏恢复

Windows 主机通过 Microsoft 的显示配置 API 与已安装的 **VirtualDrivers/Virtual-Display-Driver** 配合。仓库提供用户态 `rd-platform.exe`。驱动由电脑使用者从上游的签名发行版安装，不需要从本仓库构建内核驱动。集成核对的上游源码为 `d7244969b2aa8bb38e76d79505eda217996cefea`，许可证为 MIT。[上游源码及许可证](https://github.com/VirtualDrivers/Virtual-Display-Driver/tree/d7244969b2aa8bb38e76d79505eda217996cefea)

## 在 Windows 主机安装

1. 从上游 **Releases** 获取适合系统的已签名安装包，按上游 Virtual Driver Control 中的 Install 操作完成安装。首次安装需要本机管理员批准。[发行包](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases) · [上游安装文档](https://github.com/VirtualDrivers/Virtual-Display-Driver/wiki)
2. 打开本机「设置 → 系统 → 屏幕」，确认出现虚拟屏。运行下面的只读命令检查驱动状态、已配置的数量和系统可用显示器。
3. 在 Host 的会话显示设置中填写虚拟屏分辨率与刷新率，创建后选中新屏的设备路径。无头主机可在离开设备前预先安装并启用一个虚拟屏。超宽屏可通过虚拟屏配置使用所需尺寸，实际支持值由驱动与 Windows 校验。
4. 在已经选中 MIT VDD 虚拟屏的 Host 上打开隐私开关，Windows 暂时只保留该虚拟输出。关闭开关或退出会话后，独立守护进程通过已保存的显示路径恢复原来的输出。物理屏掉线导致原路径失效时，守护进程使用 Windows 已保存的显示配置恢复当前可用屏幕。

```powershell
.\rd-platform.exe --virtual-list
.\rd-platform.exe --displays
```

硬件 ID 通过 Configuration Manager 查询，接受 `ROOT\MttVDD` 或 `MttVDD`。显示器设备路径的 PnP 祖先还需匹配该 ID 才能用于隐私切换。配置位置取自 `HKLM\SOFTWARE\MikeTheTech\VirtualDisplayDriver\VDDPATH`，缺省路径为 `C:\VirtualDisplayDriver\vdd_settings.xml`。Host 需要目录写权限与 `MTTVirtualDisplayPipe` 的访问权限。上游驱动管道与 XML 格式见 [驱动实现](https://github.com/VirtualDrivers/Virtual-Display-Driver/blob/d7244969b2aa8bb38e76d79505eda217996cefea/Virtual%20Display%20Driver%20(HDR)/MttVDD/Driver.cpp)。

创建操作更新数量及支持模式，通知驱动重载，等待 Windows 报告新增的设备路径，再对这一个输出验证并应用所选分辨率与刷新率。返回成功前会回读实际模式。减少操作使用上游支持的数量修改，并返回实际消失的 ID；界面应将该操作显示为“移除最后一块虚拟屏”。用户确认创建或减少后，数量与模式持久保留。写入前，独立事务进程保存原 XML、拟写 XML 和原输出拓扑；驱动未确认、操作进程退出或等待超时会触发回滚。如果事务进程本身也异常退出，配置目录的 `vdd_settings.rd-transaction.json` 保留原件；下次明确申请修改时先恢复，随后需刷新列表。提交成功但确认消息丢失时，请先查询现有数量与显示器，再选择是否重试。若管理员期间已另行修改 XML，界面报告冲突并保留日志。处于隐私模式时先解除隐私再调整虚拟屏数量。机器上只剩一个活动输出时，会保留该输出。

## Windows 采集、音频与输入

- 将 `rd-platform.exe` 放在 `rd-host.exe` 同目录，或用 `RD_SCREEN_HELPER` 指定。需要带 Windows GPU 编码器的 FFmpeg 可执行文件，可通过 `RD_FFMPEG` 指定完整路径。按 GPU 与已安装的编解码器尝试 NVENC、QSV、AMF 和强制硬件编码的 Media Foundation 后端。视频的 GPU BGRA 纹理目前经过 staging texture、CPU 读回及 FFmpeg，再经 Annex B 送入内置 WebRTC。
- `--preflight` 快速打开目标显示器采集后端；加 `--width 3840 --height 2160 --fps 60` 可另外进行单档 H.264 编码初始化及首帧试编码。`--probe` 列出物理适配器及 H.264 / HEVC 在 1080p、1440p、4K 的 30/60 FPS 及 4K120 档位的一帧试编码结果。FFmpeg 自动选择编码设备，同型号多卡需在目标主机上测量。持续帧率、延迟、HDR 和 4:4:4 需使用相应链路单独测试；内置传输当前协商 H.264。
- 默认优先 DXGI Desktop Duplication，初始化失败时尝试 WGC。将 `RD_WINDOWS_CAPTURE` 设为 `wgc` 或 `dxgi` 可指定后端。在 Windows 本机实际切换分辨率、改变旋转或锁屏再解锁，可检查采集器重建与首帧恢复。[Desktop Duplication](https://learn.microsoft.com/en-us/windows/win32/direct3ddxgi/desktop-dup-api)
- WASAPI Loopback 读取当前默认呈现端点，向节点交付 48 kHz 单声道有符号 16 位 PCM。本机静音由端点音量 API 操作，在持有私有管道期间保留原始静音状态。退出会话后恢复该端点。
- OS 输入需要当前交互会话和普通桌面，遵守同等或更低完整性级别的输入限制。Host 默认 echo。显式启动 `--input-backend os` 后，已批准 input 权限的会话可使用 SendInput。禁用本机输入仅允许本机 Host 请求，单次最长 15 秒。Windows 安全注意序列 Ctrl+Alt+Del 可解除阻止，控制进程退出也会释放输入。[SendInput](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput) · [BlockInput](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-blockinput)

## 验证

```sh
cargo test -p rd-platform
cargo check --target x86_64-pc-windows-msvc -p rd-platform
cargo clippy --target x86_64-pc-windows-msvc -p rd-platform --all-targets -- -D warnings
```

本仓库在 Apple Silicon 完成了 Windows MSVC 目标的类型检查，以及可移植的拓扑恢复、VDD XML 事务和 H.264 输出封包测试。Windows 实机验收应记录操作系统、显卡驱动、VDD 发行版本、FFmpeg 版本、实际选中显示器及协商档位，并观测屏幕切换、虚拟屏创建/减少、Host 意外退出后的物理屏恢复、WASAPI 音频和真实输入释放。
