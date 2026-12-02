# 筝序 · Kiteclef 桌面验收图集

| 场景 | 截图 | 采集方式 |
| --- | --- | --- |
| 登录与设备 | [登录](01-login.jpg) · [设备工作台](02-devices.jpg) | 在 macOS 启动 Release QA 副本，连接本机测试账号和真实节点，截取产品界面。 |
| 双栏文件与端口 | [双栏文件管理器](03-dual-pane-files.png) · [双向端口映射](04-bidirectional-ports.png) | 正式 Flutter 组件使用本轮双端授权后的 RPC 快照渲染。两个方向分别传输并核对 32 KiB、24 KiB。 |
| 外设 | [手柄与 USB](05a-peripherals.png) · [麦克风](05b-microphone.png) | USB 使用标有「样例」的测试目录。麦克风与手柄界面显示测试节点的关闭状态。 |
| 终端 | [两个标签及 ANSI 输出](06-terminal-tabs.png) · [保留后台或彻底结束](06b-terminal-close.png) | 使用加密会话中演示处理器生成的输出，展示产品实际的关闭选择框。 |
| 融合桌面 | [Mac 实机入口](07-seamless-entry.jpg) · [设备申请页](07-seamless-entry.png) · [原生承载窗口](08-native-window.png) | 实机入口来自 Release QA 副本，设备申请页来自 Flutter。最后一张是独立 NSWindow 的实机截图，内容由获准共享的测试应用经数据通道提供。 |

[功能截图复现方法与测试数据来源](../../../../apps/client/tool/feature_screens.md)
