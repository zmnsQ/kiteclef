# rd-terminal

筝序的桌面与移动客户端通过 `rd.term.v1` 交换终端帧。当前远程端点是内存演示终端，支持中文输入回显、ANSI 欢迎行、多标签、尺寸调整、后台保留、历史续读与结束标签。宿主目录、环境变量和系统进程均留在本机。

## 网络端点与授权

Viewer 需要请求 `terminal` 权限，Host 明确批准，双方完成签名应答、DTLS 校验及扩展协商后才能开启可靠有序通道。演示处理器只接收标准协议的强类型请求。用户输入经过 UTF-8 拼接，换行规范为 CRLF，终端控制字符串按可见文本处理。

每个已登录的 Host 实例独立维护授权域。同账号的直接会话按已验证的主控设备及其密钥版本隔离。断线后，原主控设备需要在新会话中重新获准，才能列出原标签并从指定游标恢复。一条临时协助授权仅对其会话有效，结束时即释放标签。设备密钥版本变化、在 Host 上吊销设备或忘记已核验配对时会清理相应历史。退出账号或退出节点会释放此实例的全部内存历史。

每个域可保留 8 个标签，每个标签最多保留最近 256 KiB。一个登录实例最多容纳 32 个域；容量已满时优先回收最早结束会话的空闲域。所有域都在使用时，新域请求会收到容量错误。标签和当前连接的附着状态分别管理，挂到后台时只释放订阅。结束标签会立即清除该标签及历史。

网络端点使用的处理接口位于 [demo.rs](src/demo.rs)，所有者与附着租约由 [节点终端 actor](../node/src/features/terminal.rs) 管理。

## 标准帧

每条请求使用 UTF-8 JSON，字段 `v` 固定为 `rd.term.v1`，`op` 指定操作，`id` 是本连接内关联响应的无符号 32 位整数。响应回显 `id`。异步输出和结束通知省略 `id`。每条请求至多 24 KiB，输入与输出每帧至多 16 KiB 原始字节，使用标准带填充 Base64 编码。

| 请求 `op` | 参数 | 响应与效果 |
| --- | --- | --- |
| `term.open` | 可选 `title`、`cols`、`rows` | `term.info`，创建独立标签。默认 80×24，尺寸可取 1 至 32767。远程指定工作目录会收到 `permission_denied`。 |
| `term.list` | 无 | `term.list`，`tabs` 为当前授权域内的标签。 |
| `term.attach` | `term_id`、可选 `since_seq` | 先返回 `term.info`，随后开始发送该游标起的历史或新输出。 |
| `term.detach` | `term_id` | `term.ack`，停止该标签的当前订阅并保留历史。 |
| `term.resize` | `term_id`、`cols`、`rows` | `term.info`，更新标签尺寸。 |
| `term.rename` | `term_id`、`title` | `term.info`，更新显示名。标题最多 256 个 UTF-8 字节，至少一个非空白字符。 |
| `term.status` | `term_id` | `term.info`，返回该标签的状态。 |
| `term.close` | `term_id` | `term.ack`，清除此标签及历史，后续使用该 ID 返回 `not_found`。 |
| `term.data` | `term_id`、`data` | 已附着时返回 `term.ack`，回显使用独立的 `term.data` 输出帧。 |

标签信息含 UUID `term_id`、显示序号 `number`、`title`、`cols`、`rows`、`attached`、`uptime_ms`、`state` 和保留的字节区间 `[first_seq, next_seq)`。演示端点的 `shell` 恒为 `demo`，`cwd` 为逻辑根 `/`。标签 ID 只用于已通过授权的域内定位。

下面的请求输入字节为 `Hi\r`。演示端点回显 `Hi\r\n`。示例沿用已附着标签在此前输出后的字节位置 120。

```jsonl
{"v":"rd.term.v1","id":3,"op":"term.data","term_id":"07d29db7-5552-4ad9-be1c-0123456789ab","data":"SGkN"}
{"v":"rd.term.v1","id":3,"op":"term.ack","term_id":"07d29db7-5552-4ad9-be1c-0123456789ab"}
{"v":"rd.term.v1","op":"term.data","term_id":"07d29db7-5552-4ad9-be1c-0123456789ab","seq":120,"data":"SGkNCg==","truncated":false}
```

## 输出游标与错误

每个标签独立记录已消费的字节位置。上例的下一游标为 124。省略 `since_seq` 时从仍保留的第一个字节读取；传入 `0` 可读取现存历史。游标超过 `next_seq` 会收到 `invalid_input`。请求的位置早于仍保留的首字节时，首个输出帧使用实际起点并标记 `truncated:true`。UTF-8 与终端转义序列可能跨输出帧，客户端需要保留解码状态并在明确发生历史缺口时重置。

重连只按游标续读。前一连接的未确认输入可能已经处理，再次发送会重复回显。客户端应等待新输入，而非自动重发。有效请求的 `term.error` 返回 `id`、`code` 与 `message`。未附着时输入返回 `not_attached`，未知标签返回 `not_found`，非法帧返回 `invalid_frame`，超限返回 `too_large`。

## 独立本机 PTY 验证

本机 `TerminalManager` 使用 Unix PTY 或 Windows ConPTY，供登录用户进程内使用。其本地接口支持明确指定工作目录、调整实际终端尺寸、附着读取、后台输出和回收子进程。网络 actor 使用独立的演示处理器。运行本地测试可以分别验证内核 PTY 行为和标准帧的序列化。

```sh
cargo test -p rd-terminal --all-targets
cargo test -p rd-node --lib features::terminal::tests
cargo clippy -p rd-terminal -p rd-node --all-targets -- -D warnings
```

在 Windows 用户桌面运行 `cargo test -p rd-terminal --test windows_conpty` 可验证真实的 ConPTY 尺寸、输出回放、双标签退出码以及 Job Object 的子进程回收。此项需要 Windows 与本机已安装的 PowerShell。
