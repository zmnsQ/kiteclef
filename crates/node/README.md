# Flutter 桌面客户端与 Rust 节点联调

Flutter 启动并持有一个 `rd-host --rpc --bidirectional` 子进程。它使用一个设备身份和一条 WSS，既可发起远控，也可接收待审批邀请。`rd-viewer --rpc` 和 `rd-host --rpc` 保留原有单角色行为。stdin / stdout 使用 UTF-8 JSON-RPC 2.0，每行一个对象。持续读取 stdout 以及 stderr，按 `id` 匹配响应，按 `method` 分发通知。子进程继承的私有管道支持 Windows、macOS、Linux 桌面。M3 的实机验收环境为 Apple Silicon macOS。

```dart
final process = await Process.start(nodePath, ['--rpc', '--bidirectional'], environment: {
  'RD_INBOX': privateDownloads,
  'RD_IDENTITY_DIR': privateIdentityDirectory,
});
process.stdout.transform(utf8.decoder).transform(const LineSplitter())
    .map(jsonDecode).listen(onResponseOrEvent);
process.stderr.transform(utf8.decoder).listen(onDiagnostic);
void call(String id, String method, Map<String, dynamic> params) {
  process.stdin.writeln(jsonEncode({
    'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params,
  }));
}
```

`RD_INBOX` 指定当前 OS 用户的私有收件目录。Flutter 通过 `RD_IDENTITY_DIR` 指定私有身份目录，缺省为 `RD_INBOX/.node-identity`。双向节点按服务地址与账号保存统一设备 UUID 和 Ed25519 密钥。首次升级优先沿用该账号旧 Host 身份，其次沿用旧 Viewer 身份。单角色 CLI 各用自己的身份槽。在未设置身份目录且旧控制面未签发刷新令牌时，单角色 CLI 继续使用临时身份。私有 CA 可经 `RD_CA_DER` 指定，HTTPS 和 WSS 校验证书链与主机名。

首次登录默认可接收入站。Host 同时核对登录账号、控制面返回的对端账号、设备公钥、签名和邀请。双方同账号且未使用协助码时，双向节点默认接受本机允许的范围。默认范围为 `view,audio,input`，实际授权取来访请求与本机允许范围的交集。请求超出本机自动范围的文件或剪贴板权限时，本次邀请转为人工审批。屏幕和真实输入的系统权限会被动预检，缺失时按待审批邀请交给本机用户。有效协助码请统一走人工批准，包括同账号使用协助码的场次。跨账号请求必须提供控制面签发的一次性 grant。

本机可选「每次询问」。关闭接收会拒绝待审邀请、结束当前入站并释放输入，出站会话可继续。节点同时处理一场会话。开关、同账号策略和自动范围按服务、账号及本机设备持久化，原子写入失败时保留原先策略。保留的单角色 Host CLI 仍要求显式批准。

## 登录、发现和审批

| 方法 | params | result 或通知 |
| --- | --- | --- |
| `account.registration_policy` / `instance.get` | `server` | 公开读取注册策略、`login_email_2fa` 与实例提供的 `latest_release`。旧实例缺省的邮箱验证开关为 false。 |
| `account.email_code` | `server,email`，可选 `invite_code` | 请求注册邮件，返回 `expires_in,retry_after`（秒）。 |
| `account.register` / `register` | `server,email,password`，可选 `invite_code,email_code` | 注册成功后返回账号资料。有刷新令牌时节点保存凭据，随后可调用 `auth.restore` 上线。验证码为六位数字字符串，保留前导零。 |
| `login` | `server`（含 `/v1` 的 HTTPS URL）、`email,password`，可选 `name` 或 `device_name` | 设备身份认证与信令上线后，返回 `mfa_required:false,email,device_id,public_key,key_version` 和原有角色字段。需要邮箱验证码时返回 `mfa_required:true,challenge_id,masked_email,expires_in,retry_after`。 |
| `login.email_code` | `challenge_id` | 在发起登录的节点进程重发，沿用原挑战 ID，返回 `expires_in,retry_after`（秒）。限流错误携带 `error.data.status:429` 和服务端提供的 `error.data.retry_after`。 |
| `login.verify` | `challenge_id,email_code,remember_device`，可选 `device_name` | 在同一节点提交六位数字字符串。成功结果与密码直登一致。选中记住设备后，下次登录同一服务器和邮箱时，节点自动附带信任凭据。 |
| `auth.restore` | 可选 `server,ca` | 缺省尝试最近一次缓存的服务器。如找到已存的会话，节点先发送 `auth.restoring {email}`（仅供展示），成功验证后返回 `restored:true` 和完整登录身份。无缓存、刷新令牌失效或设备已吊销时返回 `{"restored":false}`。网络暂时不可用时返回错误并保留缓存。 |
| `auth.trusted_devices` / `auth.revoke_trusted_device` | `{}` / `{"id":"…"}` | 当前账号的列表为 `{"devices":[…]}`，条目含 `id,name,created_at,last_used_at,expires_at,current`。以条目 ID 吊销，成功返回 `{}`。 |
| `logout` | 可选 `forget_device`，默认 false | 显式退出后清除当前刷新令牌；选择忘记设备时也清除该账号的信任凭据。返回 `logged_out:true`。发起远端吊销后，`server_revoked` 表示控制面是否确认。 |
| `incoming.get` / `incoming.set` | `{}` / 偏好局部更新，可选 `enabled`、`same_account_approval`（`auto` 或 `ask`）、`auto_scopes` | 返回三项完整值。双向节点支持修改 |
| `pairings.list` | `{}` | `{pairings:[{device_id,public_key}]}`，读取已验证的对端 |
| `pairings.forget` | `device_id,expected_key` | `{forgotten:true}`，仅删除仍匹配的记录。该设备正在待审或连接时返回 `CONFLICT` |
| `devices.list` | `{}` | 当前账号完整设备列表，自动遍历 REST 分页并过滤其他账号的协助设备 |
| `engine.probe` | 可选 `preferred,allow_fallback,role` | `engines,selected,gamestream_port_open,gamestream_serverinfo,authenticated_overlay` |
| `connect`（Viewer） | `peer_id,scopes`，可选 `pinned_key,grant_id,preferred,allow_fallback` | `sid,role:"viewer"`，随后 Host 收到 `session.invited` |
| `approve`（Host） | 邀请中的 `sid,peer_id` 和本次勾选的 `scopes`，可选 `pinned_key` | `sid,role:"host"`，双端收到 `dtls.verified`、引擎事件和 `session.ready` |
| `decline`（Host） | `sid` | 签名拒绝本次邀请 |
| `disconnect` | `sid,generation` | 双端关闭会话、释放输入状态 |
| `wake` / `wake.status` | `device_id` / `wake_id` | 控制面的 Wake 对象，含 `state,expires_at` |
| `devices.revoke` | `device_id` | 吊销设备。Go 服务端要求最近五分钟内已重新认证 |

