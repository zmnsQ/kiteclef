# 02 · 路线 C 开源复用详设、跨平台客户端 UX 架构与 P0 研发 WBS

> 文档编号：docs/architecture/02-client-ux-and-gpl-integration.md  
> 版本：v1.0（2026-12-01）  
> 作者：custom-1（T006）  
> 上游决策：路线 C——全开源 GPL/AGPL 加速，允许合法复用 Sunshine/Apollo、Moonlight、RustDesk、EasyTier 与开源虚拟驱动  
> 关联：T002 产品调研（docs/research/01-product-and-ecosystem.md）；T003 技术架构（docs/research/02-tech-architecture-and-p2p.md）；T005 协议契约（docs/architecture/01-system-and-protocol.md，进行中）  
> 目标读者：即将开始编码的 Go / Rust / C++ / Flutter 工程师与测试  
> 原则：紧凑、可执行、可直接拆工单；所有路径/接口/验收命令均按“落地即用”编写。

## 0. 结论与决策摘要

### 0.1 三句话结论

1. **主仓库采用 AGPL-3.0，第三方组件保留原 License。** AGPL-3.0 可以兼容 GPL-3.0（Sunshine/Apollo/Moonlight）与 AGPL-3.0（RustDesk）代码；LGPL-3.0（EasyTier、FFmpeg）以独立进程/动态链接方式使用；MIT/BSD（Virtual-Display-Driver、ViGEmBus、HidHide、libwebrtc、coturn）直接复用。**SudoVDA 没有明确 License，必须替换，不得直接分发。**
2. **媒体走双模：P0 原生 WebRTC，P1 增加 Sunshine/Apollo Sidecar，P2 再决定是否源码融合。** P0 先用 libwebrtc + Windows 采集/硬编 + 1080P60 打通闭环；P1 用 Apollo + moonlight-common-c 快速验证 4K/HDR/4:4:4/虚拟屏；P2 再把 Apollo 的视频管线并入 native/media，或保留 Sidecar。
3. **Flutter 只做“管理 UI + 会话 HUD + 输入覆盖层”，视频帧绝不经过 Dart。** 状态管理用 Riverpod + freezed + go_router；Rust 核心通过 flutter_rust_bridge 暴露类型化 API；C++ 媒体引擎通过 C ABI + Texture 暴露；Host 服务通过 JSON-RPC IPC 暴露。

### 0.2 P0 四个 Milestone 一览

| Milestone | 目标 | 核心交付 | 验收命令/标准 |
| --- | --- | --- | --- |
| M1 服务端控制面 | 账号/设备/在线/信令/TURN/WOL/Docker 可跑 | Go 控制面 + PostgreSQL + Valkey + coturn + Compose | go test / docker compose / 两客户端信令互通 / TURN 分配 |
| M2 Rust 核心 | P2P + E2EE + 输入/剪贴板/文件通道可跑 | crates/core + FFI + 数据通道协议 + 回环测试 | cargo test / 1GB 续传 / 篡改重放拒绝 / 切路恢复 |
| M3 媒体核心 | Windows 1080P60 采集/硬编/传输/解码/渲染；Sunshine 桥接 PoC | native/media + libwebrtc + capture/encode/decode + Moonlight 样例 | 30 分钟稳定 / input-to-photon / ctest / PoC 报告 |
| M4 Flutter 客户端 | 登录/设备/协助/会话 HUD/文件/剪贴板/端到端冒烟 | apps/client + FFI/IPC + 页面/组件 + integration_test | flutter analyze/test/build / E2E 脚本 |

### 0.3 环境基线（本机已核查）

| 工具 | 版本 | 用途 | 备注 |
| --- | --- | --- | --- |
| Flutter | 3.50.1 stable / Dart 3.14.0 | 客户端 UI | 桌面/移动共用；视频走原生 Texture |
| Rust | 1.94.0 / Cargo 1.94.0 | crates/core、Host 服务 | 固定 toolchain 文件 |
| Go | 1.27.4 darwin/arm64 | 控制面 | 生产 Linux amd64/arm64 |
| CMake | 4.5.0 | native/media | Ninja + Clang 21 |
| Clang | Apple clang 21.0.0 | C++/ObjC++ | macOS arm64 |
| Docker | 29.10.0 | 本地服务端 | Compose v2 |
| 硬件缺口 | Windows 11 x64 + NVIDIA/Intel GPU 测试机、Android 真机、EV 证书 | M3/M4 验收 | **必须在编码启动前落实，否则 M3 只能做 macOS 假引擎** |

### 0.4 需要领班/用户确认的 5 个问题

| # | 问题 | 本档建议 | 影响 |
| --- | --- | --- | --- |
| 1 | 主仓库 License | AGPL-3.0（含网络使用条款） | 决定能否直接复用 RustDesk/Sunshine；决定 iOS 分发策略 |
| 2 | iOS 是否上架 App Store | P0/P1 不上架；iOS 只做 P2 的独立 permissive 版 | GPL/AGPL 与 App Store 条款存在已知冲突，不能把 GPL 代码打进商店包 |
| 3 | 是否接受 P1 双模（Sidecar） | 接受，作为“高质量模式”验证 | 决定 M3 是否引入 Apollo/EasyTier；不影响 P0 主链路 |
| 4 | 是否 P1 就做 4K/HDR/4:4:4 | 是，但只在合格 Windows 11 24H2 + NVIDIA/Intel 配置承诺 | 决定驱动/编码/测试矩阵 |
| 5 | Windows 最低版本 | P0 Windows 10 22H2+；P1 HDR/虚拟屏要求 Windows 11 23H2/24H2 | 决定采集/虚拟显示/HDR 的回退策略 |

## 1. 路线 C 开源组件复用与改造清单

### 1.1 License 总策略

| 层 | 采用 License | 说明 |
| --- | --- | --- |
| 我方原创代码（客户端/核心/服务端/UI） | **AGPL-3.0** | 允许与 GPL-3.0 代码组合；网络使用需提供对应源码 |
| Sunshine / Apollo / Moonlight / moonlight-common-c | GPL-3.0 | 作为独立 Sidecar 或链接进 AGPL 作品；修改需公开 |
| RustDesk | AGPL-3.0 | 选择性复用；一旦复制/链接，整体按 AGPL-3.0 分发 |
| EasyTier | LGPL-3.0 | 优先独立进程；动态链接需可重链接与声明 |
| FFmpeg | LGPL-2.1+（默认构建） | 禁用 x264/x265 等 GPL 组件；专利另算 |
| libwebrtc / Pion / coturn | BSD-3 / MIT / BSD-3 | 保留版权与 NOTICE |
| Virtual-Display-Driver | MIT | 可 fork/修改/分发；驱动签名另办 |
| ViGEmBus / HidHide | BSD-3 / MIT | ViGEmBus 已归档，需 fork 维护 |
| SudoVDA | **无明确 License** | **禁止直接使用/分发**；Apollo 的虚拟屏依赖必须替换 |

**目录与合规文件：**

    LICENSE                         # AGPL-3.0 全文
    NOTICE                          # 第三方组件、版权与修改说明
    LICENSES/
      AGPL-3.0.txt
      GPL-3.0.txt
      LGPL-3.0.txt
      MIT.txt
      BSD-3-Clause.txt
    third_party/<project>/LICENSE    # 原样保留，不覆盖
    SOURCE_OFFER.md                 # 网络服务源码获取方式/Docker 镜像源码链接

**三条硬规则：**

1. **不要删除/覆盖第三方 LICENSE 与版权头。** 修改 GPL/AGPL 文件时保留原头，并在 NOTICE 记录修改。
2. **AGPL 网络条款。** 只要对外提供 SaaS/托管服务，就要向用户提供“对应源码”的获取方式；Docker 镜像需带源码链接/版本号。
3. **App Store 例外。** GPL-3.0/AGPL-3.0 与 Apple App Store 的 DRM/附加限制存在已知冲突。若 iOS 必须上架，iOS 构建不得包含 GPL/AGPL 代码；需要单独的 permissive 版或取得所有版权人例外。**P0/P1 不把 iOS 纳入 GPL 复用范围。**

### 1.2 对比“零 GPL 方案”：路线 C 到底省了什么

| 能力 | 零 GPL 方案（原计划） | 路线 C | 直接复用 | 改造量 | 代价 |
| --- | --- | --- | --- | --- | --- |
| 4K/HDR/4:4:4/高刷 | 自研采集/色彩/编码/虚拟屏，周期长 | Apollo/Sunshine 管线 + 虚拟屏 | Sunshine、Apollo | L | GPL、Windows-only 虚拟屏、SudoVDA 替换 |
| 虚拟显示器/无头 | 自研 IDD 驱动 + 签名 | Virtual-Display-Driver / Apollo 逻辑 | VDD、Apollo | L | 驱动签名、HDR 24H2、拓扑冲突 |
| 移动端解码/手柄 | 自研 GameStream/解码/输入 | moonlight-common-c + 原生解码 | Moonlight | M/L | GPL、平台解码适配 |
| Windows UAC/隐私/文件/剪贴板 | 自研服务/会话助手 | RustDesk 平台模块参考/移植 | RustDesk | M/L | AGPL、协议不匹配、状态管理重写 |
| 复杂 NAT/对称 NAT | 只做 ICE/TURN | EasyTier 兜底 | EasyTier | S/M | LGPL、额外网卡/MTU、双层中转 |
| 虚拟手柄 | 自研 HID 驱动 | ViGEmBus 分支 + HidHide | ViGEmBus/HidHide | M/L | 归档维护、签名、反作弊 |
| UI 骨架 | 从零设计 | RustDesk Flutter 页面/组件参考 | RustDesk | M | AGPL、provider/get 混用需重写 |
| 传输/编解码 | 自研/拼装 | libwebrtc + FFmpeg | libwebrtc/FFmpeg | S/M | 构建体积、License、专利 |

**结论：** 路线 C 把“媒体管线、虚拟显示、移动解码、Windows 平台能力、NAT 兜底、UI 骨架”从“自研月级”降到“集成/适配级”；代价是 **AGPL 网络条款、GPL 传染、App Store 不可用、驱动签名与上游维护**。这是一次明确的“用 License 换速度”。

### 1.3 Sunshine / Apollo

#### 1.3.1 复用范围

| 模块 | Sunshine | Apollo | 我方用法 |
| --- | --- | --- | --- |
| Windows 采集 | DXGI/WGC | 同源 | 参考/源码复用 |
| 硬件编码 | NVENC/AMF/QSV/Media Foundation | 同源 | 参考/源码复用 |
| HDR/4:4:4/色彩 | 支持 | 增强 | P1 直接受益 |
| 虚拟显示 | 需外部方案 | 内置（SudoVDA） | 复用逻辑，替换驱动 |
| GameStream 协议 | 服务端 | 服务端 | Sidecar/协议复用 |
| Web UI/配置 | 内置 | 内置 | 仅本地管理，不暴露公网 |
| 客户端 | 无（配 Moonlight） | 无 | 用 moonlight-common-c |

#### 1.3.2 三种集成方式

| 方式 | 做法 | 优点 | 缺点 | 建议 |
| --- | --- | --- | --- | --- |
| **Sidecar 进程桥接** | 被控端把 Apollo/Sunshine 作为受管子进程/服务；我方 Host Agent 生成配置、启动/停止、配对；客户端用 moonlight-common-c 连接 | 最快出效果；GPL 隔离；可跟随上游 | 双栈；端口/配对/防火墙；需要 TCP/UDP 隧道或 EasyTier | **P1 首选** |
| **源码集成（视频管线）** | 把 Apollo/Sunshine 的采集/编码/虚拟屏代码并入 native/media，替换传输为 WebRTC | 单栈、体验统一、可控 | 工程量大；GPL 维护；libwebrtc 对接复杂 | **P2 评估** |
| **仅协议复用** | 只用 moonlight-common-c 讲 GameStream，不碰 Sunshine 代码 | License 简单（仍 GPL） | 仍需 Sunshine/Apollo 做 Host | 与 Sidecar 组合 |

