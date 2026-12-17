# zbit 工程开发与发布规范（CONTRIBUTING）

## 从源码构建

使用发布包无需安装 Zig。从源码构建时，查看 [build.zig.zon](build.zig.zon) 的 `.minimum_zig_version` 确认最低版本。复现 CI 时，使用 [CI 工作流](.github/workflows/ci.yml) 选用的编译器。在仓库根目录运行以下命令。

```sh
zig version
zig build -Doptimize=ReleaseFast
./zig-out/bin/zbit -v
```

本地构建产物位于 `zig-out/bin/`。运行 `./zig-out/bin/zbit` 即可体验当前分支。

---

## 1. 分支模型（GitHub Flow / Trunk-Based）

- **`main` 永远保持可构建、可测试、可发布**：禁止日常功能开发或修复直接在 `main` 上提交代码。
- **短生命周期功能分支**：所有改动必须从最新的 `main` 拉出独立分支，通过 Pull Request 经 CI 全绿后合入（推荐 **Squash and merge**，合并后删除源分支）。
- **分支命名规范**：
  - `feat/<topic>`：新功能（如 `feat/mcp-stdio`）
  - `fix/<topic>`：Bug 修复或平台兼容修复（如 `fix/macos-pbcopy`）
  - `refactor/<topic>`：不改变外部行为的重构（如 `refactor/rpc-router`）
  - `perf/<topic>`：性能优化（附前后基准对比）
  - `docs/<topic>`：文档更新
  - `ci/<topic>`：CI/CD、脚本或构建系统改动
  - `chore/<topic>`：依赖、版本或杂项清理
  - `release/vX.Y.Z`：发版版本号同步分支

### 启用本地与 GitHub 护栏

- **本地 Git Hooks（强烈建议首次 clone 后执行）**：
  ```bash
  ./scripts/install-hooks.sh
  ```
  安装后会自动启用：
  - `pre-commit`：`zig fmt --check`、版本一致性检查（`./scripts/check-version.sh`）以及 `install.sh` / `scripts/*.sh` 语法检查；
  - `commit-msg`：强制校验 Conventional Commits 提交标题；
  - `pre-push`：默认拦截直接推送 `main`（紧急自举或特定维护操作可显式 `ALLOW_MAIN_PUSH=1 git push`）。
- **GitHub Branch Protection（已于公开仓库 `lll1412/zbit` 服务端启用）**：
  - 保护 `main`（含管理员 `enforce_admins: true`）：Require a pull request before merging（禁止直推、`required_approving_review_count: 0`）、Require status checks to pass before merging + strict up-to-date branch（必选 6 项：`PR Title (Conventional Commits)`、`Lint & Arch Gate`、`Linux Test Suite`、`macOS (Apple Silicon) Test Suite`、`Cross-Build (aarch64-linux)`、`Cross-Build (x86_64-macos)`）、Require linear history（Squash merge 后自动删除源分支）、禁止强推与删分支。

---

## 2. 提交规范（Conventional Commits 1.0.0）

所有提交信息与 PR 标题必须遵循：

```text
<type>(<scope>)[!]: <summary>
```

- **常用 `type`**：`feat`、`fix`、`refactor`、`perf`、`test`、`docs`、`ci`、`chore`、`build`、`revert`
- **常用 `scope`**：`cli`、`provider`、`model`、`agent`、`serve`、`tui`、`store`、`tools`、`ext`、`net`、`macos`、`install`、`workflow`、`arch`
- **破坏性变更**：在 `:` 前加 `!`（如 `feat(cli)!: ...`）或在正文附 `BREAKING CHANGE:`，CI 会在生成 Release Notes 时自动归类。

PR 合入 `main` 前，`ci.yml` 的 `pr-lint` 作业会自动校验 PR 标题格式。

### 提交人身份与协作人标注（Author & Co-Authored-By）