桌面端启动后先调用 `auth.restore`。临时网络故障时保持账号恢复状态并自动重试；确认没有可用会话后才启动访客协助。退出应用时关闭 RPC 管道即可保留下次登录，只有用户显式退出账号才调用 `logout`。运行期间，节点按访问令牌期限提前轮转，并把新刷新令牌原子写回后继续使用。控制面明确拒绝该刷新令牌时，节点清除相应会话缓存。

身份目录中的 `auth-v1` 按角色和服务器隔离。每个服务器记录最近登录会话及按规范化邮箱索引的受信凭据。Unix 新建目录权限为 `0700`，凭据文件为 `0600`，跨进程文件锁保护同一服务器的刷新轮转。密码、访问令牌和待验证挑战只在内存中使用。自签实例可在登录和恢复中传入 `ca`（DER/PEM 文件路径或 PEM 文本），也可通过进程环境配置 `RD_CA_DER`。

配对索引按服务、账号、本机 UUID 和本机公钥隔离。Rust 在双方同意本场会话、Ed25519 签名与 DTLS 三方指纹验证通过、双方交换匹配的 `session.ready` 后写入对端公钥。设备列表和邀请均不会建立配对。已固定的公钥发生冲突时，出站 RPC 返回 `IDENTITY_MISMATCH`，入站邀请被拒绝并通知 `pairing.mismatch {device_id,sid}`。用户明确忘记旧配对后，下一次完整握手成功才会登记新公钥。旧单角色程序继续支持已有 JSON-RPC 调用。

同一设备身份和信令连接最多同时承载五个会话，包括待审批邀请。桌面、文件、端口、融合、终端各占一个名额。文件、端口、融合、终端通过 `connect {peer_id,capability}` 独立发起，`capability` 分别为 `files`、`ports`、`seamless`、`terminal`。同类重复请求返回 `CONFLICT`。所有后续工具命令和 `disconnect` 携带各自的 `sid` 与 `generation`。关闭某个会话会保留其余会话，关闭接收入站仅结束本机作为 Host 的会话，注销会结束全部。支持单会话撤权的控制面可经已认证 WSS 发送 `session.revoked`。旧控制面仍可通过关闭 WSS 撤权。


`session.invited` 提供本地 `role:"host"`、已验签的 `peer_id,peer_name,peer_key`、`sid`、`same_account`、`approval_policy` 与 `granted_scopes`。收到 `approval_policy:"auto"` 时，Rust 已按本机策略开启握手，UI 直接按此 SID 显示会话状态。`"ask"` 需要本机调用 `approve` 或 `decline`。自动允许时，系统拒绝输入权限会保留画面并通知双方仅可观看；采集预检失败则通过 `session.incoming_failed {sid,role,reason}` 提示本机并拒绝本次邀请。协助码邀请带 `grant_id` 和 `verification`。邀请超时、取消或关闭接收时，`session.invite_cancelled {sid,role,reason}` 通知 UI 清理审批框。`session.ready` 与 `session.closed` 都含本场本地角色。

`engine.probe` 会检查 Host 本机回环端口（默认 47989，环境变量 `RD_GAMESTREAM_PORT` 可覆盖）和 `/serverinfo` 响应。端口可达只表明存在监听者。M3 交付的 GameStream 适配器报告配对证书、双端公钥绑定覆盖网及播放器尚不可用，返回 `CAPABILITY_UNAVAILABLE`。请求桥接模式且明确传入 `allow_fallback:true` 时，新会话以原授权范围签名协商 `builtin.rtc`。UI 可订阅 `engine.fallback`。

## 活动会话

以下方法的 params 都须附上当前 `sid` 和 `generation:1`。跨会话、跨代请求立即失败。普通成功响应是 `{}`，应用错误位于 `error.message` 和 `error.data.code`。