#### 1.3.3 P1 Sidecar 最小闭环

    客户端 Flutter
      └─ session.invite(mode="bridge.gamestream")
           ├─ 控制面：创建会话、审批、下发一次性凭据
           ├─ Host Agent：写 Apollo 配置 → 启动 Sidecar → 等待就绪
           ├─ 传输：预配的 pinned 点对点加密覆盖网（WireGuard/EasyTier 等）；LAN 也必须走覆盖网；TURN 不代理 GameStream
           └─ 客户端 native：moonlight-common-c → 解码 → Texture
                └─ Session HUD：路径徽章显示 OVERLAY（覆盖网内 DIRECT）

**最小配置项（Apollo/Sunshine）：**

| 配置 | 值/策略 | 说明 |
| --- | --- | --- |
| 绑定地址 | 仅覆盖网地址/本机回环 | LAN 亦同；绝不直接暴露公网 |
| Web UI | 仅 localhost，随机端口/关闭 | 由 Host Agent 管理 |
| 编码器 | 优先 NVENC，其次 QSV/AMF | 与 P0 媒体能力探测一致 |
| 分辨率/帧率 | 跟随客户端/固定档位 | Apollo 支持原生分辨率匹配 |
| 虚拟显示 | Apollo 内置；驱动替换为 VDD | 不使用 SudoVDA |
| 配对 | Host Agent 自动注入 PIN；失败回退手动 | 不让用户看到 GameStream 原始 UI |
| 端口 | 47984/47989/47990/48010 TCP；47998/47999/48000/48002/48010 UDP | 仅覆盖网监听；LAN 亦同；防火墙按需 |
| 生命周期 | 会话结束即停 Sidecar | 避免常驻占 GPU/端口 |

#### 1.3.4 改造工作量与避坑

| 项 | 工作量 | 说明 |
| --- | --- | --- |
| Sidecar 构建/打包 | M | Windows x64；MSVC/CMake；依赖 CUDA/驱动可选 |
| Host Agent 配置/生命周期 | M | 配置模板、端口分配、日志、崩溃重启 |
| 配对自动化 | M | Apollo/Sunshine Web API/配置文件；PIN 注入；失败回退 |
| 传输桥接 | L | 必须 pinned overlay（含 LAN）；TURN 不可代理 GameStream |
| 客户端 moonlight 集成 | L | C 库、解码、渲染、输入、音频 |
| 虚拟屏替换 | L | Apollo 依赖 SudoVDA，替换 VDD 需改注册表/显示管理 |
| 源码融合（P2） | XL | 视频管线并入 libwebrtc，长期维护 |

**关键避坑：**

- **SudoVDA 无 License。** Apollo 的“内置虚拟显示”默认用 SudoVDA；不能因为 Apollo 是 GPL 就认为驱动可分发。必须替换为 MIT 的 Virtual-Display-Driver 或基于 MS-PL 的 IddSampleDriver 自研。
- **GameStream 不是 NAT 穿透方案，TURN 也不能直接代理整套 GameStream。** Sunshine/Apollo 不会帮你打洞；不要暴露 47984-48010 到公网。bridge v1 只在已预配的 pinned 加密覆盖网内使用（LAN 也需覆盖网），且必须已认证主机 + E2E 保护。
- **HDR 依赖 Windows 11 24H2。** Apollo README 明确 HDR 在 23H2/24H2 的差异；Windows 10 无 HDR。产品要按系统版本禁用/降级。
- **双栈 UX。** Sidecar 模式的路径徽章、统计、错误码与原生 WebRTC 不同，HUD 要用统一的 MediaMode 抽象，不能把 GameStream 细节漏给用户。
- **GPL 修改义务。** 修改 Apollo/Sunshine 代码必须在 NOTICE 记录并公开对应源码；Sidecar 二进制分发也要提供源码获取方式。

### 1.4 Moonlight / moonlight-common-c

#### 1.4.1 复用范围

| 能力 | 复用方式 | 说明 |
| --- | --- | --- |
| GameStream 握手/配对 | 源码集成 | moonlight-common-c 的 LiStartConnection / LiPair |
| 视频解码单元 | 源码集成 | 提供 DECODE_UNIT，我方接平台硬解/渲染 |
| 音频 | 源码集成 | 解码后接平台音频输出 |
| 键鼠/手柄 | 源码集成 | LiSendKeyboardEvent / LiSendMouse* / LiSendController* |
| 平台渲染 | 参考 Moonlight Qt | 不直接复用 UI；参考 D3D11/Metal/VAAPI 渲染 |
| HDR/4:4:4 | 协议/解码能力 | 取决于 Host（Sunshine/Apollo）与客户端解码器 |

#### 1.4.2 集成方式

- 把 moonlight-common-c 作为 native/media/gamestream 的静态库（GPL-3.0），通过 C ABI 包装为 GameStreamEngine。
- 解码：Windows D3D11VA/DXVA2；macOS VideoToolbox；Linux VA-API。输出到原生 Texture。
- 输入：Flutter 手势/键位 → GameStreamEngine.send_input() → LiSend*；不要走 Dart 热路径。
- 音频：Opus/PCM → 平台音频输出；A/V 同步用 moonlight-common-c 时间戳。
- 统计：从 moonlight-common-c 的 RTT/统计接口或解码队列取 RTT/丢帧；映射到统一 SessionStats。

#### 1.4.3 工作量与避坑

| 项 | 工作量 | 说明 |
| --- | --- | --- |
| CMake 集成/交叉编译 | M | Windows/macOS/Linux/Android；iOS 需排除 GPL 版 |
| 解码/渲染 | L | 三端硬解 + 色彩/HDR |
| 输入映射 | M | 键鼠/手柄/触控；相对鼠标 |
| 配对/证书 | M | GameStream PIN/证书；与 Host Agent 协同 |
| 统计/错误 | S | 映射到统一 HUD |

**避坑：**

- **GPL-3.0 传染。** 链接 moonlight-common-c 后，客户端整体按 AGPL/GPL 分发；iOS App Store 不能带它。
- **它不解决 NAT。** 需要先有可达路径（LAN/EasyTier/隧道）。
- **协议是 NVIDIA GameStream 兼容层。** NVIDIA 已停止 GameStream；Sunshine/Apollo 是兼容实现，需关注商标/专利与上游变更。
- **HDR/4:4:4 不是“库自动搞定”。** 需要 Host 配置、编码器、解码器、渲染/显示全链路。

### 1.5 RustDesk（AGPL-3.0）

#### 1.5.1 可复用清单

| 模块 | 复用方式 | 价值 | 注意事项 |
| --- | --- | --- | --- |
| Flutter 设备列表/连接页/设置/文件传输 UI | 参考 + 组件级移植 | 省 UI 骨架时间 | RustDesk 用 provider/get/freezed；我方用 Riverpod，需重写状态 |
| Windows 服务/会话助手 | 参考 + 选择性移植 | UAC/锁屏/多用户会话 | 需按我方权限模型重写 |
| 隐私屏/黑屏/禁用输入 | 参考 + 平台代码 | 办公隐私 | 与虚拟屏/驱动耦合 |
| 文件传输/剪贴板 | 参考协议 + 逻辑复用 | 分块/续传/剪贴板 | 其协议与我方数据通道不同，需适配 |
| 输入注入 | 参考 + 平台代码 | Windows SendInput/服务 | UAC 安全桌面限制 |
| IDD 虚拟显示驱动 | 参考 | Windows 无头 | 驱动 AGPL/签名；可改用 VDD |
| 打包/便携模式/自启 | 参考 | 部署体验 | 各平台差异 |

#### 1.5.2 不建议直接做的事

- **不要把 RustDesk 的 src/ 整体搬进来。** 它有自己的 rendezvous/relay 协议、消息类型、Flutter Rust bridge 版本；会形成第二套会话栈。
- **不要混用 GetX/provider 与 Riverpod。** 只移植 Widget 外观/交互，状态全部重写。
- **不要复制其 AGPL 代码到 iOS 构建。** App Store 风险。
- **不要依赖其旧版 flutter_rust_bridge。** 我方统一 v2.x，接口重新生成。

#### 1.5.3 工作量与避坑

| 项 | 工作量 | 说明 |
| --- | --- | --- |
| Flutter 页面/组件移植 | M | 设备列表、连接页、文件抽屉、设置 |
| Windows 服务/UAC/隐私 | L | 服务/会话助手/输入桌面 |
| 文件/剪贴板协议适配 | M | 分块、续传、背压 |
| IDD 驱动参考 | M | 仅参考；优先 VDD |

**避坑：**

- **AGPL 网络条款。** 修改 RustDesk 代码并提供网络服务，需要公开修改。
- **平台代码与业务耦合。** RustDesk 的平台模块假设其 Client/Server 结构，移植时要先抽接口。
- **隐私屏实现差异。** 黑屏遮罩/关闭显示器/虚拟屏不是一回事；不要混用。
- **Windows 服务权限。** 服务只做生命周期/更新/唤醒；交互输入助手必须在用户会话，避免 Session 0 注入失败。

### 1.6 EasyTier（LGPL-3.0）

| 项 | 内容 |
| --- | --- |
| 角色 | 复杂 NAT（NAT4-NAT4）、对称 NAT、UDP 受限网络的兜底组网 |
| 集成 | **Sidecar 进程**：Host/Client 各跑一个 EasyTier 实例；控制面下发网络名/密钥/对端；我方只连虚拟 IP |
| 使用场景 | ① P1 Sunshine Sidecar 的外网可达；② ICE/TURN 成功率不达标时的可选加速；③ 企业内网/跨云 |
| 不使用场景 | P0 主链路（WebRTC ICE/TURN 优先）；不需要组网的 LAN 直连 |
| 工作量 | S/M（PoC 到产品化） |
| 避坑 | LGPL 声明/源码；额外虚拟网卡/MTU；Android VpnService/iOS Network Extension；不要与 TURN 双层中转；安全域隔离 |

**决策：** P0 不引入 EasyTier；P1 作为“Sidecar 模式/弱网兜底”的可选组件，默认关闭，UI 明确显示“OVERLAY”。

### 1.7 虚拟显示与虚拟手柄

| 组件 | License | 复用方式 | 工作量 | 关键点 |
| --- | --- | --- | --- | --- |
| Virtual-Display-Driver（VDD） | MIT | Fork/源码集成；独立驱动包 | L | 8K/500Hz；HDR 仅 Win11 24H2；EV 签名/WHQL；多 GPU/拓扑 |
| Microsoft IddSampleDriver | MS-PL | 自研起点 | L | 示例代码；产品化/签名工作量大 |
| Apollo 虚拟显示逻辑 | GPL-3.0 | 复用逻辑，替换驱动 | M | 依赖 SudoVDA，必须换 VDD |
| SudoVDA | 无 License | **不使用** | — | 默认保留所有权利；不得分发 |
| ViGEmBus | BSD-3（已归档） | Fork/维护；独立驱动包 | M/L | 签名；Win11 兼容；反作弊；长期自研 VHF HID |
| HidHide | MIT | 集成 | S | 隐藏物理手柄；用户授权 |
| vJoy | GPL（社区） | 不推荐 | — | 陈旧/GPL/兼容性 |
| Linux uinput | Kernel GPL（用户态 API） | 用户态使用 | M | Wayland 需 libei/portal |
| macOS IOHIDUserDevice/DriverKit | Apple API | 自研 | L | entitlement/签名；游戏识别/震动需实测 |

**结论：** P1 先做 Windows 虚拟显示（VDD）+ 真实手柄直通；虚拟手柄用 ViGEmBus 分支做可选实验特性；P2 再评估自研 VHF HID 与 macOS/Linux 虚拟手柄。

