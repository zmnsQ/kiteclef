# 在 macOS 上验证 Windows MSVC 构建

从仓库根目录运行 `native/platform/windows/check-msvc.sh`。它依次验证 x64 和 ARM64，对主工作区及独立的 `gamepad/` 工作区各运行 `cargo check --locked --workspace --all-targets` 和 `cargo clippy --locked --workspace --all-targets -- -D warnings`。要单独检查一种架构，可传 `x86_64` 或 `aarch64`。Windows 上的安装包构建见[打包说明](../../../deploy/windows/README.md)。

## 一次性准备

需要可用的 macOS Command Line Tools、rustup、Python 3、cargo-xwin、LLVM（含 clang-cl）、lld-link、CMake 3.24 或更高版本及 Ninja。x64 的 OpenH264 汇编还需要 NASM。主工作区声明的 Rust MSRV 是 1.85，但 Windows 锁定依赖中的 `wide 1.7.1` 和 `uuid 1.29.3` 至少要求 1.89。双架构验收使用 Rust 1.94.0（含 Clippy）、cargo-xwin 0.24.2、Clang 22.1.8、LLD 21.1.8、CMake 4.5.0、Ninja 1.13.2 和 NASM 3.02。

在已安装 Homebrew 和 rustup 的主机，可手动运行以下命令。Rust 工具链仅在当前 shell 中选用；`gcc-ld` 目录提供了 Rust 自带的 `lld-link`。

```sh
brew install llvm@22 cmake ninja nasm
rustup toolchain install 1.94.0 --profile minimal --component clippy \
  --target x86_64-pc-windows-msvc,aarch64-pc-windows-msvc
export RUSTUP_TOOLCHAIN=1.94.0
msvc_tools="$HOME/Library/Caches/kiteclef-msvc/tools"
python3 -m venv "$msvc_tools"
"$msvc_tools/bin/python" -m pip install 'cargo-xwin==0.24.2'
rust_host=$(rustc -vV | sed -n 's/^host: //p')
export PATH="$msvc_tools/bin:$(brew --prefix llvm@22)/bin:$(rustc --print sysroot)/lib/rustlib/$rust_host/bin/gcc-ld:$PATH"
```

