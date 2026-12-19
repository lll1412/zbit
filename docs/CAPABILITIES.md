# ZBIT 功能清单

本文列出当前代码的可用功能和限制。操作方法见[使用指南](USAGE.md)，设计依据见[架构设计](DESIGN.md)，跨模块验证见[验收矩阵](../test/ACCEPTANCE.md)。

- **已实现**表示存在可用入口。表中给出实现和回归线索，可在链接的文件内搜索用例名称。
- **部分实现**表示已有可用子集或底层组件，单独列出尚缺的用户流程。
- **规划**表示已有设计，当前没有完整入口。开发分支、协议预留和历史压测结果均不充当交付证据。

## 会话与配置边界

- `session resume` 支持列表中的 ID 和已有日志路径。`session inspect` 只读。非空文件必须有完整有效记录，才能修复末尾残缺的记录。新建无头会话支持 `run --no-save`，交互和续聊时会拒绝该选项。
- 自动发现跳过停用的提供商。`model list` 和 `model refresh` 显式指定停用项也会拒绝。`provider test` 保留主动探测入口。指定 `--provider` 时，只去掉一次与该服务匹配的前缀，其余斜杠和前缀保留。
- 等待 `done` 且当前会话及其子会话的后台任务全部结束后再切换。切换成功会清除临时状态、已完成任务、订阅和重试结果。客户端应重新同步历史并建立新订阅。回放和去重限制见 [RPC 说明](RPC.md)。

## 已实现

### 启动、配置和接口

| 能力 | 可用范围 | 实现及核验线索 |
|---|---|---|
| 首次启动 | 初始端点为空。TUI 按系统语言初始化，引导连接提供商。未配置时启动提示词保留在草稿中。无头运行需先指定端点。 | [启动请求](../src/tui/rpc.zig) 的 `sendStartupRpcs`，[PTY](../test/tui_pty_e2e.py) 的 `check_first_launch` 和 `check_connection_dialog` |
| 多提供商和模型 | `provider` 管理连接，`model` 跨提供商发现和切换模型。仅当名称前缀是已配置的提供商 ID 时拆分模型名。 | [配置](../src/ext.zig) 的 `resolveProviderModel`，[RPC](../src/serve.zig) 的 `RPC first named provider`，[PTY](../test/tui_pty_e2e.py) 的 `check_model_picker` |
| 配置和诊断 | `config` 读写与来源解释，项目层限制敏感字段。可用 `doctor --json` 检查配置与宿主能力。 | [CLI](../src/main.zig) 的 `config policy lock`、`execSessionInspect and execDoctor` |
| 入口与版本 | 默认 TUI，`run` 或 `-p` 支持无头 JSON 输出。`version` 查询，`update --check` 检查发布版本。 | [CLI](../src/main.zig) 的 `parseCliArgs` 与发布清单解析测试，[二进制 E2E](../test/e2e_tracer.zig) |
| 客户端通信 | 内嵌 socketpair 和 `zbit rpc` 的 stdio JSON-RPC。支持订阅、追赶、审批、提问、插入消息和中断。 | [方法表](../src/serve.zig) 的 `RPC_METHOD_MAP`、`RBAC enforcement`，[状态机测试](../test/dst_suite.zig) 的 `DST-4` |

### 会话与工具

