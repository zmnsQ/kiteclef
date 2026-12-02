# M1 自建控制面

Linux 公网 VPS 可使用 [Caddy 自动 HTTPS 与多区域中转部署](prod/README.md)。下文为本地开发栈。

本目录启动一个 Go 控制面、一个 PostgreSQL 和一个 coturn。控制面负责 HTTPS/WSS 登录、设备授权、会合与中转票据签发。媒体和键鼠由两端加密，控制面不接收这些内容的密钥。服务使用 [v1 契约](../protocol/v1) 和 [架构规范](../docs/architecture/01-system-and-protocol.md)。

## 本机零依赖运行

需要与 go.mod 匹配的 Go 工具链。在仓库根目录执行下面的命令，密码由终端环境传入。未配置 DATABASE_URL 时使用内存存储，重启后需重新注册设备。

```sh
cd services/control
SEED_EMAIL=admin@example.test SEED_PASSWORD="$LOCAL_DEV_PASSWORD" go run ./cmd/control
```

本机入口为 `http://127.0.0.1:8080/v1` 和 `ws://127.0.0.1:8080/v1/signal`，健康检查 `GET /healthz` 返回 204。原生 WebSocket 使用 `rd.v1` 子协议和一次性 Bearer 票据。配置 TLS_CERT、TLS_KEY 可启用 HTTPS/WSS；明文模式只允许绑定回环地址。

## PostgreSQL 与 TURN 一键启动

在装有 Docker Engine、Docker Compose、OpenSSL 的主机运行。下例只在本机回环地址发布端口。

```sh
TURN_PUBLIC_IP=127.0.0.1 ./deploy/up.sh
curl --cacert deploy/.local/cert.pem https://127.0.0.1:8443/healthz -o /dev/null -w '%{http_code}\n'
```

公网节点首次启动时把 TURN_PUBLIC_IP 设为中转实际公网 IPv4，TURN_HOST 设为解析到该地址的域名，可传 SEED_EMAIL 指定账号。脚本生成一次性部署配置，后续执行沿用 `deploy/.local/stack.env`、数据库卷和证书。种子账号、随机密码与部署密钥保存在仅本机用户可读的该文件。新建数据库时才创建账号。发布前将 `.local/cert.pem` 和 `.local/key.pem` 替换成匹配域名的证书链与私钥，并保留主机文件权限。自签证书用于本机验证。公网模式默认监听所有 IPv4 接口，可在配置文件中设置 PUBLISH_IP 绑定指定接口。

| 端口 | 接口 |
| --- | --- |
| 8443/TCP | TLS 控制 API 与 WSS 信令 |
| 3478/UDP、3478/TCP | STUN/TURN 接入 |
| 5349/TCP | TURN/TLS 接入；在 stack.env 设置 TURN_TLS_PORT 可改用其他宿主端口，票据会返回实际端口 |
| 49160–49179/UDP | TURN 中转分配端口，要在防火墙和网关做同端口映射 |
| 5432/TCP | PostgreSQL 仅在 Compose 内部网络监听 |

TURN 凭据使用共享密钥 HMAC-SHA1，最长 10 分钟，并受会话剩余授权时间限制。默认限制单会话每端每分钟 4 次、账号每分钟 30 次签发。coturn 模板另设单用户名／节点分配数和带宽限额，拒绝私网、回环、链路本地目的地址。本地回环自建可验证认证与分配；公网路径须用不同网络的真实端点验证。扩大中转端口范围时同步更改 Compose、coturn 和防火墙。已有 allocation 会按 TURN 生命周期释放。

macOS 使用 Colima 验证 UDP 时，测试 profile 需采用支持 UDP 的转发方式，例如启动时传入 `--port-forwarder grpc`。SSH 端口转发仅覆盖 TCP，可能出现 HTTPS/WSS 正常而 TURN/UDP 超时的情况。[Lima 端口转发文档](https://lima-vm.io/docs/config/port/)

## 运行与存储

使用单一 control 实例。PostgreSQL 按 (bucket,id) 分行存储，启动时幂等应用 [迁移](../services/control/migrations/001_records.sql)。短事务保证挑战消费、刷新轮换、CAS、作业及幂等响应一致。设备和 ACL 长期保存，临时记录带到期时间；密码使用 Argon2id，令牌只存摘要，幂等响应使用 CONTROL_KEY 加密。数据库备份须同时保管 CONTROL_KEY。在线 socket、已批准会话、候选缓存和信令回执在内存中；控制面重启后客户端重新授权、创建新 sid。增加控制实例前需实现跨实例 presence、会话及消息路由。

可用 `docker compose --env-file deploy/.local/stack.env -f deploy/docker-compose.yml ps` 查看进程，或用同一参数执行 `down` 停止服务并保留数据库卷。使用独立的 `docker-compose` 可执行文件时采用相同参数。

## 验证

```sh
cd services/control
go test -race ./...
go build ./cmd/control
```

测试使用真实 HTTPS/WSS 客户端和独立设备密钥，验证契约向量、成功与拒绝路径、密钥和令牌轮换、旧连接替换、权限变更和并发幂等。指定 `CONTROL_TEST_DATABASE_URL` 后同一双设备测试还会运行在 PostgreSQL 上。使用专用测试数据库，测试会创建表并写入随机账号和会话。协议调整后从模块目录运行 `go generate ./internal/contract`，测试会比对嵌入快照与主仓库契约。
