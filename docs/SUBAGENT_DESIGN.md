# zbit 阶段 2 子代理架构设计（Unified Session-as-Subagent，ADR-11 ~ ADR-20）

> **核心原则：子代理 = 带血缘元数据（`SessionLineage`）的一等 `agent.Session`；委派 = 两个持久化 Session 之间的可恢复关系。**  
> 不新增第二套 `SubagentRunner`、不另起独立子进程、不另建拓扑数据库，全量复用既有 `Session` 执行循环、WAL（CRC32 + `fdatasync` + `FlockGuard` + `replayVerified`）、共享无覆盖 `BlobStore` 以及 10 文件核心 / 24 模块架构门禁。

---

## 一、业界主流方案对比（取其精华，去其糟粕）

| 产品 | 吸收（精华） | 舍弃（糟粕 / 过重设计） |
|---|---|---|
| **Codex** | 一等托管线程运行时（`ThreadManagerState`）、单调权限继承、事件驱动完成通知、可复用 Agent ID | 过大的模型生命周期工具面；维护双持久化系统（SQLite 拓扑表 + rollout 日志） |
| **OpenCode** | 父子完全同构的 `Session` 表示；TUI 内父子会话直接切换查看 | 允许子代理独立配置出高于父会话的权限；强制所有委派只能后台运行 |
| **Claude Code** | 简洁委派手感、按 ID 有状态续聊（`SendMessage`）、可选 Git worktree 写入隔离 | 复杂 Agent-Team 协同/平级消息协议；按模式特例拼凑的权限继承规则 |
| **Crush** | 终端优先的紧凑进度卡与审批队列、按角色选模型、队列化完成汇报（零轮询） | 过重的模型编排仪式；在运行中途切换子代理模型身份 |
| **Pi** | 极简正交原语、声明式 `agents/*.md` 角色定义、清晰分支血缘 | 每个子代理起独立子进程（内存翻倍且丢失 L0 KV 前缀共享）；将核心持久化放进可选扩展 |

**综合定位**：Codex 的托管运行时 + OpenCode 的会话同一性 + Claude Code 的委派手感 + Crush 的终端呈现 + Pi 的极简克制。

---

## 二、主会话 5 项前置加固（PR 1，主/子会话共同受益）

“如果子代理无法保证中断与崩溃恢复，主会话本身也不可能保证。” 实施多会话前须先把主会话自身的 5 个底层缺口补齐，补齐后子代理天然复用同一套保证：

1. **中断穿透运行中任务（`CancelScope` + `JobManager`）**：补全 `tools.zig:Scheduler.interruptSlot`（当前为空实现），为 `waitForJobOrTimeout` 与 `job(action="wait")` 接入带代际 `epoch` 的取消令牌；统一 `executeBash` 追加 `ManagedJob` 时的 `state_mutex` 锁定与进程组 `-pgid` 级联清理，避免刚启动一轮时把前一刻的取消标志误清。
2. **非正常结束持久化终态 WAL（`turn_end`）**：目前仅正常结束落盘 `turn_end`；用户中断（`Esc`/`Ctrl+C`）、HTTP 失败、预算耗尽直接发内存 `.done`。须统一落盘含 `status`（`completed` / `interrupted` / `failed`）的 `turn_end`，使重启恢复仅凭 WAL 即可明确区分“主动中断”和“异常崩溃”。
3. **工具白名单运行时强校验**：`tools.zig:executeCall()` 目前直接按工具名分发内置工具，未检查工具是否属于当前冻结 `Registry`。须做到 Schema 过滤 + 执行前运行时成员校验双保险，彻底杜绝受限模型拼出隐藏写/命令工具名绕过沙箱。
4. **独立工作目录 `cwd` 贯通底层工具**：内置文件工具（`read`/`write`/`edit`/`find`/`grep`）与 `bash` 须严格使用当前 `Session` 授权的工作区句柄/路径，不再直接依赖进程级 `std.Io.Dir.cwd()`。
5. **宿主生成唯一操作身份 `host_op_id`**：派发前由宿主生成 128-bit `host_op_id`，与模型的 `call_id` 配对写入 `tool_dispatched` / `tool_committed`，消除本地小模型跨轮复现相同 `call_id` 导致的对账歧义。

---