| 能力 | 可用范围 | 实现及核验线索 |
|---|---|---|
| 内存与诊断 | 分层内存池、输出限长与可选 `ZBIT_TRACE_FILE` 追踪。 | [内存模块](../src/mem.zig) 的 `ArenaPool retain_with_limit`、`BoundedOutput` 和 `L1 trace` |
| 流式推理 | OpenAI 兼容 Chat Completions，增量文本、思考和工具参数字节预算统计，统计缓存和解码速度。覆盖退避、停滞、槽位重映射、缺名拒绝和半截响应。 | [传输](../src/net.zig) 的 `SseScanner`，[模型](../src/llm.zig) 的 `streamChat`、`Delta.tool_arg_bytes`，[协议回放](../test/golden_suite.zig) |
| 持久化与恢复 | `session list/inspect/resume`、`--continue`、`--resume`。WAL 独占锁、损坏检测、Blob 与分页历史。结果未知的工具调用需对账。 | [存储](../src/store.zig) 的 `FlockGuard`、`sessions_index.json`，[会话](../src/agent.zig) 的 `Durable outcome_unknown`，[状态机测试](../test/dst_suite.zig) 的 `DST-1` 至 `DST-3` |
| 子代理 | 支持内置只读 `explore` 和 `agents/*.md` 角色。可以委派任务、追加输入、等待结果，在 `/agents` 查看子会话或中断任务。恢复时从父会话进入，子日志不能单独作为根会话打开。 | [运行时](../src/agent.zig) 的 `wait_agent`、[RPC](../src/serve.zig) 的 `session/children`、[终端测试](../src/tui/tests.zig) 的 `/agents` |
| 回退 | TUI `/fork` 与 `/rewind` 共用 `session/rewind`。可预览范围、回退对话或恢复有快照的文件（校验父目录与叶文件 `(dev, inode)` 身份，支持最大 32 MiB 单文件）。无法撤销一般外部命令的副作用。 | [RPC](../src/serve.zig) 的 `RPC session/turns`，[会话](../src/agent.zig) 的 `rewindToTurnWithFiles`、`writeFileAtomicCheckedSync`，[面板](../src/tui/chrome_tests.zig) 的 `workbench: scope` |
| 上下文管理 | 观测裁剪、自动或手动 `/compact`、压缩后重注、循环检测和预算控制。 | [会话](../src/agent.zig) 的 `Stage A`、`Stage B`、`LoopGuard`，[压缩回放](../test/golden_suite.zig) 的 `Compaction Probe Eval` 和负控 |
| 文件与任务 | 默认 `--tools core`（别名 `coding`）提供 `read`（文件默认 2000 行 / 总输出含诊断不超过 50 KiB 上限、首行被页脚挤占截断时标为单行截断、非行号范围读取保留 `\r\n` 与末尾换行原貌、目录列举上限 50000 项及仅基于文件头的图像识别与尺寸探测，包括 PNG/JPEG/GIF/WEBP (VP8/VP8L/VP8X)/BMP，不解码像素）、`write`（原子新建或整文件覆盖、串行化变更、提交前二次校验身份并绑定审批锚点与叶节点 `(dev, inode)`、同批仅授权变更可刷新绑定、记录 32 MiB 快照、`[DIR_SYNC_FAILED]` 诊断及校验 `STALE_FILE`）、`edit`（先读后改，支持 `edits` 批量替换、`replace_all` 保留片段边界空白并拒绝跨操作重叠、末尾换行差异可见与低开销检查点稀疏模糊匹配）、`find`（工作区边界防符号链接逃逸、支持取消、统一字典序遍历、段级 glob、花括号嵌套深度 `>=8` 显式报错、展开工作量/分支数达上限触发截断警告与字面量 `.gitignore` 忽略规则）、`grep`（单文件/目录、支持取消、字面量/ASCII 词边界与大小写折叠的 UTF-8 NFA 正则、精确 16 MiB 边界与词边界前瞻、`>16 MiB` 长行流式扫描及截断标记）和 `bash`（优先 `/bin/bash`、`pgid=0`、持目录描述符 `fchdir` 绑定 `cwd`、超时状态与精确 `start_ticks` 校验的进程树级联清理、对未知存留子进程等待做有限退避、宿主 `0700` 隔离溢出日志、`core` 提交审批前即拒绝 `background`/`idle_timeout_ms`）；交互会话额外注册 `ask_user_question`，无头 `run`/`session resume` 默认只保留紧凑版 `task`（交互与 `--tools full` 保留 `task`、`send_input`、`wait_agent`），未启用 MCP 时 `core` 不注册 `mcp_search`/`mcp_call`（运行期切换 `mcp.enabled` 持久化并提示重启生效）。`--tools full` 完整档补齐 `job`（非破坏性 `wait`/`tail`/`list`/`kill`）、`todo`（支持对象与字符串条目）、`ask_user_question` 及 MCP 元工具；`--tools minimal` 最小档只注册 `bash` 和 `job`。 | [工具](../src/tools.zig) 的 `Registry.initProfile`、`ApprovedTargetBinding`、`STALE_FILE`、`CORE_FOREGROUND_ONLY`、`CancelScope epoch`，[CLI](../src/main.zig) 的 `ToolsProfile`，[会话](../src/agent.zig) 的 `validateToolCallArgsJson`、`headless interactive_mode` |
| 审批与隔离 | 分开设置 `permission_mode` 和 `sandbox.enforcement`。受限命令支持 Linux Landlock、macOS Seatbelt。可用性依赖宿主环境。 | [策略](../src/agent.zig) 的 `permission_mode x sandbox.enforcement`，[宿主测试](../test/sandbox_e2e.py) |
| 工作区上下文 | 加载 `AGENTS.md`、只读 `MEMORY.md` 索引、按需技能、自定义命令和规则钩子。 | [扩展](../src/ext.zig) 的 `loadProjectContext`、`loadMemoryIndex`、`SKILL.md scanner` 和 `Commands loader` |
| MCP 本地客户端 | 默认关闭。启用后读取用户级受信任注册表，支持 `2025-11-25` stdio 的工具发现、清单缓存、调用、状态与刷新。 | [注册表与协议](../src/ext.zig) 的 `McpProtocolAdapter`，[运行时](../src/agent.zig) 的 `MCP runtime E2E`，[测试服务](../test/mcp_fake_server.py) |

