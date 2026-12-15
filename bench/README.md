# 性能与长期稳定性验证

先用同一提交和同一优化模式构建。下列脚本只需要 Python 标准库，进程测试使用隔离的用户目录和回环模拟服务。模型的真实解码速度、缓存命中率、网络延迟和实际终端绘制耗时需要单独实测。

## 一次完整基准

在仓库根目录运行。完整四层基准使用 Linux 和 GNU time，硬件计数器不可用时保留诊断并报告系统资源计数。使用 `--compare-cli` 才会额外运行已有的 pi 和 codex 版本命令。

```sh
zig build bench-suite -Doptimize=ReleaseFast
python3 -B bench/check_regression.py zig-out/bench/baseline_results.json
```

默认结果位于被 Git 忽略的 `zig-out/bench`。传入 `-- --output-dir DIR` 可改到仓库外，请给每轮指定独立目录。旧版 [静态报告](BASELINE_REPORT.md) 和 [FX 比较](FX_COMPARISON.md) 只作历史参考，不能用作新版回归判定。

- 核心微基准覆盖内存池、SSE、grep、日志写入与重放、会话列表和 RPC 帧。可在其他平台运行 `zig build bench -Doptimize=ReleaseFast -- --json`。
- 渲染基准保留原有 80×24 用例，另测 120×32 工作台和设置面板。两种折叠状态分别测 100 和 1,000 轮，区分首次构建和缓存命中。单帧在内存中测量。
- 启动指标是预热后新建进程并等到退出的耗时，包含命令执行。测试不清空系统页缓存。
- 工具链路验证 5 轮 read、grep、bash 的调用 ID、返回内容、总请求数、最终回复及持久化日志。每轮 SSE 响应无额外模拟延时，端到端时间仍含回环传输和进程调度。

## 比较两个版本

Linux CI 验证负载是否完整、流式扫描是否分配内存、内存池稳定后是否重新分配、渲染是否命中缓存。共享 CI 的耗时只记录到任务摘要。对固定主机可使用以下相对预算。

```sh
python3 -B bench/check_regression.py results/new/*/baseline_results.json \
  --baseline results/base/*/baseline_results.json --tolerance-percent 25
```

每组建议至少五次，交替运行基线与候选版本。保持主机、CPU 亲和性、电源模式和编译选项一致。检查器要求每组使用相同的二进制摘要，两组的平台和架构一致。每项取组内中位数，再比较耗时或空间增长百分比。25% 是可调的告警起点。超出预算或负载不完整时返回非零。首次比较先用同一构建做 A/A 实验，确认调度噪声范围。若要长期留存，请同时保存提交号、Zig 版本、环境条件、原始 JSON 和首次失败记录。

## 会话压力与持续运行

```sh
zig build test-quality -Doptimize=Debug
zig build test-soak -Doptimize=ReleaseFast -- --sessions 100 --turns 20
python3 -B test/soak.py zig-out/bin/zbit --sessions 10 --turns 512
python3 -B test/soak.py zig-out/bin/zbit --seconds 7200 --turns 50 \
  --max-fd-growth 2 --output /tmp/zbit-soak.json
```

`test-quality` 也在 `test-all` 中运行。压力测试使用一个持续存活的 RPC 进程，逐轮校验模拟请求与输出，每个会话检查历史末页和新会话隔离。`--seconds` 是最短运行时间，到达指定会话数和时间后退出。输出路径必须未被占用。长测会持续写临时日志，建议在空间充足的磁盘上设置 `TMPDIR`。

Linux 下每个会话结束后采集一次子进程 RSS、线程数和文件描述符数。增长值使用头尾各四分之一样本的中位数之差，每端最多 20 次。峰值是采样最大值。加上 `--max-fd-growth` 或 `--max-rss-growth-mib` 可设本机预算，缺少相应采样时判定失败。短时增长不足以断言泄漏，需对比固定总轮数、不同会话数量和无推理对照组。更多验收场景见[跨模块矩阵](../test/ACCEPTANCE.md)。

Linux CI 在 ReleaseFast 上运行 400 个会话，每个会话 20 轮。比较最初与最后各 20 个会话采样的中位数。文件描述符增加超过 2 或常驻内存增加超过 16 MiB 时失败。执行前确认宿主支持 `/proc` 采样。实际模型和长时间运行仍需独立验收。
