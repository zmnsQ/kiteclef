# 跨平台远程桌面与游戏串流技术架构

2026-12-01 · T003 · 架构调研与原型验收建议

**建议首版采用 Go 控制服务、可独立部署的 coturn 节点、原生 libwebrtc 端到端传输，以及 Rust 会话核心和 Flutter 客户端界面。** 两端自行采集、编解码、渲染和处理输入。服务端管理用户与设备，协调连接，只有直连在连接时限内不可用或会话已失去可用直连时，才承载中转流量。先用一套协议贯通桌面和移动端，再用对照实验判断 4K 高刷是否值得增加第二套传输。

| 需要拍板的事项 | 建议 | 何时重新评估 |
| --- | --- | --- |
| 公网可用性 | LAN、原生 IPv6、公网 IPv4／NAT 直连、TURN 依次偏好。候选并行检查 | 分运营商、地址族和网络类型统计首帧及稳定直连率后，调整等待窗口 |
| 游戏模式 | 原生 RTP/RTCP 视频和 Opus 音频，硬编硬解，软硬件能力协商。1080p60 做兼容基线，4K120 与 4K144 分开验收 | 编解码和显示链均有余量、瓶颈确在传输时，再试 QUIC DATAGRAM |
| 身份与隐私 | 首次配对在两端确认设备身份，后续用设备签名绑定会话指纹。TURN 只接触媒体及控制密文 | 发布前验证信令篡改、设备换钥、撤销及中转降级流程 |
| 平台承诺 | 共用账号、会话协议和 UI，同时按主控端／被控端及系统会话状态公布能力 | 每个高刷档位、锁屏、虚拟屏、防窥和手柄组合均须真机出具结果 |

本报告根据协议规范、操作系统 API 和项目实现整理。架构、阈值与开发次序均为设计建议。尚无本项目在真实运营商网络和设备上的打洞率、时延、画质或费用账单。

## 一、连接、控制面与中转

### 1.1 一次会话怎样建连

1. **授权。** 主控端经 HTTPS 登录，选择已绑定主机，请求观看、输入或文件等具体权限。信令服务在主机的出站 WSS 通道投递邀请。两端核验设备身份与主机本地授权。仅在此后交换候选、ICE 临时凭据及签名的会话描述。局域网发现用 mDNS/DNS-SD 或手动选择已配对设备，广播临时服务标识。设备名、账号和凭据不写入广播。AP 隔离、跨 VLAN、组播被禁时，仍可经信令交换局域网候选。[DNS-SD][dnssd]、[WebRTC 地址隐私][ipprivacy]
2. **收集与检查。** 两端运行完整 ICE，按 Trickle ICE 增量交换 host、STUN 获取的 srflx 候选，接收检查时也可发现 prflx。先检查允许使用的局域网接口与双栈地址，随后按候选到达时机交错发起其他直连检查。由 controlling 端提名实际双向可达的候选对。地址前缀相似、STUN 成功、同公网出口和设备“在线”都不足以判定两端可直连。[ICE][ice]、[Trickle ICE][trickle]、[双栈 ICE][dualstack]
3. **选路。** 下表是产品偏好。候选类别与偏好要落到原生实现支持的接口排序、ICE 检查和提名策略。一个 IPv6 host 候选既可能属于 LAN，也可能经公网路由。同 LAN 的 IPv4 应能优先于绕公网的 IPv6。公网有可达 IPv4 时直接纳入，无需制造 NAT 映射。允许系统 VPN 路由策略优先。[ICE][ice]、[双栈 ICE][dualstack]

| 优先级 | 候选及可用条件 | 连接与切换行为 |
| --- | --- | --- |
| 1 · LAN | 已配对设备在允许的本地接口上通过认证连通性检查 | 直接开流。遇到重叠私网地址或多网卡，用实际路由和候选对识别，不凭 SSID 授权 |
| 2 · 原生 IPv6 | 两端有可路由 IPv6，防火墙允许双方会话流量 | 和 IPv4 交错检查，避免 IPv6 黑洞拖慢首帧。ULA 只在实际可路由域内使用 |
| 3 · IPv4 直连／NAT 穿透 | 可达公网地址、STUN 映射、对端反射候选，或经授权获得的网关映射 | 复用该传输的 UDP socket，双端配合检查。成功即选直连，监测 NAT 重绑定与接口变化 |
| 4 · TURN 中转 | 直连检查失败、超过首连时限或当前直连已经不可用 | 按区域签发短期凭据，优先 TURN/UDP，再试网络策略允许的 TURN/TCP 或 TURN/TLS。TLS 443 须给 TURN 配置可用入口，受限 HTTP 代理仍可能拒绝 |

**首连与重选。** 建议原型从“约 1 秒仍无可用直连就并行准备 TURN，约 2 秒仍无可用直连就允许提名中转”开始。若所有直连候选已失败，可提前进入兜底。两个时限都是本项目调参起点，TURN 分配和开始大流量转发分开计量。连接后看 consent、RTT、丢包、抖动、队列和冻结。短时抖动先调码率；持续失效触发重连。Wi-Fi 切蜂窝、休眠恢复或 VPN 切换时重新收集候选。若原生栈支持双方协商的重提名则验证后使用，否则走 ICE restart 并更新代际。旧路仍可用时保留到新路实际解码出帧，随后释放旧分配。旧路已断则显示重连。中转期间在网络改变或退避定时器到期后复查直连，观察稳定窗口再切回，避免反复切换。输入的会话代际和按键状态随切换核对。[ICE][ice]、[同意有效性检查][consent]、[TURN][turn]

### 1.2 NAT 穿透方案及边界