| 方法或通知 | 内容及 UI 行为 |
| --- | --- |
| `stats`、通知 `session.stats` | 查询或每秒订阅统计。`path.badge` 取 LAN、IPv6、P2P、RELAY。`local_type,remote_type` 源自 ICE 实际提名的候选对。`rtt_ms` 为 ICE 测量，未取得样本时为 null |
| `media.stats`、`session.stats.hud` | 两处提供相同的七个 HUD 字段。`path` 为 `lan`、`p2p`、`relay` 之一，`network_ms` 为选中 ICE 对的 RTT。`encode_ms`、`decode_ms` 记录各端编解码耗时，`fps`、`width`、`height` 来自实际发送、解码或呈现的帧。缺测为 `null`，客户端显示「—」 |
| `media.video`、`media.audio` | Viewer 独立解码帧数、单调源时钟（synthetic）、解码首帧耗时、实际 FPS、视频 RTP 负载 bit/s；音频包数、解码采样数与 PCM 峰值。Host 的 `stats["sent.video"]` 与 `stats["sent.audio"]` 返回发送计数 |
| `media.preview`、`preview.presented` | 通知携带 `sid,generation,frame_id,mime,data`，data 为 base64 JPEG，最多 4 次/秒。Flutter 只保留最新预览，实际绘制后以 `frame_id` 回执。节点保留最近 16 个待确认帧。原始 RTP 和解码独立运行 |
| `media.pcm` | 解码后的单声道 48 kHz PCM，每包最多 20 ms（内置发送器），字段 `format:s16le,rate,channels,timestamp,data`。Flutter 可将解码后的字节交给本地音频输出 |
| `input.key` / `input.button` / `input.state` | Viewer 提交 `usage,down`、`button,down` 或完整 `keys,buttons`。失焦时发送空数组。Host 收到 `input.state`，事件内含当前按键和按钮集合 |
| `input.absolute` / `input.wheel` | Viewer 在有序控制通道提交采集帧内的归一化 `x,y`（0–1）或整数滚动行数 `dx,dy`（−120 至 120，正数为右/下）。两者均要求 `input`。Host 依据当前获准采集的显示器和编码尺寸还原屏幕坐标，回显事件包含 `sid,generation,payload`。 |
| `input.motion` | Viewer 发送累计 `x_total,y_total`。Host 通知 `input.motion` 含增量 `dx,dy`。echo 模式回显，显式启用 OS 后端时由原生输入助手执行 |
| `clipboard.set` | 提交 `text`（≤ 2048 字符），对端收到 `clipboard.changed`。Flutter 将其写入 OS 剪贴板，由剪贴板观察者再次上报时可收到 `suppressed:true` |
| `file.send` | 本地用户选择的普通文件 `path`，可选已有 `file_id`、`paused`。返回 `file_id,name,size,sha256`。每方向最多一笔活动传输，M3 单文件上限 1 GiB |
| `file.accept` / `file.reject` | 接收方收到 `file.offered` 后以 `file_id` 明确授权或拒绝。accept 返回 `next_offset`。分块和文件信令共用可靠有序的 `rd.file.v1` |
| `file.pause` / `file.resume` | 发送方暂停推进，resume 重新协商 offer。跨会话恢复时以同一文件和 `file_id` 再次 send，对端重新 accept。接收方按已配对设备、文件 ID、大小、名称和 SHA-256 绑定磁盘进度 |
| `file.progress` / `file.result` / `file.received` | 含下一偏移、最终状态或已提交的本地路径与摘要。分块负载 ≤ 12288 字节，收齐且 SHA-256 匹配才原子改名 |
| `privacy.set` / `mute.set`（Host） | `enabled` 布尔值。本机原生 helper 管理遮罩或输出拓扑，并操作选定的系统音频端点。正常会话结束时关闭窗口并恢复之前的静音状态。UI 应根据 RPC 成功响应显示状态 |

`engine` 通知直接携带 `protocol/v1/engine.schema.json` 定义的对象。Viewer 调用 `preview.presented` 后产生 presented 事件。收到 `session.closed` 时，UI 丢弃该 sid 的预览、PCM 和待发送操作，清空本地按键状态。被吊销或 WSS 断开时节点也会终止数据面。

双方在 `session.ready` 的 `payload.extensions` 宣告 `media.telemetry` 并获 `view` 授权后，Host 在 `rd.ctrl.v1` 上至多每秒发送一次轻量短帧。该短帧独立于普通控制消息的序号。下面的 `ts` 单位为 Unix 毫秒。时间差在本机单调时钟上测量，观看端接收时间用于判断样本是否过期。

```json
{"v":1,"type":"media.telemetry","sid":"00000000-0000-4000-8000-000000000001","ts":1733100000000,"payload":{"encode_ms":4.2,"fps":59.7,"width":1920,"height":1080}}
```

OpenH264 和新版 macOS VideoToolbox 采集助手提供真实编码耗时。VideoToolbox 以帧提交到该帧编码回调的时间计量，并从输出的格式描述读取宽高。Windows FFmpeg 采集助手和旧版助手未提供的编码耗时显示「—」。观看端更新本机解码或呈现帧率；原生解码时，由渲染器另行提供纯解码耗时。Rust 的 `native_present_ms` 单独表示接收到访问单元至呈现回执的时间。音视频样本按会话隔离，HUD 的视频指标在三秒后仍无新样本即过期。

已批准输入但 Host 的原生输入助手启动失败时，新版两端会收到 `session.input_degraded {sid,generation,reason:"host_input_permission"}` 和带该原因的 `session.permissions.changed`。通知可能早于 `session.ready`。本场的 `scopes` 与 `permissions.effective_scopes` 只移除 `input`，`approved_scopes` 保留原始授权。macOS 在发送首个视频样本后开始采集系统音频。音频助手失败时，Host 收到 `session.audio_degraded`，画面继续传输。

`session.closed` 的 `reason` 用于界面判断，`detail` 用于诊断。本机可区分 `host_screen_permission`、`media_capture_failed`、`format_mismatch`、`ice_failed`。签名信令遵守现网枚举，前三种原因在对端显示为 `unsupported`，ICE 失败在对端显示为 `transport`。

## 原生影音传输

macOS Viewer 的 Flutter 插件在当前用户私有目录创建 Unix socket。启动自己的 `rd-viewer` 时传入 `RD_NATIVE_MEDIA_SOCKET`、`RD_NATIVE_MEDIA_TOKEN` 和硬解能力 `RD_NATIVE_HEVC`。父进程负责注销纹理并移除 socket。视频和音频各用一条连接，在已验证且具有对应权限的会话中建立。Rust 校验目录与 socket 权限和对端 UID，接收端校验每次启动生成的 32 字节令牌。Windows Viewer 从 `RD_NATIVE_MEDIA_PIPE` 打开 Runner 创建的本机命名管道 `\\.\pipe\kiteclef-video-<随机标识>`，读取 `RD_NATIVE_MEDIA_TOKEN` 中的 64 个十六进制字符。两端沿用 RDM1 握手、视频访问单元和呈现回执；类型 1 对应 H.264，类型 2 对应 HEVC。Windows 的 PCM 通过 `media.pcm` 交给播放器。

