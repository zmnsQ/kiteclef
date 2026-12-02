# 筝序 · Kiteclef 移动端

Android 与 iOS 共用一个 Flutter 客户端。首次启动即可登录或注册，默认连接 `https://remote.zmns.tech/v1`。使用自建服务时，在登录页「连接设置」修改控制服务地址。在同一账号下点击设备卡上的「远程控制」发起连接。跨账号在「协助」输入对方的 8 位码，接收方确认本次访问。手机分享屏幕还需要系统授权。

注册时，移动端会读取所选服务的设置。启用邮箱验证的服务会显示六位验证码，重发倒计时取自服务响应。邀请制服务在发码与注册时使用同一邀请码。旧服务保留原来的注册流程。

[登录页](docs/login.jpg) · [在线设备页](docs/devices.jpg) · [多标签终端](docs/terminal.jpg) · [关闭终端](docs/terminal-exit.jpg) · [Rust 主机串流实测](docs/stream.jpg)

## 运行

使用 Flutter 3.50.1、Dart 3.14 和 Go。iOS 工程使用 Swift Package Manager 与系统 WebKit，原生桥由 Runner 自带，不需要安装 CocoaPods。Android 使用 JDK 21 与 Flutter 工具链对应的 SDK、NDK。自建服务地址应为受信任的 HTTPS；开发时可在宿主机启动独立控制面，iOS 模拟器可通过回环访问。Android 模拟器可用 `adb reverse tcp:8080 tcp:8080` 后访问同样的回环地址。

```sh
cd apps/mobile
flutter pub get --enforce-lockfile
flutter run --dart-define=CONTROL_URL=https://desk.example.com/v1
```

非空的 `CONTROL_URL` 可替换首次启动的默认地址。已登录过的设备优先恢复上次使用的服务。密码不会落盘。账号、服务地址与设备身份分区保存，Android 使用 Keystore AES-GCM，iOS 真机使用解锁时可用、仅限本机的 Keychain 项。仅无签名模拟器缺少钥匙串 entitlement 时，使用其私有 Application Support 目录的 AES-GCM、随机密钥、0600 权限与排除备份策略。首次连接静默固定经控制面取得的 Ed25519 公钥，已固定密钥发生变化会拒绝连接。转发服务不参与媒体解码。

## 使用

| 入口 | 操作与实际能力 |
| --- | --- |
| 设备 | 查看在线状态、同账号连接、离线设备 WOL。唤醒结果跟随控制面任务更新，需要网络中已有可用唤醒代理。 |
| 终端 | 在线桌面设备卡上点击「终端」，复用当前账号与设备身份申请独立终端权限。支持新建、切换、重命名标签，查看主机后台会话的状态和运行时长。 |
| 协助 | 签发、刷新、复制限时单次码，或输入 8 位码发起连接。跨账号邀请展示访问范围。手机作为分享方使用 Android MediaProjection 或 iOS ReplayKit。本机有停止分享入口。iOS 分享范围是当前应用。 |
| 横屏工作台 | 收起 HUD 后可使用直触、相对指针、双指缩放与滚动、FPS 视角、双摇杆、ABXY、十字键和扳机键。可展开 HUD 查看 LAN/P2P/Relay、编码耗时、网络往返延迟、解码耗时、帧率与分辨率，并保留码率。工作台返回设备页后会话仍在，可通过活动会话条重新打开或断开。 |
| 传输 | 系统文件选择器导入，本机和已授权远端文件浏览、上传、逐次确认接收、队列、暂停续传、历史和系统文件导出。传输使用 rd.file.v1 分块及 SHA-256 完成校验。远端浏览要求对端支持 rd.fs.v1。手机仅共享当前账号的文件库。 |
| 外设 | 列出系统实际可见的手柄与 USB 设备，检查物理按键、摇杆和振动。已授权输入且支持 rd.gamepad.v1 的观看会话可手动启用物理转发，虚拟手柄占 0 槽，物理设备使用 1–3 槽。拔出或离开前台会释放。 |
| 我的 | 本机与服务信息、离线操控练习、键位编辑和退出账号。拖动键位、修改大小、透明度、HID 键值，可在游戏预设间切换，或导入导出完整 JSON。云端使用 /v1/me/config 的修订号，保存键位、标签、归一化坐标、大小、透明度与形状，并能读取旧方案中缺省的外观字段。 |

观看端从 WebRTC 所选 ICE 候选对与入站视频统计读取路径、RTT、解码、帧率和分辨率。双方在已认证的 `session.ready.extensions` 中声明 `media.telemetry` 后，主机可在控制通道每秒最多报告一次编码数据。旧主机或缺少采样时对应指标显示「—」。

