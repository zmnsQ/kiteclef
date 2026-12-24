# RIV 实验性支持

筝序 0.3.5 的客户端集成了 [sqlpxc/riv v0.1.2](https://github.com/sqlpxc/riv/tree/4616dbd5a88e6757ab8cb65ccb46cfa6117724e5) 的 RIV Hybrid，遵循 [上游 MIT 许可](https://github.com/sqlpxc/riv/blob/4616dbd5a88e6757ab8cb65ccb46cfa6117724e5/LICENSE)。本文适用于发布包，本仓库旧版源代码没有这项开关。

## 启用与退出

先结束现有远控和文件传输，完全退出筝序，再用以下方式启动。环境变量只控制新进程。之后从设备列表重新连接，原有身份验证、连接授权和加密机制保持不变。

**macOS** 使用默认安装位置时，在终端运行

```sh
RD_EXPERIMENTAL_RIV=1 /Applications/remote_desktop.app/Contents/MacOS/remote_desktop
```

**Windows** 在安装目录打开 PowerShell 并运行

```powershell
$env:RD_EXPERIMENTAL_RIV = '1'
.\remote_desktop.exe
```

退出客户端后关闭这个终端，从原来的图标正常启动即可回到默认模式。

## 哪些连接可用

- **整桌面**只需在 Mac 或 Windows 被控端开启，在主控端选择 H.264 并重新连接。Mac、Windows 和 Android 能够接收。iOS 已做接收端开发和模拟器验证，暂不分发。
- **融合桌面**需要两台桌面设备都开启。共享单个窗口时先用 JPEG，接收端显示成功并确认支持后才能切换为 RGB24 无损更新。大窗口、超限或参考画面丢失时回到 JPEG。
- **兼容性**由连接双方协商决定。HEVC、JPEG 预览、专用工具及不支持 RIV 的旧客户端仍使用原有路径。实验模式不能直接连接上游演示程序。

整桌面沿用 SRTP 视频轨。双方在 session.ready 确认 riv_h264_v1 后，发送端使用原生编码器生成 H.264，以 SEI 携带 RIV 会话头、记录前缀和校验值。接收端校验记录与参考帧依赖，丢失依赖时请求关键帧。视频仍为有损压缩，启用实验不保证提高帧率或降低延迟。