### 1.8 复用决策矩阵

| 组件 | P0 | P1 | P2 | 集成方式 | 负责人角色 |
| --- | --- | --- | --- | --- | --- |
| libwebrtc | ● | ● | ● | native/media 源码/预编译 | 媒体工程师 |
| Sunshine/Apollo | — | ●（Sidecar PoC） | ●（源码融合评估） | Sidecar → 源码 | 媒体/Windows 工程师 |
| moonlight-common-c | — | ● | ● | 静态库 | 媒体/客户端工程师 |
| RustDesk | ○（参考 UI/平台） | ●（选择性移植） | ● | 参考/组件 | Flutter/Windows 工程师 |
| EasyTier | — | ○（可选） | ● | Sidecar | 网络工程师 |
| VDD | — | ● | ● | 驱动 Fork | Windows 驱动工程师 |
| ViGEmBus/HidHide | — | ○（可选） | ● | 驱动 Fork | Windows 驱动工程师 |
| FFmpeg | ● | ● | ● | LGPL 构建 | 媒体工程师 |
| coturn/Pion | ● | ● | ● | 服务端 | Go 工程师 |

### 1.9 双模媒体架构

    Flutter SessionPage
      └─ SessionController
           ├─ MediaMode.nativeWebRtc
           │    └─ native/media/webrtc → libwebrtc PeerConnection
           │         ├─ VideoTrack (H.264/HEVC/AV1)
           │         ├─ AudioTrack (Opus)
           │         └─ DataChannels (ctrl/input/file)
           └─ MediaMode.gameStream
                └─ native/media/gamestream → moonlight-common-c
                     ├─ GameStream control/video/audio
                     └─ 本地 TCP/UDP 代理 / EasyTier overlay
                        └─ Apollo/Sunshine Sidecar

**统一接口（C ABI）：**

    typedef enum { MEDIA_MODE_NATIVE = 0, MEDIA_MODE_GAMESTREAM = 1 } MediaMode;

    typedef struct {
      MediaMode mode;
      const char* host;        // native: signaling session; gamestream: 127.0.0.1/overlay IP
      int port;                // gamestream: 47989 etc.
      int width, height, fps;
      int bitrate_kbps;
      const char* codec;       // "h264" | "hevc" | "av1"
      int hdr;                 // 0/1
      int chroma_444;          // 0/1
    } MediaConfig;

    typedef struct {
      int rtt_ms;
      int fps;
      int bitrate_kbps;
      int packet_loss_ppm;
      int dropped_frames;
      const char* path;        // "lan" | "ipv6" | "p2p" | "relay" | "overlay"
      const char* codec;
      int width, height;
    } MediaStats;

    // 返回 0 成功；负值为错误码
    int media_engine_create(MediaMode mode, const MediaConfig* cfg, MediaEngineHandle** out);
    int media_engine_start(MediaEngineHandle* h);
    int media_engine_stop(MediaEngineHandle* h);
    int media_engine_set_quality(MediaEngineHandle* h, const MediaConfig* cfg);
    int media_engine_request_keyframe(MediaEngineHandle* h);
    int media_engine_get_stats(MediaEngineHandle* h, MediaStats* out);
    int media_engine_get_texture(MediaEngineHandle* h, uint32_t* out_texture_id);
    void media_engine_destroy(MediaEngineHandle* h);

**Flutter 侧：** Texture(textureId: mediaTextureId)；HUD 只读 MediaStats；不把帧数据传进 Dart。

#### 1.9.1 与 T005 的双模接口对齐（codex-1 2026-12-01 确认）

- 线上字段以 T005 protocol/v1 为准：session.invite.payload.mode、session.accept.payload.mode；枚举 builtin.rtc | bridge.gamestream。v1 没有 switch 消息；模式变更必须关闭旧 sid 并发新邀请（新 sid），不能热改。
- 同一 sid 只允许一个媒体引擎处于 active；模式变更时停止旧引擎、释放所有按键/摇杆状态、重置输入基线，再启动新引擎，避免重复注入。
- bridge.gamestream v1 仅走“已固定设备公钥的点对点加密覆盖网”（如 WireGuard）；LAN 也必须满足该条件。builtin.rtc 可直接走 LAN/ICE/TURN。
- GameStream 桥接仅在“已认证/已配对 Sunshine 主机 + 固定公钥覆盖网 + 全链路 E2E 保护”时启用；TURN 不直接代理整套 GameStream 端口。
- P0 先在 Apple Silicon 本机双进程 loopback 验证内置 WebRTC 通道；Windows 测试机到位后再做 Windows 采集/硬编与 GameStream PoC，按真实能力报告。
- 远程终端、端口映射属于后续能力版本；P0 不实现，UI 仅保留占位。

### 1.10 不建议直接复用/必须替换

| 项目 | 原因 | 替代 |
| --- | --- | --- |
| SudoVDA | 无明确 License | Virtual-Display-Driver（MIT）/ IddSampleDriver（MS-PL） |
| RustDesk 整体协议栈 | 第二套 rendezvous/relay，重复造栈 | 只复用 UI/平台模块/思路 |
| Sunshine Web UI 公网暴露 | 安全风险；与我们的控制面重复 | Host Agent 本地管理 |
| Moonlight Qt UI | GPL；与 Flutter 设计不一致 | 只参考渲染/平台胶水 |
| ViGEmBus 原仓库长期不动 | 已归档；Win11 兼容风险 | Fork 维护或自研 VHF HID |
| EasyTier 与 TURN 同时启用 | 双层中转/MTU/排障复杂 | 二选一，UI 明确路径 |
| iOS 带 GPL/AGPL | App Store 条款冲突 | 独立 permissive 版或不上架 |

## 2. 跨平台客户端（Flutter）与被控端一体化 UX / 组件树规范

### 2.1 信息架构与路由

**产品形态：** 一个安装包同时具备“主控端 + 被控端”角色；首次启动选择“本机用途”（可多选），之后可在设置中切换。桌面端以窗口 + 托盘为主；移动端以“设备列表 + 会话全屏”为主。

**顶层导航：**

    App
    └─ AppShell
       ├─ NavigationRail（桌面/平板）或 NavigationBar（手机）
       │   ├─ 设备 Devices
       │   ├─ 协助 Assist
       │   └─ 设置 Settings
       └─ SessionRoute（全屏，无底部导航）

**路由表（go_router）：**

| 路径 | 页面 | 说明 |
| --- | --- | --- |
| /login | LoginPage | 账号登录 + 自建服务器配置 |
| /onboarding | OnboardingPage | 首次启动：用途、权限、Host 服务安装 |
| /devices | DevicesPage | 我的设备列表 |
| /devices/:deviceId | DeviceDetailPage | 设备详情/快捷操作 |
| /assist | AssistPage | 本机设备码 + 连接他人 |
| /session/:sessionId | SessionPage | 串流会话全屏 |
| /settings | SettingsPage | 设置总览 |
| /settings/account | AccountSettingsPage | 账号/服务器/退出 |
| /settings/security | SecuritySettingsPage | 审批/2FA/客户端锁/历史 |
| /settings/streaming | StreamingSettingsPage | 编码/画质/HDR/码率 |
| /settings/input | InputSettingsPage | 键鼠/手柄/触控/快捷键 |
| /settings/audio | AudioSettingsPage | 声音/麦克风/降噪 |
| /settings/privacy | PrivacySettingsPage | 黑屏/静音/锁屏/剪贴板 |
| /settings/network | NetworkSettingsPage | IPv6/TURN/代理/EasyTier |
| /settings/about | AboutPage | 版本/开源许可/日志/诊断 |

**重定向规则：**

- 未登录且无自建服务器配置 → /login。
- 已登录但 Host 服务未安装 → /onboarding（可跳过，仅主控）。
- 会话被挂断/结束 → 返回来源页，并保留“最近会话”卡片。
- 深链/扫码 → 解析 device_id/assist_code，登录后跳转。

### 2.2 页面规格与组件树

#### 2.2.1 LoginPage（登录 / 自建服务器）

| 组件 | 关键元素 | 状态 | 交互/验收 |
| --- | --- | --- | --- |
| BrandHeader | Logo、产品名、版本 | — | 不显示广告/营销 |
| ServerSelector | 官方服务器 / 自建服务器 | selected | 切换后显示配置面板 |
| ServerConfigPanel | URL、TLS 指纹、测试连接、保存 | idle/testing/ok/error | 指纹不匹配给明确错误；支持扫码导入配置 |
| LoginForm | 手机号/邮箱、验证码/密码、OAuth | idle/sending/logging/error | 验证码倒计时；错误不泄露账号是否存在 |
| LoginButton | 主按钮 | disabled/loading | 登录成功写 token + 设备密钥 |
| LocalOnlyLink | “仅局域网使用” | — | P1；P0 可隐藏 |

**验收：** 自建服务器 URL 错误、证书过期、指纹不匹配、离线、登录失败均有可操作提示；登录成功 2 秒内进入设备页。

#### 2.2.2 DevicesPage（我的设备）

| 组件 | 关键元素 | 状态 | 交互/验收 |
| --- | --- | --- | --- |
| ThisDeviceCard | 设备名、设备 ID、临时验证码、倒计时、复制、刷新、允许被控开关、在线点 | host-running/host-stopped/offline | 复制成功 toast；刷新码有冷却；关闭被控后立即断开 |
| DeviceSearchBar | 名称/ID 搜索 | — | 本地过滤 + 远端搜索（可选） |
| DeviceFilterChips | 全部/在线/离线/收藏 | selected | 与搜索组合过滤 |
| DeviceList | 列表/网格 | loading/empty/error | 下拉刷新；WSS 实时更新 |
| DeviceCard | OS 图标、名称、在线点、最后在线、路径提示、标签、快捷按钮 | online/offline/busy/relay-only | 单击连接；长按/右键菜单；离线显示 WOL |
| EmptyState | 安装 Host、添加设备、扫码 | — | 一键复制下载链接/二维码 |
| WOLSheet | 唤醒方式、LAN 代理状态、进度 | idle/waking/online/timeout | 无代理时解释原因，不假装可唤醒 |

**DeviceCard 交互：**

- 主操作：连接（打开 SessionPage）。
- 次操作：观看（view-only）、文件、终端、WOL、详情。
- 在线状态：绿点在线、灰点离线、黄点“可唤醒”、红点“被占用/权限不足”。
- 路径提示：最近一次连接的 LAN/IPv6/P2P/RELAY 标签；无历史不显示。
- 系统图标：Windows/macOS/Linux/Android/iOS/TV；未知用通用图标。

#### 2.2.3 DeviceDetailPage（设备详情）

| 区域 | 内容 | 交互 |
| --- | --- | --- |
| Header | 设备名、OS、在线状态、编辑名称 | 重命名、收藏、删除 |
| 快捷操作 | 连接、观看、文件、终端、WOL、重启/关机 | 根据权限/在线状态禁用 |
| 显示 | 屏幕缩略图/数量、虚拟屏、超级屏 | P1；点击选择默认屏 |
| 质量 | 最近路径、RTT、FPS、码率 | 打开统计详情 |
| 权限 | 观看/控制/文件/剪贴板/输入 | 开关；修改需被控端确认 |
| 最近会话 | 时间、时长、路径、流量 | 点击重连；清空历史 |
| 高级 | 强制中转、IPv6、编码器 | P1/P2 |

#### 2.2.4 AssistPage（临时远程协助）