| 方案 | 解决的问题 | 代价与选型 |
| --- | --- | --- |
| 标准 ICE + STUN + TURN | ICE 负责收集、检查和提名。STUN 让端点看到特定目的地址对应的公网映射。TURN 为不可达的对端提供可达的中转候选 | 选作主线，有标准状态机、跨端实现和统计。STUN 服务器看到的端口可能随目的端变化；即使获取了公网地址也必须做端到端检查。[ICE][ice]、[STUN][stun]、[TURN][turn] |
| Tailscale 的协调服务与 DERP | 协调端分发信息，端点建立直接路径，DERP 能转发经 WireGuard 加密的包。实现还支持 peer relay | 借鉴中转后继续寻找直连、路径可观测性和节点目录。Tailscale 常先经中转建链再升级；本项目按成本目标延后媒体中转。DERP 与 TURN 的端点协议不同，直接引入整套覆盖网会增加虚拟网卡、组网和权限运维。[Tailscale 连接类型][tsconn]、[DERP 实现][derp] |
| RustDesk 的 hbbs / hbbr | hbbs 负责 ID 注册、设备会合与打洞协调，直连失败后通过 hbbr 转发；两者可分开自建 | 借鉴控制面与大流量转发独立部署。其客户端与服务端遵循自身协议；采用 WebRTC 后用 ICE 与 TURN 完成这两类职责，避免维护两个会话体系。[RustDesk 自建架构][rustdesk] |
| PCP、NAT-PMP、UPnP IGD | 主机向允许它管理的本网关申请端口映射，或申请适用的防火墙规则。PCP 有租期，NAT-PMP 和 IGD 的兼容性由网关决定 | 仅在已授权网络选用；按网关能力优先 PCP，再选 NAT-PMP／IGD。记录租约、续约与撤销，映射端口仍要求端到端认证。家庭路由器能映射不代表上游 CGNAT 同意，企业网或多级 NAT 仍回到 ICE。[PCP][pcp]、[NAT-PMP][natpmp]、[UPnP IGD][igd] |

**如何处理“对称 NAT”。** 分开看映射是否依赖目的地址／端口，以及过滤是否只允许特定来源。一次 STUN 请求只能观测那一次映射。可对本项目的多个 STUN 端点比较映射变化作为诊断信号，以实际 peer-to-peer 检查决定路由。一侧受限而另一侧端口稳定时，后者仍可能从认证检查学到有效的对端反射候选。双方均严格依赖目的端、双层 CGNAT 或 UDP 被封时，及时使用可用中转。按两端组合统计，不能把单侧 NAT 类型换算成成功率。[NAT 行为术语][nat]、[ICE][ice]、[Tailscale 的 NAT 研究][tsnat]

| 对称 NAT 增强思路 | 成立前提 | 本项目取舍 |
| --- | --- | --- |
| 端口预测 | 网关对不同目的端分配的端口存在短时稳定规律。端口随机化、并发业务或多层映射会使推断失效 | 只作为自有网关测试中的对照，统计比标准 ICE 多成功的会话，以及延长的首帧时间 |
| 生日悖论式探测 | 两边候选集合有机会相交；一次端口碰撞还须满足过滤条件。单侧困难与双侧困难的成本差异很大 | 研究价值在于解释成功率上限。生产默认关闭，无法从理想随机模型推断运营商网络结果 |
| 多端口并发 | 增加端口或映射的多样性有机会绕开单一映射的偶然失败，也会争用 NAT 表、无线电和握手预算 | 首版只并行验证已授权会话中交换的有效候选；优先补齐 IPv6、网关租约及稳定中转。评估时设检查预算、冷却和终止条件 |

这些技术的适用前提与局限可参照 Tailscale 的工程分析。实验结果必须同时报告额外直连收益、失败会话耗时、探测流量及电耗。[工程分析][tsnat]

### 1.3 中转费用、部署与端到端加密

**自建拓扑。** 最小安装可在一台有公网地址的机器上运行控制服务、PostgreSQL 和 coturn，分别配置域名、证书、端口与持久化。扩展时保留一个逻辑控制面，按区域放多台有稳定公网地址的 TURN 节点，公布区域、地址族、容量与健康状态。根据双方到节点的可达性、RTT、出口价格和余量下发少量候选，避免每次会话在所有区域分配资源。单次 allocation 绑定具体节点；节点下线先停止新分配，存量自然排空，突然失效则重新申请其他节点并做 ICE restart。直连媒体无需穿过控制服务。[TURN][turn]、[coturn][coturn]

**费用模型。** 若按单向公网出口计费，每 GB 取十进制，月中转出口约为 `会话总小时 × 按时长计算的中转占比 × 中转期间平均总输出 Mbps × 0.45` GB。例：1,000 会话小时、10% 时间经中转、平均输出 20 Mbps，约 **900 GB**。降为 5% 时约 450 GB。码率输入若取视频编码器值，要另加音频、输入、文件、重传及封装开销；若取节点实际总出口则已经包含这些流量。双向计费、跨区、双中转节点间的流量、包量或峰值带宽收费须按节点供应商账单另算。固定实例、IPv4 和监控费用另列。

**准入和限流。** 控制服务只为已授权会话发短寿命 TURN 凭据，限制每账号并发、每用户配额、单分配带宽及全节点容量；到期前为仍获授权的会话续用或重配。限制中转目的地址范围，避免公共转发和访问节点内网。忙时先压文件，再降视频档位并保留输入和音频预算。部署者可设月流量上限和地区策略。UI 显示“中转／UDP 或 TCP／当前清晰度”，额度耗尽且直连不通时明确报告原因。节点只上报流量、分配数、错误类别和粗粒度路径统计。[coturn 配额与带宽配置][turnconfig]、[TURN 权限与租期][turn]

