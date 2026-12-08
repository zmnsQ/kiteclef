# Kiteclef 融合桌面 · rd.seamless.v1

一个已授权的远端应用窗口可以附着到本机独立的 NSWindow 或 HWND。查看端能将多个窗口与自己的应用混排。此独立 Rust crate 提供两端的窗口后端、请求与增量事件、单窗 BGRA 采集和本机绘制接口。桌面应用负责打开入口、传送消息和帧，以及显示权限或重新同步提示。

## 接入一次会话

1. 完成现有 rd.v1 对等身份验证。两端均公告扩展名 `rd.seamless.v1` 后，在可靠、有序的会话通道上交换下文的 JSON。对端未公告时隐藏融合模式入口。
2. 被控端按本次本地授权生成 `Grants`。应用范围可填 `WindowScope::Applications`，其中的值与枚举结果的 `bundle_or_exe` 精确匹配。分别设置 `capture`、`control`，本机启动目录用 `BTreeMap<String, AppTarget>` 明确允许的启动项。每个对等会话创建一个独立的 `Host::new(MacBackend::default(), grants)` 或 `Host::new(WinBackend::default(), grants)`。收包时调用 `handle_json`，将返回的 `Reply` 序列化回传。
3. 查看端先取 `seamless.windows.list`。用户选择窗口后发送 `seamless.window.attach`，用返回的 `window` 和 `binding.lease` 调用 `WindowManager::attach`。启动器从 `seamless.apps.list` 取得目录键，调用 `seamless.app.launch` 后等待增量清单里出现窗口。应用也可以激活已有窗口。
4. 被控端定期调用 `Host::poll` 发布变化，按附着窗口调用 `Host::capture(&binding)` 获取 `(FrameHeader, Frame)`。帧通过已认证的媒体路径传输。观看端解码为原尺寸 BGRA 后，在 GUI 线程调用 `present_captured(&header, &frame)`。协议控制包与像素走各自的会话传输。采集是同步的单帧接口，放在工作线程上，等上一次采集完成再拉下一帧。
5. 查看端在主循环中调用 `WindowManager::poll(elapsed)`。把每个本机 `Intent` 用 `Command::from(intent)` 转成远端请求，使用新的请求 ID。收到已附着窗口的元数据更新时调用 `update(info, lease)`。收到 `removed`、主动分离成功或关闭成功时调用 `detach(id, lease)`。关闭成功表示宿主接受了关闭动作，应用仍可能显示保存对话框，可以从新清单重新附着。
6. 连接断开时分别调用 `WindowManager::disconnect()` 和 `Host::disconnect()`。前者销毁本机承载窗口，后者释放绑定。再次连接时重建两个实例，重新协商并取清单。

### 本机原生窗口

在 GUI 线程创建一次 `NativeWindows::new()?`，然后创建 `WindowManager::new(factory)`。若桌面原点、缩放或大小不同，将选定远端显示器的坐标范围和本机工作区传给 `DesktopMapping::fit(remote_display, factory.work_area()?)`，再用 `WindowManager::with_mapping(factory, mapping)` 创建管理器。调用方也可用 `DesktopMapping::new` 指定两侧原点和单位比率。这个变换同时用于接收与发送几何事件，支持负坐标显示器。嵌入 Flutter 或已有原生循环时，由应用的 GUI 线程驱动管理器。

本机标题栏、聚焦、最小化、关闭及拖动/缩放产生窗口意图。几何变化按每窗 40 毫秒合并，拖动结束后继续轮询以发出最后一个位置。远端写入的几何变化会被识别，避免在两端来回发送。用户点击本机关窗按钮时先发送远端关闭意图，待远端响应后再分离本地承载窗。若被拒绝，重新应用主机窗口信息，恢复可操作状态。

### macOS Dock 数字角标（可选）

仅在被控端已允许系统辅助功能、当前同账号设备的本地资源配置
`account.tools.set` 明确列出 `badge_apps`（应用标识数组），且该应用本身被显式共享、窗口仍附着时读取。此设置默认关闭，
可在被控端的设备授权界面修改；整个桌面或仅选中某一个窗口不会授权传输该应用的角标。
只传经确切应用位置匹配的 Dock 数字，应用可自行定义其含义；未提供、权限取消、窗口分离或采样失效会隐藏角标。
不读取通知中心、横幅、通知标题或正文，也不发本地通知。Windows 不从窗口标题猜测未读量。
macOS 本机角标仅用于操作系统实际接受的独立应用代理，不适用于旧版对端或附件模式的回退窗口。

