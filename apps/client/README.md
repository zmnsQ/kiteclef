# 筝序 · Kiteclef 桌面客户端

打开桌面客户端即可进入「我的设备」。控制面连接成功后，未登录的电脑可在「远程协助」生成 8 位协助码。让已登录的另一台设备输入该码，本机核对来访请求并点「允许」后，对方即可在批准的范围内查看画面、听到声音或使用键鼠。收起或取消登录弹窗后仍可留在工作台。

要控制其他设备，点侧栏的「登录账号」或直接点主动远控入口，在弹窗登录账号。登录成功后显示该账号的设备列表，原访客协助码失效。正在被控时须先结束当前访问再切换身份。自建部署请同时更新控制面与桌面客户端，以支持访客接入。默认控制面地址是 `https://remote.zmns.tech/v1`，点击账号弹窗右上角的「服务器设置」可以切换自建实例。注册表单按实例策略显示邀请码和邮箱验证码。启用邮箱验证时，输入邮箱并获取六位验证码，在十分钟内完成注册；一分钟后可重新获取。

每个桌面窗口托管一个双向 Rust 节点，使用一个设备身份和一条信令连接。首次登录即可发起连接和接收邀请。同账号访问默认按本机允许的权限直连，外部账号需要八位协助码和本次批准。在本机关闭被控后，重启仍保留该设置，主动远控继续可用。账号、设备列表和信令由 Go 控制面提供。本页中的桌面包与双窗口演示已在 Apple Silicon macOS 验证。

## 一键体验

在已安装 Xcode 命令行工具、Flutter、Rust/Cargo、Go、OpenSSL 和 Python 3 的 Mac 上，从仓库根目录运行：

```sh
./scripts/run_desktop_demo.sh
```

脚本构建客户端、节点和控制面，在随机回环端口启动 HTTPS 服务，打开 Studio Mac 和 Desk Mac 两个窗口。两边都预填临时账号与私有 CA。默认源为动态测试画面和测试音调。

1. 两个窗口分别登录。在「全部设备」点另一台电脑的「远程控制」。同账号的设备默认按接收方的本机设置直接连接。
2. 断开，然后在另一侧点击原来那台电脑，即可反向控制。设置里可以把同账号访问改为每次询问，也可关闭本机被控。关闭只影响来访。
3. 协助不同账号时，接收方在「远程协助」生成八位码，另一方输入后发起请求。接收方核对来访设备及访问范围，点「允许」。号码五分钟内有效，兑换成功后立即失效。双窗演示的接收文件位于 `~/Downloads/RemoteDesktop-Demo/{studio,desk}`。

`./scripts/run_desktop_demo.sh --screen` 使用本机屏幕和系统输入。`--demo` 使用测试图像与键鼠回显，`--release` 构建优化版本。已构建的 App 可以直接用于双窗体验，例如从仓库根目录运行：

```sh
RD_DEMO_APP="$PWD/apps/client/build/releases/final/筝序 · Kiteclef.app" ./scripts/run_desktop_demo.sh --demo
```

## 演示终端与融合桌面

在侧栏「我的设备」选中在线设备，点击封面下方的「终端」或「融合桌面」申请连接。接收方逐场勾选请求的工具并点「允许」。外部协助需要接收方在生成八位码前勾选对应权限。连接中的工具位于悬浮栏「终端与融合桌面」。

**演示终端**支持多标签、ANSI 彩色输出、中文输入、调整大小和历史回放。当前后端只回显输入。点「挂到后台」保留该标签，点标签名称恢复输出。点「关闭标签」可选择「保持后台运行」或「彻底结束」。后者会清除该标签及其历史。同账号的同一设备重新连接并再次获准后，列表可恢复节点仍在保留的标签。临时协助的标签随会话结束清理。桌面节点重启会释放内存中的标签。

**融合桌面**将已选远端应用窗口作为本机独立窗口打开。被控端在「共享工具 → 选择共享应用与窗口」勾选目标，点「应用共享选择」。在主控端点「独立打开」。若需要操作窗口或启动所选应用，连接申请还需勾选「键盘与鼠标」，并由被控端另行打开对应开关。「移除本机窗口」收起主控端视图。「关闭对方窗口」会请求关闭远端原窗口，执行前需要确认。被控端可以随时停止窗口共享，或从来访浮窗断开整场连接。