| 信任边界 | 实施办法与验证 |
| --- | --- |
| 初次配对 | 每个安装生成长期设备签名密钥，私钥进系统密钥库。由已信任端扫描含公钥指纹的一次性二维码，或让用户在两台设备上核对由同一次握手导出的短认证串。双方签收配对记录。无人值守授权须在主机本地启用，明确允许哪些设备以及观看、控制、文件等权限 |
| 信令与密钥 | 将会话 ID、两端设备 ID、角色、随机挑战、有效期、会话代际和双方 DTLS 证书指纹绑定到两端签名的握手记录。两端校验配对公钥、时效和实际 DTLS 指纹后才解锁媒体与输入。换钥需原可信设备批准或重新配对。账号密码重置本身不给予新设备控制权，撤销后拒绝新连并结束受影响的已连会话 |
| 媒体与控制 | 初版在两个应用端终止 DTLS。媒体密钥由 DTLS-SRTP 协商，RTP/RTCP 受 SRTP/SRTCP 保护；键鼠、手柄、剪贴板和文件的 SCTP 数据通道在端到端 DTLS 内。TURN/TLS 的外层加密止于 TURN 节点，内层保护仍在。控制面不接收解密密钥。日志与崩溃报告排除 SDP 凭据、按键和剪贴板正文。[WebRTC 安全架构][rtcsecurity]、[DTLS-SRTP][dtls]、[数据通道][sctp] |
| 其他协议选项 | 如后续评估自定义 UDP，可对照有成熟实现的 Noise 握手及协议定义的重放、序号、密钥更新机制。X25519 和 ChaCha20-Poly1305 是构件，尚需认证握手、消息边界、重放窗口和密钥生命周期。QUIC 可沿用其 TLS 身份认证并绑定已配对设备。[Noise 规范][noise]、[QUIC][quic] |

这里的“零知识”指中转／信令服务拿不到会话内容明文。它们仍能看到连接 IP、设备授权关系、时序、包大小和流量，RTP 的部分头部也可能可见；端点被控制或恶意软件更新不在此保证内。验收应让替换指纹、重放旧授权和冒用设备身份的握手均在发送首帧／执行输入前失败，另在项目自己的 TURN 节点核对流量与日志。抓包未出现明文只是其中一项检查。[WebRTC 安全架构][rtcsecurity]

### 1.4 控制服务职责与 Go / Rust 选择

| 逻辑模块 | 持久数据、接口与故障行为 |
| --- | --- |
| 账号、设备与授权 | 原生客户端采用 OIDC 授权码 + PKCE，经系统浏览器登录；控制服务校验令牌并登记设备公钥、所有者、ACL 与吊销版本。PostgreSQL 保存权威记录。观看、控制、文件、唤醒分别授权。登录成功后仍要完成设备配对。[OIDC][oidc]、[原生应用授权][nativeauth] |
| 在线状态与信令 | 每台主机主动建 WSS，带抖动的心跳刷新 TTL。区分“离线／在线／可尝试连接／已首帧”；租约过期或连接断开更新状态。信令只转发邀请、签名描述、ICE 候选、终止和代际。请求有过期时间与幂等键，晚到的上一代候选丢弃 |
| STUN、TURN 凭据与统计 | STUN 与 TURN 为独立可扩展的数据面基础设施，控制面下发端点和短寿命凭据。只对使用统计做聚合。信令暂时失联时，已建立的直连可在本地授权租期内继续；新 WAN 建连、需信令的换路和在线撤销会受影响。高敏策略可选择失联即断 |
| 同 LAN 在线设备代发 WOL | 主机在清醒时登记允许唤醒的网卡和可信代理，在代理本地绑定目标 MAC、接口和凭据。云端将带签名、时效、目标及一次性请求 ID 的唤醒请求路由给一台在线且已授权的代理。代理核验后仅向已登记网卡所属广播域发 Magic Packet。通过目标启动后认证心跳及可建连状态确认，分别显示“已提交／代理已发包／主机已上线／超时”。无代理、跨 VLAN 隔离、固件／网卡不支持该电源状态或设备断电时无法保证唤醒。代理不保存远控私钥。[Windows WOL 电源状态][wol] |
| 配置与键位同步 | 用带版本号的配置对象和条件更新检测多端冲突；保留最后可用配置。密钥、无人值守批准、设备级本地权限不随普通配置同步。若要求云端也看不到键位内容，再由可信设备端加密配置负载及管理恢复密钥 |

**推荐 Go 模块化单体起步。** HTTP/WSS、定时任务、数据库、OIDC 和配置同步属于 I/O 工作，首阶段没有中央信令处理视频帧的需求。Go 易于交付单一服务二进制，和 coturn 分开扩缩，也可用 Pion 编写互通测试。Rust + Tokio 同样适合，优势在于与端侧共用类型及细粒度资源控制，成本在多语言团队的异步学习、诊断和交付。先以版本化消息 schema 共用契约；单实例用内存保存在线连接和租约，数据库保存权威设备与授权。第二实例出现时再增加带 TTL 的共享 presence、实例路由和跨实例消息总线。中转是首要带宽成本，替换控制服务语言无法节省媒体出口。[Pion][pion]、[coturn][coturn]

## 二、音视频、输入与可靠数据

### 2.1 三条传输路线

| 路线 | 低时延与弱网行为 | 可靠业务与工程代价 | 决策 |
| --- | --- | --- | --- |
| 原生 WebRTC | ICE、DTLS-SRTP、RTP/RTCP、反馈、带宽估计、节奏发送和抖动缓冲已有实现。RTX/NACK 和 FEC 取决于协商、编解码与栈配置。原生可接硬编、设置队列和观察帧时序，默认会议参数须重测 | SCTP/DTLS 提供有序／无序、可靠／部分可靠通道。批量数据仍争用链路和发送缓存。库体积、构建与版本升级成本较高 | **生产基线。** 先实现 Windows 主机到原生跨端接收，保留浏览器互通的协议条件。[WebRTC 传输][rtctrans]、[数据通道][sctp]、[WebRTC FEC][fec] |
| QUIC DATAGRAM + Stream | DATAGRAM 不等待丢包重传，仍受连接拥塞窗口、包大小和路径 MTU 限制。独立可靠流避免跨流交付的队头阻塞；共享拥塞、排队和链路损失仍影响所有流。连接迁移可处理地址变化，首次跨 NAT 连接仍需会合、路径检查与中转适配 | Stream 可分载控制和文件。需自行定义帧分片、播放时钟、丢包恢复、反馈、自适应、发送优先级及 ICE/TURN 与 QUIC 的接合。浏览器 WebTransport 的常规客户端—服务器模型也要另行评估 | **第二阶段候选。** 仅接入相同的原生采集、编码及展示管线做 A/B，计入真正的双端互通和回退成本。[QUIC][quic]、[DATAGRAM 扩展][datagram] |
| 自定义 UDP／RTP | 自主决定帧期限、FEC 分组、NACK、关键帧恢复及 pacing。GCC 按时延／丢包反馈适配目标码率，BBR 类算法估计瓶颈带宽和传播 RTT。单有拥塞控制器仍需反馈、发包调度、编码器码率闭环、公平性及无线网络测试 | 自建加密会话、拥塞公平、PMTU、重连、可靠消息与平台互通。Sunshine/Moonlight 有现成 GameStream 系列实现及 FEC 代码；Parsec 历史公开资料描述其专有 UDP 协议 BUD 和定制拥塞控制，公开信息无法据此还原现网协议 | **专项实验。** 当可归因的尾延迟收益超过双栈维护成本再推进。无需假定三个产品共用 GCC、BBR 或同一协议。[Moonlight 视频队列][moonfec]、[Parsec 对 BUD 的描述][parsec]、[GCC 实现][gcc]、[BBR 草案][bbr]、[UDP 拥塞原则][udp] |