## 三、统一运行时、配置切片与权限单调继承

### 3.1 `SessionManager` 与资源所有权（保持 10 文件核心 / 24 模块门禁）

在 `src/agent.zig § 1` 引入轻量 `SessionManager` 托管所有 `Entry`（`*Session`、`std.Io.Group` 线程、生命周期、`Mailbox`、`leases` 计数）：`session.lineage == null` 为主会话（root），非空即为子代理（child）。

- **进程共享（`SharedResources`）**：
  - `blobs: *store.BlobStore`：工作区唯一实例指针（沿用已验证的无覆盖原子发布与碰撞重试）；
  - `pool: llm.ConnPoolAlias`：共享连接池（单次 HTTP 请求/响应状态保持私有，保留 `.keep_alive = false`）；
  - `inference: llm.InferenceGate`：全局 FIFO 推理许可闸门（仅包裹单次 HTTP 尝试）；
  - `prefixes: FrozenPrefixCache`：按内容摘要共享公共不变 `L0` 前缀与过滤后的工具描述块（任务目标放进子 `Session` 的 `L1` 首条用户消息，以最大化 Basalt/服务端 KV 前缀池命中）；
  - `budget: BudgetLedger`：树级硬预算账本（请求前预留估算用量，响应后按实际结算多退少补，防止两个并发子代理同时花超父预算）。
- **会话私有（每 `Session` 独立拥有）**：`Session.run()` 协程、L1 `SegmentStore`、L2–L4 内存、专属 `.wal + .wal.lock`、`JobManager`、`state_op_mutex`、`history_mutex`、`interact_mutex`。**绝不共享可变 L1–L4**，首期不自动克隆父会话全量历史。

### 3.2 请求参数与宿主解析配置分离 + 默认上限

模型只能传 `SessionSpawnOpts`（`role`、`objective`、`mode: foreground|background`、可选 `model`/`provider`/`effort`/`max_steps`/`max_budget_tokens`）；**宿主**解析生成不可篡改的 `SubagentConfig`（含 `session_id`、`SessionLineage`、`cwd`、`worktree_id`、`permission_ceiling`、`tool_allowlist`/`denylist`、`policy_sha256`）。

| 配额项 | 默认值 | 说明 |
|---|---:|---|
| 根深度 / 默认最大子深度 | `0` / `1` | 默认子代理不再收委派工具；可配硬上限 `3` |
| 单主会话同时活跃子代理数 | `4` | 含审批中或运行中子代理 |
| 单次主会话运行总派生上限 | `16` | 防止深度 1 下无限扇出 |
| 全局并发推理上限（`InferenceGate`） | `8`（Basalt 默认，可配） | FIFO 公平排队防饿死 |
| 默认子代理步数 / Token 预算 | `32` 步 / `64K` | 同时受所有祖先剩余预算约束 |
| 回传父会话内联摘要上限 | `4 KiB` | 完整输出留存子 WAL / `BlobStore` |

### 3.3 单调权限继承（绝不越权升级）

按 `ask ≤ auto ≤ full_access` 全序：

```text
effective_mode  = min(parent_effective_mode, role_requested_mode, launch_policy_ceiling)
effective_tools = parent_effective_tools ∩ role_allowlist ∩ requested_subset − denies
```

- 不继承父会话的 `session_allowed_tools`；子代理本地获批只在权限天花板内放行当次能力，绝不覆盖全局/角色禁用规则；
- 权限校验与同一策略快照同步覆盖 `@file`、`@skill`、`workspace/files`、审批预览与外部钩子；`pre_tool` 改写参数后必须重验工具与路径边界；
- 在接入 OS 级沙箱（Landlock/seccomp/bwrap）前，**共享工作区子代理默认只读**；需要写入代码的子代理优先使用独立 worktree 隔离。

---

## 四、工具面与消息通信协议

### 4.1 宿主原语 vs 模型工具面（兼顾前沿模型与本地 Qwen 27B/35B）

宿主内部在 `agent.zig` 实现 4 个正交操作（沿用 `ask_user_question` 先例，`tools.zig` 零反依赖）：`spawn`、`sendInput`、`waitAny`、`close`；取消、关闭与检查走 RPC / TUI，不对模型暴露过多生命周期琐碎操作：

