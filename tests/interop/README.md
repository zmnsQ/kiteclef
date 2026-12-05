# M3 跨进程验收

运行 [一键脚本](../../scripts/e2e_m3.sh) 会启动临时的 Go 控制服务、两个独立身份的 Rust 节点，以及本机可用的 coturn。各进程通过真实 HTTPS、WSS、ICE、DTLS、SRTP 与 SCTP 通信，测试驱动只使用 [Flutter 本地接口](../../crates/node/README.md)。每个运行实例使用独立的 TLS CA、临时账号、密钥和收件目录。

```sh
scripts/e2e_m3.sh
scripts/e2e_m3.sh --require-turn
```

需要 Go、Rust/Cargo、C/C++ 编译器、CMake、Python 3、OpenSSL 和 FFmpeg。FFmpeg 将 Viewer 输出的 JPEG 解码到屏外 RGB 帧缓冲，H.264 与 Opus 在 Rust 节点进程内编解码。将 coturn 的 `turnserver` 放入 PATH，或通过 `RD_TURNSERVER` 指定可执行文件。默认在没有 coturn 时打印 relay 跳过原因，`--require-turn` 会令测试失败。测试配置只监听回环，临时共享密钥只交给控制面和 coturn，两个媒体端都须从 WSS 获取凭据。

可用 `--case direct|relay|tamper|fingerprint|stale|revoked` 单独运行一个场景。需要另外验证引擎 JSON Schema 时，使用装有 `jsonschema` 的 Python 执行 `RD_PYTHON=/path/to/python scripts/e2e_m3.sh --require-turn --schema-check`。用于构造签名损坏、证书替换和旧代际消息的发送端夹具由 Cargo 的 `interop-tests` 特性编译，正常构建不包含这些分支。

## 验收条件

- 两端从登录、设备挑战、注册、单次 socket ticket 到 `rd.v1` 实时信令完整运行，验证心跳确认、对端在线通知以及重新启动后恢复本地身份。Host 明确审批 Viewer 请求。对端公钥通过另一节点自己的私有 RPC 管道带入测试驱动。
- 双方验证已签名的邀请、批准、offer 和 answer，以及前一消息的 JCS 摘要。候选项通过独立的已签名 Trickle ICE 消息到达。双端从实际 DTLS 传输读取证书，比较其 DER、SDP 和已签名指纹的 SHA-256。双方交换 `session.ready`、`media.select` 和 `media.confirm` 后启动媒体。
- Viewer 发出 HID 按键、全量释放和累计相对位移，Host 本地输入状态及增量回显须与预期一致。双方往返发送剪贴板文本，同一内容送回发送路径时被抑制。
- 发送 2 MiB 随机文件，实际写入非零偏移后暂停并关闭原会话；新 sid 重新邀请、审批并恢复同一个文件。测试比较磁盘文件全部字节和 SHA-256，再核对接收方的原子提交与发送方结果。
- Viewer 从解码出的亮度块读取 synthetic 帧号和源时钟；至少独立解码 100 帧视频、50 包 Opus，检查非零音频幅值、PCM 格式、预览的真实 JPEG 像素、呈现回执和统计推送。引擎事件按序到达，支持用 v1 Schema 逐条校验。
- 强制中转时两个端点分别发 `relay.request`，将各自的 `relay.ticket` 凭据用于真实 TURN allocation。断言两侧实际提名的本地和远端候选类型均为 relay。直连用例断言实际 host/host。
- 签名后修改 SDP 被控制面拒绝。将真实 offer 中指纹换成另一值再由 Viewer 合法签名时，DTLS 核验失败。一次有效的第二代 offer 后重发第一代已签名的 `ice.end`，服务端返回 `STALE_GENERATION`。审批前撤销 Viewer 无法开通会话；活动会话吊销也会关闭两端。每个前置负例均检查零媒体、零输入状态变更。
- WOL 测试先登记第三台设备、关闭其连接，再经 Host 代理向临时回环 UDP 接收器派发命令。接收器核对 102 字节魔术包全部内容，客户端轮询到 `sent`。该结果证明代理发包路径，真实主板唤醒需目标硬件验收。

## macOS 原生窗口用例

```sh
swiftc -parse-as-library crates/media/macos/Capture.swift -o /tmp/rd-screen-helper
/tmp/rd-screen-helper --probe
RD_SCREEN_HELPER=/tmp/rd-screen-helper scripts/e2e_m3.sh --case screen-window
```