| 组件 | 关键元素 | 状态 | 交互/验收 |
| --- | --- | --- | --- |
| MyAssistCodeCard | 设备 ID、动态验证码、倒计时、刷新、复制、允许协助开关、验证方式 | enabled/disabled/expired | 刷新冷却；复制后提示“用完即改” |
| VerificationModeSheet | 验证码/免密/双重验证 | selected | 修改需本机确认；说明差异 |
| PeerConnectCard | 对方设备 ID、验证码（可选）、连接 | idle/connecting/waiting/error | 免密模式显示“等待对方同意” |
| RecentPeers | 最近协助设备 | — | 点击填入；可删除 |
| ApprovalDialog | 请求方账号/设备、权限、倒计时 60s、允许/拒绝 | pending/approved/denied/expired | 拒绝不泄露原因；超时自动拒绝 |
| AssistSession | 复用 SessionPage，工具栏精简 | — | 默认观看模式；可请求控制 |

**验收：** 被协助方不登录也能用精简版；验证码错误不通知被控端（防骚扰）；审批弹窗在锁屏/后台时用系统通知兜底。

#### 2.2.5 SessionPage（串流会话）

**布局（桌面）：**

    ┌──────────────────────────────────────────────────────────────┐
    │ SessionHud（自动隐藏）：返回 | 设备名 | 路径徽章 | RTT/FPS/码率 | 显示 | 画质 | 隐私 | 更多 │
    ├──────────────────────────────────────────────────────────────┤
    │                                                              │
    │ SessionViewport（原生 Texture，16:9/自适应，黑边可配置）       │
    │  - 远端光标/本地光标                                          │
    │  - 输入覆盖层（触控/虚拟键/手柄）                              │
    │  - Loading / Reconnect / Error Overlay                       │
    │                                                              │
    ├──────────────────────────────────────────────────────────────┤
    │ SessionToolbar：键盘 | 鼠标/触控 | 手柄 | 剪贴板 | 文件 | 终端 | 截图 | 全屏 | 虚拟键 │
    └──────────────────────────────────────────────────────────────┘

**布局（手机）：**

    ┌─────────────────────────────┐
    │ 紧凑 HUD（返回/路径/状态）    │
    │                             │
    │ 视频区域（全屏，刘海/安全区）  │
    │                             │
    │ 悬浮工具按钮（可拖拽）         │
    │ 虚拟键/手柄覆盖层（可编辑）     │
    │ 底部手势区（返回/多任务）       │
    └─────────────────────────────┘

| 组件 | 关键元素 | 状态 | 交互/验收 |
| --- | --- | --- | --- |
| SessionViewport | Texture、宽高比、缩放模式 | loading/streaming/reconnecting/error | 双击全屏；双指缩放（P1）；不把帧传 Dart |
| SessionHud | 返回、设备名、PathBadge、StatsChip、显示、画质、隐私、更多 | visible/hidden/pinned | 3 秒自动隐藏；鼠标移动/点击显示；可固定 |
| PathBadge | LAN/IPv6/P2P/RELAY/OVERLAY | 颜色+图标+tooltip | 点击展开路径详情（候选、RTT、节点） |
| StatsChip | RTT/FPS/码率 | 正常/警告/危险 | 点击打开 StatsOverlay |
| DisplayMenu | 物理屏/虚拟屏/超级屏/跟随客户端 | 多选/单选 | 切换黑屏 0.5-2s；失败回退 |
| QualityMenu | Auto/1080p60/1440p60/4K60、HDR、4:4:4、码率 | 可选项按能力禁用 | 禁用项显示原因（GPU/系统/带宽） |
| PrivacyMenu | 黑屏、关闭显示屏、自定义屏保、静音、禁用被控键鼠、自动锁屏 | 开关 | 危险操作二次确认；本地热键解除 |
| SessionToolbar | 键盘、鼠标/触控、手柄、剪贴板、文件、终端（P1）、截图、全屏、虚拟键 | 选中态 | P0 隐藏终端；移动端可折叠为悬浮球 |
| MediaModeBadge | NATIVE / GAMESTREAM | active/switching | 仅 idle/ended 可切换；切换=关闭旧 sid+新邀请，停流并释放输入 |
| ClipboardDrawer | 本地/远端剪贴板、发送/接收开关、历史 | idle/syncing/error | 大文本截断提示；敏感内容不自动同步 |
| FileDrawer | 拖拽区、队列、进度、暂停/继续、打开文件夹 | idle/transferring/paused/error | 背压：输入延迟升高自动暂停批量 |
| TerminalSheet | 会话标签、新建/接入、Shell、输出 | connecting/ready/closed | P1；terminal 能力协商后启用；P0 隐藏/禁用 |
| VirtualKeyOverlay | 键位、摇杆、视角区、透明度、编辑模式 | edit/play | 拖拽/缩放/保存/分享码；FPS 锁定 |
| GamepadOverlay | 双摇杆、ABXY、扳机、震动 | edit/play | 布局可保存；外接手柄时自动隐藏 |
| StatsOverlay | 编码器、分辨率、FPS、RTT、丢包、抖动、路径、节点 | 实时 | 可复制诊断信息 |
| ReconnectOverlay | 尝试次数、当前路径、取消 | reconnecting | 超时给“改用中转/降低画质” |
| ErrorOverlay | 错误码、原因、操作按钮 | error | 错误码与文档链接；可复制 |

**会话状态机：**

    idle → resolving → connecting → authenticating → streaming
                                  ↘ reconnecting ↗
    streaming → ended | error
    reconnecting → streaming | error

**关键交互：**

- 连接前：选择画质（Auto 默认）、观看/控制、是否请求文件/剪贴板权限。
- 连接中：显示“正在打洞/正在中转/等待被控端同意”；可取消。
- 流中：HUD 自动隐藏；鼠标移动到顶部/底部显示；键盘快捷键可配置。
- 断线：保留最后一帧 + 模糊遮罩；倒计时重连；可手动“改用中转”。
- 结束：回到来源页；显示本次时长/路径/流量；可“再次连接”。

#### 2.2.6 SettingsPage（设置）

| 分组 | 设置项 | 默认 | 说明 |
| --- | --- | --- | --- |
| 账号/服务器 | 账号、服务器 URL、TLS 指纹、退出 | 官方 | 自建服务器可保存多个 |
| 安全 | 新设备审批、2FA、客户端锁、可信设备、会话历史 | 审批开 | 高风险操作二次确认 |
| 串流 | 编码器（Auto/H264/HEVC/AV1）、画质（Auto/1080p60/1440p60/4K60）、HDR、4:4:4、码率、帧率上限 | Auto | 能力不足时禁用并解释 |
| 输入 | 键盘布局、快捷键直通、相对鼠标、手柄、触控模式、虚拟键布局 | 自动 | 提供“恢复默认” |
| 音频 | 远端声音、麦克风、降噪、音量 | 开 | 麦克风直连标注 Host 限制 |
| 隐私 | 黑屏、关闭显示屏、自定义屏保、静音、禁用被控键鼠、自动锁屏、剪贴板方向 | 关 | 危险项说明本地解除方式 |
| 网络 | IPv6、TURN/中转、端口范围、代理、EasyTier（可选） | 自动 | 显示当前路径/节点 |
| 关于 | 版本、开源许可、日志、诊断、检查更新 | — | 许可页列出 GPL/AGPL/LGPL 组件 |

#### 2.2.7 Host 端（被控端）与托盘

| 区域 | 内容 | 交互 |
| --- | --- | --- |
| 托盘菜单 | 状态、设备 ID/验证码、允许被控、隐私、设置、退出 | 左键打开主窗口；右键菜单 |
| 主窗口 | 本机设备卡、连接审批、权限、虚拟屏、驱动状态 | 与 DevicesPage 的 ThisDeviceCard 复用 |
| 权限引导 | 屏幕录制/辅助功能/服务安装/UAC | 分平台步骤；可跳过 |
| 驱动状态 | VDD/ViGEm/HidHide 版本、签名、重启需求 | 一键安装/修复；失败给日志 |
| 日志 | 最近事件、导出诊断包 | 脱敏；不含剪贴板/按键正文 |

### 2.3 Session HUD 详细规范

#### 2.3.1 PathBadge（路径徽章）

| 路径 | 颜色 | 图标 | 文案 | Tooltip |
| --- | --- | --- | --- | --- |
| LAN | 绿 #22C55E | 局域网 | LAN | 本地直连；延迟最低 |
| IPv6 | 蓝 #3B82F6 | 地球 | IPv6 | 原生 IPv6 直连 |
| P2P | 青 #14B8A6 | 双向箭头 | P2P | NAT 打洞直连 |
| RELAY | 琥珀 #F59E0B | 云 | 中转 | 经 TURN 节点；可能增加延迟/流量 |
| OVERLAY | 紫 #8B5CF6 | 网状 | 组网 | 经 EasyTier/覆盖网络 |
| DIRECT | 灰 #6B7280 | 插头 | 直连 | GameStream pinned overlay 内直连 |

**规则：**

- 路径变化时徽章闪烁一次 + toast（“已切换到中转”），不打断会话。
- RELAY/OVERLAY 在 HUD 常驻显示流量提示；可点击查看节点/原因。
- 路径不可用/降级时，HUD 显示可操作建议（“改用中转”“降低码率”）。
- 颜色不作为唯一信息载体：同时有图标 + 文案，满足色盲可访问性。

#### 2.3.2 StatsChip（实时指标）

- 默认显示：RTT、FPS、码率（如 28ms · 60fps · 18.4Mbps）。
- 颜色阈值：RTT <50ms 绿、50-120ms 琥珀、>120ms 红；FPS 低于目标 5 帧琥珀、10 帧红；丢包 >1% 琥珀、>3% 红。
- 点击打开 StatsOverlay，显示编码器、分辨率、色彩、丢包、抖动、解码/渲染耗时、路径、节点、会话时长。
- 指标每 1 秒更新；UI 节流到 500ms，避免抖动。

#### 2.3.3 QualityMenu（画质）

| 项 | 选项 | 禁用条件/提示 |
| --- | --- | --- |
| 预设 | Auto / 1080p60 / 1440p60 / 4K60 / 自定义 | 显示器/带宽不足时提示 |
| 帧率 | 30/60/90/120/144 | 双端高刷/编码能力不足时禁用 |
| 码率 | 5–100Mbps（P1）/最高 500Mbps（P2） | 上行不足时提示 |
| 编码 | Auto/H.264/HEVC/AV1 | 硬件/授权/对端不支持时禁用 |
| HDR | 开/关 | 仅 Windows↔Windows、双端 HDR、Win11 24H2 |
| 4:4:4 | 开/关 | NVIDIA/Intel 合格；AMD 降级；Android 主控不支持 |
| 缩放 | 适应窗口/原始/拉伸 | 原始可能出现滚动条 |

**交互：** 切换画质 300ms 防抖；切换编码/HDR 触发关键帧；失败自动回退并 toast；不在流中弹大段设置。

#### 2.3.4 PrivacyMenu（隐私）

| 项 | 说明 | 风险提示 |
| --- | --- | --- |
| 黑屏遮罩 | 被控端物理屏显示黑屏，远端正常 | 软件层；本地可热键解除 |
| 关闭显示屏 | 通过驱动关闭物理屏，仅虚拟屏输出 | 需要 VDD/驱动；失败回退黑屏 |
| 自定义屏保 | 上传图片伪装 | 订阅/自定义（可选）；图片本地存储 |
| 被控端静音 | 远端有声，被控端静音 | 可设置结束后恢复 |
| 禁用被控键鼠 | 锁定物理键鼠，防本地误操作 | 必须提供本地解除热键；二次确认 |
| 结束自动锁屏 | 断开后锁屏 | 与自动解锁配合 |
| 剪贴板方向 | 双向/仅发送/仅接收/关闭 | 默认双向；敏感场景建议关闭 |

**本地解除热键：** 默认 Ctrl+Alt+Shift+Esc（可在 Host 设置修改）；HUD/托盘提示；防止用户把自己锁在外面。

#### 2.3.5 媒体模式与输入互斥

