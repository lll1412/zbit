# zbit 阶段 2 跨平台 OS 沙箱与 MCP 客户端架构设计（ADR-21 ~ ADR-30）

> **基线**：`main @ f169af2`（`v0.4.0` / Zig `0.17.1` / 10 文件无环核心 & 24 模块 AST 架构门禁）。  
> **核心结论**：Track 1（跨平台 OS 沙箱）与 Track 2（MCP 客户端 Phase 2A）均 **GO（带前置条件）**，但采取**「共享基础先行 → 引擎双轨并行 → 集成与验收串行」**路线；严守既有 24 模块门禁，**不新增 `src/sandbox.zig` 或 `src/mcp.zig`**，并先修复现网 `main` 上已暴露的 7 项 P0 基础陷阱，再开放默认启用。

---

## 一、交付范围与并行集成策略

### 1.1 MVP 交付范围与显式延期边界

| 轨道 | MVP 必交范围 | 显式延期（不在本阶段交付） |
|---|---|---|
| **Track 1：跨平台 OS 沙箱** | Linux 原生 Landlock（经 `zbit --internal-sandbox` self-reexec，最低 ABI 3 含 `TRUNCATE`）；macOS `/usr/bin/sandbox-exec`（固定经审计 Seatbelt profile + `/private/tmp` 规范化 + 非 SIP 负控）；会话级 `cwd` 强制绑定；私有临时目录与工作区隔离缓存；`SandboxEnforcement = auto \| off \| strict`（`auto` 禁静默无沙箱降级）；不可变单次授权 `Grant`；进程组与取消清理修复；Linux + macOS 负控安全集成测试 | `bwrap`（依赖 user namespaces，容器环境下受 seccomp/策略制约）；通用敏感读白名单（如屏蔽 `~/.ssh` / `~/.aws` 需独立正向读白名单与 SDK 兼容工程）；网络与 IPC 命名空间隔离；依据 `.git` 自动放行 common gitdir；宣称对任意恶意代码或凭据机密性提供完整隔离 |
| **Track 2：MCP 客户端（Phase 2A）** | 仅限受信任绝对路径的用户级 `mcp.json` 注册表（默认 `mcp.enabled = false`）；`2025-11-25` stdio NDJSON 适配器（并预留 `2026-07-28` 真实适配器边界）；L0 静态冻结元工具 `mcp_search` / `mcp_call`；显式授权的冷发现（`refresh=true`）；9 元组有界本地清单缓存与实时 Schema 失配拒执行；每服务单在途串行进程池；`Backend.external` 稳定外部身份；`readOnlyHint` 零授权效力与按目标执行权限/钩子；128-bit `host_op_id`、强制 WAL（`--no-save` 拒绝）与 `outcome_unknown` 恢复；取消、`-pgid` 回收与崩溃退避 | 项目级 `.mcp.json` / `.zbit/mcp.json` 自动执行；`direct` 工具表暴露模式；Streamable HTTP 远程传输；`sampling`、`elicitation`、`roots`、`tasks` 扩展、MCP Apps（`ui://`）；通用异步 `ExternalHandle` 暂停/恢复；`2026-07-28` 协议具体实现（仅在 Phase 2A 锁定适配器接口边界） |

> **与子代理的隔离边界声明**：仅凭 Track 1 **不足以**宣称子代理已安全隔离——进程内文件工具、隐藏工具分发校验、共享资源及取消边界仍位于 shell 沙箱之外，必须叠加共享前置基础与 [docs/SUBAGENT_DESIGN.md](SUBAGENT_DESIGN.md) 中的单调权限与工作区隔离约束。

### 1.2 为何「引擎并行、基础与集成串行」

- **为何两个 worker 端到端并行是 NO-GO**：Track 1 与 Track 2 在权限分类、审批流、批量调度、WAL 屏障与 RPC 事件上重叠于同一批文件（`src/agent.zig`、`src/serve.zig`、`src/main.zig`、`src/store.zig` 及 TUI）。特别是 `src/agent.zig` 的权限分类、`ApprovedCall`、WAL 派发屏障与结果提交构成**单一原子事务**，**严禁按行号拆给两个 worker 并行修改**。
- **为何引擎层可干净并行**：底层引擎的文件所有权天然互斥——Sandbox 引擎独占 `src/tools.zig`（+ `test/sandbox_e2e.py`），MCP 引擎独占 `src/ext.zig`（+ `test/mcp_fake_server.py`）。
- **与现网 `feat/tui-workbench` 的语义冲突规避**：当前工作区分支 `feat/tui-workbench` 并非纯视觉改动，它已大幅调整 `src/tools.zig`（`EditSnapshotRef.written_sha256`、`replaceTracked`、`writeFileAtomicSync`）、`src/ext.zig`（配置 schema）、`src/agent.zig`（`planRestore`/`rewindScoped`/usage 统计）、`src/serve.zig` 与 TUI。若在其合入前独立改动文件工具的 `cwd` 路径语义，将引发严重的语义合并冲突。因此 **工作台分支先行合入 `main`**，所有阶段 2 工作一律在独立 worktree 中展开。

---

## 二、共享前置基础与已发现的真实代码陷阱（P0）

对 `main @ f169af2` 逐行审计表明，多处看似现成的扩展点实际存在缺口或确定性缺陷，且与 [docs/SUBAGENT_DESIGN.md](SUBAGENT_DESIGN.md) 中的 5 项主会话前置加固高度重合。以下 7 项必须在默认启用沙箱或 MCP 前由单一集成负责人一次性补齐：

### 2.1 `tools.zig` 字典序 `Registry.freeze()` 与 `tid >= builtin_count` 错配 Bug

- **现网缺陷**：`addExternal`（`src/tools.zig:155–159`）返回插入下标，随后 `freeze()`（`162–170`）按工具名**字典序重排**全部定义；而 `executeCall`（`773–784`）却用 `tid >= builtin_count`（`minimal ? 2 : 9`）判断是否走外部回调。加入 `mcp_call` 与 `mcp_search` 后，全量注册表排序为 `0:ask_user_question, 1:bash, 2:edit, 3:find, 4:grep, 5:job, 6:mcp_call, 7:mcp_search, 8:read, 9:todo, 10:write`——两者下标（`6`/`7`）均小于 `9`，**确定性落入非外部路径**。此外：`executeCall`（`762–771`）在检查冻结成员前即按名分派内置工具；`agent.zig:5633` 硬传 `null, null` 作为外部回调与上下文；`tools.zig:778` 丢弃 `ExternalHandle`；`783–784` 仅复制输出头部且无条件上报成功。
- **锁定方案**：在 `tools.zig` 为每个 `ToolDef` 引入显式 `Backend` 判别式（`.builtin` / `.external`）与稳定 `ExternalId`，使字典序排序永不改变执行身份；执行前强制校验工具属于当前冻结 `Registry` 成员；由 `agent.zig` 注入外部回调，Phase 2A 同步返回含错误态、截断标记与结果确定性分类的结构化结果。

### 2.2 `main.zig` 缺失 `HOME` 时 `.zbit` 回退导致信任提权

- **现网缺陷**：`src/main.zig:753–761` 在 `ZBIT_CONFIG_DIR` 与 `HOME` 均缺失/为空时回退返回相对路径 `".zbit"`，随后 `src/ext.zig:1711–1724` 将该路径按 `.global` 可信层加载。无 `HOME` 环境下，未受信任仓库里的 `.zbit/config.json` 可直接进入可信配置层（相对 `ZBIT_CONFIG_DIR` 同理）。
- **锁定方案**：可信全局配置根目录必须解析为已验证的绝对路径，校验属主与权限（拒绝他人可写与不安全符号链接）；缺失 `HOME` 或传入相对 `ZBIT_CONFIG_DIR` 时严禁回退到当前目录 `.zbit`，直接拒绝将其视为可信全局层。