此用例需要 Screen Recording 权限和可用的 VideoToolbox H.264 硬件编码器。助手只捕获同一测试程序创建的动画 NSWindow，通过窗口 ID、进程 ID、可执行文件及标题确认归属，通过 ScreenCaptureKit 与 VideoToolbox 输出真实访问单元，经已批准的 SRTP 视频轨发送，Viewer 软件解码并呈现到屏外缓冲。该用例只授予 view，不启动音频。正常的 `--source screen` 入口采集主显示器而不是测试窗口。

在已登录的 macOS 桌面上，给 `RD_SCREEN_HELPER` 指定待测应用内的 `rd-screen-helper`，再运行 `scripts/e2e_m3.sh --case capture-cleanup`。可用 `RD_TEST_NODE_DIR` 指定同一应用的 `Contents/Helpers` 目录。用例针对一个临时测试窗口建立三次会话，逐次解码画面，在正常断开、模拟系统停止通知和主控进程退出后，检查被控端报告断开时采集进程已经退出。此用例不操作系统菜单。

## 2026-12-01 Apple Silicon 本机观测

实测表由同一次 `--require-turn --schema-check` 运行的第二个已批准会话生成。首帧从 Viewer 开始协商计至首个实际解码帧，包含审批与网络建立时间。FPS 从首个解码帧到最后一个独立帧计算，视频码率为接收轨上的 RTP 视频负载，RTT 来自实际提名候选对。两个进程的采样时刻与统计推送频率不同。

| 回环路径 | Host 发视频 / Viewer 解码 | Host 发 Opus / Viewer 解码 | 解码 FPS | 首帧 | 视频负载码率 | ICE RTT |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| LAN · host/host | 100 / 100 | 84 / 80 | 60.12 | 646 ms | 133.0 kbit/s | 0.71 ms |
| TURN/UDP · relay/relay | 132 / 100 | 110 / 100 | 60.05 | 4794 ms | 126.1 kbit/s | 18.57 ms |

两条路径均从 12,288 字节恢复。直连文件摘要为 `767fe949fd339b43397dd1553bb043383df56349e24ff11aeb9e8e5ab73665b1`，中转为 `83ecff33b6bfcb7bfff99d0795076a1fa2a4d2da82be166b0f2520ab53b554cc`。每次执行都会生成新文件，摘要随之改变。两条路径的最终会话分别通过 14 和 13 个引擎事件的 Schema 校验。

独立的 ScreenCaptureKit 窗口用例在 1282 ms 收到首帧，观测 10 个真实解码帧并通过 14 个引擎事件校验。窗口用例按内容更新频率采集。真实系统声音、全桌面防窥与静音切换、Windows/Linux 原生采集与公网丢包场景留待对应环境验收。这里的局域网与中转指标来自同机回环，不能据此外推公网延迟或 4K 高刷性能。


## T012 原生屏幕与动态档位

在已获录屏授权的 Mac 上用上面的命令运行 `--case screen-window --schema-check`。脚本启动独立的 Go 控制面、Host、Viewer 和测试窗口进程，在切换采集器时持续保留同一个窗口，只向该会话授予 view 权限。它读取真实显示器列表，重选主屏，拒绝失效 ID 与 Viewer 的管理请求，再按主屏像素尺寸和硬编能力依次协商 1080p、1440p、4K，以及 1080p 的 30/60 FPS。每次切换都要求 Viewer 在原会话解出对应尺寸的新帧。拒绝 HEVC 后还检查旧 H.264 流继续推进。

输出的 `host_sent_fps` 和 `sample_fps` 分别是同一约三秒区间的 Host 发送率与 Viewer 软件解码率。队列丢弃、等待关键帧和过期丢弃计数自会话开始累计。这些数值与 Flutter JPEG 实际绘制频率分别统计。当前 Mac 只有一个物理输出，可验证相同 ID 重开及断开目标拒绝；双物理屏交替切换仍需两块真实显示器。

同一 Apple Silicon 主机上，两轮使用独立测试窗口的直连验证均完成五次档位切换和 14 条引擎事件校验。首帧分别为 1.45 s、1.44 s。目标码率为 16 Mbit/s，采样区间约 3 秒。下表给出两轮 Viewer 解码 FPS 与第二轮 Host 实际发送 FPS。

| 顺序与协商档位 | Viewer 第一轮 | Viewer 第二轮 | Host 第二轮 |
| --- | ---: | ---: | ---: |
| 1080p60 | 56.6 | 56.6 | 56.9 |
| 1440p60 | 56.6 | 56.6 | 57.3 |
| 4K60 | 56.6 | 56.6 | 57.3 |
| 1080p30 | 3.3 | 26.6 | 29.3 |
| 回切 1080p60 | 13.3 | 10.0 | 10.0 |

