# Zbit 浏览器网关

在源码目录运行网关。它托管一个或多个 `zbit rpc` 进程，浏览器用 [TypeScript 客户端](../sdk/typescript/client.ts) 连接，终端可以同时挂载。网关只提供 `/ws` 和 `/health`，不提供网页、自动启动或反向代理。

## 本机使用

准备 Zig 0.17.1 和 Bun（测试版本 1.4.5）。网关仅用 Bun 和 Node 内置模块。先用终端配好 Zbit 的模型、工作区信任和工具审批策略。只登记可信项目，避免把家目录、凭据目录或互相嵌套的项目作为工作区。

```sh
zig build -Doptimize=Debug
bun --no-env-file gateway/main.ts issue --name local --workspace demo --role admin
bun --no-env-file gateway/main.ts serve --workspace demo=/absolute/path/to/project
```

- 默认监听 `127.0.0.1:8420`。可重复传入不同的 `--workspace ID=/absolute/path`。每个令牌绑定一个工作区。目录由管理员指定。浏览器不能指定目录、WAL 路径或切换任意工作区。
- 默认使用 `zig-out/bin/zbit`、`--tools core`、`--limit 8`。可指定同版本的 `--binary /absolute/path/to/zbit`。按需选用 `minimal` 或 `full`。单个网关的活跃根会话上限可调至 64。断开页面不会释放占用的名额。管理员可用 `session/stop` 停止空闲会话。
- 凭据和会话标题等元数据保存在 `~/.config/zbit/gateway`，可在各条命令中指定同一个 `--state /absolute/private/path`。该目录须为当前用户所有、权限 0700，放在项目外。签发命令只打印 0600 文件的路径，不覆盖同名凭据。取文件中的 `token` 字段，通过可信渠道交给浏览器，避免放入网址、日志、前端构建产物和持久浏览器存储。
- `bun --no-env-file gateway/main.ts list` 查看凭据名。`bun --no-env-file gateway/main.ts revoke --name local` 使原文件失效，每次请求复查授权，现有连接约一秒内断开。撤销不会取消已经执行的任务。重新签发同名凭据会得到新的密钥。
- 默认要求同源。独立的本地开发服务器可加 `--origin http://127.0.0.1:5173`。只接受指定的 Origin 和网关自己的 Host。非回环地址强制同时配置 `--cert` 和 `--key`，访问时使用匹配主机和证书的 WSS 地址。不要记录 `Sec-WebSocket-Protocol`。本机使用无需配置远程监听。
- 用 Ctrl+C 或 SIGTERM 关闭整个网关。先检查所有活跃任务。关闭网关会中断运行中的任务，等待托管的 RPC 进程退出并释放会话锁。用原会话 ID 重新打开后，从工作区 WAL 恢复对话、待发消息和队列回执。实时事件和待答交互只在进程内有效。

## 浏览器接入

```ts
import { ZbitClient } from "./sdk/typescript/client";

const c = await ZbitClient.connect("ws://127.0.0.1:8420/ws", token);
const info = await c.call("initialize");
const sessions = await c.call("session/list", { limit: 30 });
c.onEvent = event => appendEvent(event);
c.onDisconnect = () => keepDraftAndShowOffline();
const view = await c.open(savedSessionId); // 新建时省略参数
replaceView(view);
const operation = crypto.randomUUID();
await c.send("检查工作区中的变更", operation);
```

浏览器使用子协议 `["zbit.v1", "token." + token]`。网关只回选 `zbit.v1`。每帧一个 JSON-RPC 2.0 对象，使用安全整数 ID。每个连接只绑定一个根会话。多标签可连接同一个 ID。切换时另建连接，确认新快照可用后再关闭旧连接。

