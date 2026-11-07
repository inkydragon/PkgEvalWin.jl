# PkgEvalWin.jl

在 Windows 上运行 PkgEval 风格包评测的独立实现。目标宿主是开发者 Windows 机器；包集合由用户手动提供；结果面向开发者阅读。

**状态**：M1–M4 已实现（精确 plan / fingerprint / `--cache` / 缓存维护 / diff / 自动 baseline 缓存）。完整依赖求解、容器尚未实现。

- [架构设计（中文）](DESIGN.md)
- [实现计划](PLAN.md)
- [代码评审与重构建议](docs/code-review.md)
- [Issue #326 回复草稿（英文）](docs/issue-326-response.md)

## 快速开始

```sh
julia --project -e 'using Pkg; Pkg.instantiate()'

# 检查环境
julia --project bin/pkgeval-win.jl doctor

# 本地 fixture（不需要 registry）
julia --project bin/pkgeval-win.jl run \
  --path test/fixtures/HelloPkg --julia current --root "$PWD/.pkgevalwin"

# registry 包
julia --project bin/pkgeval-win.jl run \
  --package Example@0.5.5 --julia current --root "$PWD/.pkgevalwin"

# 从 plan 运行
julia --project bin/pkgeval-win.jl plan --package Example --julia current
julia --project bin/pkgeval-win.jl run --plan .pkgevalwin/plans/<plan>.json

# 差分：baseline vs candidate（candidate 使用 baseline 的精确版本）
julia --project bin/pkgeval-win.jl diff \
  --baseline 1.12.7 --candidate pr123 --packages-file packages.txt --jobs 4
```

结果在 `root/runs/<id>/summary.md`、`run.json` 和 `logs/` 下。

## 当前能力

- `doctor`：操作系统、Julia、root、路径长度、资源、继承的 `JULIA_*` 检查；
- `plan`：解析 `--package` / `--packages-file` / `--path`，从 registry 解析精确版本，写含 `registry_commit`/`host_fingerprint` 的 `plan.json`；`--no-resolve` 可离线跳过；
- `run`：每作业独立 depot/home/tmp，`Pkg.add` 或 `Pkg.develop` → `Pkg.test`；Windows 默认 Job Object（内存/进程数/整棵进程树/超时/日志/非活动），`--jobs` 并发、`--retry N`、`--resume`、`--cache`；失败分类和 `summary.md`；
- `collect`：从 run 目录读取失败包和日志尾部；
- `diff`：baseline/candidate 两次评测，按 regression/new_skip/fixed/still_failing/version_changed/infra 分类，输出 `diff.md`/`diff.json`；baseline 默认自动缓存（`--refresh-baseline` 强制重跑，`--baseline-run` 手动复用）；
- fixture：Hello/Fail/NoTests/Conditional，覆盖 pass/fail/load/diff。

## 已知限制

- `:local` 后端只强杀直接子进程，不限制内存/进程树；Windows 默认 `:jobobject`。
- 默认每作业全新 depot；首次运行需要下载 registry，之后复用 `root/cache/depot`。
- 不包含 TestEnv；`Pkg.test` 的预编译时间计入测试时长。
- `input_output` 目前为 0（Job Object 的 `IoInfo` 在 Windows 上不可用），后续用进程树 I/O 补齐。
- 缓存清理没有跨进程文件锁；多进程同时 `cache clean`/run 可能竞争。
- backend 抽象尚未落地；`run_job` 仍有 `if config.backend` 分支。
- `plan` 的版本是“registry 中与当前 Julia 兼容的最新非 yanked 版本”，不是完整依赖求解；复杂包可能仍需在 run 时由 Pkg 重新求解。
- `--cache` 目前是 slot depot 复用 + `--clean-cache` 复位，尚未做内容哈希校验/自动淘汰。
- 自动 baseline 缓存还没有 TTL/容量淘汰；registry/Julia/包/fingerprint 变化会使 key 失效。
- 容器、DataFrame/Nanosoldier 集成、agent skill 都是后续工作。

## 验证规模

- 单元/集成测试：Linux 66、Windows 72（Julia 1.10/1.11/1.13），含 diff regression/fixed/unchanged。
- Windows 10 包 × 4 并发 soak（`--cache`）：8 passed、2 个真实 Windows 失败、0 基础设施错误、无残留进程；清单见 [`validation/soak-packages.txt`](validation/soak-packages.txt)。

Windows 测试方法见 [`docs/windows-testing.md`](docs/windows-testing.md)；已在 Windows 11 + Julia 1.10.13/1.11.2/1.13.3 上跑通 72 个测试。

### Stability and recovery (protocol 2)

`evaluate`, `evaluate_job`, and `diff` accept `classifier=default_classifier`
and `inactivity_check=default_inactivity_check`. These Julia callables execute
in the host. `ClassificationContext` contains the process outcome, runner phase,
requested/actual goal, bounded log, absolute log/evidence paths, and available
resource statistics. Return `Classification(status, reason, tags, retryable)`.
A nonzero exit or supervisor termination cannot be marked successful. Policy
exceptions and invalid returns become non-retryable infrastructure results.
Custom policies disable automatic baseline result caching, with a diagnostic.

`InactivityContext` contains the current `ActivitySample`, up to 64 recent
samples, the last activity baseline, phase, log path, and threshold. Return
`true` to terminate. The default checks log growth and cumulative CPU progress;
unavailable CPU/I/O is `missing`. Hard time limits remain independent.
Windows accounting reports peak **Job memory**, not RSS. The local backend
provides wall/log/inactivity limits and best-effort process group cleanup;
it does not enforce Windows memory or process-count limits.

`--retry N` permits at most N extra attempts in this invocation (default 0),
with delays of 1, 2, 4, … seconds capped at 30. Only transient failures are
retried automatically: network errors, testing/loading timeouts, and explicit
transient launch/I/O errors. Assertions, dependency conflicts, crashes, OOM,
log limits, unknown failures, and policy errors are not automatically retried.
Retries use fresh writable depots. `--resume DIR --retry-failed` manually reruns
all unsuccessful packages while preserving every earlier attempt.

Each attempt has a durable start record, independent log, archived protocol,
phase/exception records, Project/Manifest, and atomic `result.json` under
`attempts/<package>/<number>/`. Results are committed before workdir cleanup.
`run.json` and Markdown are summaries; recovery reads attempts even if those
summaries are absent. Invocation records retain concurrency, retry budget, and
manual retry selection. Unfinished attempts become `interrupted` and restart at
installation. Resume checks package identity/content, Julia identity, and
execution settings; only concurrency, retry budget, and manual retry selection
may change. Protocol 1 data is rejected explicitly and is left on disk.

Runs, planning, diff, registry preparation, and cache mutation serialize across
processes using `root/locks/`. Other runs wait; manual cleanup fails immediately
when the root is busy. Resume also exclusively locks its run directory. Live
PID locks are never reclaimed based only on age. Different roots can run
concurrently. Baseline/candidate execution holds the root lock throughout.
Baseline caches include unambiguous ordered arguments, concurrency, effective
resources, log limit,
retry budget, and protocol/policy versions. Runs with transient or infrastructure
attempts remain available as evidence and are excluded from result caching.

Resource flags include `--log-limit 1MiB`, `--process-limit 256`,
`--inactivity-limit 300s`, and `--min-free-gb 2`. Invalid, duplicate single-value,
conflicting, and inapplicable options are rejected before jobs start.
The unused `precompile` configuration field has been removed: `Pkg.test`
manages its own precompilation. Only the default `registry="master"` semantics
are currently supported.
