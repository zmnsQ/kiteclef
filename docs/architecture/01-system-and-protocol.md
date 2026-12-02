# 路线 C · 系统架构与 v1 协议

**实施基线，2026-12-01。** Go 管账号、设备、授权、信令和 WOL 调度，媒体只经过两个端点或其选定的密文中转。Rust 统一处理设备身份、会话与办公副通道。内置引擎先在本机跑通画面、声音和控制；游戏模式接入 Sunshine 或 Apollo 主机及 Moonlight 客户端核心。

| 编码入口 | 权威内容 |
| --- | --- |
| [openapi.json](../../protocol/v1/openapi.json) | OpenAPI 3.1.1，HTTP 路由、请求响应、认证、幂等头和字段限制 |
| [signaling.schema.json](../../protocol/v1/signaling.schema.json) | JSON Schema 2020-12，WSS 每种消息的方向、签名、会话上下文和载荷 |
| [engine.schema.json](../../protocol/v1/engine.schema.json) / [channel.schema.json](../../protocol/v1/channel.schema.json) | 本地引擎调用、端到端功能数据通道的消息类型 |
| [errors.json](../../protocol/v1/errors.json) / [vectors.json](../../protocol/v1/vectors.json) | 共用错误码与重试分类、设备注册与会话签名、消息摘要和二进制文件块的互通向量 |

Schema 规定形状，以下条文规定授权、状态转移、时序和跨字段约束。Go 与 Rust 均须验证两者。字符串 UTF-8，JSON 不接收重复键；时间为 UTC 整秒，日历时间须有效。设备与请求 ID 使用小写随机 UUIDv4。密钥和签名是无填充 base64url，解码后分别为 32 和 64 字节，须校验规范编码。SHA-256 为小写 64 位十六进制。字节计数取八位字节。

## 1. 代码归属与复用

本节描述客户端与可自建控制面的许可。官方网络的主调度服务将独立实现和部署；节点归属、共享和撤回规则见[后续架构决策](04-official-dispatch-and-relay-sharing.md)。