**WebRTC 实现的选用。** 同名协议下，拥有媒体通道和交付完整视频引擎是两个不同的工程范围。

| 实现 | 合适位置 | 选用前要承担的工作 |
| --- | --- | --- |
| Google 原生 libwebrtc（C++） | 两端统一的媒体、ICE、DTLS、SCTP 和拥塞控制基础；支持自定义编解码工厂与原生帧缓冲 | 固定可重现的源码提交与工具链，接本地 GPU 句柄和速率回调，测拷贝、编解码队列、屏幕共享模式的帧率限制。[编码器工厂][encfactory]、[原生帧缓冲接口][framebuf] |
| libdatachannel（C++，含 C API） | 需要较薄 ICE/DTLS/SRTP/SCTP 库、自己掌握 RTP 流水线的原生客户端 | 自行承担采集、编解码、播放、抖动缓冲、码率控制及适配；适合作为裁剪或 A/B 备选。[libdatachannel][libdc] |
| Pion（Go） | 测试用对端、协议回归、无界面诊断 | 有媒体和拦截器接口；生产端另接平台采集、硬编、解码及呈现。服务端一期只做信令和 TURN，无需装媒体终止组件。[Pion][pion] |
| webrtc-rs（Rust） | Rust-only 的传输原型、互通验证 | 录制相同故障样本比对 ICE、拥塞反馈、FEC、移动端及更新节奏；屏幕和 GPU 管线需另接。以依赖锁定版本验证每个特性。[webrtc-rs][webrtcrs] |
| libp2p WebRTC transport | 多节点应用借 WebRTC 数据通道承载 libp2p 流 | 有自己的 peer identity、流和会合语义。当前是一对已配对端点做媒体串流，引入该层不能补齐媒体轨道、编解码和显示调度。[libp2p WebRTC][libp2p] |

### 2.2 从输入到屏幕发光

一次按键的完整延迟包含**主控采样 → 上行 → 主机输入注入／游戏出帧 → 抓帧／色彩转换 → 编码 → 发送排队／下行 → 接收缓冲／解码 → 合成、等待刷新与扫描输出**。4K120 的帧间隔约 8.33 ms，4K144 约 6.94 ms，多排一帧就会增加一个相应的帧间隔。3840 × 2160 × 144 约为每秒 11.94 亿像素；屏幕报告 144 Hz 只说明显示模式，不能证明每秒交付了 144 个不同的游戏画面。

| 环节 | 默认策略 | 退化／测量点 |
| --- | --- | --- |
| 采集与编码 | 尽可能保留 D3D11 texture、IOSurface/CVPixelBuffer 或 DMA-BUF，GPU 做 BGRA→NV12/P010，传硬件编码器。实时低时延模式，关闭会导致排队的帧重排／长前瞻，有限在途帧，过期帧尽早丢弃 | 检查多 GPU 跨适配器复制、格式修正、隐性 CPU readback。采集、提交、编码完成各留帧 ID 和单调时间。静态桌面按变化更新，游戏用有运动的高刷源验证。[原生帧缓冲][framebuf]、[VideoToolbox 低延迟][vtlow] |
| 编码协商 | 先做原生双端 H.264 SDR、Opus 音频；分别协商 profile/level、吞吐、分辨率、位深和刷新率。HEVC / AV1 在两端硬件、RTP 封包及本版栈均可用时开放。HDR 要贯通色彩空间、位深、传递函数及显示元数据 | 区分硬件支持某格式、支持该分辨率、达到持续高帧率三项。若 4K144 不满足实际吞吐，允许选较低分辨率保帧率，或以较低帧率保清晰度。以 GPU 清单和实测判断。[WebRTC 视频编解码要求][rtcvideo]、[NVIDIA 能力表][nvcaps] |
| 发送、恢复、拥塞 | RTP 包粒度反馈驱动码率与 pacing。只有预计能在播放截止前到达才重传；孤立的随机丢包可用协商的 RTX 或有限 FEC，RTT 大时优先按期限取舍。拥塞下先减总负载，持续丢参考帧才合并关键帧请求并控制恢复爆发 | FEC 与重传一并计入发送预算。监测原始／修复后丢包率、重传及时率、P95 发送排队、码率变化及画面冻结。TURN/TCP 的有序重传会积累时延，应降档。[RTP 重传][rtx]、[WebRTC FEC][fec]、[拥塞反馈][feedback] |
| 接收与呈现 | 用小且有上限的自适应抖动缓冲，硬解输出直达原生 surface，按显示器节奏呈现。音频有独立抖动缓冲，Opus PLC，在链路允许时试带内 FEC。用 RTP/RTCP 时钟关系校准 A/V 同步 | 记解码完成、实际展示、重复帧、跳帧和音频卡顿；双端广域时钟未校准时分别报本地阶段和 RTT。用高帧率相机同时拍输入指示灯与运动画面测 input-to-photon。[WebRTC 统计项][stats] |