- HUD 显示 MediaModeBadge（NATIVE/GAMESTREAM，内部映射 builtin.rtc/bridge.gamestream）；仅在 idle/ended 时允许切换。
- 切换 = 关闭旧 sid + 新邀请（新 sid）；旧引擎停止、释放按键/摇杆、重置输入基线、启动新引擎、重新请求关键帧。v1 没有 switch 消息。
- 同一时刻只有一个引擎接收输入；禁止 native 与 gamestream 同时注入。
- GameStream 模式显示 OVERLAY（覆盖网内 DIRECT），不显示 TURN 徽章；LAN 也走覆盖网。

#### 2.3.6 HUD 行为

- 自动隐藏：3 秒无操作；鼠标移到顶部/底部 8px 或点击屏幕边缘显示。
- 固定：双击 HUD 或 Ctrl+Alt+H。
- 移动端：HUD 半透明；安全区适配；横屏优先；竖屏提示旋转。
- 输入穿透：HUD 只消费自身区域；视频区域事件全部转发原生输入层。
- 键盘：Ctrl+Alt+Shift+Q 断开；Ctrl+Alt+Shift+F 全屏；Ctrl+Alt+Shift+S 统计；可在设置修改。

### 2.4 Flutter 状态管理与模块目录

#### 2.4.1 分层

    presentation (pages/widgets)
      ↓ watch/read
    application (controllers/notifiers)
      ↓ call
    domain (models/use cases/repository interfaces)
      ↑ implement
    infrastructure (FFI/IPC/REST/native texture)

**规则：**

- Widget 不直接调用 FFI/HTTP；只调用 Controller/Repository。
- Controller 不持有 BuildContext；导航通过 Router/回调。
- Domain 不依赖 Flutter；纯 Dart 模型 + freezed。
- 所有耗时/阻塞调用离开 UI isolate；视频帧不经过 Dart。

#### 2.4.2 依赖选型

| 库 | 用途 | 备注 |
| --- | --- | --- |
| flutter_riverpod | 状态管理/DI | 取代 RustDesk 的 provider/get 混用 |
| freezed + json_serializable | 不可变模型/联合类型 | 生成 .freezed.dart/.g.dart |
| go_router | 路由/深链/重定向 | 会话全屏路由 |
| flutter_rust_bridge | Rust FFI | v2.x；生成类型化绑定 |
| dio | REST 客户端 | OpenAPI 生成可选 |
| web_socket_channel | WSS 信令 | 或由 Rust 核心统一管理 |
| window_manager | 桌面窗口 | 最小尺寸/全屏/多窗口 |
| desktop_drop | 文件拖拽 | 桌面端 |
| file_picker | 文件选择 | 各端 |
| shared_preferences / secure_storage | 配置/令牌 | 令牌进 Keychain/Keystore |
| flutter_localizations + intl | i18n | 中/英 |
| golden_toolkit | 黄金测试 | HUD/设备卡 |

#### 2.4.3 Provider 清单

| Provider | 类型 | 职责 |
| --- | --- | --- |
| appConfigProvider | Provider | 环境/版本/功能开关 |
| serverConfigProvider | Notifier | 官方/自建服务器、TLS 指纹 |
| authControllerProvider | AsyncNotifier | 登录/刷新/登出 |
| deviceListControllerProvider | AsyncNotifier | 设备列表/搜索/过滤/刷新 |
| presenceProvider | StreamProvider | WSS 在线状态 |
| deviceDetailProvider.family | AsyncNotifier | 单设备详情 |
| assistControllerProvider | Notifier | 本机码/验证方式/审批 |
| sessionControllerProvider.family | AsyncNotifier | 会话生命周期/输入/画质/隐私 |
| sessionStatsProvider.family | StreamProvider | 实时指标 |
| transferControllerProvider.family | Notifier | 文件队列/进度/暂停 |
| clipboardControllerProvider.family | Notifier | 剪贴板方向/内容 |
| virtualKeyControllerProvider | Notifier | 键位布局/编辑/分享 |
| settingsControllerProvider | Notifier | 设置持久化 |
| hostControllerProvider | AsyncNotifier | Host 服务/驱动/托盘 |
| diagnosticsProvider | Provider | 日志/统计/导出 |

#### 2.4.4 状态机与模型

    enum SessionPhase { idle, resolving, connecting, authenticating, streaming, reconnecting, ended, error }
    enum PathType { lan, ipv6, p2p, relay, overlay, direct }
    enum TransferPhase { queued, transferring, paused, completed, failed }
    enum ApprovalPhase { pending, approved, denied, expired }

    class SessionState {
      final String sessionId;
      final SessionPhase phase;
      final PathType? path;
      final SessionStats? stats;
      final String? errorCode;
      final bool privacyBlackScreen;
      final bool hostInputLocked;
      final bool hostMuted;
    }

**SessionController 伪代码：**

    final sessionControllerProvider =
        AsyncNotifierProvider.autoDispose.family<SessionController, SessionState, String>(
      SessionController.new,
    );

    class SessionController extends AutoDisposeFamilyAsyncNotifier<SessionState, String> {
      @override
      Future<SessionState> build(String sessionId) async {
        final core = ref.watch(coreApiProvider);
        final events = core.sessionEvents(sessionId);
        ref.onDispose(() => core.closeSession(sessionId));
        return SessionState.initial(sessionId);
      }

      Future<void> connect(ConnectRequest req) async {
        state = const AsyncLoading();
        state = await AsyncValue.guard(() async {
          await ref.read(coreApiProvider).startSession(req);
          return SessionState.connecting(req.sessionId);
        });
      }
    }

#### 2.4.5 目录建议

    apps/client/
      lib/
        main.dart
        app/
          app.dart
          router.dart
          theme.dart
          l10n/
            app_zh.arb
            app_en.arb
        core/
          ffi/
            core_api.dart          # flutter_rust_bridge 生成
            core_events.dart
            core_error.dart
          ipc/
            host_ipc.dart
            host_events.dart
          media/
            native_texture.dart
            media_engine.dart
          network/
            control_api.dart       # OpenAPI 生成
            ws_signal.dart
          storage/
            settings_store.dart
            secure_store.dart
          logging/
            logger.dart
        features/
          auth/
            presentation/login_page.dart
            application/auth_controller.dart
            domain/auth_repository.dart
          devices/
            presentation/devices_page.dart
            presentation/device_card.dart
            presentation/this_device_card.dart
            application/device_list_controller.dart
            domain/device.dart
          assist/
            presentation/assist_page.dart
            presentation/approval_dialog.dart
            application/assist_controller.dart
          session/
            presentation/session_page.dart
            presentation/session_hud.dart
            presentation/session_toolbar.dart
            presentation/path_badge.dart
            presentation/stats_chip.dart
            presentation/clipboard_drawer.dart
            presentation/file_drawer.dart
            presentation/terminal_sheet.dart
            presentation/privacy_sheet.dart
            presentation/virtual_key_overlay.dart
            presentation/gamepad_overlay.dart
            application/session_controller.dart
            domain/session_state.dart
          settings/
            presentation/settings_page.dart
            presentation/streaming_settings.dart
            presentation/privacy_settings.dart
            application/settings_controller.dart
          host/
            presentation/host_page.dart
            presentation/host_tray.dart
            application/host_controller.dart
        shared/
          widgets/
            app_button.dart
            status_dot.dart
            empty_state.dart
            error_banner.dart
            confirm_dialog.dart
          models/
            device.dart
            session.dart
            transfer.dart
          utils/
            formatters.dart
            validators.dart
      test/
        widget/
        unit/
        golden/
      integration_test/
        app_test.dart
      macos/ windows/ android/ ios/

### 2.5 FFI / IPC 边界

#### 2.5.1 Rust 核心（flutter_rust_bridge v2）

**对外 API（crates/core/src/api.rs）：**

| 方法 | 入参 | 返回 | 说明 |
| --- | --- | --- | --- |
| init | InitConfig | CoreInfo | 初始化日志/设备密钥/配置目录 |
| get_this_device | — | DeviceInfo | 本机 ID/名称/平台 |
| login | LoginRequest | AuthSession | 账号/自建服务器 |
| list_devices | — | Vec<Device> | 设备列表 |
| refresh_device_code | device_id | DeviceCode | 临时码/过期时间 |
| start_session | SessionRequest | SessionHandle | 建立会话（native/gamestream） |
| accept_session | session_id, decision | () | 被控端接受/拒绝邀请 |
| send_input | session_id, InputEvent | () | 键鼠/手柄/触控 |
| set_clipboard | session_id, ClipboardData | () | 剪贴板同步 |
| offer_file | session_id, FileOffer | transfer_id | 文件传输 |
| cancel_transfer | transfer_id | () | 取消/暂停 |
| set_privacy | session_id, PrivacyState | () | 黑屏/静音/输入锁 |
| close_session | session_id | () | 主动断开 |
| shutdown | — | () | 退出清理 |

**事件（Stream<CoreEvent>）：**

    CoreEvent =
      | DevicePresenceChanged { device_id, online, last_seen }
      | SessionPhaseChanged { session_id, phase, path, error_code }
      | SessionStatsUpdated { session_id, stats }
      | ApprovalRequested { session_id, requester, permissions, expires_at }
      | TransferProgress { transfer_id, phase, bytes, total }
      | ClipboardIncoming { session_id, mime, data }
      | HostEvent { kind, payload }
      | CoreError { code, message, retryable }

**线程/内存规则：**

- FFI 调用不阻塞 UI isolate；Rust 侧用 Tokio runtime，回调切回 Dart 通过 Stream。
- 大块数据（文件/剪贴板）用 Uint8List/零拷贝视图；不逐块跨 FFI 传小对象。
- 会话句柄用 opaque ID；Dart 不持有 Rust 指针。
- 所有错误映射为 CoreError，不抛 panic；Rust 侧 catch_unwind 兜底。

#### 2.5.2 Native Media（C ABI + Texture）

- native/media/include/media_engine.h 暴露 media_engine_*（见 1.9）。
- 平台层创建原生 Texture（Windows D3D11 shared texture / macOS IOSurface / Android SurfaceTexture），把 texture ID 通过 platform channel 给 Flutter。
- Flutter 只拿到 int textureId 和 MediaStats；不接触帧数据。
- 质量切换/关键帧/停止通过 C ABI 调用；错误码映射到 MediaError。
- 音频由 native 直接输出；Flutter 只控制音量/静音。

#### 2.5.3 Host IPC（JSON-RPC 2.0）

**传输：**

- Windows：Named Pipe \\.\pipe\remote-desktop-host
- macOS/Linux：Unix Socket ~/Library/Application Support/RemoteDesktop/host.sock 或 /run/user/<uid>/remote-desktop-host.sock

**方法：**

| 方法 | 入参 | 返回 | 说明 |
| --- | --- | --- | --- |
| host.status | — | HostStatus | 服务/驱动/权限/版本 |
| host.session.accept | session_id, decision | () | 接受/拒绝邀请 |
| host.privacy.set | PrivacyState | () | 黑屏/静音/输入锁 |
| host.display.list | — | Vec<DisplayInfo> | 物理/虚拟屏 |
| host.display.select | display_id | () | 切换 |
| host.virtual_display.create | DisplayConfig | DisplayInfo | P1 |
| host.driver.status | — | DriverStatus | VDD/ViGEm/HidHide |
| host.wol.wake | device_id | WolResult | 唤醒 |
| host.logs.tail | lines | Vec<LogEntry> | 脱敏日志 |
| host.shutdown | — | () | 退出 |

**事件：** host.event：session.requested、privacy.changed、display.changed、driver.changed、wol.result。

**规则：**

- Host 服务只做生命周期/更新/驱动/托盘；交互输入助手在用户会话。
- IPC 消息带 v、id、method、params、ts；错误用 JSON-RPC error。
- 不允许 IPC 传视频帧；只传控制/状态。
- 所有 IPC 调用鉴权：本地用户 SID/UID + 一次性 token。