| 工具 | 参数 | 语义与默认行为 |
|---|---|---|
| `task` | `objective`, `role?`, `background?` | 派生子会话；**默认前台等待**；同一回复中多条前台 `task` 先全部并行拉起再统一等结果 |
| `send_input` | `id`, `text`, `mode?` | 对活跃或已完成子会话发 `steer`（下步前插入）或 `follow_up`（同一子 WAL 续聊），带 `message_id` 去重 |
| `wait_agent` | `ids` | 阻塞等待任意指定后台子代理产出未消费终态，**零 LLM 轮询** |

**分档与 KV 锁定**：默认本地小模型配置可先仅暴露前台 `task`（约 80 tok L0 开销）；三工具完整面约 257 tok；选定档位在整个会话生命周期内保持 **L0 冻结**（绝不在首次派发后动态往工具表追加 `wait_agent` 击穿 KV 前缀）。

### 4.2 双向信箱与 4 字段回报契约

- **父 → 子（`InputEnvelope`）**：携带 `message_id`、`sender/target_session_id`、目标 `generation`、`mode (initial|steer|follow_up)` 与 `text`（拷贝拥有）。父 WAL 先提交发送记录再入队；子 `executeTurn` 应用前先落盘 `input_applied` 凭条做幂等去重；若 `steer` 到达时子轮次已结束，显式返回 `too_late`，绝不静默篡改语义。
- **子 → 父（`Completion`）**：子 WAL 落盘 `turn_end` 后才向父信箱投递结果并唤醒等待谓词。前台模式直接作为 `task` 工具结果写回父 `tool_committed`；后台模式在父下一安全步边界按摘要注入（或由 `wait_agent` 消费），**同一完成键 `(child_session_id, child_generation, child_turn_id)` 仅逻辑投递一次**。若父已空闲则通知 TUI，绝不因后台子代理完成自动空烧新一轮父推理。
- **结果信封**：沿用 4 字段契约（`summary`、`files_touched`、`exact_checks_run`、`dead_ends`），其中文件改动与命令退出码优先由运行时直接填入；小模型若输出自由文本则自动包装为 `unstructured` 摘要，保证不丢成果。

---

## 五、并发控制与零死锁约束

1. **会话串行状态锁不跨会话嵌套**：保留单 `Session` 整轮持有自己 `state_op_mutex` 的设计，定死铁律——**任何会话持有自身 `state_op_mutex` 时，严禁同步进入另一个会话的 `state_op_mutex`**；父等子只走带条件变量持久化谓词的 `mailbox_mutex`，审批/追问走独立的 `interact_mutex`。
2. **全局 FIFO `InferenceGate` 许可只包裹「单次 HTTP 推理尝试」**：在进入工具、审批、`wait_agent` 或退避休眠前必须立即释放许可（若父持许可等子，并发容量为 1 时必死锁）。在 `net.zig` 补齐单次请求总超时与取消唤醒，确保单路流式阻塞不饿死排队队列。
3. **复合交互路由（解决并发审批 ID 冲突）**：将审批/追问标识由单一自增数字升级为 `(session_id, branch_generation, kind, local_id)`；TUI 维护 FIFO 交互队列一次弹一张确认卡，审批响应由 RPC 读取线程直接 `resolveApproval()`，不经过父 `state_op_mutex`。
4. **树级联取消与作用域边界**：
   - **`Esc`（当前主轮次作用域）**：仅取消当前主轮次及其直接/间接派生的全部子代理（第一跳按发起该子代理的父 `turn_id` 与 `branch_generation` 过滤，再向选中子代理的所有后代级联，含穿透已结束但仍持有活跃后代的中间子代理）；更早主轮次派生的后台子代理保持运行不受影响。
   - **`Ctrl+C`（整棵活跃树作用域）**：取消整棵活跃会话树（含更早轮次遗留的后台子代理；空闲无活跃轮次时保留既有的二次确认退出交互）。
   - **定向子代理取消（`/agents` `x` / `turn/interrupt(session_id)`）**：仅取消所选子代理及其后代，且涵盖**已接受但尚未开始执行的排队 `follow_up` 轮次**（通过基于轮次/代际的 `CancelScope` 边界提前拦截，避免在轮次间隙误报 `already_terminal`，同时绝不毒化后续无关的新轮次）。
   - 上述取消信号均同步唤醒排队/在途 HTTP 与 `JobManager` `-pgid` 进程组，遵循“首个终态生效”。