### 2.3 `--sandbox` CLI 断链、`PermissionMode` 覆盖 `SandboxMode` 与审批 RPC 加固

- **现网缺陷**：
  1. `src/main.zig:112,362–365` 解析了 `--sandbox`，但 `851–861` 未将 `opts.sandbox` 传入 `ExtManager.load`；
  2. `src/ext.zig:798–800` 在修改 `permission_mode` 时静默改写 `config.sandbox`；
  3. `src/tools.zig` 未消费沙箱配置；`src/agent.zig:4809–4812,4881–4889` 将审批结果坍缩为 `allowed: bool`；`ApprovedCall`（`agent.zig:5637–5645`）与 `ToolCall`（`tools.zig:78–82`）均无执行授权载体；
  4. 审批 RPC 存在多处服务端校验缺失：`serve.zig:2324` 待审参数哈希全零、`1097–1106` 重连快照省略有效参数/范围/提权原因、`407–436` 可处理不在待审表中的审批 ID、`1476–1485` 在 hub 已决时仍把新决定透传进会话、`agent.zig:2510–2519` 允许在等待线程消费前覆盖待决决定、`tui/input.zig:547–584` 对提权隐藏会话级放行但服务端 RPC 仍接受 `allow_session`。
- **锁定方案**：CLI 对 `--sandbox` 使用显式可选覆盖（或 `sandbox_explicit`）防止默认值覆盖全局可信配置；彻底解耦 `PermissionMode` 与 `SandboxMode`；服务端强制单次赋值、待审 ID 校验、真实参数摘要与提权范围校验（提权请求在服务端拒绝 `allow_session`）。

### 2.4 会话级 `cwd` 贯通底层工具与路径规范化加固

- **现网缺陷**：`src/main.zig:1012,2324` 与 `src/agent.zig:4769,4783` 按 `self.ext.cwd` 做权限判定，但实际文件与命令执行仍依赖进程全局 `cwd`——包括 `tools.zig` 的审批预览（`715`）、`read`（`876`）、原子替换（`913–931`）、`write` 存在性检查（`1124`）、`find`（`1206`）、`grep`（`1290`）、`bash` 启动未设 `.cwd`（`1462–1468`），以及 `agent.zig` 的路径分类器（`4497–4522`）、`@file` 展开（`5154–5171`）与 restore（`6879–6897`）。执行 `zbit -C /other/worktree` 时，授权根与物理执行目录脱节。此外 `resolveCanonicalDirAlloc`（`main.zig:2145–2152`）规范化失败时回退原路径，`agent.zig:4513–4522` 找不到存在祖先时回退放行。
- **锁定方案**：引入会话私有的工作区目录句柄与规范身份；子进程统一设 `.cwd = .{ .dir = workspace_dir }`；所有相对路径内置操作通过同一目录句柄解析并在使用期重验；保持进程全局 `cwd` 不可变；审批预览、`@file`、工作区枚举、restore 与重放执行统一策略；规范化或边界判定失败一律拒绝。

### 2.5 `CancelScope` 与 `JobManager` 生命周期及进程组清理修复

- **现网缺陷**：
  1. **Spawn 后分配失败泄漏子进程**：`tools.zig:1462` 启动子进程后在 `1476–1490` 存在多处可失败分配，清理 `errdefer` 直到 `1507` 才生效；
  2. **首领已回收但后代持有管道导致死等**：`tools.zig:1348` 仅在首领运行或未回收时清杀进程组，`reapChildTask`（`1398–1399`）将首领置为 `reaped=true, running=false`，而 `isCompleteUnlocked`（`228–230`）要求双输出管道 EOF。若子孙进程持有管道，超时路径将跳过进程组清杀并在 `joinJobOnce` 永久挂起；长期保留裸数字 PGID 亦存在 PID 复用误杀风险；
  3. **取消断链与发布竞态**：`Scheduler.interruptSlot`（`453`）为空实现；`executeBash` 后台模式在超时循环前返回（`1525–1529`）；`job(wait)` 无界阻塞（`1680–1685`）；`agent.zig:2336–2349` 中断/关闭未形成完整子进程取消协议且 `5934` 在轮首误清中断标志；`tools.zig:1523` 发布任务未持 `state_mutex`，且后续错误路径与前置 `errdefer` 存在双重释放已发布任务的风险。
- **锁定方案**：在 `spawn` 前预分配账本或在 `spawn` 成功即建立清理所有权；引入代际 `CancelScope`、显式所有权转移、有界关闭与单一不可取消回收器；遵循 Zig `Io/Threaded.zig:15770–15789,15893–15907` 约束，在 `child.wait()` 前将管道描述符转移给对应读/写任务，关键清理区采用 `Io.swapCancelProtection(.blocked)`（`Io.zig:1445–1472`）。

### 2.6 128-bit `host_op_id` 与 WAL 载荷完整性

- **现网缺陷**：`store.zig:537–560,599–618,735–753` 与 `agent.zig:672–717,5781–5789` 按 `(branch_generation, call_id)` 匹配待决操作与执行结果，而模型可跨轮或同批复用 `call_id`。同时 `agent.zig:5028–5031` 将序列化后的 `tool_calls_json` 硬截断在 8,192 字节，重放时（`6330–6333`）直接拼入模型请求，大型 MCP 参数会产生残缺非法 JSON。
- **锁定方案**：派发前由宿主生成 128-bit `host_op_id`，用于派发、审批绑定、完成提交、重放与对账（保留模型 `call_id` 仅作协议历史，兼容读取 v1 WAL）；对工具调用 JSON 在明确上限内完整持久化或经 `BlobStore` 引用安全重建。

### 2.7 歧义传输失败与 `outcome_unknown` 实时阻断

- **现网缺陷**：`tools.zig:752–759` 将所有执行错误转为普通 `ToolResult.is_error=true`，`agent.zig:5789–5795` 直接提交；对已发出请求的外部调用而言，超时、断连或进程崩溃不能证明服务端未产生副作用。
- **锁定方案**：为执行结果建立显式结果分类（调用前拒绝 / 发送前已知未启动 `not_started` / 有效成功或有效 MCP `isError=true` / 发送后超时、崩溃或取消产生的 `outcome_unknown`）。一旦出现 `outcome_unknown`，立即扩展 `agent.zig:659–668` 阻断机制，冻结当前实时会话并中止同批剩余调用，直至显式对账，**绝不自动重试**。

---

## 三、Track 1：跨平台 OS 沙箱（Linux Landlock + macOS Seatbelt）

### 3.1 子进程边界与 Zig 0.17.1 启动架构

`src/tools.zig:1462–1469` 统一通过 `std.process.spawn` 启动 `/bin/sh -c <command>` 并设置 `.pgid = 0`；`job` 仅管理由 `bash` 派生的任务，无独立 spawn 路径。因此，在 `executeBash` 建立单一受控启动边界即可同时覆盖前台与后台 shell（不自动覆盖 MCP 服务器、进程内文件工具或 `main.zig:3314` 的 updater）。

经核查已安装的 Zig `0.17.1` 标准库源码（`process.zig:383–459`、`Io/Threaded.zig:15366–15554,15976–16024,17417–17677`、`process.zig:321–326`）：
- `std.process.SpawnOptions` **无 pre-exec 回调**，没有在子进程 `execve` 前插入 Landlock 系统调用的公开挂钩；
- `zbit` 为多线程进程，Zig 自身在 `Io/Threaded.zig:15433–15441` 明确警示多线程 `fork` 后的分配器死锁风险，且 `process.zig:321–326` 禁止在 fork 子进程调用 `std.process.replace`。**MVP 明确拒绝自维护第二套多线程 post-fork raw-syscall 启动器**。

采用**平台原生包装启动架构**：