视频交付 Annex B H.264/HEVC 访问单元，音频交付从 Opus 解出的 48 kHz 单声道 s16le。Swift 解码器产生 IOSurface 支持的 BGRA 像素缓冲，Flutter 纹理直接使用同一个缓冲。HUD 的纹理呈现计数来自光栅线程实际取到的新帧。音频测试单独计 AVAudioPlayerNode 的播放完成回调，应用内静音与主机系统输出静音为两个独立开关。[Rust 二进制通道](../media/src/native.rs) · [Runner 实现](../../apps/client/macos/Runner/NativeMedia.swift)

## 访客被控模式

未登录的 Host 或双向节点可调用 `guest.start`，参数为 `{"server_url":"https://控制面/v1","name":"来访工作站"}`。`server` 与 `display_name` 分别是服务器地址和名称的别名。节点在内存生成临时 Ed25519 密钥，向控制面申请绑定该公钥的访客设备，完成标准签名注册与 WSS 签票。成功结果包含 `mode:"guest"`、`guest:true`、`account_id`（临时授权域）、`device_id`、`public_key`、`key_version`、`incoming_enabled:true`、`same_account_approval:"ask"` 和空的 `auto_scopes`。访客设备不进入账号设备目录，密钥与配对记录只保存在节点内存。

1. 调用 `assist.create {}` 获取 8 位协助码。也可提供含 `view` 的权限子集，最高为 `view,audio,input`。已登录的主控按下节流程兑换。
2. 前端收到 `session.invited` 后展示主控身份及申请权限。只有本机调用 `approve` 并选择本次权限，节点才进入远控；`decline` 拒绝来访。来访必须包含该设备的有效 grant，重新连接也需要重新批准。访客的媒体引擎为 `builtin.rtc`，可随 `view` 协商 `media.telemetry`。
3. `incoming.set {"enabled":false}` 立即拒绝待审请求并终止进行中的被控会话；传 `true` 可重新接收入站。访客仅允许更改这个开关，偏好随进程结束释放。活动会话的 `session.permissions.get/set` 可随时收回已授的输入权限。
4. 访客信令链路意外断开时，节点终止当前会话并发送 `guest.reconnecting`。有效期内，节点按退避间隔签发新的一次性 WSS 票据，恢复同一设备后通知 `guest.reconnected`。旧会话消息不重放。访客整个授权域最长有效一小时。
5. `guest.stop {}` 立即关闭本地会话并删除服务端访客身份，成功返回 `{"stopped":true}`。前端切换到账号时，可在新节点完成登录后再停止旧访客。stdin 正常关闭时节点也会尝试撤销；进程异常退出产生的临时凭证由服务端到期回收。

## 八位临时协助

已登录 Host 调用 `assist.create {"scopes":["view","audio","input"]}`，返回 `code,expires_at`。有效期五分钟，重新签发即替换旧码。Viewer 调用 `assist.redeem {"code":"01234567"}` 后得到 `{grant,device,verification}`，其中 grant 限定两台设备、可申请的权限与 60 秒邀请期限。把 `grant.grant_id` 作为 `connect.grant_id` 传入，并使用 `device.public_key`、`device.device_id` 与已选权限。节点将 grant ID 一并签入邀请。协助码与 grant 均只能使用一次。

Host 的 `session.invited` 在校验邀请签名后提供 `peer_name,peer_key,verification`。两端核对显示的 12 位十六进制指纹后，由 Host 点批准，审批可缩减范围。指纹根据同一 grant 与按角色排序的双方公钥在本机计算。原有手动核对公钥的配对方式继续可用。控制面允许会话双方在邀请和活动期间查询对端注册公钥，用于跨账号核验，终止后撤销这项临时可见性。

## 原生源和网络配置

默认使用控制服务域名的 UDP 3478 作为 STUN；回环测试不查询 STUN。设置 `RD_STUN_URL` 可指定独立 STUN 主机，显式空串可关闭 STUN。

```sh
swiftc -parse-as-library crates/media/macos/Capture.swift -o /tmp/rd-screen-helper
/tmp/rd-screen-helper --probe
RD_INBOX="$TMPDIR/rd-received" RD_SCREEN_HELPER=/tmp/rd-screen-helper target/debug/rd-host --rpc --source screen
```

`synthetic` 使用 OpenH264 编码 320×180 的动态测试图，目标 60 fps，图中携带帧号和毫秒时钟，音轨为 440 Hz。macOS `screen` 路径使用 ScreenCaptureKit、VideoToolbox H.264 硬编，授予 audio 后采集系统 PCM 并编码 Opus。采集助手 preflight 录屏权限，拒绝时退出。显示源包含会话开始时已运行的应用，后来启动的应用需重连后纳入。Windows 的 screen 源由同包 rd-platform.exe 提供。Viewer 优先使用已就绪的原生渲染器；H.264 支持 OpenH264 软件解码回退。

非回环会话在批准后用 `relay.request {reason:"refresh"}` 申请 TURN 凭据，最多等待两秒。可用的 TURN 和 STUN 一起交给 ICE，直连失败时可提名中继。票据缺失时继续尝试直连。`RD_STUN_URL` 可配置 STUN 服务。`RD_FORCE_TURN=1` 让两端各自以本次已批准会话向控制面申请短期 TURN 凭据并强制 relay-only。`RD_LOOPBACK_ICE=1` 用于单机测试。M3 提供直连和强制中转对照，自动 ICE restart 与跨路径无缝切换尚未接入节点运行循环。