## 请求与事件

所有控制包使用 UTF-8 JSON。每次发送一条完整消息。请求 `id` 为会话内严格递增的正整数，最大为 2⁵³−1，消息上限为 16 KiB。相同的最近一次请求可安全重试。窗口操作使用会话所发的 `window_id` 和本次 `lease`。服务端保留原生句柄。单窗绑定与命令不会跨连接复用。

```json
{"v":1,"id":1,"method":"seamless.windows.list","params":{}}
```

```json
{"v":1,"id":1,"result":{"kind":"snapshot","revision":7,"windows":[{"window_id":"example-a","app_name":"Notes","bundle_or_exe":"com.apple.Notes","title":"Project","bounds":{"x":-400,"y":80,"w":600,"h":360},"scale":2.0,"state":"focused","z_order":1,"closable":true}]}}
```

| method | params | 成功结果 |
| --- | --- | --- |
| `seamless.windows.list` | `{}` | `snapshot`，含 `revision` 与按 z_order 排序的窗口 |
| `seamless.apps.list` | `{}` | `apps`，含本机会话开放的 `app_ids` |
| `seamless.app.launch` | `app_id` | `applied` |
| `seamless.window.attach` | `window_id` | `attached`，含 `binding:{window_id,lease}` 和 `window` |
| `seamless.window.detach` / `focus` / `minimize` / `close` | `window_id, lease` | `applied` |
| `seamless.window.move` | `window_id, lease, x, y` | `applied` |
| `seamless.window.resize` | `window_id, lease, w, h` | `applied` |
| `seamless.window.map_input` | `frame, viewport, x, y` | `mapped`，含 `binding` 与 `point` |

`state` 为 `normal|minimized|maximized|focused`，每个快照记录一个状态。Z 序由前向后。窗口原点位于左上角，`bounds` 在 macOS 使用 Quartz 全局点，在 Windows 使用物理像素。大小为正，`scale` 表示该窗的背板比例或 DPI/96。移窗、缩放后以宿主下一次枚举为准，目标应用可执行最小尺寸等约束。

```json
{"v":1,"method":"seamless.windows.changed","params":{"from_revision":7,"revision":8,"upsert":[],"removed":["example-a"]}}
```

用 `Snapshot::apply(event)` 更新本地清单。它先检查事件版本、起始修订和重复窗口，再整体应用。修订不连续时重取快照。事件携带插入或更新窗口的完整 `WindowInfo`，移除项仅含 ID。

错误回复示例为 `{"v":1,"id":9,"error":{"code":"permission_denied"}}`。权限不足时展示原因。`stale_frame` 时等待新帧，`outside_window` 时丢弃点击，`window_gone` 或 `stale_lease` 时移除对应本机绑定并重取清单。平台缺少能力时返回 `unsupported`，原生操作错误以 `backend` 和 `message` 返回。

## 帧与输入映射

`Frame` 保存从上到下的 BGRA 像素行。每行实际跨度为 `stride` 字节，可以含尾部填充。媒体包附 `FrameHeader {window_id,lease,geometry,width,height}`，`geometry` 标识本次绘制所对应的窗口几何，同一几何下的连续帧可以复用此值。流传输中的帧时序使用媒体层时间戳。客户端绘制时保留 header 与图像配对。

将指针转换到本机内容区的左上角坐标系。用 `manager.surface(id, lease)?.content_viewport()` 获得该窗口内实际绘制的矩形，单位与指针一致。用 `manager.presented_stamp(id, lease)?` 取出成功呈现的帧标记。将该视口、帧标记和指针坐标传给 `seamless.window.map_input`。举例，400 × 200 的图像显示在 400 × 400 的内容区内，视口为 `{x:0,y:100,w:400,h:200}`。对于位置 (200,150)，当远端窗为 `{x:-300,y:25,w:200,h:100}` 时映射结果如下。

```json
{"window_x":100,"window_y":25,"screen_x":-200,"screen_y":50,"pixel_x":200,"pixel_y":50}
```

黑边、右侧和下侧边界外的点击会被拒绝。宿主重新检查窗口身份、绑定与几何，关闭、缩放、移窗或重新附着之前的样本失效。映射函数输出坐标。需要投送输入的桌面端应在宿主输入分派处再次校验绑定和目标窗口，将事件投给选中的窗口，尤其当其他应用覆盖同一屏幕坐标时。