主仓库自有代码采用 **AGPL-3.0-only**。GPLv3 与 AGPLv3 的第 13 条允许组合；GPL 部分继续按 GPL 分发，AGPL 的网络交互条款适用于该组合。向远程用户提供运行版本对应源码的获取入口，分发二进制附对应源码或按相应许可证履行源码提供义务，保留版权、修改记录、构建／安装材料。LGPLv3 组件按其条款提供通知、库源码及允许替换或重新链接的方式。各上游文件保留原授权与例外。仓库初始化时添加许可证原文和第三方清单，发布清单逐项记录来源、固定提交、许可证、修改和构建选项。[AGPLv3](https://spdx.org/licenses/AGPL-3.0-only.html) · [GPLv3](https://spdx.org/licenses/GPL-3.0-only.html) · [LGPLv3](https://spdx.org/licenses/LGPL-3.0-only.html)

| 组件 | 使用边界 |
| --- | --- |
| Sunshine / Apollo、moonlight-common-c（GPLv3 系列） | 主机选择其中一个原生服务，沿用采集、硬编、GameStream 会话与支持的输入后端；主控链接 common-c 接收压缩视频、音频和控制回调，平台侧提供解码、呈现、HTTPS 配对及启动。按 GPU、客户端、协议和驱动交集协商 4K144、HDR、4:4:4、虚拟屏、手柄。common-c 单独不能交付完整播放器。[Sunshine](https://github.com/SunshineStream/Sunshine) · [Apollo](https://github.com/ClassicOldSong/Apollo) · [Moonlight ABI](https://github.com/moonlight-stream/moonlight-common-c/blob/master/src/Limelight.h) |
| 虚拟显示／手柄驱动 | 可复用可核验许可的驱动，如 MIT 的 Virtual Display Driver；按版本核对源码、二进制、签名与可恢复性。Apollo 依赖的 SudoVDA 单独核权，未确认可分发前可探测用户本机已安装组件。驱动、编解码专利、商标和商店发行各有独立条件。[VDD](https://github.com/VirtualDrivers/Virtual-Display-Driver) · [Apollo 对 SudoVDA 的说明](https://github.com/ClassicOldSong/Apollo/blob/master/README.md) |
| RustDesk / EasyTier / coturn | 借鉴 RustDesk 的会合与转发分离，EasyTier 的加密覆盖网可作后续桥接候选。首版直接使用 coturn；Go 自研票据、限额、选路策略与身份绑定，端点使用标准 ICE。EasyTier LGPLv3、RustDesk AGPLv3 的实际引入以固定提交清单为准。[RustDesk](https://github.com/rustdesk/rustdesk) · [EasyTier](https://github.com/EasyTier/EasyTier) · [coturn](https://github.com/coturn/coturn) |

运行边界为 `Flutter → Rust 会话 → 原生引擎／OS 助手`。服务侧为 `HTTPS/WSS → Go control → PostgreSQL`，在线连接可在单实例内存中维护，有多个实例时增加跨实例路由。STUN/coturn 独立部署。桥接主机凭据、设备私钥和明文办公数据只在端点使用。

## 2. HTTP 控制面

前缀 `/v1`。原生客户端用 HTTPS，REST 除登录和刷新外均带 `Authorization: Bearer <access_token>`。v1 基线采用预置账号的邮箱密码登录；本机种子账号由部署者配置，凭据不入仓库。生产可增加 OIDC 登录入口并复用下列会话与设备契约。访问令牌、刷新令牌和 socket 票据均为各自独立的 32 字节随机值，服务端保存摘要。访问令牌 15 分钟，刷新令牌最长 30 天，轮换时旧令牌作废；客户端串行刷新，重用旧令牌撤销该令牌族。失败登录统一返回 UNAUTHENTICATED。

| 方法与路径 | 调用者与结果 |
| --- | --- |
| POST /auth/login、/auth/refresh | 登录或轮换，返回 Tokens；刷新不得并发重试 |
| POST /devices/challenges、POST /devices | 本账号取得 60 秒一次性挑战，新设备证明持有私钥后登记。客户端生成 device_id，初始 key_version 为 1 |
| PUT、DELETE /devices/{device_id}/key | 仅所有者可轮换／吊销；轮换需新旧双签，版本加一。吊销须最近 5 分钟内重新登录。两者均断开旧设备 socket、结束受影响会话并作废旧票据，吊销设备 ID 不再使用 |
| GET /devices、GET /devices/{device_id} | 返回自有、ACL 允许或临时 grant 可见的设备，含公钥版本和在线状态。列表按 device_id 升序游标分页，不可见资源返回 NOT_FOUND |
| POST /devices/{device_id}/signal-tickets | 所有者用当前设备私钥答 socket 挑战，换取 30 秒、仅一次升级的票据 |
| GET、PUT /devices/{device_id}/acl | 仅所有者可读写。完整替换，viewer_device_id 唯一，CAS 冲突返回 CONFLICT。减少权限立即关闭受影响会话 |
| POST /devices/{device_id}/access-codes、POST /access-codes/redeem | 所有者签发 8 位十进制随机码，5 分钟有效，每个主机同时一个。已登录访客用自有 viewer_device_id 兑换一次性、60 秒的 grant，绑定双方 ID 和范围。兑换与消费各自原子执行；主机仍需审批。按账号、来源和主机限速，连续 5 次失败使当前码失效，验证错误统一 FORBIDDEN |
| POST /devices/{device_id}/wake、GET /wake/{wake_id} | 所有者要求唤醒或查询自己的作业。已在线目标直接返回 online；否则向同账号登记的在线代理派发，返回 202。无可用代理返回 DEVICE_OFFLINE |
| GET、PUT /me/config | 读／完整替换账号偏好。初始 revision 为 0、preferences 为空；每次成功更新加一，按 expected_revision 比较。键位云同步仅含配置，不下发远端操作或设备授权 |

**设备证明。** 读取服务端保存的原样 Challenge。签名输入为 ASCII 域名 `remoteDesktop/v1/device`、一个零字节、随后 RFC 8785 JCS 编码的 UTF-8 对象。注册／socket 的对象为 `{"challenge":Challenge,"public_key":key}`，key 分别取新注册或现存公钥；轮换为 `{"challenge":Challenge,"public_key":old_key,"new_public_key":new_key}`，两把钥匙签同一串。服务端核对 purpose、账号、设备、过期、版本及签名后原子消费挑战并写入。密钥轮换会与已有固定记录冲突。确认对端确已重装或换钥后，可在本机忘记旧设备记录并重新连接。[JCS](https://datatracker.ietf.org/doc/html/rfc8785) · [Ed25519](https://datatracker.ietf.org/doc/html/rfc8032)

**重试语义。** OpenAPI 要求的 Idempotency-Key 为 UUIDv4。按账号、方法、路径和键保存请求摘要与原响应 10 分钟，写入与业务变更同事务；同键同请求重放结果，不重新消耗挑战／授权，异体返回 CONFLICT。已过期响应不延长票据有效期。其余一次性票据遇到响应丢失，重新申请新挑战。无正文的 204 不返回 JSON。错误使用 errors.json 对应 HTTP 状态、服务端生成的 request_id 及可选 retry_after_ms。JSON 解码前设置请求体上限 256 KiB。ACL 的初始 revision 为 0。桌面端只在「我的设备」展示当前账号拥有的设备。首次连接信任经过 TLS 认证的目录及本次设备握手，成功后在本机固定身份。

## 3. WSS、授权与 ICE

客户端在 `GET /v1/signal` 使用 `Authorization: Bearer <socket_ticket>`，WebSocket 子协议 `rd.v1`；服务端验证后一次性消费，协商失败不建立 socket。有新 socket 时替换同一设备旧连接，关闭旧连接不得清除新连接的 presence。每帧一个 UTF-8 JSON 文本，最大 256 KiB；禁止把凭据放进 URL。所有端点帧的 from 必须等于 socket 身份。服务端不改写签名字段。每 15 秒 heartbeat，45 秒未续期标离线，presence 仅推给可见主体。连接关闭后重新申请票据。v1 信令断线时双端暂停新操作，最多等 15 秒恢复；恢复后重新邀请并建立新 sid，不能恢复时释放输入并关闭传输。

| 消息 | 方向与作用 |
| --- | --- |
| heartbeat / presence | 设备 → 服务端上报本机可代发 WOL 的已登记目标；服务端 → 订阅设备发布在线变化。代理仅接受本地显式绑定的目标、MAC 与网卡 |
| session.invite / accept / reject | 主控 → 主机邀请，主机 → 主控批准／拒绝；同账号可直接邀请。跨账号必须携带绑定双方设备且未消费的有效 grant，已有 ACL 只能进一步限制权限。服务端核对在线状态。sid 由主控新建，generation=1。accept.mode 必须与邀请一致，granted 为请求、授权与主机本地策略交集，须含 view。同账号根据接收方的本机偏好自动授予指定范围或逐次询问。超出自动授权范围及携带 grant 的请求须逐次审批 |
| rtc.offer / answer | 只允许主控发 offer、主机回 answer，含本端 SDP、DTLS 证书摘要及前序消息摘要。禁止外部 SDP 改写。每代各一个 offer/answer |
| ice.candidate / ice.end / rtc.restart_request | 双端发送增量 RFC ICE 候选和每个 MID 的结束标记；主机可请求主控发起重启。candidate 字段为 SDP candidate 属性值，含 candidate: 前缀；mid 与 ufrag 必须匹配该代 SDP。支持 UDP host/srflx/prflx/relay，prflx 通常由 ICE 检查发现。TURN/TCP、TLS 指客户端至 TURN 的接入传输 |
| relay.request / relay.ticket | 已获准会话的端点 → 服务端申请本端凭据，服务端仅回请求端。返回 coturn URL、username、credential、expires_at，默认 10 分钟；剩余 2 分钟时按需刷新，必要时 ICE restart。密钥轮换、会话撤销后不再签发，现有 TURN 租约以到期／运维撤销回收 |
| wol.dispatch / wol.result | 服务端选择一台同账号、已声明目标的代理，下发 60 秒作业；代理按 wake_id 防重复并通过本地允许列表发送。sent 只表示已发包。目标认证上线才置 online；失败或超时置 failed／expired。代理和查询方不得指定任意 MAC 或广播目标 |
| session.close / ack / error | 双端均可关闭；服务端对成功受理的端点请求回 ack，relay.ticket 可代替 ack。ack 与 error 的 payload.request_id 回指原帧 id，表示服务端处理结果。权限撤销服务端对双方关闭受影响的 socket（1008），端点立即停止当前会话，禁止套用普通失联的宽限期；凭据或服务日志均不携带媒体内容 |

**帧与代际。** 原始 WSS envelope 见 schema。设备互发的消息带 Ed25519 sig、key_version、sid 和 generation，服务端管理帧依赖经过认证的 TLS socket。发送方按每个 sid 串行写入同一 socket，接收方先核签再交给状态机。按 (from,id) 至少去重至会话结束／过期；重复同帧可重回 ack，不再投递，不同内容复用 id 返回 CONFLICT。乱序候选最多缓存每端每代 64 条、最多 3 秒，拿到匹配 SDP 后处理；过期丢弃，旧代返回 STALE_GENERATION，不能因缓存写入未知设备提供的地址。邀请有效期最多 60 秒，accept.expires_at 最多 1 小时，到期重新授权。同一设备对一个 sid 最多同时保留当前代与一个待切换的新代。只允许当前授权的主控发起 current+1 代 ICE restart，新的 DTLS 指纹也要重新核对；切换中按 sid/代区分，新代可用后停旧代。会话重新配对、模式变更和权限扩大均使用全新 sid。

**路径状态机。** inviting → approved → checking → securing → active → closing。checking 阶段以 LAN host、可路由 IPv6、IPv4 公网／UDP 打洞、TURN 的顺序偏好，交错收集与检查。mDNS 只负责发现。直连均失败可立刻启动 TURN；初始策略为 1 秒无可用直连可准备 allocation、2 秒仍不可用允许提名 relay。选中候选对后仍须通过 securing。active 发生 consent 失败或接口变化时进入 checking；中转期网络改变或退避计时（起始 30 秒，最多 5 分钟）到期复查直连，持续可用 3 秒才切换。实现若无法在当前 ICE 上重提名，主控发起 ICE restart；旧路径可用期间继续服务，收到新代 session.ready 后交接。每次切换释放旧输入状态。测试可显式强制 relay 并单列指标。[ICE](https://datatracker.ietf.org/doc/html/rfc8445) · [Trickle ICE](https://datatracker.ietf.org/doc/html/rfc8838) · [TURN](https://datatracker.ietf.org/doc/html/rfc8656)

### 3.1 端到端身份绑定

1. **首次信任与后续固定。** 桌面应用从已认证的控制面查询对端设备和当前公钥版本，双方验证签名与 DTLS 证书，并在双向 ready 后将对端身份记录在本机。日常连接无需用户传递公钥。首次使用信任控制面的设备目录；已固定设备的换钥不能由目录更新自动覆盖。本机需要明确忘记旧记录才能重新建立信任。已吊销设备及身份不匹配的会话会在媒体和输入开放前拒绝。
2. **签名。** 令 F 为完整端点帧，签名输入为 ASCII `remoteDesktop/v1/signal`、一个零字节、以及 `JCS(F 去掉顶层 sig)`。所有前序引用取 `hex(SHA256(JCS(完整已签名帧)))`，包含 sig。主机 accept/reject 引用 invite_hash，offer 引用 accept_hash，answer 引用本代 offer_hash。双方核对角色、from/to、sid、代际、范围、时限和签名。测试向量涵盖注册证明、四个签名帧、测试证书 DER、各代前序摘要和 session.ready；向量中的证书仅作字节比对。[JCS](https://datatracker.ietf.org/doc/html/rfc8785) · [WebRTC 安全架构](https://datatracker.ietf.org/doc/html/rfc8827)
3. **通道绑定。** 内置会话使用一个 BUNDLE 的 DTLS transport，所有活动 MID 的有效 SDP fingerprint 必须为同一个 SHA-256 值（继承会话级属性时按 SDP 解析）。将 SDP 的冒号分隔十六进制规范化，与已签的 fingerprint_sha256 和 DTLS 对端实际证书 DER 的 SHA-256 三方比对。由已验证 SDP 约束的 DTLS 实现执行证书检查，适配器必须返回成功证明。拒绝明文 RTP、无受认证 DTLS 的 SCTP 或任一身份降级。候选成功、TLS 连到 TURN 均不构成这一证明。[SDP 指纹](https://datatracker.ietf.org/doc/html/rfc8122) · [DTLS-SRTP](https://datatracker.ietf.org/doc/html/rfc5763)
4. **放行。** 两端在已认证的办公控制通道各发 session.ready，均须等到对端确认同一个 answer_hash。随后主机选定媒体参数、主控确认，才能发送首帧、播放音频、读取剪贴板或执行输入。重启一代重复握手。服务端只见账号、设备、SDP／候选、连接时序及流量等元数据；TURN 持有的中转凭据无法解开 SRTP 媒体或 DTLS 内的办公数据。撤权时双端停止引擎并清除按下状态，文件临时块由传输策略回收。

## 4. 双模引擎与办公通道

| 约定 | builtin.rtc（P0 必须） | bridge.gamestream（可选加速） |
| --- | --- | --- |
| 媒体与输入 | 原生 WebRTC 的 H.264/Opus + SCTP；设备能力以实际探测为准。主机通过 OS 采集、系统音频与已授权输入，主控原生解码显示 | 一个已安装并已配对的 Sunshine/Apollo 实例，主控用 moonlight-common-c + 本地配对、启动、硬解和渲染适配。画面、游戏音频、键鼠与手柄全由这套引擎负责 |
| 统一控制 | Rust 负责签名、ICE、授权、文件、剪贴板、UI 指标和恢复 | 同一已认证 WebRTC 办公通道保留，桥接不并发发送内置视频和游戏输入。两条路径各自报告实际端点和路由 |
| 传输边界 | DTLS-SRTP 与 SCTP/DTLS 穿过同一个 ICE 选定路径 | v1 桥接要求两端预配的、逐设备绑定公钥的加密点对点覆盖网（例如 WireGuard）。全部 GameStream HTTP(S)、RTSP、音视频及输入仅绑定／路由至该覆盖网；核对 overlay 双端公钥和已配对 GameStream 服务端证书指纹。端点地址只允许本机预置的该主机覆盖网地址和应用 ID。桥接服务的配对／管理接口不得开放给信令或中转 |
| 不可用的处理 | OS 拒绝权限、无编码器或输入未获准，返回明确能力／权限状态 | 缺主机／证书、覆盖网、真实高刷能力或路径无法核验时呈现原因。普通 TURN allocation 无法原样转发整套多端口 GameStream。终止旧 sid，用户或预设策略以相同或更小权限发起 builtin.rtc 新邀请；禁止把游戏明文自动改走公网。P0 桥接不占用自研中转，自建加密游戏隧道留给后续验收 |

**桥接授权。** 主机适配器在服务端执行本会话允许的 app、声音、键鼠和手柄策略。只读会话必须实际禁用上游输入；上游无法逐会话隔离时就报告 CAPABILITY_UNAVAILABLE。桥接对端在会话期内只获得固定 GameStream 服务所需流量的访问权；结束、撤权和失联超时由主机收回访问规则、关闭上游串流。已保存的 Moonlight 配对证书不能单独重开本产品会话。显示与游戏能力逐项探测，缺驱动时可以仅用物理屏。

**本地调用。** 每个引擎会话以 (sid,generation) 标识；probe/capabilities 可用预分配的本地 sid 和 generation=1，不触发采集。调用顺序为 probe → capabilities → start → ready → presented（解码并实际显示新帧时）→ stop → stopped；失败发 failed。ready 的 input_owner 与 mode、granted.input 相符（builtin、gamestream 或 none）。重复 stop 无害，重复相同 start 返回当前状态，冲突返回 CONFLICT。旧代回调不得注入或更新新代画面。start.transcript_hash 为当前 answer_hash；formats 按整条元组比较，禁止把不同编码组合的宽高、位深和色度拼成新能力。若 requested audio 未获授权，端点不启动音频。引擎收到未授权的格式、桥接参数或能力时中止当前尝试。见 [engine.schema.json](../../protocol/v1/engine.schema.json)。

**媒体协商。** 主控按偏好顺序在 invite.formats 列出完整元组。主机在双方 session.ready 后选择第一个与实际采集／编解码、协商 SDP 或桥接能力相符的元组，发 media.select。桥接必须带两端已预置信任的 overlay 公钥、主机 IP、证书摘要及 app_id，内置模式禁止 bridge 字段。主控验证整条元组及桥接参数，回 media.confirm(select_id)；此后两端启动对应引擎。游戏桥接的办公 PeerConnection 可仅协商 application；内置模式配置好原生媒体轨道后暂扣真实源直至授权放行。统一 v1 规定每次会话至少授予 view，方向以主机为基准，read=主机发给主控，write=主控发给主机。

| DataChannel 标签 | 有序性／消息 | 对端处理 |
| --- | --- | --- |
| rd.ctrl.v1 | 可靠有序，session.ready、media.select/confirm、input.key/button/state、clipboard.text | 只在内置输入所有者且有 input 授权时接受主控输入。usage 取 USB HID Keyboard/Keypad 页；input.state 是完整按下集合，按需要及至少每秒发送。失焦、撤权、代际切换或断线清空。剪贴板按方向授权 |
| rd.motion.v1 | 无序，maxRetransmits=0，input.motion | 内置主控从本代原点 (0,0) 发送累计相对位移，按更新的 seq 与上一累计值求差；旧包丢弃。断线重置基线 |
| rd.file.v1 | 可靠有序，file.offer/accept/commit/result 为文本，文件块为二进制 | 文件发送方发 offer，接收端经授权、大小与可用空间检查后答 accept；name 只作显示名，本地选择目标。已有同设备、文件 ID、大小、摘要的持久化进度可回 next_offset，否则为 0。限权传输，校验摘要后原子提交并回 complete |

主控创建以上三个通道，使用 SCTP DCEP 自动协商 stream id（protocol 字段为空）；主机拒绝重复标签及错误的可靠性参数。媒体和输入在当前代 ready 之前一律暂扣，暂停期间不回放滞留按键。主机仅接受主控发来的 input；文件发送方、接收方和 clipboard 的每条消息在端点分别检查方向授权。每个 JSON 消息都须匹配 [channel.schema.json](../../protocol/v1/channel.schema.json)，单消息 UTF-8 最多 16 KiB；seq 从 1 开始，按 (sid,generation,发送方,标签) 递增，不因丢包阻塞 motion；相同 id 不重复执行。文件块为 **1 字节版本 0x01 + 16 字节 sid + 4 字节 generation + 16 字节 file_id + 8 字节 offset + 1–12,288 字节内容**。整数无符号大端，UUID 按字符串去连字符后的十六进制顺序。仅接受本代已批准传输的连续偏移，零长文件直接 commit。先写临时文件，file.commit 时核对长度及 SHA-256，再返回结果；file.accept 可报告已持久化偏移。bufferedAmount 达 256 KiB 暂停写入，降至 64 KiB 恢复。v1 的远程终端、端口映射保留在后续能力版本；未协商消息一律 INVALID_MESSAGE。WOL 经授权控制面独立运行，可在目标尚未开流时使用。

## 5. Monorepo 与 P0 交接

以下是 git init 后的目标结构。T005 实际交付范围是本蓝图和 protocol/v1；引擎、服务、授权和媒体运行证据由实现任务提交。

```text
LICENSE                         AGPL-3.0-only 全文
third_party/manifest.json       固定上游版本、许可证、构建选择和源码入口
docs/architecture/              本协议及后续兼容决议
docs/research/                  已验收的产品与技术研究
protocol/v1/                    OpenAPI、WSS、引擎、数据通道、错误码、向量
services/control/               Go module
  cmd/control/                  启动入口
  internal/{auth,devices,acl,signal,wol,relay,config,store}/
  migrations/                   持久化与原子幂等约束
crates/{session,identity,transfer,input}/    Rust workspace
apps/{host,viewer}/             本机双进程入口，后续封装为桌面包
apps/client/                    Flutter 设备、配对与串流 UI
native/media/{builtin,moonlight}/            原生引擎与窄 C ABI
native/platform/{windows,macos,linux,android,ios}/
drivers/                        独立发布的虚拟显示和输入组件
deploy/{control,coturn}/         自建控制面与可选中转
tests/{contract,interop}/        共享向量、双端互通与故障用例
tools/bench/                    实际呈现、延迟、链路类型的测量
```

| 编码工作 | 首个可核验结果 |
| --- | --- |
| Go 控制面与 Rust 会话 | 各自验证 vectors，注册两台设备，完成用户审批、签名 offer/answer、Trickle ICE 与双向 session.ready。替换 SDP 指纹、过期授权或重放旧代时不发送首帧、不执行输入 |
| Apple Silicon 本机闭环 | 两个独立进程／设备密钥，先用动态测试图和音调排障，再经系统授权采集真实窗口与音频，在接收端实际显示／播放。用一个受控测试窗口验证输入回显、双向文本剪贴板与文件摘要；记录 synthetic／real 信号来源。用独立接收窗口避免自身画面反馈 |
| 中转和桥接 | 内置模式分别记录直连与强制 TURN 的实际候选对、本地转发字节和首帧。单机测试只证明协议端到端，运营商 NAT 与 4K144/HDR/4:4:4 分别真机取证。桥接适配器先实现探测／错误／回退，只有真实配对主机、加密路径和首帧通过后，才标为可串流 |

协议变更由服务端与端侧共同审阅。v1 严格拒绝未知字段、类型与模式；新增不兼容消息走新子协议和独立 schema。跨端发布时保留当前 v1 解析器，避免先升级的一端改变既有会话语义。