### 2.3 同一会话内不同数据的交付语义

| 业务 | 通道与顺序 | 遇到拥塞、失焦或断线 |
| --- | --- | --- |
| 视频、音频 | 分 RTP 流，分别适配带宽与播放截止时间；游戏侧保住语音／系统音和输入的预算 | 先减文件与视频负载，保持音频连续。发生链路切换时避免重复播放 |
| 鼠标位置、摇杆轴 | 无序、可过期的 DataChannel，带序号。绝对位置／轴状态按最新值覆盖；相对鼠标按累计位移或序号差分更新 | 丢掉已过期状态。直接丢弃相对位移会造成转视角丢量，重连重设累计基线 |
| 按键、鼠标按钮、手柄按钮 | 独立有序可靠的小消息；状态带会话代际和序号。周期性发完整按下集合，接收端幂等应用 | 断线、切主机、撤销权限或窗口失焦时释放所有远端按下状态；拒绝上一代滞留事件 |
| 剪贴板 | 可靠控制通道，按方向授权，限定 MIME 与大小，内容 ID 防回环 | 默认用户可关闭任一方向。超限对象按文件传输处理，正文不进入日志 |
| 文件 | 单独可靠通道，协商最大消息大小，分小块，按 `bufferedAmount` 高低水位背压。记录文件 ID、持久化偏移和最终摘要 | 限制未确认块数，验证摘要后原子提交并处理重名，重连续传需重新授权。SCTP 未支持消息交错时，大消息会挡住其他流；即使支持交错，多通道仍共享链路，输入时延上升即暂停批量传输。[数据通道][sctp]、[消息交错][interleave] |

## 三、跨平台客户端与操作系统能力

### 3.1 共享引擎与界面

**Rust 与 C++ 的分工。** 建议 Rust 承担设备状态、配对、授权、输入状态恢复、文件和平台能力协商。C++ 保留给 libwebrtc、厂商 SDK 和 GPU 帧接口，各平台再用少量 ObjC++/Swift、Win32 或 Linux 原生代码。跨边界用窄 C ABI、不透明句柄、显式所有权、线程约定和可取消回调；像素不经过 Rust/Dart 序列化。全 C++ 方案少一层 FFI，适合已有 Qt/实时媒体团队，但需要对网络消息解析、回调寿命和多线程资源做更严格的隔离与检查。全 Rust 仍须对接原生 GPU API 和编解码栈，单语言收益有限。[libwebrtc 编码接口][encfactory]、[webrtc-rs][webrtcrs]

| UI | 桌面与移动复用 | 视频／输入结合与研发成本 |
| --- | --- | --- |
| **Flutter** | 一套设备列表、配对、设置、权限提示和触控布局覆盖五端 | 推荐管理界面。视频走原生 surface／独立原生窗口，按平台验证外部纹理、HDR、全屏和呈现时钟。原始相对鼠标、系统快捷键、游戏手柄走原生插件。桌面打包及移动生命周期仍需分别维护。[Flutter 平台集成][flutter] |
| Tauri | Web 前端和 Rust 后端可复用，桌面＋移动端共享管理页 | 适合已有 Web 团队；系统 WebView 差异、原生视频 surface 叠层和鼠标捕获需插件。把视频帧传进 DOM/JS 会浪费预算。[Tauri][tauri] |
| Slint | Rust/C++ 与声明式 UI 结合紧，覆盖桌面，有 Android 和 iOS 路径 | 可做足够轻的设备面板；需验证移动输入法、无障碍、纹理导入与发布链，对 UI 团队的经验要求不同。[Slint 文档][slint]、[Slint iOS][slintios] |
| Qt | 桌面、多窗口和高 DPI 方案成熟，亦支持 Android/iOS | 若全 C++ 团队且桌面功能优先，是最有力备选。处理 QML／原生画面合成、安装包及各模块授权；移动端交互仍需适配。[Qt 平台清单][qt] |
| 各端原生 | WinUI/Win32、AppKit/SwiftUI、GTK/Qt、Android 与 iOS 各自实现 | 视频、光标、触控和生命周期接入最直接，业务 UI 与一致性测试要维护多套。首版在串流窗口及系统授权入口保留这种做法 |

### 3.2 能力矩阵

以下矩阵分别考虑**主机采集和注入**及**主控端解码和输入采样**。能以 4K 解码的主控设备未必能作 4K 高刷主机。所有受限操作遵循用户授权与平台安全会话边界。