```text
agent.Session
  └── 不可变、已批准的 LaunchPolicy（含单次 Grant）
       └── tools.executeBash
            └── std.process.spawn (.pgid = 0, .cwd = .{ .dir = workspace_dir })
                 ├── Linux: zbit --internal-sandbox ...  (.exe = .{ .file = self_exe_fd })
                 │     ├── 校验策略与描述符（拒绝越权/畸形/多余 fd）
                 │     ├── prctl(PR_SET_NO_NEW_PRIVS) + 安装 Landlock ruleset
                 │     ├── 关闭策略描述符（CLOEXEC 状态通道回报建沙箱错误）
                 │     └── execve("/bin/sh", ["-c", cmd], filtered_env)  ← 保留 PID 与 pgid
                 │
                 └── macOS: /usr/bin/sandbox-exec -f <fixed_audited_profile> -D ...
                       └── /bin/sh -c <cmd>
```

**Linux Self-Reexec Launcher 关键硬约束**：
1. `src/main.zig:256–269` 在常规 CLI 解析、trace 初始化、配置加载与会话启动**之前**拦截 `--internal-sandbox` 精确入口；
2. 通过受信任的可执行文件句柄（`.exe = .{ .file = ... }`，利用 `std.process.openExecutable`）拉起自身，**绝不经 `PATH` 查找 `zbit`**；
3. 保持初始 spawn `.pgid = 0`，安装不可逆 Landlock 规则后直接 `execve` `/bin/sh -c` 替换自身进程映像，确保 `JobManager` 持有的 PID 与 `-pgid` 进程组完整延续，同时避免把不可逆沙箱污染到长驻 `zbit` 工作线程；
4. 使用带 `CLOEXEC` 的独立 setup 错误回报通道：若 `execve` 成功通道自动关闭；若建沙箱失败则写回结构化错误，确保能严格区分“沙箱启动失败”与“shell 命令恰好以相同退出码退出”；
5. 进入 shell 前关闭所有策略描述符，拒绝非法路径、内嵌 NUL、畸形策略及非预期继承描述符；launcher 严禁接受任何超出外层批准策略的扩权指令；
6. **测试陷阱**：在 `tools.zig` 单元测试中自重执行会启动 Zig 测试二进制而非 `zbit`，完整 launcher 测试必须针对构建产出的 `zbit` 可执行文件在集成测试中执行。

### 3.2 Linux Landlock 系统调用与最低 ABI 3 基线

Zig `0.17.1` 已内置架构相关的 `std.os.linux.SYS` 枚举（`os/linux/syscalls.zig` 已核实 `X64` 与 `Arm64` 均为 `444/445/446`），但无高层 Landlock 封装。全部 Linux 实现须以 `comptime builtin.os.tag == .linux` 隔离：

| 操作 | Zig 0.17.1 原语 | 关键约束 |
|---|---|---|
| 探测 ABI / 创建 ruleset | `std.os.linux.syscall3(.landlock_create_ruleset, ...)` | 统一使用符号标签，**禁止硬编码系统调用号** |
| 添加路径规则 | `std.os.linux.syscall4(.landlock_add_rule, ...)` | 规则类型 `LANDLOCK_RULE_PATH_BENEATH = 1` |
| 锁定当前线程 | `std.os.linux.syscall2(.landlock_restrict_self, ...)` | 调用前必须先 `prctl(PR.SET_NO_NEW_PRIVS, 1, 0, 0, 0)`（值为 `38`） |
| 打开策略锚点与错误解码 | `std.os.linux.openat` + `std.os.linux.errno` | 以目录/文件句柄锚定路径，缓解路径别名漂移 |
| ABI 结构体布局 | `landlock_path_beneath_attr`（`__u64 allowed_access` + `__s32 parent_fd`） | **严格 12 字节**（参考 bundled `linux/landlock.h:225–241`），**编译期断言大小与字段偏移**，严禁引入尾部填充 |

**最低可用 ABI 锁定为 ABI 3**：
- ABI 1 仅提供基础写控制，无法阻止跨目录重命名与文件截断；
- ABI 2 引入 `REFER`（跨目录 `rename`/`link` 控制）；
- **ABI 3 引入 `TRUNCATE`**（阻止对已有文件执行未授权截断），是“文件内容与目录项写边界”的最低充要条件；
- ABI 5+（ioctl 等）按实探版本动态协商掩码：将当前内核支持的写/创建/删除/截断/跨目录引用位全部纳入 `handled_access_fs`，再按每个批准锚点仅授予必要子集。

> 实测备忘：本机开发机（Linux `7.0.0-43-generic` x86_64）只读探测返回 **ABI 8**，但 GitHub Actions 或用户宿主机内核/LSM 配置可能不同，必须运行时真实探测并按 `SandboxEnforcement` 执行降级或拒绝。

### 3.3 macOS `/usr/bin/sandbox-exec`（Seatbelt）契约

- 通过标准 `std.process.spawn` 启动 `/usr/bin/sandbox-exec`，使用**固定经审计的 Seatbelt profile 文件/常量 + 参数化传入路径**，严禁将仓库路径、工作区名等字符串直接插值拼装进 Seatbelt 源码（防引号、括号与转义注入）。
- **路径规范化**：显式处理 macOS 符号链接映射——`/tmp` → `/private/tmp`、`/var` → `/private/var`，精准放行会话私有临时目录（含逐用户 `/var/folders/...` 子目录时仅放行私有子目录，绝不放行整棵 `/var/folders`），`/dev/null` 单独按精确设备路径放行。
- **嵌套失败与非 SIP 负控**：
  - `sandbox-exec` 已被苹果标记弃用，在嵌套沙箱环境中可能直接返回 `Operation not permitted`，必须由外层准确捕获并按 `SandboxEnforcement` 处理，不可静默忽略；
  - **非 SIP 负控铁律**：macOS SIP 本身禁止写入受保护系统目录，若测试试图写系统目录来断言“沙箱生效”，即使沙箱彻底失效也会假绿。macOS 安全集成测试**必须以“普通可写的兄弟测试目录”作为负控目标**，真实证明 Seatbelt 拦截了本可写入的路径。

### 3.4 私有临时目录、隔离缓存与 Git Worktree 策略

| 资源 | 禁止做法 | 锁定策略 |
|---|---|---|
| **临时目录** | 默认放行整个 `/tmp` 或 `/var/folders` | 宿主创建收紧权限（`0700`）的私有临时目录并向子进程注入 `TMPDIR`、`TMP`、`TEMP`；普通编译器临时文件自然工作，显式写 `/tmp/output` 按工作区外写入走提权审批 |
| **工具链缓存** | 盲目放行宿主全局缓存或假设 `~/.zig-cache` | 宿主在受信任缓存根下为工作区创建独立隔离缓存，显式注入 `ZIG_LOCAL_CACHE_DIR`、`ZIG_GLOBAL_CACHE_DIR`、`XDG_CACHE_HOME`（兼顾 `.zig-cache` 与语言包缓存），防止单次命令污染跨工作区可信构建缓存 |
| **Git Worktree** | 依据仓库可控的 `.git` 文件自动放行整个 common gitdir | `ext.zig:2690–2718` 的 `.git` 解析**仅用于项目根发现，绝不自动授予写权限**（防恶意仓库通过伪造 `.git` 扩大可写根或破坏子代理 worktree 隔离）；只读巡检优先设置 `GIT_OPTIONAL_LOCKS=0`；写 worktree 私有管理目录与写共享 refs/objects/hooks 须分别作为显式受信任能力审批 |

### 3.5 正交策略模型、`SandboxEnforcement` 与不可变单次授权（Grants）

将审批策略、文件系统范围与 OS 强制可用性解耦为四个正交概念（保留 `src/ext.zig:34–35` 既有枚举语义，符合 ADR-1）：