macOS 被控端可在共享选择页主动申请屏幕录制和辅助功能权限。若系统尚未放行，在「系统设置 → 隐私与安全性」中为正在使用的这份桌面应用授权，返回后点「刷新窗口」。Windows 的窗口操作遵循目标应用的权限级别。

## Host 显示与输入

- 普通 macOS 客户端默认使用本机屏幕，在允许其他人连接时按提示授权屏幕录制。Windows 需安装含相应硬编码器的 FFmpeg，将 `ffmpeg.exe` 放入 PATH 或设置 `RD_FFMPEG` 为完整路径。
- 登录后可在「节点诊断 → 显示与画质」查看显示设备。进入真实屏幕会话后，本机可从显示与画质设置按名称、像素尺寸和缩放比例选择采集目标，调整 1080p、1440p 或 4K 分辨率、帧率与目标码率。会话画质菜单按对端报告的组合显示 30、60、90、120、144 Hz；1080p 和 1440p 在双方支持时还可选择 240 Hz。HUD 显示实际帧率。1080p、1440p 与 4K 默认码率依次为 18、28 与 45 Mbps，支持单独调节。仅切换帧率时会保留当前码率。显示配置以 Host 节点回执为准。「探测硬件」读取本机编码器能力，包括 HEVC 能力。编码格式取决于双方协商结果。
- 「虚拟显示器」页在 Windows 上检测已安装的 MIT Virtual Display Driver，提供官方安装指南。安装签名驱动后，可以在会话中选择分辨率与刷新率，创建或减少虚拟显示器。观看端需要本次键鼠权限及宿主明确允许，才能创建和切换临时虚拟屏。断开会话时自动回收本场临时屏。更改拓扑前先解除防窥。macOS 可使用系统已经枚举的显示器，外接假负载与第三方虚拟屏的类型有时只能报告为未知。
- Windows 的 Host 选择 OS 输入且本次已批准「键盘与鼠标」时，来访控制提供「锁定本机键鼠」。本机确认后生效，15 秒后自动释放，也可按 Ctrl+Alt+Del。macOS OS 输入需要辅助功能权限。

首次在 macOS 提供真实桌面时，客户端按所选访问能力提示开启所需的系统权限。只观看屏幕时无需辅助功能。从系统设置回到工作台会重新检查应用和屏幕助手的授权。真实桌面会话按批准的读取、写入方向同步本次新复制的文本，可在剪贴板面板关闭。演示默认关闭系统剪贴板同步。工作台默认使用绝对定位，工具栏鼠标按钮切换相对移动；按 F8 或切换焦点会释放远端按键和鼠标按钮。

### 别人正在远控这台 Mac

收到连接后，你可以继续使用当前页面，或将主窗口最小化。屏幕右上会出现独立的来访胶囊，显示对方的设备名，并始终保留红色「断开」。点击箭头查看连接路径和时长，同时调整本次允许的键鼠、剪贴板及文件访问。已收回的访问可在原批准范围内恢复。锁本机键鼠、静音和防窥只在相应设备、会话与系统权限支持时可用。结束会话后浮窗自动关闭。

## 两台 Mac 连接自建服务器

1. **部署服务。** 在双方都能访问的主机部署控制面与 coturn，并为控制面配置 TLS。局域网可使用含服务器 LAN 域名或 IP 的私有证书，两端导入签发它的 DER 根证书。公网使用公网域名、匹配的 TLS 证书及防火墙端口。两端分别使用控制面上已配置的账号登录。[部署命令与端口表](../../deploy/README.md)
2. **打开两个客户端。** 同架构的 Mac 可使用同一构建。在两个窗口使用同一套登录流程，填写控制面 URL，例如 `https://desk.example.net:8443/v1`。局域网与公网均可直接双击 App。客户端优先使用服务端公布的 STUN 地址，也可用环境变量覆盖。以下为源码构建及自定义 STUN 地址的示例。

   ```sh
   cd apps/client
   flutter pub get
   flutter build macos --release
   RD_STUN_URL=stun:desk.example.net:3478 build/macos/Build/Products/Release/remote_desktop.app/Contents/MacOS/remote_desktop
   ```