| 能力 | Windows | macOS | Linux |
| --- | --- | --- | --- |
| 桌面、窗口与多屏采集 | DXGI Desktop Duplication 按输出获取 GPU 图像及变化信息；WGC 用于用户选择窗口／显示器。显示模式或桌面切换后重建采集资源。单屏选择和跨屏布局独立表示。[DXGI][dxgi]、[WGC][wgc] | ScreenCaptureKit 选择显示器、窗口或应用，按配置取帧和时间戳。屏幕录制授权、Retina 像素尺寸、热插拔和缩放变更需处理。[ScreenCaptureKit 实例][sck] | Wayland 优先 ScreenCast portal 选源 → PipeWire；协商 DMA-BUF，失败时使用共享内存和较低档位。X11 可用 XShm／XDamage 抓取与变化通知。按 compositor 和会话类型报告支持。[ScreenCast portal][portalcast]、[PipeWire][pw] |
| 硬编、硬解与显示 | 按适配器探测 NVENC/NVDEC、AMD AMF、Intel QSV/oneVPL 或系统解码能力；客户端从硬解纹理到 D3D swap chain。核显采集＋独显编码须测跨卡开销。[NVIDIA][nvcaps]、[AMF][amf]、[oneVPL][vpl] | VideoToolbox 按型号、编解码方向和尺寸探测，CVPixelBuffer → Metal 显示；启用实时属性，记录是否实际选到硬件编码器。[VideoToolbox][vt]、[低延时属性][vtlow] | Intel/AMD 优先 VA-API，NVIDIA 可用其原生 SDK；驱动、设备节点、容器权限和 DMA-BUF modifier 决定能否高效导入。硬解后经 EGL/Vulkan 等原生路径呈现。[VA-API][va]、[NVIDIA][nvcaps] |
| 系统音频 | WASAPI loopback 选定播放端点；默认设备改变、耳机切换或独占／受保护音频需处理。[WASAPI][wasapi] | ScreenCaptureKit 请求采集系统／应用音频，按捕获过滤与权限检查；采集和播放设备采样率分别处理。[Apple 演示][sckwwdc] | PipeWire／PulseAudio 取所选输出的 monitor，桌面屏幕 portal 返回的画面源和系统音频源分别选择。沙盒、音频图权限和默认设备变化需探测。[PipeWire][pw] |
| 输入、锁屏、UAC／登录 | 普通会话用 SendInput，受 UIPI 与完整性级别限制。经管理员安装的服务负责在线、更新和会话生命周期，交互助手驻留在被授权用户会话。Session 0、Winlogon 锁屏、UAC 安全桌面分别验证；遇到受保护桌面，暂停画面／远端输入并提示本地确认。管理员安装本身不构成任意安全桌面的控制许可。[SendInput][sendinput]、[服务会话隔离][session0]、[UAC][uac] | 用户会话通过获辅助功能授权的 CGEvent 处理输入，录屏和辅助功能分别申请。区分锁定、切换用户、登录窗口和 FileVault 预启动；首版无人值守限定已配对且有权限的可用图形会话，预启动解锁不计入桌面控制能力。[辅助功能授权][macaccess]、[CGEvent][cgevent]、[FileVault][filevault] | Wayland 用 RemoteDesktop portal，后端支持时用 EIS；持久恢复令牌依赖 portal 版本、后端及用户授权，可随时失效。X11 对授权的 X 会话可用 XTest。普通已登录会话和显示管理器是不同安全域；GNOME 的专用 remote login 是单独系统集成。[RemoteDesktop portal][portalinput]、[XTest][xtest]、[GNOME 远程登录][gnomelogin] |
| 虚拟显示器、多屏、防窥黑屏 | 可用受签名和安装流程约束的 IddCx 间接显示驱动提供虚拟输出。在虚拟输出开流，另做物理显示器停用及恢复；断开、崩溃、显示器拔插时用本地恢复路径复原。受保护内容另行报告。[IddCx][idd] | 先支持选择物理显示器并映射 Retina 坐标。DeskPad 展示虚拟显示可行性，产品须单独核实其依赖的 API、兼容版本及发行通道。实体屏防窥需验证所有物理屏是否仍显示敏感内容；仅建虚拟屏不能证明防窥。[DeskPad][deskpad] | ScreenCast portal 有可选 VIRTUAL 源，取决于后端公布的能力。专用虚拟会话与镜像当前桌面是两种产品模式。物理输出停用及恢复依赖 compositor/KMS，按 GNOME/KDE/其他后端分别验证。[ScreenCast 源类型][portalcast] |
| 虚拟手柄 | ViGEmBus 已归档，有兼容性参考价值；长期路线评估维护中的签名驱动／合作组件或基于 VHF 的 HID。通用 HID 能枚举不代表游戏的 XInput、扳机或震动都可用。[ViGEmBus][vigem]、[VHF][vhf] | 主控可读 Game Controller；主机侧虚拟 HID 需评估 CoreHID 的 HIDVirtualDevice、相应 entitlement、最低系统版本及各游戏实际识别能力，震动回传另验。[Game Controller][gamecontroller]、[虚拟 HID 授权][hident] | 主机经受限的 uinput 权限创建游戏手柄，按目标游戏测 SDL 映射、热插拔、座位、震动和权限恢复。Wayland 桌面输入 portal 的支持范围与虚拟游戏手柄分开。[Linux uinput][uinput] |

**移动端的第一职责是主控。** Android 用 MediaCodec → Surface，iOS 用 VideoToolbox → 原生显示层；两者共享账号、扫码配对、触控手势布局、物理手柄映射与协议核心。分别验收后台切前台、旋转、蜂窝切换、发热和可持续帧率。Android 若作主机，MediaProjection 的用户同意与前台服务、播放捕获的应用策略、辅助功能授权各自独立；不承诺任意应用的声音或系统级无人值守输入。iOS 如提供分享，可按系统版本评估 ReplayKit 或 ScreenCaptureKit 的用户发起采集能力，跨应用任意键鼠注入不列入常规第三方 App 能力。[Android MediaCodec][androidcodec]、[MediaProjection][projection]、[播放音频捕获][androidsound]、[Android 辅助功能][androidinput]、[ReplayKit][replay]、[iOS 屏幕采集][ioscapture]

**多屏验收。** 用显示器稳定标识、物理像素、逻辑坐标和旋转信息维护布局，先支持“选一个屏切换”，再验证多流并发的总像素率与带宽。防窥先验证远端持续看见指定画面，再由本地观察全部物理输出和系统提示；断线、服务被终止、驱动升级、系统睡眠及热插拔后必须可恢复。若无法证明物理面板已退出敏感桌面，该平台只展示“虚拟屏”功能。

## 四、推荐架构、研发次序与风险

### 4.1 运行拓扑与仓库草案

```mermaid
flowchart LR
    C["主控端 · 原生解码、显示、输入"] <-->|"HTTPS / WSS"| S["Go 控制服务"]
    H["被控端 · 原生采集、硬编、输入助手"] <-->|"WSS"| S
    S --- DB[("PostgreSQL")]
    S -->|"经已有出站连接派发授权请求"| A["同 LAN 在线唤醒代理"]
    A -. "Magic Packet" .-> H
    C <-->|"首选 · 端到端媒体与数据"| H
    C <-->|"查询公网映射"| ST["STUN"]
    H <-->|"查询公网映射"| ST
    C <-->|"兜底 · 密文"| T["区域 coturn"]
    T <-->|"密文"| H
```

一个桌面产品包可以同时具备主控与被控角色，功能分别授权、按能力探测启用。WOL 代理可由选定的常在线桌面设备或小主机承担。建议使用以下 Monorepo 边界。目录是规划，本次交付限于研究文档。