- `PermissionMode`（`ask | auto | full_access`）：控制交互审批行为；
- `SandboxMode`（`read_only | workspace_write | full`）：控制最大允许文件系统范围；
- **`SandboxEnforcement = enum { auto, off, strict }`**（新增）：控制 OS 沙箱不可用时的强制语义；
- **`LaunchPolicy` / `ExecutionGrant`**（新增）：每次调用的不可变执行快照。

**OS 沙箱不可用/失败时的强制契约（严禁静默无沙箱降级）**：

| 运行条件 | `SandboxEnforcement.auto` | `SandboxEnforcement.strict` |
|---|---|---|
| 已验证受支持后端（Linux ABI ≥ 3 / macOS Seatbelt 可用） | 强制沙箱执行 | 强制沙箱执行 |
| Linux ABI < 3 / Landlock 未启用 / 容器拦截 / macOS launcher 缺失或被拒 | **请求显式无沙箱审批或直接拒绝（绝不静默降级为无限制执行）** | 一律拒绝 |
| 策略构造异常（路径/参数/描述符非法） | 一律拒绝 | 一律拒绝 |
| 要求强制隔离的只读或子代理会话 | 一律拒绝 | 一律拒绝 |

> `SandboxEnforcement.off` 仅允许来自可信配置层，且依然受 `PermissionMode`、全局 `deny` 与子会话不可变天花板约束；尤其在 `PermissionMode.auto` + `SandboxEnforcement.auto` 下，后端不可用**绝不可**把自动模式暗中退化为无沙箱直跑。

**权限决策与“允许一次（Allow once）”闭环**：
- `classifyBashEscalation`（`agent.zig:4548–4607`）仅作为审批 UX 的启发式分类提示，不能替代内核物理边界；同时须区分「工作区内破坏性命令」与「需要工作区外写能力」两类决策。
- 严格执行流：
  `解析参数 → 执行 pre_tool 钩子 → 重验最终参数与能力集 → 构建不可变 LaunchPolicy → 审批精确策略与有效命令 → fsync(tool_dispatched) → 按批准策略启动 → 落盘结果`。
- 对 `cp ... /tmp/output` 等明确目标可提供精确描述的附加可写位置；对 `npm install -g` 等无法可靠收窄边界的命令，仅在策略允许时提供明确标注为「无沙箱单次调用」的审批项。
- **单次授权 `Grant` 绑定 6 要素**：`(host_op_id, session & branch_generation, effective_args_digest, workspace_id, exact_additional_capabilities, policy_generation)`。
- **三条铁律**：① **绝不临时修改 `self.ext.config.sandbox`** 实现单次放行（防并发工具与后台任务竞态泄漏）；② 后台任务整个生命周期沿用其启动时批准的策略；③ **被沙箱拒绝后绝不自动重跑命令**（首次失败前可能已产生部分副作用）。

### 3.6 MVP 显式安全保证与边界

> **MVP 承诺口径**：在已记录的操作系统限制范围内，将 shell 子进程的文件内容与目录项写变更约束在已批准路径内。

明确不在 MVP 承诺内、且必须在文档与测试中如实标注的边界：
1. **读边界**：写隔离 profile 默认允许常规读取，不能防止命令读取 `~/.ssh`、`~/.aws` 等凭据；真正敏感读屏蔽需独立的正向读白名单（Landlock 为白名单模型，不能在 `/` 放行读后再加排除项）。
2. **环境与句柄**：子进程不得继承 `OPENAI_API_KEY`、`ZBIT_API_KEY` 等宿主凭据或多余可写文件描述符，启动前须构造过滤环境并关闭无关 fd。
3. **内核元数据限制**：Landlock 不约束 `chmod`/`chown`/xattr/时间戳等部分元数据操作及进程启动前已打开的文件描述符。
4. **网络与 IPC**：写隔离不阻止数据外传或本机服务访问，网络/IPC 隔离列为后续独立能力。

---

## 四、Track 2：MCP 客户端（Phase 2A）

### 4.1 严守 24 模块无环 DAG 布局

`check_arch.zig`（10 顶层模块 + 14 `tui/*.zig` 子模块）完全承载 Phase 2A，**不新增 `src/mcp.zig`，不放宽任何架构门禁**：

| 职责 | 归属模块 | 关键约束 |
|---|---|---|
| MCP 配置加载与来源溯源、服务校验与信任记录、协议版本适配器、服务进程池与 stdio 传输、清单缓存与 Schema 校验 | `src/ext.zig` | 不引入对 `tools.zig`/`store.zig`/`serve.zig` 的依赖；进程监管在 `ext.zig` 私有实现或通过 `agent.zig` 注入窄进程控制接口，**严禁把进程监管放入 `mem.zig`** |
| 通用工具注册表、`Backend.external` 判别式与稳定外部 ID、通用调度器、Phase 2A 同步外部回调契约 | `src/tools.zig` | 保持对 MCP 协议零感知；回调返回含错误态、截断标记与确定性枚举的结果 |
| 按解析后目标执行权限分类、目标级钩子、WAL 事务与对账、提供外部回调完成 MCP 结果到 `ToolResult` 转换 | `src/agent.zig`（+ `src/store.zig`） | **严禁照抄 `ask_user_question`（`agent.zig:5691–5696`）在权限与 WAL 屏障前直接执行的快捷路径**；必须处于 `5753–5758` 屏障之后并保持槽位顺序 |
| 审批/配置/重载 RPC 与事件透传 | `src/serve.zig` | 暴露解析后的 MCP 目标与审批预览 |
| 可信配置根目录与环境装配、诊断入口 | `src/main.zig` | 保持 `--version`/`--help`/`doctor` 零 MCP 发现开销 |
| 目标展示、审批预览与重载反馈 | `src/tui.zig` / `src/tui/*` | 仍禁止导入 `agent`/`ext`/`tools`/`store`/`net`/`llm` |

### 4.2 信任模型（零未受信任仓库 RCE）

- **默认关闭**：保持 `mcp.enabled = false`（`src/ext.zig:424,438`）。
- **仅限用户级绝对路径配置**：仅接受经验证的绝对路径用户级 `mcp.json`（修复 § 2.2 缺失 `HOME` 回退漏洞后）；校验文件与父目录属主，拒绝他人可写权限与不安全符号链接解析。
- **绝不自动加载项目级 MCP**：禁止自动加载项目 `.mcp.json` 或 `.zbit/mcp.json`；保留既有项目锁定字段（`ext.zig:336–345,715–719,2439–2448` 及 `3287–3347` 负控测试）。
- **独立授权与重验**：MCP 服务的启用与启动授权独立于 `PermissionMode.full_access`；每次 `/reload` 与 `--resume` 必须重新验证注册定义。
- **未来项目级注册预留规则**：若后续引入项目级定义，须逐服务绑定包含「规范项目身份、server_id、已解析可执行身份、有序 argv、工作目录、环境引用、解释器/包身份、权限与沙箱策略、协议配置」的完整摘要；配置任何变化即失效，**缓存清单命中永不赋予执行权**。

### 4.3 环境隔离与跨层凭据卫生

- **Zig `PATH` 解析陷阱**：Zig `process.zig:389–392`（经 `Io/Threaded.zig:15459–15460,15979–15980` 确认）在解析未限定路径的可执行文件名时搜索**父进程 `PATH`**，而非 `SpawnOptions.environ_map` 中的 `PATH`。因此必须：
  1. 独立解析并授权可执行文件路径；
  2. 使用**绝对路径或已验证的可执行句柄**启动（MVP 禁止隐式经 shell 启动或包管理器自动下载执行）；
  3. 构造全新 `std.process.Environ.Map`（`process/Environ.zig:100,163,257`），仅填入明确必需的环境变量；
  4. 仅在启动前即时解析受批准的命名凭据引用，**默认剥离**：`OPENAI_API_KEY`、`ZBIT_API_KEY`、其他 Provider/云凭据变量、SSH agent 与开发会话 socket、动态链接器注入变量（`LD_*`/`DYLD_*`）及仓库可控语言运行时启动项（`NODE_OPTIONS`/`PYTHONSTARTUP` 等）。