- **Author / Committer 必须统一为当前人类开发者本人**（例如仓库维护者 `lll1412 <920595557ljz@gmail.com>`），禁止把 AI Agent、自动化脚本或临时占位身份（如 `zbit-integrator <zbit@local>` 等）设为 Git `user.name` / `user.email` 或 `--author`。
- 首次在本仓库提交前，请确认本地仓库或全局 Git 身份已配置为开发者本人：
  ```bash
  git config user.name "<your-github-username>"
  git config user.email "<your-github-email>"
  ```
- **协作标注按实际参与工具如实记录，不固定单一名称或邮箱**：
  - 实际由哪个代理/工具协助完成，就署名对应的工具（例如 Codex、Claude Code、Pi、Antigravity 等，切勿统一改写成同一个工具）。
  - 优先保留或沿用对应代理工具自身默认生成的标准 Git `Co-authored-by: <Name> <email>` trailer；若工具默认不自动附加，可按需在提交正文末尾（空一行后）手动补充标准 `Co-authored-by:`。
- PR 与 Squash 合并提交说明遵循同一原则：主提交人保持为当前人类开发者，正文按需保留实际协作人的 `Co-authored-by:`。

---

## 3. 版本号规范（SemVer 2.0.0）

当前处于 `0.y.z`（`0.x` 初始开发阶段）：

| 变更级别 | 递增位 | 适用范围 |
|---|---|---|
| `PATCH`（`0.2.2` → `0.2.3`） | 第三位 `z` | 向后兼容的 Bug 修复、跨平台修复、文档/脚本修复 |
| `MINOR`（`0.2.x` → `0.3.0`） | 第二位 `y` | 新特性，或 `0.x` 阶段包含不兼容的 CLI/配置/协议变更 |
| `MAJOR`（`0.x.y` → `1.0.0`） | 第一位 `x` | 公开 CLI、RPC 与持久化格式进入长期稳定承诺 |

版本必须在以下源码位置保持严格一致（由 `./scripts/check-version.sh` 自动检查）：
1. [build.zig.zon](build.zig.zon)（`.version`）
2. [src/main.zig](src/main.zig)（`ZBIT_VERSION`）
3. [src/ext.zig](src/ext.zig)（`ZBIT_VERSION`）
4. [src/tui/render.zig](src/tui/render.zig)（fallback `version` / Status 面板版本展示）