3. **连接。** 同一账号从设备目录直接点远控。不同账号通过八位码建立临时协助，接收方逐次批准。HUD 显示实际选中的 LAN / IPv6 / P2P / RELAY 路径。当前版本在两端设置 `RD_FORCE_TURN=1` 并重启客户端后，可使用服务器签发的 TURN 票据显式中转。

设备身份、本机来访设置以及已核验的配对保存在当前用户目录。连接过的设备身份发生变化时，应用会阻止连接并提醒核实设备。如果已确认对方重装，可在详情里忘记旧记录后重新连接。设备列表支持唤醒与吊销。唤醒需要同局域网在线代理配置 `RD_WOL_MAP`，吊销需要五分钟内重新认证。

| 环境变量 | 用途 |
| --- | --- |
| `RD_NODE_DIR` | 包含 rd-host 的目录。桌面应用通过它启动双向节点，专用命令行客户端仍可使用 rd-viewer |
| `RD_INBOX`、`RD_IDENTITY_DIR` | 接收文件及身份种子的本地目录。macOS 默认位于当前用户的 Library/Application Support/RemoteDesktop |
| `RD_CA_DER` | 用于校验 REST 与 WSS 的私有根证书，在登录页可更改 |
| `RD_STUN_URL`、`RD_FORCE_TURN=1` | 配置 STUN 或请求强制走 TURN。强制中转需要服务端已配置 coturn，双端均须启用 |
| `RD_SCREEN_HELPER` | 原生 Host 辅助程序。macOS 默认使用包内 rd-screen-helper，Windows 默认使用节点同目录下的 rd-platform.exe |
| `RD_UI_SOURCE`、`RD_UI_INPUT_BACKEND` | `screen / synthetic` 与 `os / echo`。macOS 工作台默认真实屏幕及系统输入；双窗演示默认合成画面与回显，可用 `--screen` 体验真实模式 |
| `RD_UI_NAME`、`RD_UI_SERVER`、`RD_UI_EMAIL` | 预填设备名称、服务地址与账号 |
| `RD_UI_PASSWORD` | 一键演示在新进程环境中预填临时密码。日常使用可在登录页输入 |

## 运行和验证范围

```sh
cd apps/client
flutter pub get
flutter analyze
flutter test --reporter expanded
flutter build macos --debug
```