在有相应授权与对端能力时，HUD 可向主机请求画质配置、显式发送剪贴板，或打开会话麦克风。接收方可查看收到剪贴板的提示后复制到系统。移动麦克风默认关闭，启用时要求本地系统许可和双方签名 SDP 对上行音轨的协商。主机发送的系统声音和观看端的麦克风分别协商。虚拟手柄可按 HID 映射控制仅支持键鼠的桌面主机。

手机分享屏幕时，可在活动会话的「管理共享权限」中收回或重新开启本次已批准的文件、剪贴板等权限。撤回文件权限会取消未完成传输并清除暂存文件。旧版对端需要重新连接才能更改权限，界面会在操作前提示。

桌面 Rust 主机与移动端共用基础文件通道和键鼠输入。移动端的目录浏览、原生手柄与上行麦克风还需要对端支持相应的移动端协商方式。当前 Rust 主机使用另一套扩展协商。连接这类主机时，虚拟手柄可使用键鼠映射。

支持实时权限的对端可在重新授权后发起新的文件传输。目录浏览和原生手柄扩展的消息没有权限代际字段。一旦撤回对应权限，这两项扩展需要新建会话才能再次使用。

## 互操作范围

终端使用 [rd.term.v1](../../crates/terminal/README.md)。控制端在签名邀请中申请 `terminal`；主机接受时须明确授予。DTLS 证书核验完成后，双方在绑定本次 `answer_hash` 的 `session.ready.extensions` 中均声明 `rd.term.v1`，才能打开同名可靠有序数据通道。旧端会在终端入口提示未开通或未授权。Go 控制面已支持独立的 `terminal` 和 `seamless` 作用域。普通设备连接使用原有权限。兑换协助码后，客户端只申请手机支持且在本次授权范围内的能力。

终端页按字节游标恢复输出并解析 ANSI 色彩、光标与备用屏幕。快捷栏提供 Ctrl、Esc、Tab、方向键、竖线、波浪号及粘贴。关闭标签或离开多个已打开的标签时，「保持后台运行（下次连上继续）」释放本连接的订阅；「停止并结束会话」结束所选终端并清除主机中的该项。桌面 Rust 节点默认在系统 PTY 中启动 shell，移动端显示主机返回的 shell 与工作目录。会话可在主机进程存活且授权有效时跨连接恢复。主机显式设置 `RD_TERMINAL_MODE=demo` 时才使用演示后端。移动端不会把终端输入、输出或剪贴板历史写入磁盘。

- 控制层覆盖 [OpenAPI、信令和通道契约](../../protocol/v1/)。WSS 使用一次性设备票据、rd.v1 与 Ed25519 签名。实际视频经系统 WebRTC，音视频和文件使用端到端 DTLS/SRTP/SCTP。开放输入前检查已签 SDP、实际 DTLS 证书、双方授权、answer 摘要、ready 握手与格式确认。
- 首轮 ICE 同时收集直连和可用的 TURN 候选，以兼容仅支持第一代 ICE 的对端。申请 TURN 票据会占用服务端的票据配额，最终走哪条路径由实际选中的候选对决定。
- iOS VideoToolbox 与 Android MediaCodec 支持独立 H.264 Annex B → Flutter 纹理桥，S16LE PCM 可送到 AVAudioEngine / AudioTrack。正式 RTC 页面由系统 WebRTC 渲染。手机作为分享端的预览链路以 JPEG 缩放帧送入 H.264 编码画布，目标约 8 帧/秒。
- 双向端口规则支持创建、持久保存和启停配置。现行共享契约尚未提供可与移动端配对的 TLS/Yamux 隧道入口，规则会明确显示未监听。USB 状态按系统开放的设备展示，iOS 的公开 API 不提供通用 USB/IP 设备挂载。真实跨端 USB/IP、TCP 转发、系统级手机输入注入以及未协商的多屏、远端系统静音、防窥命令仍待配套。对应 HUD 开关按能力启用。
- 设备支持哪些画质、帧率和编解码取决于双方实际协商。移动端可请求桌面已提供的画质预设，本项目没有把 4K60 或物理外设互通作为已实测指标。

## 验证和构建

```sh
cd apps/mobile
flutter pub get --enforce-lockfile
flutter analyze
flutter test --reporter expanded
flutter build ios --simulator --no-codesign
flutter build apk --debug
```

