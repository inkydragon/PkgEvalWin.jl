# PkgEvalWin.jl 代码评审与重构建议

> 评审基线：`3595e9c` 之后、M4 diff 完成后的工作树。  
> 目标：在“开发者机器 + 手动包集合 + 人类可读结果”的 v1 范围内，评估正确性、可维护性、性能和测试缺口。

## 1. 当前进展快照

| 里程碑 | 状态 | 说明 |
|---|---|---|
| M1 单包/小批量 | 完成 | plan、local backend、runner、summary、doctor |
| M2 Job Object | 完成 | CreateProcessW、Job 限制、整棵树终止、`--jobs` 并发 |
| M3 可复现/缓存 | 主体完成 | registry 精确版本、fingerprint、`--cache`、缓存维护、10×4 soak |
| M4 diff | 完成 | baseline/candidate、版本 pin、`diff.md`/`diff.json`、退出码 |
| 后续 | 未开始 | 自动 baseline 缓存、容器、DataFrame/agent、完整依赖求解 |

规模：

- `src/` 约 2.8k 行，`runner/` 约 160 行，测试约 300 行；
- Linux：62 tests；Windows 1.13.3：68 tests（含 Windows-only supervisor/diff）；
- Windows 10 包 × 4 并发 soak：8 passed、2 个真实包失败、0 infra、无残留进程。

## 2. 做得好的部分

1. **包边界正确**：PkgEvalWin 不依赖 PkgEval 的 Linux 运行时；结果词表、plan/run JSON 契约独立。
2. **Job Object 是真实资源边界**：`CreateProcessW` suspended → assign → resume，`TerminateJobObject` 和 `KILL_ON_JOB_CLOSE` 覆盖整棵树；不是“只用 `kill` 假装隔离”。
3. **depot 分层务实**：job depot + registry cache + Julia share depot；没有在 Windows 上伪造 overlayfs。
4. **结果优先面向人**：`summary.md` + 控制台 + 日志尾部，JSON 是可选项；diff 只报告变化。
5. **跨版本验证**：Julia 1.10/1.11/1.13 都实际跑过 Windows 原生测试，暴露并修复了空 `julia_args`、Unicode 日志截断等问题。
6. **测试会打真实路径**：fixture 走 `Pkg.develop`/`Pkg.test`，Job Object 有 timeout/log/inactivity fixture，不是纯 mock。

## 3. 本轮已完成的低风险重构

- `run_job` 改为 `try/catch/finally`：无论 `write_job_file`、`job_env`、backend 启动、结果解析哪一步失败，都写 infra result 并清理 job 目录；
- 统一 `job_depot` 计算，消除 `job_env` 与 `run_job` 的重复判断；
- `truncate_log` 改为 UTF-8 code point 边界截断，避免 `StringIndexError`；
- diff 强制 baseline/candidate 使用 `cache_mode=:fresh`，避免共享 slot 缓存掩盖回归（`--cache` 在 diff 中会警告并忽略）；
- `WinConfiguration(cfg; kwargs...)` copy constructor；
- `evaluate` 复用已解析的 `JuliaInstall`，避免 `plan_packages` 再探测一次 Julia；
- 删除未使用代码：`status_message`、`package_spec`、`plan_entry` 参数、`WAIT_TIMEOUT`、`JOB_OBJECT_BASIC_LIMIT_INFORMATION`、重复的 `is_diff_success`。

## 4. 主要技术债

### P1：正确性/行为

1. **缓存维护没有跨进程锁**
   - `ensure_cache_space` / `cache --clean` 可能删除另一个进程正在使用的 slot depot。
   - 建议：在 `root/cache` 下用 `FileWatching.Pidfile.mkpidlock` 保护 `clean_slots!`/`ensure_cache_space`，或要求 `cache clean` 在无活动 run 时执行。

2. **`input_output` 恒为 0**
   - Job Object 的 `IoInfo` 是保留字段；`GetProcessIoCounters` 只覆盖单个进程。
   - 建议：`JobObjectBasicProcessIdList` + 每个 PID 的 `GetProcessIoCounters` 求和，或明确标记为“不可用”。

3. **`peak_rss` 语义**
   - `PeakJobMemoryUsed` 与 Linux cgroup `memory.peak` 不等价；内存 limit 触发时观测到的 peak 可能高于 limit。
   - 结果/文档已注明，但 diff/分析工具不应跨平台比较。

4. **diff 的 `version_changed` 优先级**
   - 版本变化会压过 regression/fixed 分类；如果 candidate 换了版本且失败，报告只看到 `version_changed`。
   - 建议：`version_changed` 作为 tag，同时保留 regression/fixed；或者输出 `version_changed` + “candidate failed”。

5. **baseline 复用是手动的**
   - `--baseline-run` 可复用，但没有按 `(Julia commit, package version, config hash, fingerprint)` 自动命中。
   - 这是 diff 用于持续 PR 检查的关键缺口。

6. **plan 解析不是完整 solver**
   - 目前按 registry 的 Julia compat 选最新版本；依赖冲突可能让 candidate 在 `Pkg.add` 时改选版本。
   - 需要时用 Pkg 的 resolver 在临时环境中 dry-run，或接受 `version_changed` 标注。

### P2：架构/可维护性

1. **Backend 抽象缺失**
   - 设计里承诺 `AbstractBackend`，实现中是 `run_job` 直接 `if config.backend == :jobobject`，`win32.jl` 和 `process.jl` 各自返回 `ProcessResult`。
   - 建议抽出：
     ```julia
     abstract type AbstractBackend end
     prepare(backend, job_spec) -> handle
     execute(backend, handle) -> RawExecution
     cleanup(backend, handle)
     ```
     `LocalBackend` 包装 `run_captured`，`JobObjectBackend` 包装 `run_jobobject`；`run_job` 只依赖接口。