同 LAN 的 WOL 代理在启动前通过 `RD_WOL_MAP` 指定本地 JSON 文件。例如 `{"<已登记目标设备 UUID>":{"mac":[2,0,0,0,0,1],"destination":"192.168.1.255:9"}}`。心跳上报设备 ID，代理仅向本地配置中的 MAC 和目的地址发送魔术包。Go 控制面负责账号和代理资格判断。联调入口和已验证范围见 [M3 验收](../../tests/interop/README.md)。


## 被控端显示、编码与输入

以下查询只允许已登录的本机 Host 通过私有 stdio 调用。耗时的硬编探测独立运行，信令循环仍能处理吊销与断开。

| 查询 | 结果 |
| --- | --- |
| `displays.list {}` | `displays[]` 包含 `display_id,name,primary,width,height,logical_width,logical_height,scale,refresh_hz,rotation,kind`。尺寸单位为像素或逻辑点，旋转单位为度，刷新率未知时可为空。macOS 对未报告固定刷新率的模式使用屏幕报告的最高刷新率。macOS ID 来自 CoreGraphics 显示 UUID，Windows ID 来自 DisplayConfig 目标设备路径 |
| `virtual_display.list {}` | `provider,configurable,displays`。Windows 返回已安装的 MIT VDD 状态、当前配置数量和安装指引。macOS 查询镜像 helper 的可用性、临时屏模式与系统显示器。指定 `width,height,fps` 可查询本场所需的自定义模式 |
| `platform.probe {}` | macOS 返回 VideoToolbox 分格式硬件会话初始化结果、录屏与辅助功能权限；Windows 返回 DXGI 适配器、可用 FFmpeg 硬编后端与各档位试编码结果。详细探测可持续数十秒 |

以下变更须附活动会话的 `sid,generation:1`。服务端和远端 Viewer 均不参与本机管理操作。

| Host 方法 | 附加参数 | 成功结果和范围 |
| --- | --- | --- |
| `display.select` | `display_id` | screen 源依据稳定 ID 查找已连接屏。返回 `{display_id,profile}`。若选中屏无法承载当前档位，先降低档位再切换 |
| `media.profile.set` | `width,height,fps,bitrate,codec` | 同样返回 `{display_id,profile}`。协商的 RTP 视频支持 320×180、1920×1080、2560×1440、3840×2160，30 或 60 FPS，SDR 8-bit 4:2:0。macOS 原生主控可协商 HEVC 或 H.264，同一会话保持已签名确认的编码格式。目标码率 100,000–100,000,000 bit/s。节点校验签名邀请中的格式、当前屏和 H.264 硬编能力，再通过可靠控制信道确认格式。成功回执要求新采集器已交付首个编码帧 |
| `virtual_display.create` | `width,height,fps` | Windows MIT VDD 的本机配置操作。创建、启用和验证虚拟屏时可能短暂重枚举桌面 |
| `virtual_display.remove` | 无 | 减少 MIT VDD 配置的屏幕数量。仅有一个可用输出时保护当前显示。VDD 配置操作期间应先关闭隐私模式 |
| `host_input_lock.set` | `enabled` | 已授予 `input` 且显式启用 OS 后端的 Windows Host。返回 `enabled,lease_seconds`。显式确认后可暂时阻止被控端本地输入，15 秒到期自动解锁，Windows 安全注意序列可提前解除 |
| `privacy.set`、`mute.set` | `enabled` | macOS 遮罩覆盖当前物理输出并随显示器拓扑调整。Windows 隐私模式要求选中已识别的 MIT VDD 目标，独立守护进程保存并恢复原拓扑。静音助手绑定原输出端点，在控制管道关闭时恢复原静音值 |

Host 的 `session.ready.capture` 和 `capture.changed.settings` 都使用 `{display_id,profile}`。例如活动会话可发送以下单行请求，将目标码率改为 16 Mbit/s。

```json
{"jsonrpc":"2.0","id":"7","method":"media.profile.set","params":{"sid":"00000000-0000-4000-8000-000000000001","generation":1,"width":2560,"height":1440,"fps":60,"bitrate":16000000,"codec":"h264"}}
```

`rd-host --rpc --source screen --input-backend os` 开启真实输入。macOS 默认值为 `screen` 与 `os`。合成测试源默认 `echo`，测试也可显式传入 `--source synthetic --input-backend echo`。macOS 需辅助功能权限，Windows 需与用户同一交互会话，并受 UIPI 和安全桌面边界约束。完整按键集合经已有的防重放和授权检查后交给输入助手；失焦发送空集，结束会话或父进程退出后管道 EOF 触发释放。

Windows 将 `rd-platform.exe` 放在节点可执行文件旁，或通过 `RD_SCREEN_HELPER` 显式指定。默认 DXGI 采集，WGC 可用作后备；图像经 staging texture 和 FFmpeg 硬编适配器输出。配置 `RD_FFMPEG` 指向含目标硬编编码器的本机 FFmpeg。WASAPI Loopback 经节点编码为 Opus。HEVC 格式探测与 4K120 档位初始化用于呈现硬件能力，内置 RTP 播放链使用 H.264。Windows 签名驱动、配置、拓扑恢复及测试步骤见 [MIT VDD 集成说明](../../drivers/vdd/README.md)。

macOS 原生 helper 可用 `--permissions` 检查屏幕录制与辅助功能权限，`--displays` 枚举屏幕，`--probe` 创建硬件编码会话。macOS Flutter Viewer 优先随节点启动创建私有 Unix socket。H.264 或 HEVC 访问单元及 48 kHz PCM 在已验证的会话内分别传输，Runner 提交 IOSurface 像素缓冲并通过 AVAudioEngine 输出。纹理 HUD 用 Flutter 光栅线程实际取到的新帧计数。便携 H.264 路径继续使用宽度最多 960、每秒最多四帧的 JPEG 预览。系统已有的虚拟屏可与物理屏一样选为源。Linux 继续使用动态测试画面。


### 桌面设置、连通性与画质