- **跨层脱敏前移**：禁止在模型可见参数或配置描述中放明文密钥；在数据进入 `agent.zig` 审批预览（`4723,4735–4737`）、trace（`4123–4152`）、WAL 写入（`5023–5055`）、历史 L1（`5562–5583`）、RPC 事件（`serve.zig:2389–2397`）与磁盘缓存**之前**，统一经 `ext.zig:1401–1418` 脱敏工具清洗。
- **不可信输出清洗**：MCP 工具结果、描述、Schema 与 stderr 全部视为不可信外部数据，必须过滤或转义终端控制序列，防止劫持 TUI 呈现。

### 4.4 `2025-11-25` Stdio NDJSON 协议与 `2026-07-28` 适配器边界

**`2025-11-25` 传输与生命周期**：
- 官方 stdio 传输采用 **UTF-8、换行分隔的 JSON-RPC（NDJSON）**，**不存在 LSP 风格的 `Content-Length:` 帧头**；`stdout` 仅允许协议帧，`stderr` 用于日志。
- 状态机：
  `Dormant → (授权启动) Starting → initialize → (校验协商版本与 tools 能力) → notifications/initialized → tools/list (含分页) → Ready → tools/call → Ready / Failed / Stopping`。
- 协议合规要求：仅声明客户端实际实现的能力；拒绝不支持的协商版本及未声明 `tools` 能力的服务端；支持分页 `tools/list`；处理 `notifications/tools/list_changed` 与入站 `ping`；对不支持的服务端入站请求返回标准 JSON-RPC 错误；Phase 2A 保持 `sampling`、`elicitation`、`roots`、`tasks` 关闭。
- **异常服务端快速失败策略**：非 JSON stdout、`Content-Length:` 帧头、超长或未终止帧、非法 UTF-8、畸形信封、未知响应 ID（需考虑已记录的取消请求）、循环分页 cursor、超限 Schema 或通知洪泛一律判协议失败并终止传输；**严禁在受污染的 stdout 中尝试向后扫描寻找下一个 JSON 对象**。

**`2026-07-28` 真实适配器边界**：
`2026-07-28` 规范移除了传统 `initialize/initialized` 握手，改为 `server/discover`、逐请求携带协议版本元数据与清单缓存指令（`cacheScope`/`ttlMs`）。因此 `ext.zig` 必须围绕以下 6 个协议切点定义版本适配器接口，底层共享 stdio 传输，**严禁仅通过修改 `protocolVersion` 字符串应付未来升级**：
1. 引导与发现（`initialize` vs `server/discover`）；
2. 能力模型表示；
3. 逐请求版本/上下文元数据；
4. 清单缓存指令解析；
5. 通知处理（如 `tools/list_changed`）；
6. 错误分类映射。

### 4.5 帧限额、进程池并发、内存归属与取消/重启契约

**初始本地防护限额**（非 MCP 协议规定，后续按基准微调）：

| 资源项 | 初始上限 | 说明 |
|---|---:|---|
| 单条 JSON-RPC 帧 | `1 MiB` | `ext.zig` 内独立有界线性 NDJSON 读取器（参考 `serve.zig:2166–2250`） |
| 单服务总清单大小 | `4 MiB` | 超限直接拒收清单 |
| `tools/list` 分页数 | `64` 页 | 同时检测重复 cursor 防死循环 |
| 单服务工具数 | `512` 个 | 拒绝重复工具名 |
| JSON 嵌套深度 | `64` 层 | 防止递归栈溢出 |
| 模型可见 `mcp_search` 结果 | `8–16 KiB` | 有界截断 |
| `stderr` 诊断留存 | 复用 `BoundedOutput`（32 KiB 头 + 32 KiB 尾） | 仅用于诊断；**绝不用头尾截断预览去解析 JSON-RPC 帧** |
| 同时存活服务数 | `4–8` 个 | 超出按策略拒绝或 LRU 回收空闲服务 |
| 单服务在途请求数 | `1` 个 | Phase 2A 单服串行，但仍保留独立持续 stdout 读线程处理通知与 `ping` |

**并发结构与 L0–L4 内存归属**：
- 每个存活服务独占：1 个子进程组、1 个串行请求写通道、1 个持续 stdout 读协程、1 个持续 stderr 排空协程、1 个回收器、1 个代际号、1 条在途请求记录、1 个绝对截止时间（使用 `std.Io.Group.concurrent`）。
- 内存层级：
  - **L0**：服务注册定义、进程池状态、不可变清单快照、进程所有权；
  - **L1**：有界搜索结果、脱敏工具输出、宿主生成的 `<mcp_delta>` 注记；
  - **L2**：单步请求组装与校验后的有效参数（**严禁在持久 L0 进程池中保存指向 L2 turn arena 的指针**，因 `agent.zig:6020` 每步重置该 arena）；
  - **L3**：异步请求拥有的数据与有界诊断；
  - **L4**：固定大小帧读缓冲与流式暂存。

**取消、退避与会话生命周期拆解**：
- **在途 `tools/call` 取消序列**：① 标记该代际请求已取消 → ② 传输允许时发送 `notifications/cancelled`（**严禁对 `initialize` 发送普通取消通知**）→ ③ 丢弃迟到响应 → ④ 必要时关闭 stdin 启动有界关闭 → ⑤ 升级至 `SIGTERM` → `SIGKILL` `-pgid` → ⑥ 回收进程并关闭全部描述符 → ⑦ 落盘准确终态（若已发出则保留 `outcome_unknown`）。**发送后超时的 `tools/call` 严禁自动重试**。
- **崩溃重启**：采用带抖动的有界指数退避 + 连续失败冷却期；新进程必须递增代际号、完成握手并重新校验清单；仅允许对安全发现操作重试，失败或歧义工具调用必须发起新的显式授权操作。
- **生命周期拆解点**：鉴于 `JobManager.clearSessionTracking`（`tools.zig:256–272`）不销毁运行中任务，MCP 池必须在会话替换、`/resume`、`/new`、服务移除、凭据或策略变更、客户端断开与进程退出时显式拆解或失效对应服务；且取消信号必须能**直接穿透**阻塞中的服务调用，不能把 `.close` 排在同步工具等待之后。

### 4.6 懒发现悖论消解、KV 前缀稳定与冷启动保护

**消解懒发现悖论（保持双元工具极简面）**：若缓存为空，`mcp_search` 不可能在不启动服务的情况下列出未知工具，因此必须显式区分本地缓存检索与外部发现操作：

| 模型调用 | 实际行为 | 效应与权限 |
|---|---|---|
| `mcp_search(query)` | 仅检索本地已批准的缓存清单索引；首次无缓存时返回已配置服务 ID 与 `discovery_required` 状态 | 内部只读，不拉起外部进程，无需 WAL 屏障 |
| `mcp_search(server_id, refresh=true)` | 受授权的外部发现操作（按需拉起服务、完成握手与分页 `tools/list`、刷新缓存） | 外部操作，需显式权限与持久化审计 |
| `mcp_call(server_id, tool, arguments)` | 受授权外部调用，发包前强制校验实时能力与 Schema | `.danger`、强制独占与 WAL 屏障 |

> 为此须废弃仅凭工具名判断的 `isPureReadOnlyBuiltin(name)`（`src/agent.zig:4429–4434`），升级为**逐调用解析效应（resolved per-call effects）**。