### 2.6 设计 Tokens 与组件规范

| Token | 值 | 用途 |
| --- | --- | --- |
| space.xs | 4 | 图标/紧凑间距 |
| space.sm | 8 | 卡片内间距 |
| space.md | 12 | 列表项 |
| space.lg | 16 | 页面边距 |
| space.xl | 24 | 区块间距 |
| radius.sm | 8 | 输入框/按钮 |
| radius.md | 12 | 卡片 |
| radius.lg | 16 | 弹窗/抽屉 |
| path.lan | #22C55E | LAN |
| path.ipv6 | #3B82F6 | IPv6 |
| path.p2p | #14B8A6 | P2P |
| path.relay | #F59E0B | 中转 |
| path.overlay | #8B5CF6 | 组网 |
| path.direct | #6B7280 | 直连 |
| hud.height | 48 | 桌面 HUD |
| hud.autoHide | 3s | 自动隐藏 |
| motion.fast | 120ms | 按钮/开关 |
| motion.normal | 200ms | 抽屉/弹窗 |
| type.title | 16/600 | 页面标题 |
| type.body | 14/400 | 正文 |
| type.caption | 12/400 | 辅助信息 |

**组件规范：**

- 按钮：主按钮填充、次按钮描边、危险按钮红色；加载态禁用 + 进度。
- 输入框：错误态红色边框 + 说明；密码可见切换。
- 卡片：hover/pressed 反馈；在线点 + 文本，不只靠颜色。
- 弹窗：最大宽度 480；危险操作需输入确认或二次确认。
- Toast：底部/顶部；不遮挡 HUD；3 秒自动消失。
- 空态：插画 + 一句解释 + 主操作；不写营销文案。
- 加载：骨架屏优先于转圈；超过 2 秒显示“仍在连接/可取消”。

### 2.7 桌面端 / 移动端差异

| 维度 | 桌面端 | 移动端 |
| --- | --- | --- |
| 导航 | NavigationRail + 多窗口 | NavigationBar + 全屏会话 |
| 会话窗口 | 可调整大小/多窗口/画中画 | 全屏/横屏/小窗（P1） |
| 输入 | 键鼠、快捷键直通、相对鼠标 | 触控、虚拟键、外接键鼠/手柄 |
| 文件 | 拖拽、剪贴板、文件夹 | 系统分享/文件选择器/相册 |
| 后台 | 托盘/服务常驻 | 前台服务/后台保活；来电/切换网络 |
| 权限 | 屏幕录制/辅助功能/服务 | 录屏/无障碍/通知/电池优化 |
| 性能 | 高码率/多屏 | 发热/电量/网络切换；默认 1080P60 |
| 安全 | 客户端锁/老板键 | 生物识别/应用锁 |

**移动端手势：**

- 单指：鼠标左键/拖动。
- 双指：滚动/缩放（可配置）。
- 三指：呼出键盘/工具栏（可配置）。
- 长按：右键。
- 边缘滑动：系统返回；HUD 区域不拦截视频手势。
- 虚拟键编辑：长按空白进入编辑；拖动/缩放/透明度；保存/分享码。

### 2.8 可访问性与国际化

- 所有图标按钮有 tooltip/semanticLabel；路径/状态不仅有颜色。
- 键盘全导航：Tab 顺序、Enter/Space 激活、Esc 关闭弹窗。
- 字体缩放 0.8–1.3 不破坏布局；HUD 可换行/折叠。
- 中/英 ARB；错误码有对应文案；不拼接句子。
- 对比度 ≥ 4.5:1；深色/浅色主题。
- 动画可关闭（减少动态效果）。

### 2.9 UX 验收清单

| # | 场景 | 通过标准 |
| --- | --- | --- |
| 1 | 首次启动 | 3 步内完成登录/自建服务器；权限引导可跳过 |
| 2 | 设备离线 | 显示最后在线 + WOL 可用性；不显示“连接”可点 |
| 3 | 连接审批 | 弹窗 60s 倒计时；拒绝/超时都有明确结果 |
| 4 | 路径切换 | HUD 徽章 1s 内更新；不中断画面；toast 不遮挡 |
| 5 | 画质切换 | 失败自动回退；禁用项有原因 |
| 6 | 隐私黑屏 | 本机热键可解除；断开后恢复 |
| 7 | 文件传输 | 1GB 文件进度准确；暂停/续传；冲突提示 |
| 8 | 剪贴板 | 方向可关；大文本截断提示；不写日志 |
| 9 | 断线重连 | 保留最后一帧；3 次退避；可手动中转 |
| 10 | 结束会话 | 回到来源页；显示时长/路径/流量 |
| 11 | 无障碍 | 键盘可完成连接/断开；屏幕阅读器可读状态 |
| 12 | 多语言 | 中/英切换不重启；无硬编码文案 |

## 3. P0 垂直闭环工程 WBS

### 3.1 P0 范围与前置假设

**P0 目标：** Windows 被控端 + Windows/macOS/Android 主控端，1080P60，LAN/IPv6/STUN/ICE/TURN，E2E，文件/剪贴板/输入，基础隐私，开机自启，端到端冒烟通过。

**P0 明确不做：** 4K/HDR/4:4:4、虚拟显示/多屏/超级屏、键位映射/虚拟手柄、iOS/TV、macOS/Linux 被控、WOL、UAC/锁屏界面、多用户/审计、全球节点、Web 客户端、EasyTier 产品化。

**P0 允许的 PoC：** Sunshine/Apollo + moonlight-common-c 的 1080P60 桥接验证（只验证可行性，不进入产品主路径）。

**前置条件：**

| 条件 | 要求 | 责任 |
| --- | --- | --- |
| 协议 v1 | T005 的 OpenAPI/JSON Schema 可生成 Go/Rust/Dart 类型 | 架构/协议 |
| Windows 测试机 | Windows 11 x64 + NVIDIA/Intel GPU + 管理员权限 + 双网卡可选 | 测试/IT |
| macOS 开发机 | Apple Silicon，Flutter/Rust/Go/CMake 已就绪 | 开发 |
| Android 真机 | Android 10+，支持 USB 调试/无线调试 | 测试 |
| 网络样本 | 家庭 NAT、公司网、5G 热点、IPv6、对称 NAT/双 CGNAT | 测试 |
| 代码签名 | Windows EV 证书（P1 驱动前）；macOS notarization 证书 | 运维/法务 |
| CI | macOS arm64 + Windows x64 runner；缓存 libwebrtc/Flutter | DevOps |

### 3.2 M1：服务端控制面 + 信令 + 中转兜底 + Docker

**目标：** 两个客户端能登录、看到在线状态、创建会话、交换 SDP/ICE、拿到 TURN 凭据；Docker 一键启动。

| ID | 工作包 | 交付物（文件/接口） | 验收 |
| --- | --- | --- | --- |
| M1-01 | 协议骨架 | 直接消费 protocol/v1/openapi.json、signaling.schema.json、errors.json、vectors.json；Go/Rust 生成类型；契约测试 | 生成代码可编译；schema/向量校验通过；UUIDv4/RFC3339 整秒；未知字段拒绝 |
| M1-02 | 账号/设备 REST | services/control/internal/api/auth.go、devices.go；PostgreSQL migrations；JWT；设备公钥/挑战 | openapi.json 的 /auth/login、/devices/challenges、/devices、/devices/{id}/signal-tickets、/devices/{id}/access-codes、/access-codes/redeem、/me/config 通过；错误码来自 errors.json |
| M1-03 | 信令/在线 | services/control/internal/signal/hub.go、session.go；WSS /v1/signal；presence TTL；幂等/重放保护 | 两客户端 offer/answer/candidate；在线/离线 5s 内更新；重复消息不重复应用 |
| M1-04 | TURN 票据 | internal/relay/ticket.go；WSS relay.request/relay.ticket；coturn HMAC；短 TTL/限额 | turnutils_uclient 可分配/中继；过期/撤权拒绝；日志不含 secret |
| M1-05 | WOL 协调 | internal/wol/agent.go；openapi /devices/{id}/wake、/wake/{wake_id}；WSS wol.dispatch/wol.result；一次性 wake_id | 假 agent 收到请求；重放拒绝；超时/离线有明确状态 |
| M1-06 | 部署 | deploy/docker-compose.yml、coturn/turnserver.conf、Caddyfile、.env.example、Makefile | 全新机器 docker compose up -d 后 /healthz 200；迁移自动执行 |
| M1-07 | 互操作测试 | tests/interop/signaling_test.go、turn_test.sh、wol_test.sh | CI 一键跑；失败样本入报告 |

**M1 验收命令：**

    cd services/control
    go test ./...
    go vet ./...
    cd ../..
    docker compose -f deploy/docker-compose.yml up -d
    ./tests/interop/run_m1.sh
    ./tests/interop/turn_test.sh

**M1 完成定义：**

- OpenAPI 与 schema 进入 protocol/v1，Go/Rust 类型由生成器产出。
- 两个真实客户端（可用 Go 测试客户端）完成登录/在线/会话/候选交换。
- TURN 凭据可用；中转路径能跑通 echo。
- Docker 一键启动；健康检查/日志/迁移/备份路径明确。
- 无明文密钥/令牌/验证码进入日志。

### 3.3 M2：Rust P2P 核心 + E2EE + 输入/文件/剪贴板通道

**目标：** 两个 Rust 进程完成设备配对、会话建立、路径选择、E2E 数据通道、输入状态恢复、1GB 文件续传；支持 LAN→RELAY 切换。

| ID | 工作包 | 交付物（文件/接口） | 验收 |
| --- | --- | --- | --- |
| M2-01 | crates/core 骨架 + FFI | crates/core/Cargo.toml、src/lib.rs、src/api.rs、src/ffi.rs；直接消费 signaling/channel/engine/vectors；flutter_rust_bridge 配置 | cargo test 通过；Flutter 生成绑定可编译；不自定义第二套 envelope/错误码 |
| M2-02 | 身份/配对 | src/identity/{keys.rs,pairing.rs}；ed25519 设备密钥；QR/短认证串；配对记录签名 | 篡改/重放/换钥失败；撤销后拒绝；密钥存系统密钥库 |
| M2-03 | 会话/路径状态机 | src/session/{state.rs,path.rs,signaling.rs,capability.rs}；session.invite/accept、rtc.offer/answer、ice.*、relay.*；LAN/IPv6/P2P/RELAY；重连 | 状态机单测覆盖；模式变更走新 sid；路径切换不丢输入基线；首帧前失败可回退 |
| M2-04 | 输入通道 | src/input/{protocol.rs,state.rs}；rd.ctrl.v1（input.key/button/state）+ rd.motion.v1（input.motion）；序号/代际；按下集合恢复 | 断线/切路释放所有按键；相对鼠标不丢量；1000 次事件无重复 |
| M2-05 | 文件/剪贴板 | src/transfer/{clipboard.rs,file.rs,chunk.rs,resume.rs}；rd.file.v1 45 字节头；SHA-256；背压/续传；clipboard.text | 1GB 文件续传校验一致；剪贴板 16KiB/消息；超限走文件 |
| M2-06 | E2EE/安全 | DTLS 指纹绑定；数据通道加密；重放窗口；日志脱敏；权限检查 | 篡改指纹/重放/冒用设备在首帧前失败；抓包无明文；日志无正文 |
| M2-07 | 互操作/回环 | tests/loopback.rs、tests/e2ee.rs、tests/transfer.rs；两个进程脚本 | CI 一键跑；LAN/RELAY 两种路径；失败报告含原因 |