两轮在这些采样点均报告零 RTP 序号缺口与零接收队列丢弃。同一个测试窗口另做采集助手的独立对照。依次启动五个档位，每档读取约五秒 H.264 编码帧，得到 57.1、57.1、56.8、29.3、57.0 FPS。这个对照没有复现完整会话在 30 → 60 回切后的下降。完整会话的原因和持续 60 FPS 仍待验证。Flutter 当前的 JPEG 预览上限为每秒 4 帧、宽 960 像素。

Windows FFI 的编译验收与驱动真机验收步骤见 [Windows 原生模块](../../drivers/vdd/README.md)。Windows 的虚拟屏创建、物理拓扑停用与本地输入锁均须在经授权的交互桌面验证。

## T013 · macOS 原生呈现测量

使用已获录屏权限的 Apple Silicon 图形会话，运行以下命令。脚本构建独立的 Flutter 测试窗口，启动真实的 HTTPS/WSS 控制面与两个 Rust 节点。测试窗口只共享脚本创建的运动图。另用合成音调用例校验 Opus、PCM 与 AVAudioEngine 的实际播放完成回调，应用内静音以便无人值守运行。

```sh
python3 apps/client/tool/measure_native_media.py
```

原生结果中的编码发送率、VideoToolbox 解码率、Flutter 光栅线程唯一纹理取帧率分别计数。窗口可见状态、焦点、会话开始至首次取帧、各档转换耗时分别记录。纹理数据来自实际 Flutter Runner。采集侧用单调 PTS 与源帧号辨别重复画面，按采集器代次分段。端到端测量口径见 [Flutter 纹理注册接口](https://api.flutter.dev/macos-embedder/protocol_flutter_texture_registry-p.html)。

T012 回切时，旧采集器和候选采集器同时持有同一屏幕，新采集器送出首帧后曾退出并触发约两秒的自动重建。T013 改为等待旧 macOS 采集器退出、启动新配置并在失败时恢复原配置。真实 SCK 窗口经 Go 和两个 Rust 进程复验，1080p60 → 1440p60 → 4K60 → 1080p30 → 1080p60 的采集器代次连续为 2、3、4、5、6。每次切换由请求至采到第 15 个新画面分别为 984、897、1059、1135、959 毫秒。五个约三秒采样区间的源帧率、管道读帧率与 Host 实发率一致，分别为 57.6、57.2、57.6、29.6、57.3 FPS。回环 RTP 序号缺口与接收队列丢弃均为零。

### macOS 自有窗口的真实输入验收

使用现有的 Release App 进行验收。默认路径是 `apps/client/build/macos/Build/Products/Release/remote_desktop.app`。若用户授权了另一处正式安装，可用 `--app /path/to/remote_desktop.app` 指定它。报告包含 LaunchServices 实际启动路径、Bundle ID 和 CDHash，便于与授权的签名版本核对。

```sh
python3 tests/interop/macos_input_fixture.py
python3 tests/interop/macos_input_fixture.py --run --output /tmp/rd-input.json
```

第一条命令读取正式 Runner 和它启动的包内 helper 的系统权限。第二条命令启动临时的回环 TLS 控制面，正式 App 使用合成画面及 `view`、`input` 权限创建一次会话。测试模式只将带标记的 CGEvent 投递给本次创建的窗口进程。外部脚本从 AppKit 观测核对 PID、窗口 ID、按键与修饰键、绝对指针、拖动、左右中键、双轴滚轮以及断开后的按键释放。macOS 首次允许控制电脑时，在正式 App 的权限界面按提示操作。

### Apple Silicon Release 实测

控制面、两个节点和可见的 Flutter 窗口运行在同一台 Mac。SCK 捕获 320×180 的运动窗口并按协商的全分辨率硬编。发送端为系统调度预留少量时间，按原始单调 PTS 限制实际编码帧率。测试窗口期约四秒，按全窗口累计计数。H.264 和 HEVC 从 Viewer 发起连接至第一个真实纹理分别为 1.342 秒和 1.179 秒。[原始逐秒计数与对照数据](results/macos-t013-release.json)

| 档位 / 目标码率 | H.264 发送 / 硬解 / 实际取帧 FPS | HEVC 发送 / 硬解 / 实际取帧 FPS |
| --- | ---: | ---: |
| 1080p / 18 Mbit/s | 60.2 / 58.7 / 58.9 | 59.8 / 58.5 / 41.1 |
| 1440p / 28 Mbit/s | 60.0 / 58.7 / 58.7 | 59.8 / 58.5 / 55.3 |
| 4K / 45 Mbit/s | 59.9 / 58.9 / 57.6 | 58.5 / 57.2 / 55.3 |
| 1080p30 回切 60 / 18 Mbit/s | 59.8 / 58.6 / 58.1 | 58.8 / 57.3 / 56.5 |

HEVC 首次 1080p60 的一次测试出现取帧下降，发送和硬解仍超过 58 FPS。相同 Release Runner、相同可见及前台状态下独立复测，优化后发送 59.7、纹理取帧 57.9 FPS，旧节拍为 57.8 / 55.3。另两次独立样本为 58.7 与 58.3 纹理 FPS。该首次波动尚未完全解释。上表的 16 次切换均在同一新代次内持续运行。各采样窗的 RTP 序号缺口、队列丢弃及恢复丢弃均为零。由切换请求到 Host 回执后的新呈现共 781–1103 毫秒。真实游戏内容、外网延迟和物理屏幕扫描输出需在相应环境测量。

正式工作台组件另经 `python3 apps/client/tool/measure_native_media.py --desktop-ui` 验证，使用应用的登录、八位码与私有节点托管路径。合成源在 1.59 秒观察窗口内硬解 52 帧、取纹理 47 次，最近取帧速率为 57.67 FPS。该窗口内系统音频播放完成 40 次且无丢弃。两轮单独的 Release 音调用例分别有 65、88 次输出完成回调与零音频丢弃，测试期间应用内静音。


### T016 双向设备与持续会话切换复测（2026-12-02）

在同一台 Apple Silicon Mac 上用两个持续运行的双向节点完成 B → A 逐次审批、断开和 A → B 同账号自动接受。两次只授权观看，通过本机 TLS 信令、签名和 DTLS 验证，均在 LAN 解出并回执 1080p 视频。窗口捕获用同一可执行文件的 PID、窗口 ID 和标题限定在项目自建的 320 × 180 运动窗口，全分辨率数据来自 ScreenCaptureKit 放大和 VideoToolbox 编码。

原版的两次持续会话实测在切入 1440p 时未收到新编码器的首帧。修订后，macOS 接受有效的初始帧并立即输出首个 IDR。macOS 14 及以上版本在静止源缺少首帧时，使用同一授权过滤器取一个实际样本。失败候选退出后再恢复旧配置。临时夹具抑制周期回调时，1080p、1440p、4K 仍分别在 2.12、2.00 和 1.89 秒内输出一个真实编码帧。

修订前另一次加观测的回切虽然完成，源帧率从 29.5 升到 56.6 FPS，软件解码只从 23.2 升到 26.6 FPS。修订后，原仓 `scripts/e2e_m3.sh --case screen-window` 的五次切换与两次故障回滚全部通过。逐次切换 1080p60、1440p60、4K60、1080p30、1080p60，源帧率为 51.9、56.3、57.3、29.3、56.5 FPS。便携软件接收端同期解码率为 53.2、36.6、30.0、29.9、56.5 FPS。JPEG 预览另有限频。

下表为 `python3 apps/client/tool/measure_native_media.py --release` 路径的独立测量。每档约四秒，列内依次为 Host 编码发送、Viewer 硬件解码、Flutter 光栅线程取得的新纹理 FPS。各端独立采样，队列边界会导致秒级计数略有差异。两种编码各完成八次切换，所有窗口报告零 RTP 序号缺口和零接收队列丢弃。

| 目标档位 | H.264 发送 / 硬解 / 纹理 | HEVC 发送 / 硬解 / 纹理 |
| --- | --- | --- |
| 1080p60 | 56.2 / 55.0 / 53.0 | 56.3 / 55.1 / 50.9 |
| 1440p60 | 56.5 / 56.0 / 54.2 | 57.3 / 56.3 / 53.8 |
| 4K60 | 56.8 / 57.5 / 52.3 | 57.4 / 56.2 / 52.9 |
| 回切 1080p30 | 29.4 / 28.9 / 29.1 | 30.0 / 29.3 / 28.8 |
| 再回 1080p60 | 56.7 / 55.5 / 53.7 | 57.5 / 56.0 / 51.5 |

H.264 和 HEVC 从发起连接到 Flutter 首次读取真实纹理分别为 1.91 和 2.09 秒。这组数据测量局域网单机测试窗口的采集、编解码与应用实际呈现。[完整逐秒样本与回滚记录](results/macos-t016-capture.json)