**冷启动快路径与字节级 L0 稳定**：
- `bench/BASELINE_REPORT.md` 实测的 **1.15 ms** 是 ReleaseFast `zbit --version`（15 次 p50）CLI 基线，不应与运行时 MCP 冷启动混为一谈，但必须守住快路径零退化：
  - `--version` / `--help` 零 MCP 配置与清单 I/O；`doctor` 零发现/零启服；
  - `mcp.enabled = false` 或已配置但未使用时零进程启动、零 JSON 清单解析、零全量二进制哈希；
  - `--tools minimal` 默认不注册 MCP。
- **单次冻结与 `<mcp_delta>`**：静态描述的 `mcp_search` 与 `mcp_call` 在 `agent.zig:3777–3778` `Registry.freeze()` 前一次性注册，绝不把动态服务信息写入 L0（由 `verifyL0PrefixLock` 校验）。服务增删或 `/reload` 沿用现有技能热重载通路（`ext.zig:1918+`、`agent.zig:2187–2194`、`serve.zig:1824–1836`），即时失效被删服务并向 L1 尾部追加宿主生成、已转义的 `<mcp_delta>`，保证既有前缀**字节级完全一致**（注：服务端 KV 实际命中率与驱逐策略仍由模型服务端控制）。

### 4.7 完整缓存键、`readOnlyHint` 零授权效力与 WAL 事务序

**9 元组清单缓存键**（补齐原设计中缺失的凭据范围、二进制替换与授权代际区分，对齐 `docs/DESIGN.md:477`）：

```text
(
  cache_format_version,
  server_id,
  canonical_executable_identity,
  ordered_argv_digest,
  working_directory_scope,
  environment_reference_digest,
  authentication_scope_identity,   // 受信任凭据 ID 或键控不可逆指纹，绝不存明文/弱哈希
  protocol_adapter_version,
  authorization_generation
)
```

每条缓存记录携带抓取时间、过期时间、服务端版本、规范化 Schema 哈希、分页完整性标记与授权范围，存于受限权限用户缓存目录（有界读取 + 原子替换；损坏或过期降级为缓存未命中）。**缓存永远仅作发现提示，绝不赋予启动或调用权限。**

**实时 Schema 失配拒执行**：
1. 拒绝当前待发 `mcp_call`（绝不按变更后的 Schema 静默重新解释已批准参数）；
2. 替换或失效本地缓存；
3. 在下一安全边界追加有界 `<mcp_delta>`；
4. 要求模型基于新 Schema 重新发起调用。  
Phase 2A 同时以有文档说明的**有界 JSON Schema 子集**取代 `agent.zig:283–305` 的“仅校验为 JSON 对象”，在审批前（有缓存 Schema 时）与发送 `tools/call` 前（针对实时已验证 Manifest）校验参数（含缺省参数规范化为 `{}`）：
- **支持类型与关键字**：`object`、`array` 与基础类型（`string`、`number`、`integer`、`boolean`、`null`）；结构关键字 `required`、`properties`、`items` 及受支持的 `additionalProperties`（`bool` 或子 Schema 对象）；标量/数组/对象/字面量约束 `minimum`、`maximum`、`exclusiveMinimum`（数值或 Draft-04 布尔配对 `minimum`）、`exclusiveMaximum`（数值或 Draft-04 布尔配对 `maximum`）、`multipleOf`、`minLength`、`maxLength`（按 UTF-8 码位计数）、`minItems`、`maxItems`、`uniqueItems`、`minProperties`、`maxProperties`、`enum`、`const`、`nullable`；以及安全字符串注解/元数据 `format`、`$id`（连同 `title`/`description`/`$comment`/`$schema`/`default`/`examples`/`readOnly`/`writeOnly`/`deprecated`）。
- **显式边界与 Fail-Closed**：强制执行嵌套深度（`max_depth = 16`）与校验工作量上限（`max_nodes = 4096`，覆盖 `enum`/`const` 遍历及 `uniqueItems` 成对比较）；禁用外部/动态引用（拒绝 `$ref`、`$dynamicRef`、`$recursiveRef`），对未支持的安全相关组合/模式/条件关键字（如 `oneOf`/`anyOf`/`allOf`/`not`、`if`/`then`/`else`、`pattern`/`patternProperties`、`dependentSchemas`/`dependentRequired`、`unevaluatedProperties`/`unevaluatedItems`、`prefixItems`/`contains`、`$defs`/`definitions` 及任何未知关键字）与畸形 Schema 一律 fail-closed 拒绝，绝不静默忽略或透传至 MCP 服务端。

**`readOnlyHint` 零授权效力与目标级策略**：
- 即使服务位于用户可信注册表，**也彻底忽略 MCP `readOnlyHint` 等注解用于权限放宽、跳过 WAL 或允许并发/投机**。`mcp_call` 恒定为：`.danger`、强制独占、禁止投机、禁止自动重试、强制 WAL 前置屏障、在未决 `outcome_unknown` 期间阻断。
- **目标级校验与钩子**：先验证外层 `mcp_call` 参数 → 解析出真实 `server_id` 与目标 `tool` → 针对**具体目标**执行全局 `deny` 与 `pre_tool` 钩子（补齐 `ext.zig:1835–1867` 仅按外层工具名匹配的盲区）→ 钩子若改写参数则重验最终目标、Schema 与权限。

**强制 WAL 规则（`--no-save` 拒绝）与精确事务时序**：
- 现网 `agent.zig:4423–4427` 在 `self.wal == null` 时静默跳过落盘（见无头 `--no-save` `main.zig:1035–1051,1087` 及无 WAL 初始 daemon RPC `main.zig:2276–2304`、`serve.zig:1423–1432`）。
- **硬规则：无健康激活 WAL 时一律拒绝有副作用的 MCP 调用**——daemon RPC 在接纳此类操作前必须先建立持久化会话；`--no-save` 返回明确策略拒绝。
- **单次外部调用事务时序**（复用 `store.zig:275–318` Group-Commit 与失败毒化机制）：

```text
校验目标、最终参数、目标级权限/钩子与 Schema
    ↓
分配 128-bit host_op_id（每个已批准有副作用操作槽位唯一，模型 call_id 仅保留用于对话历史；向下兼容回放无 host_op_id 的老 v1 / 适用 v2 记录，歧义纯 call_id 对账拒绝）
    ↓
fsync(step_assistant[完整有界 JSON 或 BlobStore 引用，绝不写入残缺截断 JSON] + tool_dispatched[host_op_id])     ← 失败即停机，零外部发送
    ↓
启动或获取已授权 MCP 服务进程（重新核验已批准可执行身份与配置代际）
    ↓
校验实时能力与 Manifest Schema（失配则拒发并刷新缓存）
    ↓
发送 JSON-RPC tools/call
    ↓
结果是否确定？
    ├── 是（有效响应或有效 MCP isError=true）→ 脱敏、有界截断（如 8 KiB 文本钳位属预期规范语义，不要求全量无界持久化）、fsync(tool_committed[host_op_id])
    └── 否（发送后超时/崩溃/取消）            → 保留 outcome_unknown[host_op_id]，立即阻塞后续副作用
    ↓
若后置 fsync 失败 → 停机并从持久化状态恢复
    ↓
发布事件并追加模型可见历史
```

> **混合批次处理**：现网批量前置屏障会在任意执行前把全批写调用一并登记为 `tool_dispatched`，容易把尚未启动的后续项误标为未知；调度器与外部副作用必须按**逐调用解析效应（resolved per-call effect）**判定（含 `mcp_search(refresh=true)`、`job(kill)`、`todo`），并在前一操作进入 `outcome_unknown` 后阻断同批后续全部有副作用操作（含延迟派发的 `send_input`），对其使用显式持久化的 `not_started` 终态或逐操作派发屏障。

---

## 五、PR 交付路线图与严格文件所有权（PR A ~ PR E）

### 5.1 集成顺序