**M2 关键接口：**

    // crates/core/src/session/state.rs
    pub enum SessionPhase {
        Idle, Resolving, Connecting, Authenticating, Streaming, Reconnecting, Ended, Error,
    }

    pub struct SessionConfig {
        pub session_id: String,
        pub peer_device_id: String,
        pub media_mode: MediaMode, // NativeWebRtc | GameStream
        pub permissions: Permissions,
        pub preferred_path: PathPreference,
    }

    pub trait Transport {
        async fn send(&self, channel: Channel, msg: Bytes) -> Result<()>;
        async fn recv(&self) -> Result<(Channel, Bytes)>;
        fn stats(&self) -> TransportStats;
    }

**M2 验收命令：**

    cargo test --workspace
    cargo clippy --workspace -- -D warnings
    cargo fmt --all --check
    ./tests/interop/run_m2.sh

**M2 完成定义：**

- 两进程可配对、建会话、传输入/剪贴板/文件；路径切换后输入状态正确。
- E2EE 失败路径全部拒绝；日志不含敏感正文。
- FFI 绑定在 Flutter 侧可调用；内存/线程规则有文档。
- 1GB 文件续传/摘要校验；背压不会拖垮输入。

### 3.4 M3：跨平台媒体串流核心 + Sunshine/Moonlight 桥接验证

**目标：** Windows 采集/硬编 1080P60 → libwebrtc → macOS/Windows 解码/渲染/音频；input-to-photon 可测；Sunshine/Apollo + moonlight-common-c 1080P60 PoC 跑通。