### 终端体验

| 能力 | 可用范围 | 实现及核验线索 |
|---|---|---|
| 工作台 | 首页居中、会话输入框全宽。设置与审批使用居中遮罩。支持中英文切换、主题、时间线和光标预览。 | [面板回归](../src/tui/chrome_tests.zig) 的 `settings overlay`、`workbench modals`、`appearance: theme` |
| 输入与队列 | `/` 和 `@` 在原输入框搜索。支持文件排除、原子删除、粘贴、草稿和排队修改。TUI 和 Web 网关共用[持久化队列、跨重启回执和异常恢复](RPC.md#recover-the-root-queue)。 | [面板回归](../src/tui/chrome_tests.zig) 的 `slash and reference`、`workbench: queue`，[会话](../src/agent.zig) 的 `reference exclusions` |
| 图像 | 工作区图片和支持的剪贴板导入、预览与随消息发送。显示效果取决于终端能力，图片理解取决于所选模型。 | [会话](../src/agent.zig) 的 `image validation`，[模型](../src/llm.zig) 的 `encodeDataUriBase64`，[PTY](../test/tui_pty_e2e.py) 的 `check_focus_content` |
| 流式展示与定位 | Markdown、代码块与差异、思考和工具折叠、滚动锚点、上下文和速度指标。 | [渲染测试](../src/tui/tests.zig) 的 `StreamPacer`、`VisualRowCache`、`ScrollAnchor`，[面板回归](../src/tui/chrome_tests.zig) 的 `focus turn footer` |

## 部分实现与规划

| 方向 | 主线边界 | 补齐条件 |
|---|---|---|
| MCP 与扩展 · 部分实现 | `2026-07-28` 适配器只预留接口。规则钩子与自定义斜杠命令可用。 | 分别验收新版协议、sampling、Apps、`command` 与 `mcp` 钩子、插件包管理。详见 [MCP 设计](SANDBOX_MCP_DESIGN.md)。 |
| 独立会话分叉 · 部分实现 | RPC `session/fork` 支持空闲且历史完整的普通根会话，独立写入新 WAL，共用工作区。 | 子代理树、未完成记录和 CLI `--fork` 尚未开放。 |
| 多端 · 部分实现 | 可选的 [Bun 网关](../gateway/README.md) 托管工作区，支持 WebSocket、角色授权、快照重连、会话元数据、分页导出、TLS 及终端挂载。 | 原生服务管理、代理身份校验及 ACP 仍属规划。 |
| 其他规划 | 当前无独立 `session export`、`/rename`、`/export` 或 `/trust` 入口。工具变更可查看差异。 | 独立 `/diff`、持久 shell、行首 `!cmd` 与 inline 终端模式仍属设计范围。 |

## 子代理回归检查

按[子代理设计](SUBAGENT_DESIGN.md)第六、七节检查运行时、通信和终端之间的配合。

1. **运行时**。通过真实工具表调用 `task`、`send_input`、`wait_agent`。检查启动失败也能结束等待，切换根会话重置配额，子会话按实际工作目录限制写入。
2. **通信与恢复**。让同一客户端枚举子会话、只读查看记录、向指定子会话审批和中断。模拟父子 WAL 落盘间崩溃，验证回执只补写一次，未知结果先对账，回退后拒绝旧代迟到事件。
3. **端到端**。通过真实 PTY 打开 `/agents`，切换子视图再返回，检查父会话草稿、滚动位置和配额。覆盖并发审批与中断，逐项检查 [验收矩阵](../test/ACCEPTANCE.md) 中的 12 项故障注入和 10 项 PTY 流程。

## 复核方式

在仓库根目录运行 `zig build test-all -Doptimize=Debug`。各步骤见 [build.zig](../build.zig)。测试可用本地模拟服务完成。真实模型、图形剪贴板和特定终端图形能力需单独验收。性能与长时间运行的测量方法见 [基准说明](../bench/README.md)。