2. **`job.jl` 过大（约 420 行）**
   - 同时包含 `Result`/`RunReport`、JSON 序列化、加载、环境、depot、进程调度、分类、清理。
   - 建议拆成：
     - `result.jl`：`Result`、`RunReport`、`result_dict`/`result_from_dict`；
     - `report.jl`：`load_run_results`/`load_run_report`/`write_run_json`；
     - `jobenv.jl`：`job_env`/`job_depot`/registry cache；
     - `run.jl`：`run_job` 生命周期。

3. **环境/depot 策略重复**
   - `job_env`、`resolver_env`、`run_job` 都拼 `JULIA_DEPOT_PATH`；`startswith(key, "JULIA_")` 清理逻辑重复。
   - 建议引入 `DepotLayout`/`clean_julia_env`，让 job、resolver、registry bootstrap 共用。

4. **summary/diff 结果格式化重复**
   - `status_label`/`format_seconds`/`is_success`/结果表逻辑在 `summary.jl` 和 `diff.jl` 各有一套。
   - 建议抽 `src/format.jl`，提供 `status_label`、`result_label`、`format_seconds`、`result_table_row`。

5. **runner 与控制器协议重复**
   - `runner/main.jl` 自己构造 `PackageSpec`，控制器有 `Package` → `PackageSpec` 逻辑（已删除未用的 `package_spec`）。
   - 这是有意的隔离（runner 只依赖 stdlib），但 `job.toml` 字段变更需要两处同步；应在 `docs/job-protocol.md` 固定 schema，并加一个 schema 版本测试。

6. **`WinConfiguration` 与 CLI 构造**
   - 已加 copy constructor；CLI 仍手工解析每个字段。可以把 CLI 映射抽成 `config_from_options` 的纯函数，便于测试。

### P3：性能

1. **每次 `evaluate` 的 registry/plan 开销**
   - `plan_packages` 对 registry 包启动一个 Julia resolver；已有 registry cache 时仍要一次进程启动。
   - 可缓存 `(package list, registry commit, Julia version) -> resolved plan`，在 `root/cache/plans` 下复用。

2. **`cache_info` 深度遍历**
   - `doctor` 调用 `cache_info`，会对整个 `root/cache`（包括 Julia 安装）做 `walkdir`；缓存大时明显变慢。
   - 建议 `cache_info(deep=false)` 只统计 slot，或把 Julia 安装大小与 depot 缓存分开。

3. **`capture_registry` 每个作业复制**
   - 每个 job 结束都 `cp` registry；可以比较 tree hash/mtime，已存在则跳过。

4. **fresh depot 的预编译成本**
   - 默认每作业全新 depot 很干净，但 stdlib/测试依赖会重复预编译；`--cache` 已是 opt-in 缓解。
   - 对 diff 强制 fresh 是正确性优先；未来可用“按配置隔离的 slot”兼顾速度。

### P4：文档/测试

- `DESIGN.md` 约 1.6k 行，部分“M1/M2 尚未实现”描述已经过时；需要以 `PLAN.md`/`README.md` 为状态源，DESIGN 只保留设计决策。
- Windows CI 矩阵目前是 Julia 1.10/1.12；本地验证过 1.10/1.11/1.13，建议加 1.13。
- Job Object fixture 没覆盖 memory limit/process limit 的自动化断言；目前只有手动/ soak 证据。
- diff 没有 flaky 判定；`--retry` 只重试 `:fail`，`crash/kill` 不重试是刻意的，但 diff 报告应标注“可能是资源/超时噪声”。

## 5. 建议的重构顺序

| 顺序 | 重构 | 风险 | 价值 |
|---|---|---|---|
| 1 | Backend 接口 + `ProcessResult` 统一 | 中 | 去掉 `if backend`，为容器/未来后端留缝 |
| 2 | 拆 `job.jl` + `format.jl` | 低 | 降低单文件复杂度，便于 review |
| 3 | `DepotLayout`/`clean_julia_env` | 低 | 消除三处环境策略漂移 |
| 4 | 自动 baseline 缓存 | 中 | diff 可用于持续 PR |
| 5 | 缓存文件锁 + IO 指标 | 中 | 多进程安全、结果完整 |
| 6 | 完整依赖求解/dry-run | 高 | 提高 plan 精度 |

**不建议现在做**：把所有逻辑重写成“通用后端框架”；当前 2.8k 行、单机场景，过度抽象会让调试更难。先做 1–3 的低风险拆分，再决定是否值得。

## 6. 复现/度量命令

```sh
# Linux
JULIA_DEPOT_PATH=$PWD/.deps/depot julia --project -e 'using Pkg; Pkg.test()'

# Windows（WSL 调用原生 Julia）
WIN_JULIA=/mnt/d/env/julia/.julia/juliaup/julia-1.13.3+0.x64.w64.mingw32/bin/julia.exe
"$WIN_JULIA" --startup-file=no --project=D:/env/julia/PkgEvalWin-test \
  -e 'using Pkg; Pkg.test()'
```

## 7. 结论

当前实现已经越过“能跑”的阶段：有真实 Job Object、真实 Windows 测试、真实 soak、可读结果和差分。  
下一阶段的主要风险不是功能缺失，而是 **job 执行层过于集中、backend 抽象名存实亡、diff 的 baseline 复用/缓存并发还不够产品化**。优先做低风险拆分和自动 baseline 缓存，比继续加新后端更划算。