- `test/node_rpc_client_test.dart` 驱动独立 stdio 进程，覆盖逆序响应、UTF-8 通知、stderr、错误、超时和 EOF。
- `test/desktop_controls_test.dart` 验证画布留黑及拖动坐标，使用模拟系统剪贴板覆盖单向授权与防回环。
- 在 macOS 仓库根目录运行 `python3 apps/client/tool/measure_native_media.py --desktop-ui`，可用隔离的测试包启动真实工作台，验证双节点登录审批、Texture 取帧和本地静音下的音频播放回调。该测试使用合成画面和音调。
- `test/host_display_test.dart` 检查切屏、画质协商与错误、VDD 增删、主机输入锁的确认和到期释放，以及测试源的能力限制。
- `test/widget_test.dart` 检查登录与配对、受邀权限、Host 拒绝审批、焦点释放、旧会话预览隔离和绘制回执。
- `test/full_stack_test.dart` 启动独立 HTTPS Go 控制面和两个真实 Rust 节点，从普通登录表单、设备页及协助页进入工作台。相同的两台设备在首次会话断开后反向连接，覆盖来访关闭时拒绝、开启后同账号直连、反向出画、外账号逐次审批和单一设备身份。测试等待画布绘制并由节点确认同一会话的 presented 事件，同时验证主控端拓扑修改拒绝、合成源画质修改拒绝、回显后端输入锁拒绝、DTLS、视频和音频统计、输入、双向剪贴板、回环抑制、二进制文件摘要和断开。测试自行创建临时 CA、账号与接收目录，选择真实回环 ICE。强制中转的独立复现入口见 [M3 联调说明](../../tests/interop/README.md)。
- macOS 构建将本机架构的 Rust 双节点和 Swift helper 放入 app 的 Contents/Helpers，PCM 通过 AVAudioEngine 输出。该直接运行的开发包使用本机签名，可访问用户选择的节点和文件。Windows 运行 `flutter build windows --debug`，CMake 按目标架构编译并安装 rd-host、rd-viewer、rd-platform、rd-seamless-window 和 rd-gamepad-win 五个 EXE。Windows 观看端会实际探测 H.264 和 HEVC 的 D3D11 解码能力，可用时通过命名管道和共享纹理呈现。H.264 支持兼容预览。WASAPI 播放使用本机默认音频输出设备。macOS 和 Windows 的构建及合成源联调均配置在仓库 CI；Windows GPU、显示拓扑、WASAPI 和 VDD 行为需 Windows 实机验收。Linux 可在本机构建节点并设置 RD_NODE_DIR 使用合成源。Android 需要独立的应用内节点托管后端。
- 在 macOS 原生路径中，VideoToolbox 输出的 IOSurface 像素缓冲由 Flutter 纹理直接读取。HUD 分别统计硬解帧与光栅线程取到的新纹理帧。该计数的接口定义见 [FlutterTextureRegistry](https://api.flutter.dev/macos-embedder/protocol_flutter_texture_registry-p.html)。音频由 AVAudioEngine 播放，可在主控端本地静音。便携路径和 Widget 测试使用 JPEG 预览。

## 代码入口

| 位置 | 职责 |
| --- | --- |
| lib/rpc/node_rpc_client.dart | 启动和回收私有子进程，匹配 JSON-RPC 请求、分发通知、限长保留 stderr |
| lib/state/desk_controller.dart | 设备、会话、权限、统计、预览及传输状态；隔离不同登录和会话代际 |
| lib/ui/login.dart、devices.dart、session.dart | 登录、设备与配对、会话输入与 HUD、剪贴板与文件 |
| macos/Runner/MainFlutterWindow.swift、macos/bundle_nodes.sh | macOS 窗口、音频输出及构建时打包节点 |
| [Rust 节点接口](../../crates/node/README.md) | 各方法、通知、参数、权限方向与各平台后端能力 |


macOS 将屏幕录制、辅助功能等 TCC 权限绑定到应用的签名身份和 designated requirement。每次变化的 ad-hoc 签名会让系统把更新视作另一个应用，这是更新后反复授权的原因。要让后续版本沿用权限，使用同一 Apple Development 或 Developer ID Application 身份签署每个版本：

```sh
export KITECLF_MACOS_SIGNING_IDENTITY="Apple Development: ..." # 或证书 SHA-1
export KITECLF_MACOS_TEAM_ID="YOURTEAMID"                       # 可选
./scripts/build_macos_stable_signature.sh
```

该脚本把签名设置传给 Flutter/Xcode，签署主程序和包内 helper，并执行 `codesign --verify --deep --strict`。第一次从 ad-hoc 包迁移到团队签名包时，macOS 可能需要为新签名身份重新批准一次；之后使用同一身份、Team ID、Bundle ID 更新才可稳定复用授权。不要将证书私钥或密码放进仓库。常规未签名开发构建仍可能触发 TCC 重新授权，不用于验证更新保权。


### 桌面工作台

设备目录显示本机、其他设备的在线状态和连接入口。「远程协助」支持生成和兑换八位码，接收方在协助请求中确认本次访问范围。选中设备后，可从封面下方打开双栏文件传输、融合桌面、终端或端口映射。「更多」中提供仅观看、外设与 USB/IP、麦克风与手柄和游戏键位工作室。「系统设置」可检查本机权限、设置默认画质或测量控制端与 STUN 延迟。登录启动需要系统支持；macOS 如显示需要批准，可在登录项中确认。

主动远控时，悬停或点击顶部胶囊可查看连接方式、编码耗时、网络往返时间、解码耗时、解码帧率和实际分辨率。缺少测量时显示「—」。收起后保留路径、网络往返时间及帧率。已协商真实屏幕的主控端可以从胶囊请求画质切换。切换失败时保留原画质。远程增删虚拟屏由宿主按会话授权，防窥与本机输入锁由被控端控制。[界面实测与设计依据](../../docs/architecture/03-ui-design-system-uu-benchmark.md)