---

## 六、同源 WAL 增量扩展、目录隔离与恢复协议

### 6.1 存储目录隔离（不污染 `/resume` 与 `zbit -c`）

```text
~/.config/zbit/sessions/<workspace>/
├── sessions_index.json           # 仅索引根目录根会话 WAL
├── s_root_1.wal / .wal.lock
├── blobs/                        # 根与所有子会话共享（注意按显式目录传入，不按 dirname(sub_wal) 派生）
└── subagents/                    # 子代理一等 WAL，不进入 listSessionsInDir
    ├── s_child_a.wal / .wal.lock
    └── s_child_b.wal / .wal.lock
```

同时 `session/resume` 读取头部血缘信息后拒绝将子 WAL 直接当作无限制根会话打开，必须通过主会话树或专用只读检查视图进入。

### 6.2 WAL 增量记录与 5 步派发握手

现有 WAL 格式、CRC32 校验、`fdatasync`、残缺尾截断与 `replayVerified` 全部复用（保持兼容读全部 v1 WAL，引入显式 v2 血缘与终态字段）：

- 仅增量增加：`session_meta`（根可随首轮懒写以保留空 WAL 清理语义；子写入完整 `SessionLineage`、只读配置快照引用与能力哈希，绝不存 API key）、`input_applied`、`subagent_spawned`、`subagent_report`，以及完善 `turn_end` 的终态与报告引用；
- 对存在截断风险的大载荷（工具参数、目标、报告）采用“内联或 `BlobStore` 引用 + SHA-256 校验”。

**跨双 WAL 的 5 步严格落盘序（无双文件原子写也能处处可恢复）**：

```text
P1 父 WAL: step_assistant + tool_dispatched(op_id, child_id, config_ref, mode) ── fdatasync
C1 子 WAL: 获取 .wal.lock + openExclusive + session_meta                        ── fdatasync
P2 父 WAL: subagent_spawned(op_id, child_id, child_meta_sha256) (+ 后台回执)  ── fdatasync
C2 子 WAL: 放开子执行闸门 -> turn_accepted -> 正常 executeTurn -> C3 turn_end  ── fdatasync
P3 父 WAL: 投递完成至父信箱 -> tool_committed(op_id, child_id, report_ref)       ── fdatasync
```

### 6.3 4 类崩溃/中断恢复闭环与 `/rewind` 协同

1. **子 WAL 创建前崩溃**（父有 `tool_dispatched`，无 `subagent_spawned` 且子文件缺失或仅有头）：执行闸门从未开启，确定性补齐 `not_started` 中断结果，由模型下一轮决定是否重试。
2. **子代理运行中途崩溃**：
   - 有未闭合写/命令调用 → 复用同款 `outcome_unknown` 并阻塞该子代理为 `needs_reconciliation`，同时在共享工作区施加**写围栏**防父会话并发踩踏未知状态文件；
   - 停在安全步边界 → 保留已完成前序步并标记重启中断，允许用户/父会话显式按 ID 续跑（不在重启后静默自动烧 token）。
3. **子已写完 `C3 turn_end`，父尚未写 `P3 tool_committed` 就崩溃**：重启 `replayVerified` 顺着 `child_id` 读出子 WAL 终态回执与 Digest 校验后的报告，自动幂等补写父 `tool_committed`——**零重复推理、零重复工具执行**。
4. **多子代理并发时按 `Esc`/`Ctrl+C`**：级联置位取消、`JobManager` `-pgid` 清杀、各自持久化终态（若某子代理先一步完成落盘则按“首个终态生效”保留成果）。
- **与 `/rewind` 协同（逻辑回退 vs 物理还原）**：
  - **纯逻辑历史回退（`restore_files=false`）**：只要父会话当前无活跃主轮次即可执行（允许更早分支上的后台子代理仍在运行）；递增 `branch_generation`，历史子 WAL 原样保留供只读查看，来自废弃分支的迟到回报与旧代际交互请求（`-32010 stale_branch_gen`）按代际直接拒收，物理副作用与 `outcome_unknown` 跨分支全局保留。
  - **物理文件快照还原（`restore_files=true` 或 `files_only=true`）**：严禁与活跃子代理或后台作业并发写盘竞争，只要会话树存在任何活跃工作（`hasActiveTreeWork()`：活跃作业、运行/等待中子代理、未完成派发轮次或活跃后代）即返回 `-32011`（`session_busy`）拒绝执行；worktree 隔离的子会话文件不随父回退直接回写，在独立集成步骤受父会话追踪。