私有节点 `config.get {}` 与 `config.put {expected_revision,preferences}` 共享控制面的配置修订号。客户端写入时保留其它偏好，过期修订返回 `CONFLICT`。`preferences.gaming` 包含版本、选中的方案以及归一化键位位置。`preferences.desktop_settings` 保存工作台安全锁、前台隐藏快捷键、会话防休眠和被控端画质。登录系统时启动属于本机设置，需要本机交互修改。

`network.diagnose {}` 返回控制面实际请求耗时、已发布 UDP STUN 节点的 Binding 往返耗时及控制面测得的 TURN 区域健康状态。实际 P2P/RELAY 路径由已建立会话的 ICE 候选对决定。Viewer 在建立或改变路径后上报分类，遥测失败不影响串流。`RD_RELAY_REGION` 可以设置首选中转区域。`RD_STUN_URL` 可覆盖实例发现的 STUN 地址。

Viewer 从本机 `session.ready` 和后续 `session.display_capabilities` 读取 `remote_profiles`、`extended_profiles`、`profile_formats`。后者列出当前显示器尺寸、刷新率和本场编码格式允许请求的组合。硬件编码器在切换时逐档预检。新版节点在双方签名的 SDP 中确认 `a=x-kiteclef-display-catalog:1` 及对应的高等级 RTP 格式。原版邀请仍最多携带 16 个条目，旧 Viewer 和 Host 继续使用原有动态载荷类型与具名预设。

| 本机 API | 参数与成功条件 |
| --- | --- |
| Viewer `media.profile.request` | 附当前 `sid`、`generation:1`，传 `{preset:"uhd144"}` 或 `{width:3840,height:2160,fps:144,codec:"h264",bitrate:108000000}`。新 Viewer 向旧 Host 发送 smooth、hd、qhd 或 uhd。Host 本机使用 `media.profile.set`。同一媒体轨道只能请求已协商的 codec。 |
| `media.profile.result` | `applied:true` 表示 Host 已取得新配置的首个编码访问单元，`profile` 为实际设置。失败时返回 `applied:false` 和 `reason`。HUD 的 `fps` 来自实际帧样本。 |
| Windows `virtual_display.list` | `target:"host"` 和本场身份查询被控机。`provider`、`driver_installed`、`supported_modes`、`displays`、`installation` 说明驱动状态与可选物理模式。本场返回 `leased_display_id`。本机设备目录可通过 `target:"local"` 查询。 |
| Host `virtual_display.allow` | 本机显式设置 `{sid,generation:1,enabled:true}`，并要求本场有有效 input 权限。Viewer 收到 `remote_virtual_display` 和 `virtual_display_authorized` 后可创建临时屏。撤回授权或输入权限会释放 Viewer 创建的租赁。 |
| Viewer `virtual_display.create` | 传 `{sid,generation:1,target:"host",width:1920,height:1200,fps:144,auto_remove_on_disconnect:true,select:true}`。成功结果包含 `display_id`、实际显示器 `mode` 和 `selected`；已选中时 `profile` 给出实际编码尺寸。节点选择可装入物理屏的最大已协商编码框，等比缩放。Viewer 取本机物理像素宽高比并从 `supported_modes` 选择。 |
| `virtual_display.remove` | Viewer 带本场 `display_id`，恢复先前采集源并释放该显示器。断线、Host 退出也会释放租赁。仅本机 Windows Host 可用 `auto_remove_on_disconnect:false` 显式配置持久屏，支持在连接前准备无头主机。 |

在新 macOS Host 上，`native_display_size` 给出所选显示器的 backing 像素、缩放系数与系统枚举的 `capture_sizes`。首次连接且未设置默认画质时，节点优先选取已协商的原生尺寸，最高 60 fps。可用帧率取自当前刷新率及硬编码器探测。签名 SDP 传递双方兼容的尺寸，旧端继续使用原目录。单边最长 4096 像素，每帧至多 3840 × 2160 个像素；超限时选择相同比例的可用尺寸。

Viewer 将当前屏幕的宽、高、帧率传给 `media.profile.request`。省略 `bitrate` 可启用自适应，显式传入 bps 固定目标码率，例如 3000000、8000000、15000000、30000000、50000000、80000000、150000000。`bitrate_modes` 和 `max_bitrate` 指示对端支持范围，应用结果带 `bitrate_mode` 与实际配置的 `profile.bitrate`。VideoToolbox 逐次核对硬件状态和目标码率。实际发送的比特数会随画面内容变化。`encode_ms` 计量编码提交到回调，包含编码器内部等待；`capture_delivery_ms` 另行计量 WindowServer 显示时刻到提交的耗时。两者使用 Host 本地时钟。

`virtual_display_platform:"macos"` 时，`mirror_profiles` 列出已通过硬编探测及会话协商的候选。Host 屏幕缺少所需模式时，Viewer 先查 `virtual_display.list {target:"host",width,height,fps}`，确认 `supported_modes` 包含目标。Host 须授予本场 input 并在本机开启 `virtual_display.allow`。Viewer 随后发送 `virtual_display.create {target:"host",width,height,fps,mirror:true,select:true,auto_remove_on_disconnect:true}`。返回的 `selected` 和 `profile` 确认实际采集尺寸。替换或结束镜像时恢复原采集目标。

### 本场受控权限

本机 Host 在签名及 DTLS 握手完成后，可调用 `session.permissions.get {sid,generation:1}` 读取状态，或用 `session.permissions.set {sid,generation:1,input?:bool,clipboard?:bool,file?:bool}` 修改至少一项。每个会话从双方确认的授权范围开始，部分更新整组通过后才应用。恢复剪贴板或文件只会恢复初次同意的读写方向。未批准的开关返回 `FORBIDDEN`，过期会话或代际返回 `STALE_GENERATION`。