```text
apps/client/                Flutter 管理 UI、配对、触控布局、各端打包入口
apps/host/                  被控端服务与用户会话助手入口、IPC 和安装生命周期
crates/session/             身份、配对、授权、信令状态机、路径策略和能力协商
crates/input/               输入序号、坐标、按下状态恢复与手柄映射
crates/transfer/            剪贴板同步、文件分块、续传与完整性校验
native/media/               libwebrtc 适配、硬编／硬解工厂、队列与时间戳
native/platform/            Windows、macOS、Linux、Android、iOS 系统适配
drivers/                    需签名或特殊授权的显示／输入组件，独立发布
services/control/           Go 账号设备、WSS、presence、TURN 凭据、WOL 与配置
protocol/                   版本化消息、能力枚举、兼容样例与错误码
deploy/                     单机自建模板、区域 TURN 配置与健康检查
tests/interop/              混合端版本、数据通道、换路与恢复验证
tools/bench/                可重复的网络条件、帧时间线与输入到光子测量
```

### 4.2 五项关键风险与验证方法

| 风险 | 试验及通过依据 | 不满足时的交付边界 |
| --- | --- | --- |
| 1. 直连率、首帧时间和中转费用互相制约 | 用已获同意的端点覆盖同 LAN、双栈公网、家庭 NAT、双方 CGNAT、蜂窝、校园／企业禁 UDP，以及 Wi-Fi 切蜂窝。按两端拓扑和运营商分桶。记录请求数、成功首帧、30 秒时仍直连的会话、失败原因、TURN 占用秒数、实际出口和 P50/P95 建连时间，失败样本也入分母 | 优先修复候选遗漏与回切。对已证实难以直达的组合尽早中转，依据用户时长估算扩容。有限样本同时列样本数与区间，不发布“全网打洞率” |
| 2. 高刷瓶颈出在 GPU 复制、编解码或呈现 | 同一游戏回放、两端设备、显示模式与画质下，先在 LAN 测 1080p60、1440p120、4K120、4K144。每档持续 10 分钟并记录温度、独立帧 ID、P95/P99 帧间隔、input-to-photon 与音频中断。建议试验门槛为动态片段实际呈现独立帧 ≥ 目标 98%，每档另报绝对输入时延 | 先做 GPU 直通、限制队列与编码器调参，公布通过的 GPU、驱动、编解码组合与时延。给每个未达档位提供已通过的下一档 |
| 3. 弱网恢复或文件争抢卡住游戏 | 在匹配场景中分别加入 RTT 20/60/120 ms、随机丢包 0/1/3%、突发丢包和带宽陡降，叠加文件传输。测冻结时长、输入 P95、文件续传一致性和带宽公平。按键抬起丢包、切路时必须避免卡键或重复动作 | 先调拥塞反馈、pacing、重传期限和文件背压。只有残余问题定位在传输且同等画质下显著，才值得做 QUIC 对照 |
| 4. 权限、驱动与防窥跨平台差异 | 对每个系统版本／GPU 记录授权拒绝、锁屏／解锁、重启、无显示器、物理屏恢复、手柄枚举和目标游戏兼容。Windows 验证驱动发行，Apple 核实 entitlement，Linux 覆盖 GNOME/KDE 的 portal 后端 | 功能开关由能力矩阵驱动；受限会话给出原因。任何一块物理屏泄漏内容或断线后不能恢复，均不得标为“防窥已启用” |
| 5. 配对或换钥存在身份替换，导致中转内容保护失效 | 以两个自有端点测试首次配对、未批准新设备、篡改签名／指纹、重放、换钥、吊销及撤权并发。确认失败时零明文交付、零输入执行；验证日志与中转抓包的数据最小化 | 阻断对应控制权限，旧配对重新核验。不得用自动接受新指纹或云端重置来“修复”连接 |

**建议开发顺序。**

1. **垂直原型。** Windows 主机 → Windows/macOS 主控，跑通本地配对、1080p60、系统音、按键状态恢复、设备鉴权、跨公网 ICE 与强制 TURN 对照。强制中转只作测试条件。同步埋点采集各段时延，在两台机器且不同网络上验证。
2. **验证跨平台边界。** 增加 macOS 主机、Linux 主控及典型 Wayland 主机，拉通 Android/iOS 主控。接入 WOL 代理、剪贴板及文件背压。建立已验证的权限／硬件／显示模式清单。验证无可用代理、设备离线与文件断点的界面反馈。
3. **提高游戏和自建上限。** 在已通过组合中逐档提升至 4K120／144，再验证区域 TURN 故障切换、驱动与防窥。对照 QUIC 时固定编码器、码率或目标画质、帧源、硬件、链路及文件负载，记录首帧、冻结、输入 P95、成本和新增维护面。没有可归因的显著收益即沿用单栈。

**交付依据。** 发行前应保存原始测量、系统／驱动版本、双方采样点、媒体协商结果和所选候选对。分别记录点选连接至 ICE 可用、解码首帧、实际呈现首帧和首次远端输入获确认的时间。用户看到的首帧时间取实际呈现，成功率分母包含已获授权的全部建连尝试，重试记录在原尝试之下。WOL 成功以目标主机认证上线为准，文件成功以接收端持久化与摘要一致为准。

