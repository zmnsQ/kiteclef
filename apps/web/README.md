# 筝序 · Kiteclef 网页端

官网根路径提供平台下载与校验清单。用 iPhone Safari 打开同源网页端 `/app/`，登录后点选在线设备，或输入对方发来的八位协助码。跨账号连接时，双方可核对同一组校验码。宿主批准后显示画面。轻点画面发送左键，双指轻点发送右键，双指滑动滚动。可在工具栏开启声音、展开键盘或切换全屏。软键盘通过宿主的 HID 键位输入英文、数字和符号，中文可通过宿主输入法输入拼音。

轻点 Safari 的分享按钮并选取「添加到主屏幕」即可独立打开。服务选择器会打开指定控制面的 `/app/`，账号、设备密钥与站点来源绑定。注册遵循该控制面的开放、邀请码或关闭策略。

## 连接与指标

浏览器在 IndexedDB 中保留设备身份，访问令牌保存在页面内存中。支持持久登录的控制面使用 HttpOnly Cookie 保存刷新凭据，每次轮转后续期 30 天。刷新页面或返回前台时，网页会恢复会话。启用登录邮箱验证的实例会向新设备发送六位验证码。勾选「记住此设备」后，可在「账号设置」查看或移除信任设备。设备使用 WebCrypto Ed25519 签名。缺少原生算法时使用随应用提供的 noble-ed25519 2.3.0，种子以不可导出的 AES-GCM 密钥加密保存。第三方代码和 MIT 许可证位于 [assets](public/assets/)。

同源浏览器经 `/web/signal` 连接 `rd.v1`。服务校验 Origin，使用一次性设备票据完成升级。原生客户端继续使用 `/v1/signal`。邀请、授权、SDP 签名链和对端实际 DTLS 证书验证完成后，通过 `rd.ctrl.v1` 确认选定的媒体格式。音频和输入按已签授权生效，宿主撤回输入会立即禁用键盘和触控。

HUD 每秒读取选定 ICE 候选对和入站视频统计。任一端为 relay 显示 Relay，双方均为 host 显示 LAN，其余已知直连类型显示 P2P。RTT 以毫秒显示，解码延迟按累计解码时间除以已解码帧数计算。宿主编码时间只取双方通过 `session.ready.extensions` 协商后的 `media.telemetry`。缺失或过期显示「—」。

## 官网发行版发现

首页只向同源的 GET /web/release 请求下载清单。Go 控制面从固定的公开仓库 zmnsQ/kiteclef 查询 GitHub 最新正式 Release，不向上游转发访客数据，也不需要 GitHub 凭据。每个进程把完整清单缓存 5 分钟，合并并发刷新；上游异常时保留上次完整清单，1 分钟后才允许下一次尝试。冷启动尚无清单、禁用脚本或离线时，页面保留已发布的 v0.2.8 下载和配套校验清单。PWA 预缓存仅包含静态资源，不会锁住发行版接口。

发布时保留 Kiteclef-版本-平台 的资产命名。macOS Universal DMG、Windows 两种架构 EXE、Android Universal APK 与 SHA256SUMS.txt 都已上传才切换整套链接；可选包缺失时隐藏，而不沿用其他版本的包。无需为后续发布重新部署此官网，刷新页面会在服务器缓存和浏览器缓存过期后看到新版本。

## 构建和验收

`public/` 是浏览器源文件。Go 直接嵌入已同步的静态副本，构建和运行控制面无需安装前端工具。图标、设备封面和登录图来自仓库 [assets/brand](../../assets/brand/)。修改静态资源后，从仓库根目录执行以下命令。

```sh
python3 apps/web/sync.py
python3 apps/web/sync.py --check
(cd apps/web && npm test)
(cd services/control && go test -race -count=1 ./...)
```

浏览器互通脚本在临时目录内启动 HTTPS Go 控制面及使用合成画面和音频的 Rust 宿主。可通过 `CHROME_BIN` 指定已安装 Chrome 的可执行文件。WebKit 测试可通过 `RD_TURNSERVER` 指向本地 coturn，为隐藏本机地址的浏览器提供回环 STUN/TURN。以下命令使用已安装 Python Playwright 的环境。

```sh
cargo build --locked -p rd-host --features interop-tests
python3 apps/web/tests/browser.py
python3 -m playwright install webkit
python3 apps/web/tests/login_session.py
RD_TURNSERVER="$(command -v turnserver)" python3 apps/web/tests/browser.py --engine webkit --legacy-ed25519 --screenshots
RD_TURNSERVER="$(command -v turnserver)" python3 apps/web/tests/browser.py --relay-host
```

两张截图来自 390 × 844 CSS 像素的移动视口。远控截图中显示 Rust 测试宿主当时传输的 H.264 画面和实时指标。[设备页](docs/devices.png) · [远控 HUD](docs/remote.png)

官网截图可通过浏览器测试的 `--home-screenshots` 选项刷新。桌面图涵盖全部平台，手机图使用 390 × 844 视口。[桌面官网](docs/home.png) · [手机版官网](docs/home-mobile.png)

## iPhone Safari 的 Liquid Glass 皮肤

`/app/` 的登录、验证与协助主按钮可使用一个共用的 WebGL2 小画布，移植自
[Liquid Glass](https://github.com/bilalgursen/liquid-glass/tree/240f035e2157ef829b8855ea11abe10dda4d57c6)
的折射边缘与弹簧模型，保留 [MIT 许可](public/assets/liquid-glass.LICENSE)。
玻璃折射只采样程序生成的品牌色场，不截取表单、DOM 或远控视频。远控画面的工具外观只用 CSS，不改变命中区域。
页面隐藏、动画收敛时不画帧；不支持 WebGL、初始化失败或上下文丢失则保留 CSS 按钮。
减少动态效果会停用弹簧，减少透明度或提高对比度会切回不透明按钮。

## 独立窗口与交互小窗

远控画面首帧出现后，在「工具」中选择「分离窗口」或「交互小窗」。后者只在浏览器支持
Document Picture-in-Picture 时显示，不使用只能观看的视频画中画。窗口沿用原会话的视频、
已授权的触控和键盘，不打开新的登录页，不建立第二条远控连接。关闭小窗、点「返回主页面」，
或在原页面点「将画面移回本页」都会返回原视图。对端终止会话或离开原标签页时，窗口随会话关闭。
Safari 没有交互小窗入口时可直接全屏；分离窗口被阻止时会切换到本页全屏。
分离窗口和交互小窗显示原会话已授权的整桌面。网页主控不提供单应用融合桌面；
该功能请使用支持的原生客户端。跨账号协助码照常走原桌面授权流程。

可在完整仓库中运行 `python3 apps/web/tests/browser.py --remote-windows`，
走真实的浏览器/宿主连接，验证分离时键盘和触控以及同一媒体流迁回。