[README](README.md) 链接到[发布页](https://github.com/lll1412/zbit/releases)。示例需要指定版本时，在发版前核对示例是否仍适用。

### PR 合并 vs Release 发布决策标准

- **核心原则**：**PR 合并**是高频代码集成边界（每个逻辑独立的功能、修复或重构完成后经 CI 全绿即合入 `main`）；**Release 发布**是面向最终用户的二进制交付边界（触发 4 平台构建、校验并更新 `zbit update`），**不要每个 PR 都发一版 Release**。

| 场景 | 操作 | 判断标准 |
|---|---|---|
| **仅合 PR，不发 Release** | Merge 到 `main` 即可 | 纯文档（`README`/`CONTRIBUTING`/`AGENTS`）、纯测试/Benchmark、CI/Workflow 调整、`install.sh` 脚本改动（脚本从 `main` 直拉即生效）、纯内部 `refactor`、大特性拆分中的中间 PR，或非紧急小优化仍在连续迭代期间 |
| **紧急修复 / Hotfix** | 合 PR 后发 `PATCH`（`0.y.z → 0.y.(z+1)`） | 已发布版本存在阻断性 Bug、崩溃、跨平台无法启动或核心 CLI 失效，需要用户立即通过 `zbit update` 升级修复；或累计一批面向用户的 `fix` |
| **功能里程碑打包** | 合 PR 后发 `MINOR`（`0.y.z → 0.(y+1).0`） | `main` 已累计 1 个或多个完整面向用户的 `feat` 里程碑且 CI 全绿稳定，准备统一打包交付全平台二进制 |
| **常规节奏兜底** | 按里程碑或每周定时评估 | 活跃迭代期若累计多项体验优化而未触发热修，按“功能里程碑闭环”或每周一次统一打包发布；遇阻断问题可随时插队发 `PATCH` |

---

## 4. 本地开发与 PR 前必跑门禁

在发起 PR 前，请在本机完成以下检查（完整工程边界见 [AGENTS.md](AGENTS.md)）：

```bash
zig fmt --check src/ build.zig check_arch.zig
zig build check-arch
zig build test-all -Doptimize=Debug
./scripts/check-version.sh
sh -n install.sh scripts/*.sh
```

涉及浏览器协议、网关或终端挂载时，在源码根目录再执行 `zig build test-gateway -Doptimize=Debug`。该步骤使用 Bun 1.4.5 和临时工作区，不访问在线模型。详见[网关手册](gateway/README.md)。

### 合并前强制审阅门禁（Pre-Merge Review Gate）

禁止在未检查 GitHub Review / Inline 评论前直接执行 `gh pr merge`。合并任何 PR 到 `main` 前，**必须**执行：

```bash
sh scripts/check-pr-ready.sh <PR_NUMBER>
```

该脚本自动校验三件事，任意一项未过即退出非零并阻断合并：
1. PR 所有 GitHub Actions CI 检查（Linux / macOS / 交叉编译 / Lint）均为 `pass`；
2. `chatgpt-codex-connector` 已针对**当前最新 `HEAD` commit** 完成审阅，且无未解决 Finding；
3. PR 内所有 Review Thread 均已解决（0 unresolved threads）。

合并后还须核对 `main` 分支最新 `push` CI 流水线（`gh run list --branch main --limit 3`）全部变绿。

---

## 5. CI / CD 流水线与自动化发布

### CI（[.github/workflows/ci.yml](.github/workflows/ci.yml)）

针对所有指向 `main` 的 PR 及 `main` 分支推送自动执行：
1. `pr-lint`（仅 PR）：校验 PR 标题符合 Conventional Commits；
2. `lint-and-arch`（Ubuntu）：`sh -n`、版本一致性校验、`zig fmt --check`、`zig build check-arch`；
3. `test-linux`（Ubuntu）：完整 `zig build test-all -Doptimize=Debug`（含单元/DST/Golden/E2E/真实 PTY）、`ReleaseFast` 构建及 CLI 冒烟；
4. `test-macos`（`macos-15` Apple Silicon 原生）：完整 `zig build test-all -Doptimize=Debug`、`ReleaseFast` 构建及 CLI 冒烟；
5. `cross-build`（Ubuntu）：交叉编译校验 `aarch64-linux` 与 `x86_64-macos`。
6. `test-gateway` 在独立的 Ubuntu 作业中构建浏览器 SDK，检查协议文件并用真实 RPC 和 PTY 运行网关测试。

### CD 自动发布（[.github/workflows/release.yml](.github/workflows/release.yml)）

发版标准步骤：
1. 新建发布分支 `git checkout -b release/vX.Y.Z`；
2. 更新上述源码版本号，运行 `./scripts/check-version.sh vX.Y.Z` 验证。
3. 提交 PR 并合并至 `main`，等待 `CI` 全绿；
4. 拉取最新 `main` 并打附注标签推送（或在 GitHub Actions 手动触发 `Release` 工作流）：
   ```bash
   git checkout main && git pull --ff-only origin main
   git tag -a vX.Y.Z -m "zbit vX.Y.Z"
   git push origin vX.Y.Z
   ```
5. `release.yml` 自动完成：
   - `verify`：验证 tag 格式、`check-version.sh vX.Y.Z`、`fmt`、`check-arch` 与 Linux 全量 `test-all`；
   - `build`：矩阵构建并打包 4 个产物（`linux-x86_64`、`linux-aarch64`、`macos-aarch64`、`macos-x86_64`，其中 `macos-aarch64` 在 `macos-15` 原生构建并校验 `LC_CODE_SIGNATURE`）；
   - `publish`：统一生成与校验 `SHA256SUMS.txt`，幂等创建/更新 GitHub Release 并按 [.github/release.yml](.github/release.yml) 自动分类生成 Release Notes。