[ice]: https://datatracker.ietf.org/doc/html/rfc8445
[trickle]: https://datatracker.ietf.org/doc/html/rfc8838
[dualstack]: https://datatracker.ietf.org/doc/html/rfc8421
[stun]: https://datatracker.ietf.org/doc/html/rfc8489
[turn]: https://datatracker.ietf.org/doc/html/rfc8656
[nat]: https://datatracker.ietf.org/doc/html/rfc4787
[consent]: https://datatracker.ietf.org/doc/html/rfc7675
[dnssd]: https://datatracker.ietf.org/doc/html/rfc6763
[ipprivacy]: https://datatracker.ietf.org/doc/html/rfc8828
[tsconn]: https://tailscale.com/kb/1257/connection-types
[tsnat]: https://tailscale.com/blog/how-nat-traversal-works
[derp]: https://github.com/tailscale/tailscale/blob/main/derp/README.md
[rustdesk]: https://rustdesk.com/docs/en/self-host/
[pcp]: https://datatracker.ietf.org/doc/html/rfc6887
[natpmp]: https://datatracker.ietf.org/doc/html/rfc6886
[igd]: https://openconnectivity.org/developer/specifications/upnp-resources/upnp/internet-gateway-device-igd-v-2-0/
[coturn]: https://github.com/coturn/coturn
[turnconfig]: https://github.com/coturn/coturn/blob/master/examples/etc/turnserver.conf
[rtcsecurity]: https://datatracker.ietf.org/doc/html/rfc8827
[dtls]: https://datatracker.ietf.org/doc/html/rfc5763
[sctp]: https://datatracker.ietf.org/doc/html/rfc8831
[noise]: https://noiseprotocol.org/noise.html
[oidc]: https://openid.net/specs/openid-connect-core-1_0.html
[nativeauth]: https://datatracker.ietf.org/doc/html/rfc8252
[wol]: https://learn.microsoft.com/en-us/troubleshoot/windows-client/deployment/wake-on-lan-feature
[rtctrans]: https://datatracker.ietf.org/doc/html/rfc8835
[quic]: https://datatracker.ietf.org/doc/html/rfc9000
[datagram]: https://datatracker.ietf.org/doc/html/rfc9221
[fec]: https://datatracker.ietf.org/doc/html/rfc8854
[rtx]: https://datatracker.ietf.org/doc/html/rfc4588
[feedback]: https://datatracker.ietf.org/doc/html/rfc8888
[udp]: https://datatracker.ietf.org/doc/html/rfc8085
[bbr]: https://datatracker.ietf.org/doc/draft-ietf-ccwg-bbr/
[gcc]: https://webrtc.googlesource.com/src/+/refs/heads/main/modules/congestion_controller/goog_cc/
[moonfec]: https://github.com/moonlight-stream/moonlight-common-c/blob/master/src/RtpVideoQueue.c
[parsec]: https://parsec.app/blog/a-networking-protocol-built-for-the-lowest-latency-interactive-game-streaming-1fd5a03a6007
[encfactory]: https://webrtc.googlesource.com/src/+/refs/heads/main/api/video_codecs/video_encoder_factory.h
[framebuf]: https://webrtc.googlesource.com/src/+/refs/heads/main/api/video/video_frame_buffer.h
[libdc]: https://github.com/paullouisageneau/libdatachannel
[pion]: https://github.com/pion/webrtc
[webrtcrs]: https://github.com/webrtc-rs/webrtc
[libp2p]: https://libp2p.io/docs/webrtc/
[rtcvideo]: https://datatracker.ietf.org/doc/html/rfc7742
[stats]: https://www.w3.org/TR/webrtc-stats/
[interleave]: https://datatracker.ietf.org/doc/html/rfc8260
[flutter]: https://docs.flutter.dev/platform-integration
[tauri]: https://v2.tauri.app/start/
[slint]: https://docs.slint.dev/latest/docs/slint/
[slintios]: https://docs.slint.dev/latest/docs/slint/guide/platforms/mobile/ios/
[qt]: https://doc.qt.io/qt-6/supported-platforms.html
[dxgi]: https://learn.microsoft.com/en-us/windows/win32/direct3ddxgi/desktop-dup-api
[wgc]: https://learn.microsoft.com/en-us/windows/uwp/audio-video-camera/screen-capture
[sendinput]: https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput
[session0]: https://learn.microsoft.com/en-us/windows/win32/services/interactive-services
[uac]: https://learn.microsoft.com/en-us/windows/security/application-security/application-control/user-account-control/how-it-works
[wasapi]: https://learn.microsoft.com/en-us/windows/win32/coreaudio/loopback-recording
[idd]: https://learn.microsoft.com/en-us/windows-hardware/drivers/display/indirect-display-driver-model-overview
[vhf]: https://learn.microsoft.com/en-us/windows-hardware/drivers/hid/virtual-hid-framework--vhf-
[vigem]: https://github.com/nefarius/ViGEmBus
[nvcaps]: https://developer.nvidia.com/video-encode-and-decode-gpu-support-matrix-new
[amf]: https://github.com/GPUOpen-LibrariesAndSDKs/AMF
[vpl]: https://github.com/intel/libvpl
[vt]: https://developer.apple.com/documentation/videotoolbox
[vtlow]: https://developer.apple.com/documentation/videotoolbox/encoding-video-for-low-latency-conferencing
[sck]: https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos
[sckwwdc]: https://developer.apple.com/videos/play/wwdc2022/10155/
[macaccess]: https://support.apple.com/guide/mac-help/allow-accessibility-apps-to-access-your-mac-mh43185/mac
[cgevent]: https://developer.apple.com/documentation/coregraphics/cgevent/post(tap:)
[filevault]: https://support.apple.com/guide/security/volume-encryption-with-filevault-sec4c6dc1b6e/1/web/1
[deskpad]: https://github.com/Stengo/DeskPad
[gamecontroller]: https://developer.apple.com/documentation/gamecontroller
[hident]: https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.hid.virtual.device
[pw]: https://docs.pipewire.org/
[portalcast]: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.ScreenCast.html
[portalinput]: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.RemoteDesktop.html
[uinput]: https://docs.kernel.org/input/uinput.html
[va]: https://github.com/intel/libva
[xtest]: https://www.x.org/releases/current/doc/libXtst/xtestlib.html
[gnomelogin]: https://release.gnome.org/46/
[androidcodec]: https://developer.android.com/reference/android/media/MediaCodec
[projection]: https://developer.android.com/media/grow/media-projection
[androidsound]: https://developer.android.com/media/platform/av-capture
[androidinput]: https://developer.android.com/reference/android/accessibilityservice/AccessibilityService
[replay]: https://developer.apple.com/documentation/replaykit
[ioscapture]: https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-on-ios