---

## 七、TUI 交互与 4 个 PR 实施路线图

- **RPC 与 TUI（不让 `tui/*` 导入 `agent.zig`）**：`SessionManager` 聚合全树事件经单个 `SubscriptionHub` 统一编排全局 `seq` 推送前端；主时间线内默认渲染折叠子代理卡片，宽屏右侧边栏展示层级 `Agents` 树，`/agents` 打开选单可切入查看子代理完整对话并按 `Esc` 返回（仅切换视图，绝不调用父 `switchToWal`），多条子审批按 FIFO 队列弹出提示来源子代理与角色。
- **分阶段交付（均须通过 `zig build test-all -Doptimize=Debug`）**：
  1. **PR 1 (`refactor(agent): unify session ownership and interruption`)**：`SessionManager`、`SharedResources`（共享 `BlobStore`/`ConnPool`）、独立 `cwd` 贯通、运行时工具强校验、`CancelScope` + 统一 `turn_end`、FIFO `InferenceGate` + 传输超时/取消；
  2. **PR 2 (`feat(agent): add durable child sessions and delegation`)**：v2 WAL `session_meta`、128-bit `host_op_id`、5 步握手、`task`/`send_input`/`wait_agent`、前后台信箱去重、树级 `BudgetLedger`、`subagents/` 隔离、内置只读 `explore` 角色；
  3. **PR 3 (`feat(serve): route child interactions and recover session trees`)**：会话树 `replayVerified` 联合恢复、缺失父回执自动修复、工作区写围栏、复合审批路由、`session/children` 等 RPC，以及 **12 项 DST 故障注入测试**（覆盖全部 4 类崩溃点与 2 个死锁负控）；
  4. **PR 4 (`feat(tui): add agent definitions, isolation hooks and session tree`)**：`agents/*.md` 发现与校验、worktree 隔离准备/清理钩子、Agent 树/卡片/FIFO 审批队列、10 项 PTY E2E 测试，以及 Qwen-27B / Qwen-35B / 前沿模型对照基准。

---

## 八、架构决策记录（ADR-11 ~ ADR-20）

| ADR | 决策摘要 |
|---|---|
| **ADR-11** | 所有委派子代理均为带 `SessionLineage` 的一等 `agent.Session`，拥有私有状态机与 WAL |
| **ADR-12** | `SessionManager` 统一托管会话树、固定地址生命周期与共享资源（`SharedResources`） |
| **ADR-13** | 子代理权限与工具能力必须严格单调不大于父会话受信任策略（`ask ≤ auto ≤ full_access`） |
| **ADR-14** | 父派发意图与子执行结果各自独立持久化，通过 128-bit `host_op_id` 跨 WAL 幂等对账 |
| **ADR-15** | 所有跨会话协调采用拷贝拥有的信箱消息与带持久化谓词的可取消条件等待，禁止嵌套持有他方 `state_op_mutex` |
| **ADR-16** | 全局推理许可 `InferenceGate` 采用 FIFO 公平排队并严格限定包裹单次 HTTP 尝试（含 `net.zig` 取消唤醒） |
| **ADR-17** | 子 WAL 存放在 `<workspace>/subagents/`，不污染普通 `/resume`、`zbit -c` 与 `session/list` |
| **ADR-18** | 父 `/rewind` 区分逻辑回退（允许旧后台子代理存活、保留历史子 WAL 并以 `branch_generation` 围栏拒收废弃分支迟到回报）与物理文件还原（存在活跃树工作时返回 `-32011` 禁止并发写盘），并跨分支全局保留未决物理效应证据 |
| **ADR-19** | 共享工作区子代理默认只读；写入隔离优先使用受信任的独立 worktree 与显式变更追踪 |
| **ADR-20** | 严守既有 10 文件无环核心与 `check_arch.zig` 24 模块门禁，`tools.zig` 与 `tui/*` 不反向依赖 `agent.zig` |