## 平台行为

- **macOS** 使用 Core Graphics 枚举，每个已附着窗口使用独立的 ScreenCaptureKit 采集流；分离、撤权和断开时显式停止对应流。外部窗采集要求系统录屏权限，单帧后端要求 macOS 14 及以上。AX 操控需要辅助功能授权，并按所属进程、标题和几何唯一匹配。不能唯一匹配或权限不足时，调用方会收到错误。启动目录本机值为 bundle identifier。[Apple 单窗过滤器](https://developer.apple.com/documentation/screencapturekit/sccontentfilter)
- **Windows** 在当前交互登录桌面上枚举顶层窗口，使用 DWM 可见边界与每窗 DPI，以 Win32 窗口操作同步几何、聚焦和关闭。WGC 通过 `CreateForWindow(HWND)` 获取该窗的 D3D11 表面，读回 BGRA。宿主拦截 Session 0，并检查登录身份与交互桌面。目录值为本机绝对 EXE 路径。Windows 前台焦点策略可能拒绝激活，应将错误带回界面。[Microsoft 单窗采集接口](https://learn.microsoft.com/windows/win32/api/windows.graphics.capture.interop/nf-windows-graphics-capture-interop-igraphicscaptureiteminterop-createforwindow)

## 构建与实机验证

在仓库根目录运行以下命令。测试使用各自的专用窗口，断开和清理测试面向这些窗口。窗口清单、映射和状态机测试包含在默认测试集中。带桌面交互的夹具单独运行以方便 CI 使用。

```sh
cargo test --manifest-path crates/seamless/Cargo.toml
cargo clippy --manifest-path crates/seamless/Cargo.toml --all-targets -- -D warnings
cargo check --manifest-path crates/seamless/Cargo.toml --all-targets --target x86_64-pc-windows-msvc
cargo test --manifest-path crates/seamless/Cargo.toml --test macos -- --ignored --nocapture --test-threads=1
cargo run --manifest-path crates/seamless/Cargo.toml --example client_windows_probe
```

Windows 的原生用例在已登录 GUI 会话中执行。跨平台编译只能检查目标符号和类型，验证 WGC 像素与 HWND 尺寸需要 Windows 桌面。测试入口见 [Windows 夹具](tests/windows.rs)、[macOS 夹具](tests/macos.rs) 和[本机双窗绘制示例](native/client/probe.rs)。

在 Windows 客体的仓库根目录可执行以下用例。第一条在已登录的桌面运行，第二条专门验证由服务发起的非交互会话。如果使用预编译测试 EXE，将 `cargo test ... --` 替换为测试 EXE 的路径并保留后续参数。

```powershell
cargo test --manifest-path crates/seamless/Cargo.toml --test windows -- --ignored --exact native_window_operations --nocapture
cargo test --manifest-path crates/seamless/Cargo.toml --test windows -- --ignored --exact session_zero_rejects_native_access --nocapture
```

### 本次桌面夹具的测量结果

| 平台 | 检查 | 观察结果 |
| --- | --- | --- |
| macOS | 两个完全重叠的 Cocoa 窗，跨进程采集 | 后方绿窗返回 440 × 344 BGRA，2×。前方红窗返回自己的颜色 |
| macOS | JSON 列窗、附着、取帧、输入、分离 | 后窗帧像素 (220,172) 对应窗内 (110,86)，全局点与 Core Graphics 窗口原点吻合。分离后同一输入收到 `stale_lease` |
| macOS | 窗口几何与辅助功能权限 | Core Graphics 准确读回测试窗自行移动和调整的尺寸，另一窗保持原位。该次构建的进程缺少辅助功能授权，五种 AX 控制均明确返回 `permission_denied`。授权后的跨进程 AX 成功路径留待有授权的宿主验证 |
| Windows 11 ARM64，x64 测试进程 | WGC 遮挡与缩放 | 两个重叠窗口的中心 BGRA 分别为 [32,80,210,255] 和 [210,70,30,255]。目标窗调整为 490 × 325 后，重新读回的帧尺寸与颜色通过 |
| Windows 11 | 窗口生命周期与会话边界 | 登录桌面通过焦点、移动、最小化、关闭、过期窗口拒绝及允许目录应用启动。服务 Session 0 的枚举、采集和控制均收到 `permission_denied` |
| macOS、Windows 11 | 两个本机承载窗口 | 实际绘制路径分别回读 RGB [255,0,0] 与 [0,0,255]，移动、缩放和关窗带回对应窗口 ID 与租约，操作系统中的承载窗由 2 减为 1，断开后减为 0 |

在 Windows 夹具中额外抓取 15 帧并三次销毁、重建后端，每次回收后测得进程句柄数均为 222。构建验收包括 x86_64-pc-windows-msvc 全目标检查、Clippy 和 Rust 库编译。上述客体实跑使用 x86_64-pc-windows-gnu 测试 EXE。macOS 上另用项目声明的最低 Rust 1.85.0 运行默认测试。此处的实测覆盖单帧抓取和原生绘制，持续媒体帧率及跨网络延迟尚未测量。

## Kiteclef 桌面集成

桌面节点同时检查签名会话的 `view`、`seamless` 许可与经 DTLS 身份验证、绑定本次 SDP answer hash 的双端扩展声明。声明交集包含 `rd.seamless.v1` 时才打开同名可靠有序通道。每个会话从空授权清单开始。

| 本机 JSON-RPC | 作用 |
| --- | --- |
| `seamless.local.list` | Host 枚举本机可共享的应用和窗口，返回会话内选择 ID 以及 `screen_permission`、`input_permission`。名称与标题在用户选择之前只存在于 Host。 |
| `seamless.share {window_ids,app_ids,control,allow_launch}` | Host 原子替换当前授权。选窗口限该窗口及其所属进程，选应用可包括该应用稍后打开的窗口。两个数组都为空即撤销。控制、远端启动还需要签名 `input` 许可。 |
| `seamless.status` | 当前可见目录、授权范围和已附着窗口。Viewer 可查看每窗成功绘制次数、图像尺寸和本机绘制视口。收到 `seamless.changed` 后刷新。 |
| `seamless.windows.list`、`seamless.apps.list`、`seamless.app.launch {app_id}` | Viewer 列举已授权的窗口、可启动的目录键，或激活该键绑定的本机应用。可执行路径和参数不可由 Viewer 指定。 |
| `seamless.window.attach {window_id}`、`seamless.window.detach {window_id,lease}` | 为该租约创建或移除独立 NSWindow/HWND。一次最多同时附着四个。点本机关闭按钮只分离该窗口。 |
| `seamless.window.move/resize/focus/minimize/close` | 作用于已附着且被控端明确允许控制的远端窗口，参数见上表。macOS 的实际 AX 操作需要系统辅助功能授权。 |
| `seamless.window.map_input {window_id,lease,x,y}` | 以本机已呈现的帧、实际视口和 Host 再校验的窗口几何求坐标。读坐标本身不会投递键鼠，也无需 AX 权限。 |
| `seamless.window.inspect {window_id,lease}` | 从本机承载窗查询已绘制帧、窗口 ID 与中心像素。仅能查询该会话已附着的本地窗口。 |

节点将控制和 JPEG 帧放在同一条 DTLS/SCTP 有序流中。记录以两个大端 u32 分别给出 JSON 元数据和二进制载荷的字节数，上限分别为 96 KiB 和 4 MiB。每次共享重新生成授权代际。窗口命令携带递增序号及当前代际，帧还携带窗口 ID、租约和几何标记。单次最多有一帧等待 Viewer 确认。JPEG 使用原图尺寸，解码前限制边长、总像素和颜色格式。Flutter 接收窗口状态与统计，实际图像由随包的 `rd-seamless-window` 直接提交给系统原生窗口。上游原窗已包含标题栏，macOS 使用 full-size content view 保留原生拖动、缩放和本地关闭入口。

在 Mac 上可用 Flutter 测试复验，屏幕录制授权不足时强制测试会失败。下面的图像文件只包含测试会话中的原生承载窗口。

```sh
cd apps/client
RD_SEAMLESS_REQUIRE_NATIVE=1 \
RD_SEAMLESS_SCREENSHOT=/tmp/kiteclef-seamless-window.png \
flutter test --reporter expanded test/full_stack_test.dart
```

测试建立实际 Go 控制面与两个 Rust 节点，启动专用本机窗口，只在指定 PID 中选择测试样本。它验证独立窗口捕获、帧回读、带租约的中心坐标投影和原生窗口的释放。Windows 测试仅授权夹具的具体 HWND。