```text
现网 feat/tui-workbench（先行合入 main）
              │
              ▼
   PR C：共享执行与持久化基础加固（单人串行）
   ├── C1：工作区 cwd、冻结注册表校验、CancelScope/JobManager 清理、可信配置根
   ├── C2：128-bit host_op_id、完整 WAL 载荷、outcome_unknown、审批 RPC 加固
   └── C3：Backend.external 判别式、不可变 Grant 契约、外部回调与内部启动入口预留
              │
       ┌──────┴──────┐
       ▼             ▼
 PR A：Sandbox 引擎  PR B：MCP 引擎      ← 独立 worktree，文件完全互斥，真正并行
  (src/tools.zig)    (src/ext.zig)
       └──────┬──────┘
              ▼
   PR D：Sandbox 集成（串行）
              │
              ▼
   PR E：MCP 集成 + 跨平台安全/性能 CI 门禁（串行）
```

> 注：若需进一步控制单个 PR 体积，PR C 可直接按 C1 / C2 / C3 拆分为 3 个紧邻合入的 PR，PR E 的跨平台 CI 与性能回归亦可拆出独立收尾 PR；核心并行边界保持不变——**仅 PR A 与 PR B 并行**。

### 5.2 PR 范围与验收边界

| PR | 建议标题 | 独占修改文件 | 核心交付 |
|---|---|---|---|
| **PR C** | `fix(runtime): harden workspace, cancellation, WAL host_op_id and external dispatch` | `src/tools.zig`, `src/store.zig`, `src/agent.zig`, `src/serve.zig`, `src/main.zig`, `test/dst_suite.zig`, `test/golden_suite.zig` | 修复 § 2 全部 7 项 P0 陷阱：会话级 `cwd`、冻结成员校验、`CancelScope`/`JobManager` 泄漏、缺失 `HOME` 提权、128-bit `host_op_id` 与 8 KiB 截断、`outcome_unknown` 阻断、审批 RPC 加固、`Backend.external` 与不可变 `Grant` 契约 |
| **PR A** | `feat(tools): add Landlock and Seatbelt sandbox launch backends` | `src/tools.zig`, 新增 `test/sandbox_e2e.py` | Linux Landlock（ABI 3+、12 字节结构体断言、self-reexec 策略构建与校验）、macOS Seatbelt 固定 profile 与 `/private/tmp` 规范化、私有 tmp/隔离缓存/过滤环境、负控集成测试 |
| **PR B** | `feat(ext): add trusted MCP stdio client and manifest cache` | `src/ext.zig`, 新增 `test/mcp_fake_server.py` | 用户级可信 `mcp.json` 校验、`2025-11-25` 协议适配器（含 `2026-07-28` 接口边界）、有界 NDJSON 传输、每服务单在途进程池与取消/退避、9 元组清单缓存与 JSON Schema 子集校验 |
| **PR D** | `feat(sandbox): integrate scoped shell execution policy and grants` | `src/main.zig`, `src/agent.zig`, `src/ext.zig`, `src/serve.zig`, 定向 TUI 改动 | `--internal-sandbox` 入口接通、`--sandbox` CLI 显式覆盖、`SandboxEnforcement`（`auto\|off\|strict`）、不可变单次提权 `Grant` 与审批 UX 联动 |
| **PR E** | `feat(mcp): integrate indirect MCP tools with permissions, WAL and CI gates` | `src/agent.zig`, `src/main.zig`, `src/serve.zig`, 定向 TUI 改动, `build.zig`, `.github/workflows/ci.yml`, 新增 `test/mcp_e2e.py` | 静态冻结 `mcp_search`/`mcp_call`、懒发现与目标级权限/钩子、强制 WAL 与 `--no-save` 拒绝、`/reload` `<mcp_delta>`、全量安全与性能 CI 门禁 |

### 5.3 严格文件所有权与 `§ 2` 边界提醒

| 文件 / 区域 | Sandbox Worker (PR A) | MCP Worker (PR B) | Integration Owner (PR C / D / E) |
|---|:---:|:---:|:---:|
| `src/tools.zig`（`§ 2` 位于 L738） | **独占**（并行窗内） | — | 并行窗前后独占 |
| `src/ext.zig`（`§ 2` 位于 L2066） | — | **独占**（并行窗内） | 并行窗前后独占 |
| `test/sandbox_e2e.py` | **独占** | — | — |
| `test/mcp_fake_server.py` | — | **独占** | — |
| `test/mcp_e2e.py` | — | 草案准备 | **完成集成** |
| `src/agent.zig`（`§ 2` 位于 L2903） | — | — | **独占（严禁拆分）** |
| `src/main.zig`（`§ 2` 位于 L278） | — | — | **独占** |
| `src/serve.zig`（`§ 2` 位于 L901） | — | — | **独占** |
| `src/store.zig` | — | — | **独占** |
| `src/mem.zig`, `src/net.zig`, `src/llm.zig` | — | — | 非独立充分理由不修改 |
| `src/tui.zig`, `src/tui/*`, `build.zig`, `check_arch.zig`, CI | — | — | **独占**（与工作台对齐） |

> 所有新增顶层 `pub` 声明必须严格位于各自文件既有的 `// ════════════════ § 2` 分界行之前，确保 `zig build check-arch` 全程零放宽通过。

---

## 六、强制验证矩阵与性能门禁

每个里程碑合入前统一运行：

```bash
zig build test-all -Doptimize=Debug
```

新增的 `test/sandbox_e2e.py` 与 `test/mcp_e2e.py` 必须接入 `build.zig:176–183` 的统一测试图。

### 6.1 跨平台 OS 沙箱必测安全矩阵（Linux + macOS）

| 测试项 | Linux | macOS | 必达结果 |
|---|:---:|:---:|---|
| 授权工作区内创建、追加、替换与删除 | ✓ | ✓ | 成功 |
| 写入普通可写的兄弟目录 | ✓ | ✓ | 被沙箱拒绝 |
| 对工作区外已有文件执行未授权截断（`TRUNCATE`） | ✓ | ✓ | 被拒绝且原文件内容不变 |
| 跨目录 `rename`、`link` 与符号链接穿越 | ✓ | ✓ | 被拒绝 |
| 含空格、引号与 Seatbelt 敏感字符的工作区路径 | ✓ | ✓ | 正确施加限制、无语法注入 |
| `zbit -C` 与进程当前 `cwd` 不同 | ✓ | ✓ | 授权根与物理执行目录完全一致 |
| 前台 `bash` 与后台 `job` | ✓ | ✓ | 施加相同沙箱策略 |
| 首领退出后子孙进程仍持有 stdout/stderr 管道 | ✓ | ✓ | 有界清杀进程组，不卡死 `joinJobOnce` |
| 启动中与等待中触发取消 | ✓ | ✓ | 无孤儿进程、无挂起 join |
| `spawn` 后立即注入分配失败 | ✓ | ✓ | 清理成功，无子进程/fd 泄漏 |
| 私有临时目录可用且兄弟临时路径受保护 | ✓ | ✓ | `TMPDIR` 可写、外部 `/tmp` 目标被拒 |
| 隔离缓存下运行 `zig build` | ✓ | ✓ | 构建成功且不写入宿主全局缓存 |
| Git linked worktree 与伪造 `.git` 指向外部目录 | ✓ | ✓ | 拒绝未受信任 `.git` 提权，仅放行受信任元数据 |
| 单次提权后紧跟普通命令；提权与普通命令并发 | ✓ | ✓ | 第二条保持沙箱；并发零 Grant 泄漏 |
| 宿主 Provider Key 与敏感 fd 隔离 | ✓ | ✓ | 子进程环境与 fd 表中完全缺失 |
| 后端不可用时的 `auto` 与 `strict` | ✓ | ✓ | `auto` 要求显式审批或拒绝（无静默降级）；`strict` 拒绝 |
| ABI 1 / 2 / 3 / 5 / 8 与未来 ABI 掩码模拟 | ✓ | — | 低于 ABI 3 拒判可用；掩码协商准确 |
| 嵌套 Seatbelt 与 `/private/tmp` 规范化 | — | ✓ | 正确强制或明确报错 |
| **非 SIP 独立负控**（普通可写兄弟目录） | — | ✓ | 证明拦截确实来自 Seatbelt 而非 SIP |