两种方法均返回 `{sid,generation,approved_scopes,effective_scopes,input,clipboard,file}`。`session.ready.permissions` 提供初始值，`session.permissions.changed` 提供每次完整快照。Viewer 可接收通知，设置权属于本机 Host。关闭输入会立即释放会话持有的按键、鼠标和 Windows 本地输入锁。撤回文件权限时双方中止当前上传、接收与待接收提议，并报告 `file.result {status:"rejected",reason:"permission_revoked"}`。已写入的私有临时分块停止增长，已取消的 ID 在本场失效；重新开启后需使用新 ID 发送并重新接受。视频与音频继续运行。

支持 `session.ready.live_permissions` 的对端通过可靠加密控制通道同步权限，分组代际阻止重新启用时执行前一代积压的指令。旧版 Viewer 仍可连接，Host 独立执行撤权；旧版界面会沿用握手时的显示状态。向旧版 Viewer 正在发送的文件由 Host 挂起并报告 `file.paused`，重新开启文件权限后需显式调用 `file.resume`。真实回归可运行 `scripts/e2e_m3.sh --case permissions`，使用仅回环的控制面、合成视频、音调及键鼠回显。

### 双向桌面扩展

双方完成设备身份、签名 SDP 和 DTLS 指纹验证后，在加密的 `session.ready.extensions` 中交换能力。当前节点支持 `files`、`ports`、`avinput`、`usb` 和演示终端 `rd.term.v1`。macOS 与 Windows 节点还会公告融合桌面 `rd.seamless.v1`。未公告扩展的旧设备仍可使用基础串流。除已登录本机的 `usb.devices` 外，以下私有 JSON-RPC 都要求当前 `sid`、`generation: 1`。应用根据本场实际协商结果启用入口。结束会话会关闭通道、设备和监听端口。

| 工作台 | RPC | 操作与授权 |
| --- | --- | --- |
| 传输中心 | `fs.share {path}`、`fs.unshare`、`fs.status {side}` | 本机选择一个可共享目录，默认关闭。每端独立选择根目录，节点自己的身份文件与收件箱受保护。对端看到共享名称与当前目录租约。 |
| 双栏目录 | `fs.list`、`fs.mkdir`、`fs.rename`、`fs.delete` | 传 `side: local/remote` 与 `lease`。列目录与创建目录用相对 `path`，翻页附上返回的 `cursor`。重命名用 `from/to`，删除用 `paths`、`confirmed: true` 及可选 `recursive`。跨端读写受已批准的文件方向限制。 |
| 批量传输 | `fs.copy`、`fs.job`、`fs.pause`、`fs.resume` | `side` 指源端，`base` 与 `paths` 描述选择，`destination` 为另一端目录，同时传 `source_lease/destination_lease`。暂停和恢复均传 `job_id`。恢复前核验部分文件摘要，接收方核验完整 SHA-256 后原子发布。快速撤权再开启会使旧租约失效，须显式恢复。 |
| 端口映射 | `ports.list/create/approve/reject/start/stop/remove` | 创建时传 `name`、`direction: local_to_remote/remote_to_local` 与 `local_port`。对端使用自己的 `local_port` 批准 `rule_id`。两侧各自选择回环监听端或固定回环服务。启停与删除针对该规则，重启须对端再次批准。`ports.changed.rules` 含状态、活跃连接数及累计收发字节。 |
| 麦克风 | `mic.devices/status/configure/set` | 当前主动控制方采集，被控方选定本机音频输出。双方分别调用 `mic.set {enabled:true}` 后才启动，且须具有 `audio` 范围。发送端可选设备、增益和静音；`mic.status` 含实时电平。若需把音频作为第三方应用麦克风，被控端应选择已装虚拟音频设备的输出端。 |
| 手柄 | `gamepad.devices/status/configure/set` | 两端支持自动映射时，同账号桌面在获得 `input` 后识别及热挂载四个槽位。Host 的 `incoming.set {gamepad_auto:false}` 可关闭自动挂载。跨账号协助需双方逐场开启。状态提供设备名称、类型、可映射性和宿主已接受的槽位。Windows 虚拟端依赖 ViGEmBus，Linux 依赖 uinput，macOS 依赖含相应 Apple 授权的构建。 |
| USB 目录 | `usb.devices`、`usb.refresh/status/publish` | `usb.devices` 仅读本机。显式 `usb.publish {enabled:true}` 才向本场对端公布设备目录；`bus_id:null` 是只读条目。关闭目录共享同时收回设备共享。 |
| USB 映射 | `usb.offer/decline/unshare/mount/unmount` | 双端皆可按本机驱动能力发起。每次指定 `bus_id`，挂载传入当前目录项的 `expected_offer`；换设备及过期授权会拒绝旧请求。先由系统绑定选定设备，应用才可导出。状态在 `usb.status`，待审批事件在 `usb.changed.request`。macOS 当前支持 IOKit 枚举与目录展示，系统导出/挂载未实现。 |

文件控制与数据分别使用 `rd.fs.v1`、`rd.fs.data.v1`；端口和 USB 使用独立可靠通道对并各自复用其数据流。手柄与麦克风通过 `rd.avinput.v1` 独立协商双方同意；有序 `rd.gamepad.v1` 携带手柄状态与反向震动，无重传的 `rd.mic.v1` 携带 Opus 音频。私有节点 RPC 及本场明确授权是进入这些服务的入口。

在 `apps/client` 运行 `flutter test --reporter expanded test/full_stack_test.dart`，会启动真实 Go 控制面和两个 Rust 节点，校验双向 TCP 和目录传输、暂停恢复、撤权、Opus 解码、手柄与震动以及双向 USB/IP 的 IMPORT/URB。硬件替身仅随 Cargo 的 `interop-tests` 特性构建，发布包直接使用平台后端。

### 终端与融合桌面

每场会话单独审批 `terminal` 和 `seamless`。双方在通过 DTLS 验证的 `session.ready` 中提交本次 SDP 应答的 `answer_hash` 和各自的 `extensions`。只有对应 scope 已签名授予、两边的哈希均匹配本次应答，且两边都公告相同扩展时，节点才向功能模块开放同名可靠有序 DataChannel。跨账号还需协助码 grant 包含所请求的 scope。旧版客户端可以继续使用已授权的基础串流。