1. 首次连接可调用 `initialize`、`workspace/list`、`session/active`。工作区级授权还可以在打开会话前调用 `session/list`，支持 `query`、`archived`、`offset` 和 `limit`。历史按项目隔离，默认隐藏归档。只有管理员能看到用于挂载的 `socket`。
2. `session/open {session_id?}` 返回含 `handle` 和 `role` 的[快照](../docs/RPC.md)。先渲染 `messages`，再合并 `live_events`。审批与追问以快照里的待处理列表为准。网关自动转发晚于 `snapshot_at_seq` 的通知。SDK 对该连接按序号去重。同进程内可用 `c.replay(from_seq)` 分页回看事件，若合并进实时视图须按序号去重。重连用原会话 ID 重新打开并整体替换视图，避免跨进程复用旧序号或请求。
3. 使用 `c.write(method, params, operationId)` 自动附加当前 `handle`、`root_session_id` 和 `root_generation`。指向子会话时另传事件中的 `session_id`、`branch_generation`。每个操作使用唯一的 ID（最多 64 个字母、数字、下划线或短横线）。转发时加上凭据名和方法的散列前缀，事件中最后一个点后是原 ID。根会话发送、注入、中断及队列写操作的回执可跨进程查询。其他方法仍使用各自的进程内语义。网络失败时保留草稿和操作 ID，先核对结果。
4. 遇到 `-32010` 或回退成功后，通过 `c.refresh()` 替换视图和写目标。不要自动再次发送上次的写请求。锁冲突返回 `-32008`，忙碌或名额已满返回 `-32011`，越权返回 `-32003`。
5. `session/rename {title}` 与 `session/archive {archived}` 只改网关元数据。归档保留进程和历史。`session/fork` 返回新的会话 ID，源会话不动。暂仅支持空闲、非空且没有子代理记录或待对账调用的完整 WAL。分叉共享工作区和不可变内容，文件并不隔离。`session/export` 导出当前分支的对话页，`c.exportPages()` 从新到旧迭代，页内按时间正序，不包含网关凭据文件或原始 WAL。导出内容可能含用户输入和项目数据。
6. `workspace/status` 返回 Git 状态码与路径，限制为 1 MiB，超时 5 秒。其他方法见[协议说明](../docs/RPC.md)和 [JSON Schema](../sdk/protocol.schema.json)。渲染文件、工具输出、Markdown 和差异时按不可信文本处理。元数据、队列与任务日志按需重新查询。用户消息单条上限为 256 KiB，注入队列共用 4 MiB 的序列化预算。队列满时保留草稿，待队列有空位再提交。

## 恢复与编辑待发消息

用同一凭据名重新打开原会话。查看 `view.queue`，收到 `queue_changed`、`turn_started` 或 `done` 时用 `c.queue()` 刷新。按会话和版本更新视图，编辑冲突时保留草稿。消息正文和历史编辑会保存在 WAL 中，队列移除仅取消发送。

- 运行期间用 `c.inject(text, "follow_up", view.active_turn_id, op)` 排队，或用 `"steer"` 在本轮下一个可用步骤插话。把操作 ID 和原始参数保存到收到确认时为止。
- 响应丢失时用 `c.receipt("turn/inject", op)` 查原操作。已入队或已应用的消息无需重发。核对身份、方法、会话和分支后，可用原 ID 和相同参数重试。相同 ID 搭配不同内容会报错。
- 编辑时用 `c.editQueue(id, version, {text, mode}, op)`，取消时用 `c.removeQueued(id, version, op)`。要防止上一轮结束时抢先发送，可在编辑前用 `c.holdQueue(version, activeTurnId, op)` 暂缓跟进。关闭编辑器时用 `c.releaseQueue(currentVersion, heldVersion, newOp)`，仅解除本次暂缓。
- 异常中断后，先检查 `queue.paused` 和 `interrupted_turn_id`。核对未确认的工具结果，把过期的 Steer 改成 `follow_up` 或移除，最后用 `c.resumeQueue(version, op)` 继续。每次新操作使用独立 ID。状态含义见[恢复协议](../docs/RPC.md#recover-the-root-queue)。

## 访问范围

| 角色 | 可用操作 |
| --- | --- |
| observer | 加入活跃会话、查看历史、事件、队列、任务和待处理交互 |
| approver | 在观察权限上增加审批，决策支持 `allow_once`、`allow_session` 或 `deny` |
| controller | 观察、发送、注入、打断、回答、编辑队列、管理任务、回退、压缩、选择当前模型。工作区级授权另可新建、恢复、分叉、查看文件及配置摘要 |
| admin | 包含以上权限，工作区级授权另可停止空闲会话、刷新模型、重新加载扩展和处理未决结果 |

签发时加 `--session ID` 可限定到单个根会话及其子会话，禁用跨会话列表、分叉和工作区浏览。观察、审批有权读取会话中的代码和工具结果。控制权限可通过模型工具操作项目，授权时须信任操作者。令牌没有提供操作系统账户隔离。浏览器没有修改全局配置或写入提供商密钥的接口。

## 终端同时使用

```sh
zig-out/bin/zbit session attach --socket /absolute/path/from/session-active
```

Unix socket 位于私有临时目录中，权限 0600，面向同一系统用户的可信终端，具有本机控制权限。可用 `--no-sockets` 禁用。一个挂载连接固定一个根会话，终端退出只会断开挂载。其他客户端回退后，终端可重新挂载取得新代际。

## 验证

```sh
zig build test-all -Doptimize=Debug
zig build test-gateway -Doptimize=Debug
```

后者是独立的 Bun 测试，使用临时项目、回环模拟模型、真实 RPC 进程和 PTY。无需访问在线模型。
