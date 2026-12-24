# 筝序 · Kiteclef

筝序提供远程桌面和游戏串流，客户端覆盖 macOS、Windows、Android 和 iOS。本仓库中的客户端和自建控制面采用 **AGPL-3.0-only**。桌面端打开即可用访客身份接受协助；登录后，同一台设备既能发起远控，也能接受来访。同账号设备从设备列表连接，跨账号协助使用 8 位单次码，并由接收方批准。[桌面客户端](apps/client/README.md) · [移动客户端](apps/mobile/README.md)

官方中转网络的主调度服务规划为独立的闭源服务，统一决定哪些会话可以使用哪些节点。社区节点将允许所有者选择独享或共享。当前版本支持管理员配置 coturn，用户自助加入中转网络属于后续功能。[官方调度与自建中转设计](docs/architecture/04-official-dispatch-and-relay-sharing.md)

**连接优先走 P2P。** 两端通过自建控制面完成设备发现、授权与 WSS 信令，通过已签名的 DTLS 指纹核验对端。ICE 选择可达路径，音视频走 SRTP，数据通道走 DTLS 加密的 SCTP。直连受限时可由 coturn 转发。这里的「零知识 TURN 兜底」指中转节点没有端到端媒体或数据通道的解密密钥。运营者仍可看到连接端点、时序和流量。桌面 HUD 显示实际使用的 LAN、IPv6、P2P 或 RELAY 路径。部分移动端在首轮 ICE 同时收集 TURN 候选，签发票据与最终走中转是两项独立统计。[协议与信任边界](docs/architecture/01-system-and-protocol.md) · [公网部署与运维](deploy/prod/README.md)

## 能做什么

| 能力 | 当前实现与适用范围 |
| --- | --- |
| 高清远程桌面与游戏 | 桌面可请求 1080p、1440p、4K 及 30/60 FPS，实际帧率取决于采集、编解码、网络和显示设备。同机 Apple Silicon 的两轮 4K60 档测试均测得观看端 56.6 解码 FPS。iOS 模拟器的 59–60 FPS 记录使用 320×180 合成流。[桌面实测记录](tests/interop/README.md) · [移动端验证范围](apps/mobile/README.md) |
| 文件与双向 TCP 端口映射 | 桌面双栏文件管理器支持目录授权、批量复制、暂停续传与 SHA-256 校验。端口规则支持本地→远端及远端→本地，每端选择自己的回环端口，需对端批准。移动端当前可保存规则，TCP 监听仍待隧道接入。[节点扩展](crates/node/README.md) |
| 麦克风、手柄与双向 USB | 麦克风和手柄逐场授权，支持 Opus 音频、手柄槽位与反向震动。USB/IP 导出、导入依赖两端驱动。macOS 当前可枚举 USB 设备，iOS 的公开接口限制通用挂载。物理外设的适配范围见平台说明。[节点扩展](crates/node/README.md) · [Windows 驱动](deploy/windows/README.md) |
| 持久终端 | 多标签使用 Unix PTY 或 Windows ConPTY。主机进程持有会话期间，客户端可断开并按字节游标恢复输出。须取得独立的 `terminal` 授权并协商 `rd.term.v1`。[终端实现与接入状态](crates/terminal/README.md) · [移动端终端](apps/mobile/README.md) |
| 融合桌面 | macOS 与 Windows 原生模块可采集单个远端窗口并将其呈现在本地独立窗口。已验证的本机采集、绘制与生命周期，以及跨网络接入的条件，见[融合桌面验证记录](crates/seamless/README.md)。 |
| RIV 实验性支持 | 0.3.5 发布包集成 [sqlpxc/riv](https://github.com/sqlpxc/riv)。桌面融合窗口可传输无损更新，整桌面支持 H.264 记录，Android 可接收。默认关闭，见[启用方法与限制](docs/riv.md)。 |

## 在两台设备上连接

1. 在一台公网 Linux VPS 部署控制面与 coturn，给客户端填写同一个服务地址，例如 `https://desk.example.com/v1`。公网模板使用 443/TCP，本地 Compose 示例默认使用 8443/TCP。[公网部署](deploy/prod/README.md) · [本地开发栈](deploy/README.md)
2. 在两台设备登录。同账号从设备列表点击对方。接收方可设置逐次确认，或关闭本机被控。跨账号时由接收方生成 8 位协助码，发起方输入后等待对方点「允许」。
3. 在会话 HUD 核对连接路径、分辨率与实际帧率。macOS 采集真实屏幕需要屏幕录制权限，注入键鼠还需辅助功能权限。iOS 分享当前应用画面，Android 分享通过 MediaProjection 向系统申请授权。

## 从源码运行

**macOS 双窗口演示。** 在安装 Xcode 工具链、Flutter、Rust/Cargo、Go、OpenSSL 和 Python 3 的 Mac 上，从仓库根目录执行下列命令。脚本启动本地控制面和两个独立身份的客户端，默认展示合成画面与测试音调。`--screen` 切换至真实屏幕。[桌面构建与授权](apps/client/README.md)

```sh
./scripts/run_desktop_demo.sh
```

**Windows 桌面。** 在 Windows x64、Visual Studio C++、Windows SDK、Flutter、Rust MSVC、CMake 与 NASM 环境中，从仓库根目录构建便携包。正式签名、MSIX、硬编码 FFmpeg 与驱动的要求见 [Windows 打包说明](deploy/windows/README.md)。

```powershell
.\deploy\windows\package.ps1 -Format Portable -Version 0.1.0.1
```

**Android 与 iOS。** 在已配置相应 SDK 的开发机上运行。Android 使用 JDK 21。iOS 构建需要 macOS 和 Xcode。iOS 真机分发还需要有效的开发者签名。[移动构建命令](apps/mobile/README.md)

```sh
cd apps/mobile
flutter pub get --enforce-lockfile
flutter run --dart-define=CONTROL_URL=https://desk.example.com/v1
```

**Go 控制面。** 使用与 [go.mod](services/control/go.mod) 匹配的 Go 工具链。默认开发实例使用内存存储并只监听回环地址。生产配置、邀请注册及凭据初始化见[公网部署指南](deploy/prod/README.md)。

```sh
cd services/control
go test -race ./...
go run ./cmd/control
```

## 仓库导航

| 目录 | 内容 |
| --- | --- |
| [apps/client](apps/client/) · [apps/mobile](apps/mobile/) | 桌面与移动 Flutter 客户端、平台原生桥、界面和测试 |
| [apps/host](apps/host/) · [apps/viewer](apps/viewer/) · [crates](crates/) | 桌面节点入口、WebRTC、身份与会话、媒体、输入、文件及扩展 |
| [native](native/) · [drivers](drivers/) | 平台原生实现、Windows 虚拟显示与驱动接入 |
| [services/control](services/control/) · [deploy](deploy/) | Go 控制面、`/admin` 运维台、本地和生产 Compose 模板 |
| [protocol/v1](protocol/v1/) · [tests/interop](tests/interop/) | 机器可读契约、测试向量与端到端互通记录 |
| [docs](docs/) · [assets/brand](assets/brand/README.md) | 架构、研究、[界面规范与截图](docs/architecture/03-ui-design-system-uu-benchmark.md)及品牌资产 |

设计背景见[产品与生态](docs/research/01-product-and-ecosystem.md)、[P2P 架构调研](docs/research/02-tech-architecture-and-p2p.md)与[客户端设计](docs/architecture/02-client-ux-and-gpl-integration.md)。仓库自有代码采用 GNU Affero General Public License v3.0 only。[LICENSE](LICENSE) · [第三方组件清单](third_party/manifest.json)