| 本机入口 | 行为 |
| --- | --- |
| `terminal.list/open/attach/detach/data/resize/rename/close` | 每个 RPC 带本场 `sid` 和 `generation`，其余字段与同名 `term.*` 帧一致。订阅 `terminal.output` 与 `terminal.end`。演示后端回显输入，可以验证 ANSI、多标签与字节续读。每台获准设备最多 8 个标签，每标签保留最近 256 KiB。 |
| `terminal.overview` | 读取本机终端面板的状态。后台标签保存在本次登录进程中。已配对的同一设备重新获批后可按偏移续读；一次性协助授权的标签限于本场。退出登录或节点重启会清空演示标签。宿主系统 Shell 仅在独立的本机 PTY 测试中运行。 |
| `seamless.local.list`、`seamless.share`、`seamless.status` | 被控端在本机选定可见窗口或应用，并可随时撤回。主控端仅收到本场共享目录。 |
| `seamless.window.*` | 主控端在当前租约内附着单窗，画面显示于独立的本机窗口。定位使用该帧的几何参数。变更远端窗口另需 `input` 授权及系统输入权限。撤回、断开或节点结束会释放承载窗。 |

终端线协议与融合桌面租约的完整字段分别见 [rd.term.v1](../terminal/README.md) 和[融合桌面说明](../seamless/README.md)。

### 同账号设备工具会话

主控调用 `connect {peer_id, capability}`，其中 `capability` 为 `files`、`ports`、`seamless` 或 `terminal`。终端须在被控端开启同账号终端访问。文件可通过 `scopes:["file.read"]` 或 `["file.write"]` 限定一个方向，省略时请求两个方向。连接在签名协商中使用空 `formats` 和该工具的精确授权；双端核对 DTLS 指纹并在 `session.ready.extensions` 中确认唯一服务。SDP 仅含 SCTP 数据通道。`session.invited` 和 `session.ready` 均带 `capability`，客户端据此打开该设备的工具页。早期控制面与客户端无法协商时，用户可更新后重试。

本机 `incoming.get/set` 的 `account_capabilities` 是允许本机同账号设备访问的工具数组，默认三项开启。关闭本机被控或禁用指定工具后，现有对应的入站会话结束。`same_account_approval:"ask"` 保留每次人工审批。跨账号和访客继续使用带明确授权的常规协助会话。

同一个已登录节点可同时运行一个远控桌面、一项文件传输、一项端口映射、一个融合桌面和一个终端会话。各会话有独立的 `sid`。同一工具再次打开时，客户端复用该会话。关闭单个工具后，其余会话继续运行。退出账号会结束全部会话。

同账号文件工具会列出两台电脑上实际存在的下载、文稿、桌面、图片、音乐和视频目录。两侧分别用 `fs.status {side}` 读取 `roots`，用 `fs.root.select {side,root_id,lease}` 选择书签，再以新租约执行 `fs.list` 或 `fs.copy`。书签名在目标电脑上解析。用户可以从本机另选共享目录。系统文件访问权限继续生效。

- 本机 `account.tools.get {peer_id}` 返回 `{ports:[{name,local_role,local_port}],apps:null|[string],background_apps:[string]}`。`account.tools.set` 接收同样的 `peer_id` 与需替换的 `ports` 或 `apps` 数组；融合应用为 null 时允许选择常规桌面窗口，列出应用时仅共享清单内窗口，空数组清除该类授权，修改即断开对这台设备的该类活跃工具会话。资源授权与双方身份及对端已核验公钥绑定。
- macOS 主机的 `account.tools.apps {peer_id}` 返回当前可共享应用的 `{name,identifier}` 和本机 `background_actions:{supported,accessibility}`。在 `account.tools.set {peer_id,background_apps:[identifier]}` 中保存允许后台操作的应用。默认空；编辑后中止该对端的融合工具会话，重新连接后按新范围生效。
- 已核验同账号的融合会话中，`seamless.status` 同时公开宿主能力和每个可操作窗口的 `background_actions`。Viewer 点击原生承载窗内容时发送 `seamless.window.press`（坐标以实际已绘制画面与窗口租约为准）。普通按钮、复选框、单选按钮可按下；点击可写文本框后，`seamless.window.set_text {sid,generation,window_id,lease,text}` 替换其内容，最多 4096 字节。Host 在执行前核对窗口、最新几何、具体 AX 元素和权限。安全输入、系统审批、网页和未暴露相应 AX 操作的控件无法操作。应用自身对按钮动作的响应由该应用决定。

- 端口授权仅允许回环 TCP，宿主预设 `local_role:"target"`（访问本机服务）或 `"listen"`（在本机监听）。主控从 `ports.list.available_rules` 选择 `name` 和 `direction`，再选本侧端口并调用 `ports.create`。首次以本机 `ports.approve` 选定端口时可传 `remember:true`。再次连接使用同名同方向规则会自动复用宿主原定的本地端口。
- 融合桌面的 `seamless.local.list.apps` 额外返回本机 `identifier`。本机 `seamless.share` 配合 `remember:true` 保存所选应用，临时窗口 ID 仅当前会话有效。后续在同一对端上只恢复已选应用的只读窗口权限。默认目录会过滤系统授权窗口、筝序窗口和平台标记为不可共享的窗口。录屏权限在实际打开对应窗口时检查。

新版节点通过 WSS 升级头 `Kiteclef-Session-Events: revoke-v1` 声明可独立处理撤权。服务器经 WSS 发送 `session.revoked`（from=server、to=本机、指定 sid/generation、payload.reason=access_revoked）。控制面在 ACL 减权及设备失效时回收对应 sid，并使其 TURN 票据申请失效。已吊销的设备断开信令；仍有其他有效会话的新版对端仅结束收到撤权的会话。旧节点沿用断开信令的行为。