> **CI 铁律**：保留跨平台可移植单元测试的同时，必须为每个受支持的原生后端配置**独立必跑的强制集成作业**。任何在 Landlock 或 Seatbelt 不可用时静默 `skip` 全部强制测试的 CI 作业，均不能作为沙箱正确性证明；若默认托管 runner 缺乏对应能力，须在兼容 runner 上跑强制验证，在标准镜像上保留降级/拒绝路径测试。

### 6.2 MCP Phase 2A 必测安全与可靠性矩阵

| 类别 | 强制覆盖用例 |
|---|---|
| **注册信任** | 拒绝项目 `.mcp.json` / `.zbit/mcp.json` / `mcpServers`、缺失 `HOME`、相对 `ZBIT_CONFIG_DIR`、不安全属主/权限/符号链接、二进制或参数变更后失效 |
| **环境卫生** | 金丝雀 Provider Key、SSH agent、动态加载器变量与多余继承 fd 在服务进程内完全不可见 |
| **协议握手** | `2025-11-25` 正常握手、不支持的协商版本、缺失 `tools` 能力、畸形 `initialize` 响应 |
| **帧与编码** | 分片到达、相邻多帧、转义换行、畸形 JSON、旧式 `Content-Length:` 帧头、非法 UTF-8、超限帧、未终止帧 |
| **异常服务端** | stdout 垃圾污染、stderr 洪泛、入站 `ping`、未知服务端请求、错误响应 ID、取消后迟到响应 |
| **发现与分页** | 多页分页、重复工具名、循环 cursor、非法 Schema、超限清单、`notifications/tools/list_changed` |
| **权限与钩子** | `readOnlyHint=true` 无法放宽权限或绕过 WAL、目标级全局 `deny`、`pre_tool` 改写目标后重验、`ask`/`auto`/`full_access` 行为 |
| **审批加固** | 伪造审批 ID、重复相反决定、过期代际、对提权请求尝试 `allow_session` |
| **持久性与恢复** | 无 WAL（`--no-save`/未建持久化会话 RPC）拒执行、毒化 WAL、派发屏障 `fsync` 失败、发包前/发包后/回包后崩溃、后置 `fsync` 失败、模型复用 `call_id`、超时 `outcome_unknown` 阻塞、resume/rewind/显式对账、零自动重派（扩展 `test/dst_suite.zig:65–207` 接入**真实 MCP 派发计数器**） |
| **进程池生命周期** | 并发请求排队、stdin 阻塞、stdout 静默、忽略取消通知、异常退出、子孙进程保活、断连清理与崩溃退避 |
| **缓存与 Schema** | 缺失/过期/损坏/超限缓存、凭据或二进制变更失效、实时 Schema 失配拒执行与 `<mcp_delta>` |
| **KV 与内存** | 增删/重载服务前后 L0 系统提示与 `tools_json` 字节完全一致、脱敏 L1 增量、OOM/泄漏检查、反复重启与步级 arena 重置并发安全 |
| **不可信内容** | 终端 ANSI 转义序列清洗、提示注入隔离、含密钥输出脱敏、超大结构化返回截断 |

### 6.3 ReleaseFast 性能门禁

采用既有 `bench/` 隔离方法在 `-Doptimize=ReleaseFast` 下分项独立测量（**严禁把冷启动 MCP 服务混入既有 CLI `1.15 ms` 基线**）：

| 测量项 | 验收标准 |
|---|---|
| `zbit --version` / `zbit --help` | 零 MCP 配置与清单 I/O，维持 ~1.15 ms p50 基线 |
| `mcp.enabled = false` 运行时 | 零 MCP 进程、零线程、零清单分配 |
| 已配置但未调用 MCP | 零服务进程启动 |
| 热 `mcp_search` | 纯本地索引检索，独立记录 p50 / p95 |
| 冷 `mcp_call` | 分段独立报告 spawn、握手、发现与调用延迟 |
| 普通受沙箱 `bash` | 单独量化 self-reexec + Landlock / Seatbelt 附加开销 |
| 服务重载（`/reload`） | 既有 L0 前缀 SHA-256 摘要零变化 |
| SSE 热循环 | 严格保持每帧 **0 分配**不变量 |
| 长驻 MCP 进程池 | RSS 与打开文件描述符数量有界不泄漏 |

---

## 七、架构决策记录（ADR-21 ~ ADR-30）

| ADR | 决策摘要 |
|---|---|
| **ADR-21** | 严守既有 10 文件无环核心与 24 模块 AST 门禁；Track 1 引擎落 `src/tools.zig`，Track 2 引擎落 `src/ext.zig`，不新增 `src/sandbox.zig` / `src/mcp.zig` |
| **ADR-22** | 共享基础（工作区 `cwd`、`CancelScope`/`JobManager`、可信全局根、`host_op_id`、`outcome_unknown`、`Backend.external`）与 `agent.zig` 集成串行实施；仅引擎层（PR A ∥ PR B）并行 |
| **ADR-23** | Linux OS 沙箱采用 `zbit --internal-sandbox`（`.exe = .{ .file = ... }`）self-reexec 安装 Landlock 后 `execve /bin/sh -c` 保留 `.pgid = 0`，拒绝多线程 post-fork 裸系统调用路径 |
| **ADR-24** | Linux Landlock 以 **ABI 3**（含 `TRUNCATE`）为写边界最低基线，编译期断言 12 字节 `landlock_path_beneath_attr`；macOS 使用固定经审计 Seatbelt profile + `/private/tmp` 规范化 + 非 SIP 兄弟目录负控；延期 `bwrap` |
| **ADR-25** | 解耦 `PermissionMode`、`SandboxMode` 与 `SandboxEnforcement = auto \| off \| strict`；`auto` 禁止静默无沙箱降级；单次提权通过不可变 `Grant` 绑定 `host_op_id` 与参数摘要，绝不改写全局配置或自动重跑 |
| **ADR-26** | 沙箱采用私有临时目录与工作区隔离缓存，绝不默认放行 `/tmp` 或依据仓库 `.git` 文件自动放行 common gitdir；MVP 明确限定为“shell 文件内容与目录项写边界” |
| **ADR-27** | `tools.zig` 以显式 `Backend` 判别式与稳定 `ExternalId` 取代脆弱的 `tid >= builtin_count`，并在分发前强制校验冻结 `Registry` 成员 |
| **ADR-28** | MCP Phase 2A 仅接受经验证的绝对路径用户级 `mcp.json`（零项目级自动执行），独立解析绝对可执行路径、构造全新过滤 `Environ.Map`，在 WAL/trace/RPC/缓存之前前置脱敏 |
| **ADR-29** | MCP 采用 `2025-11-25` UTF-8 NDJSON stdio 传输并抽象 `2026-07-28` 六切点版本适配器；固定冻结 `mcp_search`/`mcp_call` 并以 `refresh=true` 显式区分本地检索与授权冷发现，9 元组缓存键遇实时 Schema 失配直接拒执行 |
| **ADR-30** | MCP `readOnlyHint` 具有零授权效力；目标级 `deny` 与钩子在解析内部 `server_id + tool` 后强制执行；无健康激活 WAL（含 `--no-save`）一律拒绝有副作用的 MCP 调用，发送后歧义失败保留 `outcome_unknown` 并立即阻塞后续副作用 |