协议测试会在随机回环端口启动仓库中的 Go 控制面，使用临时 CA、HTTPS/WSS、内存存储与一次性账号，使用本地 TLS 测试邮箱验证发码、重发限流、错误码拒绝和成功注册，覆盖 注册与设备等 REST 操作、17 类 WSS 消息、8 位协助码，以及 `terminal` 和 `seamless` 的独立授权。独立签名向量取自 protocol/v1/vectors.json。保留仓库相对目录结构，并为工作台的 JavaScript 测试准备 Node 20 或更高版本。Widget 和手势测试覆盖登录、导航、虚拟手柄、FPS 触控、编辑器与云端冲突。文件测试包含错误偏移、篡改内容、拒收、断点、最终确认丢失以及共享目录权限。

登录和设备页截自 iPhone 17e 模拟器，设备页通过 Go TLS 控制面登录并显示真实在线的 Rust 测试主机。两张终端图来自 iPhone 18 Pro 模拟器：XCTest 操作正式终端页面，打开两个标签并触发退出对话框，输出来自模拟对端的固定 ANSI 日志。`test/terminal/rust_vectors.json` 记录了 Rust `Connection` 使用本地测试 PTY 实际产生的九组请求/响应和一条 ANSI 输出，Flutter 测试验证同一批数据的字段、字节及顺序。

[Android 横屏 HUD](docs/android-hud.png) 记录了正式 APK 在 Android 15 ARM64 模拟器上接收 Rust 合成桌面视频的一次采样。该帧通过 P2P 到达，分辨率 320×180，网络 RTT 2 ms。本次主机没有发送编码遥测，编码处显示「—」。

[Android 双标签 PTY](docs/android-terminal.png) 截自 Android 15 ARM64 模拟器。Release 客户端登录本机 Go 控制面，与合成桌面 Rust 主机连接后打开两个系统 shell。脱离、断开再连接后仍可附加到原有终端。长按当前标签的 shell 与工作目录可查看主机返回的完整路径。

串流图保留自上一轮 iPhone 17e 互通验证。Rust 主机输出 320 × 180 的 H.264 合成画面，观看端在回环 P2P 链路上连续读到 59–60 FPS。按下并松开虚拟手柄 A 键，Rust 宿主收到了映射的 HID 空格键按下和释放。

`ios/RunnerTests` 含模拟器原生测试，验证 H.264 解码到纹理、身份存储与 WebKit WebRTC。两台浏览器的合成音视频验证可使用已有 Python Playwright 和 Chrome，运行 `python3 test/workbench/webrtc_audio_smoke.py --chrome /path/to/chrome`。这些测试不读取物理麦克风、真实桌面或用户文件。

[移动 CI](ci-mobile.yml) 使用同一锁文件，产出 Android 调试 APK、iOS Simulator 应用构建和由真机归档包装的 unsigned IPA。未签名 IPA 须重新签名才能安装。启用 GitHub Actions 时须将模板置于仓库的 `.github/workflows/`。手动触发的签名任务使用仓库 secrets 中的 `IOS_P12_BASE64`、`IOS_P12_PASSWORD`、`IOS_PROFILE_BASE64` 与 `IOS_EXPORT_OPTIONS_PLIST_BASE64`，分发证书和描述文件须匹配应用 ID。Android Release 使用下列本地构建流程。

### Android 正式安装包

Android 7.0 及以上版本使用包名 `tech.zmns.kiteclef`。现代 ARM64 手机可安装 `Kiteclef-android-arm64-v8a-release.apk`。需要兼容其他架构时选择 `Kiteclef-android-universal-release.apk`。原开发版包名为 `com.directeye.remote_mobile`，两者可并存。首次打开新包需重新登录。

从 `apps/mobile/` 构建时，将 `ANDROID_KEYSTORE_PATH` 指向仓库外的密钥文件，并通过环境提供 `ANDROID_KEY_ALIAS`、`ANDROID_STORE_PASSWORD` 与 `ANDROID_KEY_PASSWORD`。为保留覆盖安装能力，后续发布请沿用同一签名密钥。以下命令把两份 APK 放到 `build/releases/`。

```sh
mkdir -p build/releases
flutter build apk --release
cp build/app/outputs/flutter-apk/app-release.apk build/releases/Kiteclef-android-universal-release.apk
flutter build apk --release --split-per-abi
cp build/app/outputs/flutter-apk/app-arm64-v8a-release.apk build/releases/Kiteclef-android-arm64-v8a-release.apk
```

## 视觉资产

客户端使用仓库的[官方品牌资产](../../assets/brand/README.md)。独立风筝标志、九枚透明功能图标、空状态、三套桌面封面及双屏牵线登录图均可在 [assets](assets/) 找到。iOS 通过 15 个不透明 PNG 覆盖 19 个清单槽位；Android 包含五档传统图标、自适应图标透明前景及官方底色。