SDK 和 CRT 使用 Microsoft 的许可条款。请自行核对所选版本的适用许可和使用资格，再运行下面的缓存命令。脚本使用该缓存，工具链和许可由使用者准备。验收时缓存包含 Windows SDK 10.0.26100 和 Visual C++ 14.44 系列的两种架构。[Windows SDK](https://developer.microsoft.com/en-us/windows/downloads/windows-sdk/) · [Visual Studio 许可目录](https://visualstudio.microsoft.com/license-terms/) · [cargo-xwin 安装和缓存说明](https://github.com/rust-cross/cargo-xwin/tree/v0.24.2)

```sh
export XWIN_CACHE_DIR="$HOME/Library/Caches/kiteclef-msvc/xwin"
cargo xwin cache xwin
native/platform/windows/check-msvc.sh
```

验证入口从锁定的 Cargo 元数据定位 `audiopus_sys` 的 Opus 源码，用 Ninja 为每种架构编译静态库。只有 x64 中运行时按 CPU 特性分派的 SSE4.1 源文件带 `-msse4.1`。在 ARM64 上，脚本将 C 头文件搜索选项改为 clang-cl 与 ring 所用 GNU 风格 clang 都能识别的形式。

后续运行复用 Cargo 和 Ninja 的产物，默认放在 `native/platform/windows/target/msvc-check/`。可通过 `CARGO_TARGET_DIR` 指定专用构建目录，通过 `CARGO_BUILD_JOBS` 和 `CMAKE_BUILD_PARALLEL_LEVEL` 控制两类编译的并发数。

## Windows 11 双架构运行验收

2026-12-02 在 Windows 11 Pro ARM64（Build 26300）中分别执行了 ARM64 原生程序与 x64 仿真程序。启动前校验了每个测试程序及其本地运行库的 PE Machine 和 SHA-256。

| 测量 | ARM64（`0xAA64`）与 x64（`0x8664`）结果 |
| --- | --- |
| 核心引擎 | 各执行 24 套 Rust 测试，97 项通过，另有 `rd-host --help` 和 `rd-viewer --help` 两项成功退出。包含真实 RDM1 命名管道收发与呈现回执、OpenH264/Opus 回环、WebRTC 控制通道遥测和端口撤销回归 |
| 显示与输入 | DXGI、WGC 均在 2894 × 1578 显示器中读到已知窗口的 BGRA 像素。自有 HWND 收到左键和 F15 的按下、释放，Session 0 拒绝输入与采集 |
| 融合窗口 | 远端窗口被覆盖时仍捕获到源窗口的已知颜色，调整尺寸前后从 542 × 371 变为 490 × 325。断开后本地 HWND 数量由 2 降至 1，再降至 0 |
| 终端 | 真实 ConPTY PowerShell 从 128 × 32 调整到 142 × 41，复连后按序回放 8 条输出，两个标签页独立返回退出码 17 和 23 |
| 音频和驱动 | WASAPI 枚举到默认录音、播放端点各一个。该来宾缺少 ViGEmBus 和 USB/IP，实体手柄、震动和 USB 挂载仍需装有对应驱动及外设的机器 |

两种架构上，窗口直接接收的合成左键和 F15 同时携带 `dwExtraInfo=0x5244494e` 和 `IMO_INJECTED`。在两个自有窗口之间用 `SetCapture` 重定向中键时，按下与释放的 `dwExtraInfo` 均为 0，`GetCurrentInputMessageSource` 在四次测量中均成功返回 `IMO_INJECTED`。授权界面使用系统提供的输入来源判断这类消息。

交互采集和输入回归使用独占前台的自有测试窗口。设置 `RD_PLATFORM_TEST_HELPER` 指向同架构 `rd-platform.exe`，然后分别以 `RD_WINDOWS_CAPTURE=dxgi`、`RD_WINDOWS_CAPTURE=wgc` 运行平台测试程序的 `--ignored --exact platform::desktop_tests::owned_window_bgra_and_sendinput --nocapture`。终端和融合窗另有专用夹具。[平台夹具](src/platform/desktop_tests.rs) · [ConPTY 夹具](../../../crates/terminal/tests/windows_conpty.rs) · [WGC 窗口夹具](../../../crates/seamless/tests/windows.rs) · [HUD 与 RDM1 契约](../../../crates/node/README.md)

## Windows USB 驱动

Windows 端从已认证的设备会话进入 USB 工具。导出端访问本机 usbipd，接入端把 usbip-win2 指向本场会话实际分配的回环端口。请根据 Windows **内核架构**选择 ARM64 或 x64 安装器。

| 用途 | 已验证版本 | 官方安装包与许可 |
| --- | --- | --- |
| 导出本机 USB | usbipd-win 5.3.0 | [上游 MSI](https://github.com/dorssel/usbipd-win/releases/tag/v5.3.0) · [GPL-3.0-only](https://github.com/dorssel/usbipd-win/blob/v5.3.0/COPYING.md) |
| 接入远端 USB | usbip-win2 0.9.8.1 | [上游安装包](https://github.com/vadimgrn/usbip-win2/releases/tag/v.0.9.8.1) · [BSD-2-Clause](https://github.com/vadimgrn/usbip-win2/blob/v.0.9.8.1/LICENSE.txt) |

**导出准备。** 官方 MSI 的服务监听所有接口，并添加允许本地子网入站的规则。先在管理员 PowerShell 中从筝序安装目录运行下面的命令，再以官方默认目录安装对应架构的 MSI。已有 usbipd 安装也可以用此命令保护。该设置会阻止其他机器直接使用该主机的 usbipd，包括同网段原先使用它的客户端；本机回环和经筝序认证通道的共享仍可使用。程序会核验活动防火墙配置、规则及服务监听。

```powershell
.\rd-platform.exe --prepare-usb-export
```

在筝序 USB 窗口刷新后，选中具体设备并共享。对于尚未绑定的设备，Windows 会请求本地管理员授权。租赁仅覆盖这次选择的 PnP 设备，收回、关窗或节点退出后按该次创建的 GUID 释放；此前由用户建立的绑定继续由用户管理。已在别处接入的设备会显示不可用。接入远端设备只需安装官方 usbip-win2 并刷新。可用其 `usbip.exe port` 检查虚拟端口与源地址。

两项驱动均通过上游安装器单独安装。本项目源码不包含这些安装包。若后续分发 USB/IP 客户端二进制，须随附上游 BSD 版权、条件与免责声明；分发 usbipd-win 二进制还须履行 GPLv3 对许可和相应源码交付的要求。安装器所含第三方组件按各自许可核对。
