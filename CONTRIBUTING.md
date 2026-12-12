# zbit 工程开发与发布规范（CONTRIBUTING）

本文档定义 `zbit` 的日常开发分支模型、提交规范、版本管理、本地门禁及 GitHub Actions CI/CD 自动化发布流程。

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
- **GitHub Branch Protection（仓库改为 Public 或开通 GitHub Pro 后建议开启）**：
  - 保护 `main`：Require a pull request before merging（禁止直推）、Require status checks to pass before merging（必选 `PR Title (Conventional Commits)`、`Lint & Arch Gate`、`Linux Test Suite`、`macOS (Apple Silicon) Test Suite`、`Cross-Build Check`）、Require linear history（Squash/Rebase）。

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

---

## 3. 版本号规范（SemVer 2.0.0）

当前处于 `0.y.z`（`0.x` 初始开发阶段）：

| 变更级别 | 递增位 | 适用范围 |
|---|---|---|
| `PATCH`（`0.2.2` → `0.2.3`） | 第三位 `z` | 向后兼容的 Bug 修复、跨平台修复、文档/脚本修复 |
| `MINOR`（`0.2.x` → `0.3.0`） | 第二位 `y` | 新特性，或 `0.x` 阶段包含不兼容的 CLI/配置/协议变更 |
| `MAJOR`（`0.x.y` → `1.0.0`） | 第一位 `x` | 公开 CLI、RPC 与持久化格式进入长期稳定承诺 |

版本必须在以下位置保持严格一致（由 `./scripts/check-version.sh` 自动检查）：
1. [build.zig.zon](build.zig.zon)（`.version`）
2. [src/main.zig](src/main.zig)（`ZBIT_VERSION`）
3. [src/tui/render.zig](src/tui/render.zig)（Status 面板 `Engine   zbit X.Y.Z`）
4. [README.md](README.md)（示例 tag）

---

## 4. 本地开发与 PR 前必跑门禁

在发起 PR 前，请在本机完成以下检查（完整工程边界见 [AGENTS.md](AGENTS.md)）：

```bash
zig fmt --check src/ build.zig check_arch.zig
zig build check-arch
zig build test-all -Doptimize=Debug
./scripts/check-version.sh
sh -n install.sh scripts/check-version.sh scripts/install-hooks.sh
```

---

## 5. CI / CD 流水线与自动化发布

### CI（[.github/workflows/ci.yml](.github/workflows/ci.yml)）

针对所有指向 `main` 的 PR 及 `main` 分支推送自动执行：
1. `pr-lint`（仅 PR）：校验 PR 标题符合 Conventional Commits；
2. `lint-and-arch`（Ubuntu）：`sh -n`、版本一致性校验、`zig fmt --check`、`zig build check-arch`；
3. `test-linux`（Ubuntu）：完整 `zig build test-all -Doptimize=Debug`（含单元/DST/Golden/E2E/真实 PTY）、`ReleaseFast` 构建及 CLI 冒烟；
4. `test-macos`（`macos-15` Apple Silicon 原生）：完整 `zig build test-all -Doptimize=Debug`、`ReleaseFast` 构建及 CLI 冒烟；
5. `cross-build`（Ubuntu）：交叉编译校验 `aarch64-linux` 与 `x86_64-macos`。

### CD 自动发布（[.github/workflows/release.yml](.github/workflows/release.yml)）

发版标准步骤：
1. 新建发布分支 `git checkout -b release/vX.Y.Z`；
2. 更新上述 4 处版本号并运行 `./scripts/check-version.sh vX.Y.Z` 验证；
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
