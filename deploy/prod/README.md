# 筝序 · Kiteclef 公网自建与控制面运维

这套模板在一台具有公网 IPv4 的 Linux VPS 上部署 Caddy、Go 控制面、PostgreSQL 与 coturn。macOS、Windows、Android 和 iOS 客户端填写同一个地址，例如 `https://desk.example.com/v1`。同账号设备可互相发起连接，跨账号通过 8 位协助码和接收方确认授权。完整功能及平台边界见[项目首页](../../README.md)。仓库自有代码采用 [AGPL-3.0-only](../../LICENSE)。

控制面负责账号、设备、授权与信令。媒体和数据优先由两端直连。需要中转时，coturn 在 3478 端口接收 UDP/TCP 连接，转发端到端加密流量。这里的「零知识 TURN」指中转无会话内容解密密钥。管理员仍可观察网络端点、流量及票据用量。公网 HTTP 入口由 Caddy 自动申请、续期证书并反向代理 HTTPS/WSS。Caddy 共享 control 容器的网络命名空间，通过回环地址访问 Go 服务。[生产 Compose](docker-compose.prod.yml) · [Caddy 配置](Caddyfile) · [Caddy 自动 HTTPS](https://caddyserver.com/docs/automatic-https)

| 入口 | 用途 |
| --- | --- |
| `https://你的域名/v1` | 客户端 REST 基址，信令使用同域 WSS |
| `https://你的域名/admin` | 控制面运维台，使用独立的管理员凭据 |
| `https://你的域名/healthz` | 控制服务探活，成功返回 HTTP 204 |

## 首次启动

1. 安装 Docker Engine、Compose v2 和 Python 3.8+，将项目检出到 VPS。给域名添加指向公网 IPv4 的 A 记录。如果还配置了 AAAA，请确保该地址也能到达 Caddy。域名使用 DNS 直连解析，以便 UDP 能到达 coturn。
2. 在云安全组和主机防火墙开放 TCP 80、443、3478，UDP 3478 和 49160–49259。UDP 443 供 HTTP/3 使用。控制面还需从 Docker 网桥到达宿主的 UDP 3478。PostgreSQL 只在 Compose 内部使用，Go 控制面只监听共享网络命名空间内的回环 8080。
3. 在仓库根目录执行下面的命令，替换域名、邮箱和 IP。普通公网网卡使用 `PUBLIC_IP` 作为中转绑定地址。若云主机做了 1:1 NAT，再传入实际网卡的 `TURN_BIND_IP=10.0.1.7`，并让防火墙按原端口转发 UDP 中转范围。

```sh
DOMAIN=desk.example.com ACME_EMAIL=ops@example.com \
PUBLIC_IP=203.0.113.10 REGION=ap-east ./deploy/prod/up.sh
```

首次运行生成 `deploy/prod/.local/stack.env`，权限为 0600。之后再次执行 `./deploy/prod/up.sh` 会沿用这份配置。`./deploy/prod/up.sh --config` 会在首次运行时生成同一份私有配置并校验 Compose，随后退出。初次校验也需要上面的域名等参数。公网证书的签发时间取决于 DNS 生效和 ACME 服务可达性。

访问 `https://你的域名/admin`，用户名为 `admin`，密码取私有配置文件中的 `ADMIN_TOKEN`。默认采用邀请注册，在后台「注册邀请」创建单次邀请码。使用下面的接口即可建立首个用户。密码最少 12 个字符。

```http
POST /v1/auth/register
Content-Type: application/json

{"email":"member@example.com","password":"<账户密码>","invite_code":"<一次性邀请码>"}
```

注册表单继续提交 `invite_code`。六位码可输入大小写字母，旧版长码保持大小写敏感。管理员指定的值与预置码或尚未到期的后台码重复时，签发会失败。已使用、已撤销的后台码保留到原有效期结束，届时可用同一值重新签发。

## 控制面运维台

用浏览器打开 `/admin`，通过 HTTP Basic 验证登录。左侧导航分别进入监控、账号管理和安全记录。窄屏顶部可横向切换。下图来自隔离的回环测试实例，设备使用合成画面与演示账号。[运维台原尺寸预览](../../docs/architecture/screenshots/admin_console.png)

| 查看或调整 | 读数与作用 |
| --- | --- |
| 设备、会话与路径分布 | 在线设备是请求当时的快照。直连和中转会话按 UTC 自然月内最近上报的 ICE 路径归类。尚无确认路径时，占比显示「—」。 |
| 中转节点 | 「正常」表示控制面已取得有效的 UDP STUN Binding 响应。RTT 测量控制面到该节点，客户端的端到端时延在会话 HUD 查看。 |
| 账号配额 | 显示当月已签发的 TURN 票据，以及当前限额。按行保存，设为 0 将暂停该账号新票据。账号多时使用表末的翻页入口。 |
| 注册邀请 | 在 `REGISTRATION_MODE=invite` 时显示。表单字段 `code` 留空时随机生成六位码，可指定六位 `A–Z` 或 `0–9`。完整码在创建时显示，有效期可选 24 小时（默认）、7 天或 30 天。 |
| 近期安全记录 | 按事件查看账号标识、UTC 时间、结果与相关会话。业务账号的注册、访问和权限范围仍由控制面的认证逻辑处理。 |

运维页内联风筝谱线标志、样式和 SVG 页签图标，不依赖外部静态资源。当前服务端 CSP 限制浏览器加载页签图标，页面内的品牌标志正常显示。

## 注册、节点与配额

编辑 `.local/stack.env` 后再次运行 `up.sh`。需要开放注册时将 `REGISTRATION_MODE` 改为 `open`，关闭新增用户时设为 `closed`。可选的 `SEED_EMAIL` 和 `SEED_PASSWORD` 必须同时设置，为首次启动预置账号。已有用户保留当前密码。使用 Bearer 的 `POST /v1/auth/password` 提交 `old_password` 和 `new_password` 后，全部登录设备需要重新登录。

| 配置 | 用途 |
| --- | --- |
| `ADMIN_TOKEN` | 独立运维凭据。直接运行 Go 服务时，留空会关闭后台入口。 |
| `REGISTRATION_INVITE_CODES` | 可选，逗号分隔的预置单次邀请码。可填写六位 `A–Z` 或 `0–9` 的码，既有 12–128 字节的长码继续按原值使用。预置码无时间期限，使用或撤销状态保存在数据库。 |
| `STUN_URLS` | 向客户端公布的 STUN 地址，逗号分隔。 |
| `RELAY_NODES_JSON` | coturn 节点数组。每项配置唯一 id、region、urls、UDP probe_addr 和该节点自己的共享 secret。直接运行 Go 也可使用私有 `RELAY_NODES_FILE` 代替 JSON 环境变量。 |
| `RELAY_MONTHLY_QUOTA` | 每个账号每 UTC 自然月可签发的 TURN 票数，默认 1000。后台支持按账号覆盖，0 会暂停签发。 |
| `CONTROL_KEY` | 固定的 32 字节 base64url 密钥，保护私密缓存与邀请码摘要。保留在备份中。 |

增加异地节点时，在另一台 VPS 部署 coturn，使用独立的 DNS、共享密钥、公网地址和 UDP 转发端口段。可复用本目录的 `start-turn.sh`、`turnserver.conf` 与 `coturn` 服务。远端单独部署无需 Caddy 或控制面。将该节点加入原控制面的 `RELAY_NODES_JSON`，并将可公开使用的 STUN 地址加入 `STUN_URLS`。下面是两节点数组的结构，部署时替换示例值，并保存成环境文件中的单行 JSON。

```json
[
  {"id":"primary","region":"ap-east","probe_addr":"relay-host:3478","secret":"<首台 coturn 的 TURN_SECRET>","urls":["turn:desk.example.com:3478?transport=udp","turn:desk.example.com:3478?transport=tcp"]},
  {"id":"eu1","region":"eu-west","probe_addr":"eu.example.com:3478","secret":"<欧洲 coturn 的 TURN_SECRET>","urls":["turn:eu.example.com:3478?transport=udp","turn:eu.example.com:3478?transport=tcp"]}
]
```

控制面每 20 秒并行发起 UDP STUN Binding，校验响应事务 ID 和映射地址。节点首测成功后方可签发。客户端在 WSS 路径 `/v1/signal?region=ap-east` 提供可选区域偏好。同区域健康节点优先，再按本月已签发量与探测 RTT 选择。失败或超过一分钟无成功更新的节点停止领取新票。公开目录上的 RTT 是控制面到节点的 RTT。诊断台可分别查看客户端的实际探测。原有单组 `TURN_URLS` 与 `TURN_SECRET` 可继续用于旧部署，该模式保留固定节点签发行为。

`/v1/metrics/summary` 返回当前账号的 UTC 月度数据。每次成功签发短期凭据计一票，重发同一 WSS 消息沿用原票。Viewer 在已建立的签名会话中报告 ICE 实际选路，切换路径会更新该会话的归类。局域网、IPv6 和 P2P 计入直连。后台占比以已报告会话为分母，另列仍待上报的在线会话。票数、会话数与流量字节是不同计量单位。coturn 的 `max-bps` / `bps-capacity` 单位为字节每秒，`user-quota` / `total-quota` 限制并发分配。凭据最长 10 分钟，且受会话有效期限制。[coturn 配置示例](https://github.com/coturn/coturn/blob/master/examples/etc/turnserver.conf)

## 检查与维护

```sh
cd deploy/prod
docker compose --env-file .local/stack.env -f docker-compose.prod.yml ps
curl --fail --silent --show-error https://desk.example.com/healthz
curl --fail --silent --show-error https://desk.example.com/v1/instance
docker compose --env-file .local/stack.env -f docker-compose.prod.yml logs --tail=80 caddy control
```

`/healthz` 成功时返回 204，`/v1/instance` 的 `relay_regions[].healthy` 应在首次探测后为 true。用不同网络上的两端完成一次直连，再强制 TURN 建立会话，检查 HUD 与账号月度统计。TCP 443 由 Caddy 使用。需对外提供 TURN-over-TLS 时，可为 coturn 单独配置 5349/TCP、可续期的证书和私钥，移除 `no-tls` 并在节点目录加入 `turns:<主机>:5349?transport=tcp`。

数据库卷 `pgdata` 保存账号、设备、配置、审计、邀请码与用量；`caddydata` 保存 ACME 状态。备份 PostgreSQL（例如 `pg_dump`）、Caddy 数据卷与私有 `stack.env`。HTTP 或 WSS 进入单一控制面进程，重启会关闭活跃会话，两端可重新连接。查询 `GET /v1/audit?limit=50` 需要账号 Bearer，使用响应的 `next_cursor` 翻页。每账号最多保留最近 512 项、最长 90 天，后台显示最近 100 项。审计内容包含事件、结果、设备和时间。