| ID | 工作包 | 交付物（文件/接口） | 验收 |
| --- | --- | --- | --- |
| M3-00 | libwebrtc 构建 spike | tools/build/libwebrtc.md；macOS arm64/Windows x64 构建脚本；固定 revision | 两端可产出静态库/动态库；CI 缓存；失败有回退方案 |
| M3-00a | macOS 双进程 loopback | tools/loopback/README.md；macOS 采集/编码/解码环回；无 Windows 依赖 | 本机两进程 1080P60 连续 10 分钟；验证 native 通道与统计 |
| M3-01 | MediaEngine C ABI + 假引擎 | native/media/include/media_engine.h、src/fake_engine.cc；Flutter Texture stub | Flutter 可显示假帧；C ABI 单测；错误码映射 |
| M3-02 | Windows 采集 | src/capture/win/{dxgi_capture.cc,wgc_capture.cc}；帧池/时间戳/重建 | 1080P60 采集 30 分钟；分辨率/显示器切换恢复 |
| M3-03 | 硬件编码 | src/encode/{nvenc_encoder.cc,qsv_encoder.cc,amf_encoder.cc,openh264_encoder.cc}；码率/关键帧 | 1080P60 硬编；CPU 占用达标；失败回退软件 |
| M3-04 | WebRTC 传输 | src/webrtc/{peer_connection.cc,video_track.cc,data_channel.cc}；RTP/RTCP/统计 | 两进程 1080P60；RTT/丢包/码率可观测；RELAY 回退 |
| M3-05 | 解码/渲染/音频 | src/decode/{d3d11_decoder.cc,videotoolbox_decoder.mm}；src/audio/{wasapi_loopback.cc,opus_encoder.cc}；src/render/* | 音画同步 <80ms；无花屏/撕裂；30 分钟稳定 |
| M3-06 | Sunshine/Apollo PoC | integrations/sunshine/README.md、scripts/fetch_apollo.sh、config/apollo.conf；integrations/moonlight-common-c/ 子模块；PoC 客户端 | 1080P60 串流成功；pinned overlay（含 LAN）+ 已认证主机 + E2E；记录端口/配对/延迟/画质；不暴露公网；TURN 不代理 GameStream |
| M3-07 | 基准工具 | tools/bench/{latency_probe,frame_trace,network_sim}.md；报告模板 | input-to-photon P50/P95；帧时间线；弱网 1%/3% 丢包报告 |

**M3 验收命令：**

    cmake -S native/media -B build/media -G Ninja -DCMAKE_BUILD_TYPE=Release
    cmake --build build/media
    ctest --test-dir build/media --output-on-failure
    ./tools/bench/run_latency.sh --duration 600 --resolution 1920x1080 --fps 60

**M3 完成定义：**

- Windows→macOS/Windows 1080P60 稳定 30 分钟；硬件编码优先；软件回退可用。
- 输入到光子 P50 <50ms（LAN 目标）、P95 可解释；音频同步可测。
- 统计项（RTT/FPS/码率/丢包/编解码耗时）进入 HUD。
- Sunshine/Apollo PoC 有可复现脚本、配置、结果与风险清单；不进入 P0 产品路径。
- 若 libwebrtc 构建阻塞，回退 libdatachannel 做 P0 闭环，需领班确认。

### 3.5 M4：Flutter 桌面端 UI 联调与端到端冒烟

**目标：** 用户可登录/自建服务器、看设备、连接、看 HUD、切画质、用剪贴板/文件、断开/重连；macOS/Windows/Android 可构建。

| ID | 工作包 | 交付物（文件/接口） | 验收 |
| --- | --- | --- | --- |
| M4-01 | App Shell/路由/主题/i18n | apps/client/lib/app/{app.dart,router.dart,theme.dart}、l10n/*.arb | flutter analyze 通过；深链/重定向正确；中英切换 |
| M4-02 | 登录/自建服务器 | features/auth/*；core/network/control_api.dart | 官方/自建切换；TLS 指纹校验；错误提示 |
| M4-03 | 设备列表/在线/WOL | features/devices/*；DeviceCard/ThisDeviceCard；presence | 在线/离线实时；WOL 状态；空态/错误态 |
| M4-04 | 协助/审批 | features/assist/*；ApprovalDialog | 60s 倒计时；允许/拒绝/超时；免登录精简版入口 |
| M4-05 | 会话/HUD/工具栏 | features/session/*；PathBadge/StatsChip/QualityMenu/PrivacyMenu | 连接/断开/重连；路径徽章；画质切换；隐私开关 |
| M4-06 | 剪贴板/文件/虚拟键（终端占位） | ClipboardDrawer/FileDrawer/VirtualKeyOverlay；TerminalSheet 仅占位 | 1GB 文件；暂停/续传；剪贴板方向；键位编辑/分享；终端 P1 |
| M4-07 | E2E/黄金/构建 | integration_test/app_test.dart；test/golden/*；CI 脚本 | macOS/Windows 构建；E2E 冒烟；黄金图稳定 |

**M4 验收命令：**

    cd apps/client
    flutter analyze
    flutter test
    flutter test integration_test/app_test.dart -d macos
    flutter build macos --debug
    # Windows CI:
    flutter build windows --debug

**M4 完成定义：**

- 从登录到会话到断开全流程可点；错误可恢复。
- HUD 路径/统计/画质/隐私与核心事件一致；无假数据。
- 视频通过 Texture 显示；HUD 不拦截视频输入。
- 桌面/移动布局可用；无障碍标签/键盘导航基础可用。
- E2E 脚本在 CI 可重复跑；golden 图稳定。

### 3.6 P0 端到端验收矩阵

| # | 场景 | 步骤 | 通过标准 |
| --- | --- | --- | --- |
| E1 | 登录/自建 | 输入官方/自建 URL、TLS 指纹、账号 | 2s 内进设备页；错误可操作 |
| E2 | 在线状态 | 两台设备登录/退出/断网 | 5s 内更新；不闪断 |
| E3 | LAN 连接 | 同 LAN Windows 主机 → macOS 客户端 | 首帧 <3s；1080P60；LAN 徽章 |
| E4 | WAN P2P | 家庭 NAT → 5G 热点 | 首帧 <5s；P2P 徽章；RTT 可解释 |
| E5 | 中转兜底 | 阻断 UDP/对称 NAT | 自动 RELAY；画面可用；提示流量 |
| E6 | 审批 | 新设备连接 | 60s 弹窗；拒绝/超时；无未授权输入 |
| E7 | 输入 | 键盘/鼠标/相对鼠标/快捷键 | 无卡键；断开释放所有按键 |
| E8 | 剪贴板 | 双向文本、超限、关闭方向 | 内容一致；超限提示；日志无正文 |
| E9 | 文件 | 1GB 文件、暂停/续传、冲突 | 摘要一致；续传正确；冲突可处理 |
| E10 | 隐私 | 黑屏/静音/输入锁/自动锁屏 | 本机热键解除；断开恢复 |
| E11 | 重连 | Wi-Fi→5G、睡眠恢复 | 3 次退避；保留最后一帧；可手动中转 |
| E12 | 长连 | 30 分钟 + 文件 + 音频 | 不崩；内存/CPU 达标；无泄漏 |

### 3.7 并行派工与代码所有权

    T005 协议 v1
      ├─ M1 服务端（Go）────────────┐
      ├─ M2 Rust 核心（Rust）────────┤
      │    └─ M3 媒体（C++/Rust）────┤
      └─ M4 Flutter（Dart）──────────┘
           ↑ 可先用 mock API/假媒体并行

| 角色 | 负责 | 主要目录 | 交接物 |
| --- | --- | --- | --- |
| Go 工程师 | M1 | services/control、deploy | OpenAPI 实现、集成测试 |
| Rust 工程师 | M2 | crates/core | FFI API、状态机、通道 |
| 媒体工程师 | M3 | native/media、integrations | C ABI、采集/编解码、基准 |
| Flutter 工程师 | M4 | apps/client | 页面/组件、E2E |
| Windows 驱动工程师 | P1 | drivers/* | VDD/ViGEm 驱动包 |
| QA | 全链路 | tests/*、tools/bench | 验收报告、回归集 |
| DevOps | 基础设施 | deploy、CI | Docker/CI/签名/监控 |

**并行规则：**

- M1-01（协议骨架）必须先完成；之后 M1/M2/M4 可并行。
- M3 依赖 M2-03（会话/路径）与 M2-06（E2EE）；在此之前用假 Transport/假引擎。
- M4 依赖 M1-02/M1-03 的 mock 与 M2-01 的 FFI 骨架；不等待 M3。
- 每周一次集成分支；contract test 必须绿；跨组接口变更先改 schema。

### 3.8 风险与回退

| 风险 | 触发 | 回退/缓解 |
| --- | --- | --- |
| libwebrtc 构建失败 | macOS/Windows 工具链/版本 | 固定 revision + 预编译缓存；P0 回退 libdatachannel，P1 再评估 |
| Windows 测试机缺失 | 无 GPU/管理员权限 | 先用假引擎 + 录屏样本；M3 验收延期但不阻塞 M1/M2/M4 |
| Apollo/SudoVDA License | 虚拟屏依赖 | 替换 VDD；不使用 SudoVDA；P1 只做 PoC |
| ViGEmBus 归档/签名 | Win11/反作弊 | 真实手柄优先；虚拟手柄可选；长期自研 VHF HID |
| Flutter 视频纹理/HDR | 平台合成差异 | P0 只 SDR 1080P60；HDR 走原生窗口/独立 surface 评估 |
| UAC/锁屏 | 安全桌面 | P0 不承诺；P1 服务级方案；失败时提示本机确认 |
| EasyTier 双层中转 | MTU/延迟/排障 | 默认关闭；UI 显示 OVERLAY；与 TURN 二选一 |
| GPL/AGPL App Store | iOS 上架 | P0/P1 不做 iOS；P2 独立 permissive 版 |
| 范围蔓延 | 同时做 4K/虚拟屏/键位 | 按 P0 清单门禁；PoC 不进入主路径 |

### 3.9 Definition of Done（所有任务通用）

- 代码格式化/静态检查通过（gofmt/go vet、cargo fmt/clippy、clang-format、dart format/analyze）。
- 单元测试 + 集成测试；关键路径有 E2E。
- 错误码/日志/指标/追踪埋点；日志脱敏。
- 公开接口有 schema/注释；协议变更更新 protocol/v1。
- 第三方 License 头/NOTICE 更新；无新增未登记依赖。
- 功能开关/降级路径；失败可恢复。
- 文档：README/运行说明/故障排查；变更记录。
- 性能预算：首帧、RTT、CPU/内存、包体；超预算需评审。

## 4. 线上协议：以 T005 protocol/v1 为唯一权威

> 本节不再定义第二套字段。所有线上字段、枚举、错误码、文件头、签名/JCS 规则以 T005 落盘契约为准；客户端/服务端从同一份 schema 生成类型，禁止手写第二套 JSON。T006 只保留“UI/核心如何消费这些字段”的映射。

### 4.1 权威文件与消费方

| 文件 | 用途 | 消费方 |
| --- | --- | --- |
| protocol/v1/openapi.json | HTTP 控制面：登录、设备、ACL、临时码、WOL、配置 | Go 控制面 / Flutter（生成 Dart client） |
| protocol/v1/signaling.schema.json | WSS 帧：信封、签名、会话、ICE、中转、WOL | Go 信令 / Rust 会话 |
| protocol/v1/engine.schema.json | 本地引擎：probe/capabilities/start/ready/presented/stop/stopped/failed | Rust / C++ 媒体 |
| protocol/v1/channel.schema.json | DataChannel：session.ready、media.select/confirm、input、clipboard、file | Rust / Flutter |
| protocol/v1/errors.json | 错误码、HTTP 状态、重试分类 | Go / Rust / Flutter |
| protocol/v1/vectors.json | 注册、签名、摘要、二进制文件块向量 | 全部 / CI 契约测试 |

### 4.2 线上字段与 UI 映射

| UI/业务概念 | 线上字段/枚举 | 规则 |
| --- | --- | --- |
| 媒体模式 | session.invite.payload.mode、session.accept.payload.mode；builtin.rtc | bridge.gamestream | UI 可显示 NATIVE / GAMESTREAM；线上必须用枚举 |
| 模式切换 | 关闭旧 sid → 发新 session.invite（新 sid） | v1 没有 switch 消息；不能热改；旧引擎停止、释放输入、重置基线 |
| 桥接传输 | media.select.payload.bridge.transport = pinned_overlay | 必填 host_overlay_ip、host_overlay_public_key、viewer_overlay_public_key、gamestream_cert_sha256、app_id |
| 桥接安全 | 固定公钥覆盖网 + 已配对 GameStream 证书 | LAN 也必须走 pinned overlay；TURN 不代理整套 GameStream |
| 权限 | session.invite.payload.scopes、session.accept.payload.granted | view/audio/input/clipboard.read/write/file.read/write；至少 view；方向以主机为基准 |
| 画质 | invite.payload.formats[]、media.select.payload.format、media.confirm.payload.select_id | 整条元组比较；禁止把不同宽高/位深/色度拼成新能力 |
| 路径 | builtin：LAN / IPv6 / P2P / RELAY；bridge：OVERLAY / DIRECT | UI 的 DIRECT 只表示 pinned overlay 内直连；不是公网直连 |
| 输入 | rd.ctrl.v1（input.key/button/state）、rd.motion.v1（input.motion） | 单引擎输入；断线/撤权/切代清空按下状态 |
| 文件 | rd.file.v1（file.offer/accept/commit/result） | 45 字节头；1–12288 字节内容；无 CRC32 |
| 剪贴板 | rd.ctrl.v1 的 clipboard.text | 方向授权；单消息 UTF-8 ≤16 KiB |
| 终端/端口映射 | v1 未定义 | 后续能力版本；P0/P1 不实现，UI 仅占位 |
| 错误 | errors.json 的 code | 不使用自定义错误码；UI 按 retry 分类显示 |

### 4.3 WSS 帧（引用 T005，不复制）

**通用必填：** v=1、id（UUIDv4）、type、from、to、payload。设备互发帧另带 sid、generation（v1 为 1）、key_version、sig；服务端管理帧不带这些字段。

**v1 消息类型（仅此列表）：**

| 类型 | 方向/用途 |
| --- | --- |
| heartbeat / presence | 设备→服务端心跳/WOL 目标；服务端→订阅方在线状态 |
| ack / error | 服务端处理结果；error.payload.request_id 回指原帧 |
| session.invite | 主控→主机；payload.mode = builtin.rtc 或 bridge.gamestream；scopes/formats/expires_at/grant_id |
| session.accept | 主机→主控；payload.mode 必须与 invite 一致；invite_hash/granted/expires_at |
| session.reject | 主机→主控；invite_hash/reason（declined/expired/untrusted/unsupported） |
| session.close | 双端；reason（user/revoked/expired/transport/identity/unsupported） |
| rtc.offer / rtc.answer | 主控 offer、主机 answer；accept_hash/offer_hash、sdp、fingerprint_sha256 |
| ice.candidate / ice.end | 双端增量候选与每个 MID 的结束标记 |
| rtc.restart_request | 主机请求主控发起 ICE restart；reason |
| relay.request / relay.ticket | 已获准会话申请 TURN 凭据；返回 urls/username/credential/expires_at |
| wol.dispatch / wol.result | 服务端派发唤醒作业；代理回执、目标上线确认 |

**v1 不存在：** session.offer、session.answer、session.approve、session.ready（WSS）、session.error、session.media_mode、ts 字段、session_id 字段、UUIDv7。

**签名/编码：**

- 设备互发帧用 Ed25519 签名；签名输入为 ASCII 域 remoteDesktop/v1/signal + 零字节 + JCS(帧去掉顶层 sig)。
- 前序引用为 hex(SHA256(JCS(完整已签名帧)))，例如 invite_hash/accept_hash/offer_hash。
- 密钥/签名用无填充 base64url；ID 用 UUIDv4；时间 RFC3339 UTC 整秒；SHA-256 小写 64 位十六进制。
- 服务端不改写签名字段；接收方先验签再进状态机。

### 4.4 DataChannel（引用 T005）

**标签与可靠性：**

| 标签 | 可靠性 | 消息 |
| --- | --- | --- |
| rd.ctrl.v1 | 可靠有序 | session.ready、media.select、media.confirm、input.key、input.button、input.state、clipboard.text |
| rd.motion.v1 | 无序，maxRetransmits=0 | input.motion |
| rd.file.v1 | 可靠有序 | file.offer、file.accept、file.commit、file.result + 二进制块 |

**约束：**

- 单条 JSON UTF-8 ≤16 KiB；seq 从 1 开始，按 (sid,generation,发送方,标签) 递增。
- 文件块头 45 字节：1 字节版本 0x01 + 16 字节 sid + 4 字节 generation + 16 字节 file_id + 8 字节 offset + 1–12288 字节内容。
- bufferedAmount ≥256 KiB 暂停写入，≤64 KiB 恢复；文件摘要 SHA-256，原子提交。
- 终端/端口映射不在 v1；未协商消息返回 INVALID_MESSAGE。

### 4.5 M1/M2/M3/M4 引用规则

| 任务 | 必须消费 | 禁止 |
| --- | --- | --- |
| M1 服务端 | openapi.json、errors.json、signaling.schema.json、vectors.json | 自建 /sessions、/turn/credentials、自定义错误码、UUIDv7 |
| M2 Rust 核心 | signaling/channel/engine/vectors | 自定义 envelope、session.offer/answer、CRC32 |
| M3 媒体 | engine.schema.json、channel.schema.json 的 media.select/confirm | 绕过 engine 状态机直接起流 |
| M4 Flutter | 生成的 Dart 类型 + 本表映射 | 手写 JSON、复制字段名、用 UI 枚举上线上 |

### 4.6 禁止清单（防两套规范漂移）

- 禁止 UUIDv7：v1 用 UUIDv4。
- 禁止 ts/session_id：WSS 用 sid/generation，时间按 T005 规则处理。
- 禁止 /v1/sessions、/v1/turn/credentials：用 openapi.json 的 /devices/{id}/signal-tickets、/devices/{id}/access-codes、/access-codes/redeem、/devices/{id}/wake 等。
- 禁止 session.offer/answer/approve/ready/error：用 rtc.offer/answer、session.accept、DataChannel session.ready、error。
- 禁止 CRC32：文件完整性用 SHA-256；块头按 45 字节。
- 禁止第二套错误码：只用 errors.json。
- 禁止把 bridge.gamestream 走 TURN 或公网明文：v1 只允许 pinned_overlay。

## 5. 附录

### 5.1 推荐 Monorepo 目录（编码起点）

    remoteDesktop/
      apps/
        client/                 # Flutter
        host/                   # Rust/C++ Host 服务 + 用户会话助手
      crates/
        core/                   # Rust 会话/身份/输入/传输/FFI
        protocol/               # 由 protocol/v1 生成的 Rust 类型
      native/
        media/                  # libwebrtc + 采集/编码/解码/渲染 + gamestream
        platform/               # Win32/ObjC++/Linux 平台胶水
      drivers/
        virtual-display/        # VDD fork（MIT）
        vigem/                  # ViGEmBus fork（BSD-3）
      integrations/
        sunshine/               # Apollo/Sunshine Sidecar 构建/配置
        moonlight-common-c/     # GPL-3.0 子模块
      services/
        control/                # Go 控制面
      protocol/
        v1/                     # OpenAPI/JSON Schema/错误码
      deploy/
        docker-compose.yml
        coturn/
        caddy/
      tests/
        interop/
        e2e/
      tools/
        bench/
        build/
      docs/
        research/
        architecture/

### 5.2 常用命令（CI 基线）

    # Go
    cd services/control && go test ./... && go vet ./...

    # Rust
    cargo test --workspace
    cargo clippy --workspace -- -D warnings
    cargo fmt --all --check

    # Native
    cmake -S native/media -B build/media -G Ninja -DCMAKE_BUILD_TYPE=Release
    cmake --build build/media
    ctest --test-dir build/media --output-on-failure

    # Flutter
    cd apps/client
    flutter analyze
    flutter test
    flutter test integration_test/app_test.dart -d macos
    flutter build macos --debug

    # 服务端
    docker compose -f deploy/docker-compose.yml up -d
    ./tests/interop/run_m1.sh

### 5.3 参考

1. T002 产品调研：docs/research/01-product-and-ecosystem.md
2. T003 技术架构：docs/research/02-tech-architecture-and-p2p.md
3. T005 协议契约：docs/architecture/01-system-and-protocol.md（进行中）
4. Sunshine：https://github.com/LizardByte/Sunshine（GPL-3.0）
5. Apollo：https://github.com/ClassicOldSong/Apollo（GPL-3.0）
6. Moonlight：https://github.com/moonlight-stream/moonlight-qt（GPL-3.0）
7. moonlight-common-c：https://github.com/moonlight-stream/moonlight-common-c（GPL-3.0）
8. RustDesk：https://github.com/rustdesk/rustdesk（AGPL-3.0）
9. EasyTier：https://github.com/EasyTier/EasyTier（LGPL-3.0）
10. Virtual-Display-Driver：https://github.com/VirtualDrivers/Virtual-Display-Driver（MIT）
11. ViGEmBus：https://github.com/nefarius/ViGEmBus（BSD-3-Clause，归档）
12. HidHide：https://github.com/nefarius/HidHide（MIT）
13. libwebrtc：https://webrtc.googlesource.com/src/（BSD-3-Clause）
14. coturn：https://github.com/coturn/coturn（BSD-3-Clause）
15. Flutter：https://flutter.dev/（BSD-3-Clause）
16. flutter_rust_bridge：https://github.com/fzyzcjy/flutter_rust_bridge（MIT）
17. Riverpod：https://riverpod.dev/（MIT）
18. go_router：https://pub.dev/packages/go_router（BSD-3-Clause）

### 5.4 变更记录

| 版本 | 日期 | 作者 | 变更 |
| --- | --- | --- | --- |
| v1.0 | 2026-12-01 | custom-1 | 初版：路线 C 复用清单、Flutter UX/组件树、P0 WBS、协议最小约定 |
