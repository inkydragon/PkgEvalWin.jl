# PkgEvalWin.jl 实现计划

> 依据：[`DESIGN.md`](DESIGN.md) v0.2（开发机、手动包列表、summary 优先、污染控制 + 可复现性）。
> 状态：M1–M4 已完成（精确 plan/fingerprint/`--cache`/缓存维护/10×4 soak/diff/自动 baseline 缓存）。完整依赖求解、缓存内容哈希、baseline TTL 待做。

## 0. 原则

- 先做**一个能手工验证的闭环**，再扩展并发/缓存/Windows 专用隔离；
- 每一步都有一个可执行验收命令；
- 默认不要求管理员权限、Docker、全局 depot 写入；
- Windows 专用代码用 `Sys.iswindows()` 隔离，非 Windows 上跳过；
- 不在 v1 引入 DataFrames/HTTP；只用 stdlib + JSON3。

## 1. M1：可运行的单包/小批量切片（已完成）

### 1.1 仓库与骨架

- [x] `git init`、`.gitignore`（`.deps/`、测试 depot、运行目录、Manifest）
- [x] `Project.toml`：stdlib + JSON3，Julia 1.10+
- [x] `src/PkgEvalWin.jl` 模块入口
- [x] `src/configuration.jl`：`WinConfiguration`、effective limits、校验
- [x] `src/packages.jl`：`Package`、`name[@version]`/`key=value` 解析
- [x] `src/julia.jl`：current / 本地路径 / juliaup 版本定位
- [x] `src/job.jl` / `src/process.jl`：job 生命周期、目录、env、进程、日志
- [x] `src/evaluate.jl`：批量入口（M1 顺序执行）
- [x] `src/classifier.jl`：exit code + 日志 → status/reason/tags
- [x] `src/summary.jl`：`summary.md` + 控制台表格
- [x] `src/plan.jl`：解析包列表、写 `plan.json`
- [x] `src/doctor.jl` / `src/cli.jl` + `bin/pkgeval-win.jl`：doctor/plan/run/collect
- [x] `runner/main.jl`：沙箱内安装/预编译/测试协议

### 1.2 运行与结果

- [x] 每次运行创建 `runs/<id>/`（runs 可配置到 root）
- [x] 每作业创建 `jobs/<id>/`：depot/home/tmp/work/output/logs
- [x] 作业环境隔离：`JULIA_DEPOT_PATH`、`HOME`/`USERPROFILE`、`TMP`、清理 `JULIA_PROJECT`/`JULIA_LOAD_PATH`
- [x] 子进程超时/日志上限（M1 用本地进程 + 轮询；Windows Job Object 在 M2）
- [x] 失败分类：install/precompile/test/crash/timeout
- [x] `result.json`（内部契约）+ `summary.md` + `logs/<pkg>.log`
- [x] 退出码：0 全通过、1 有失败、2 基础设施、3 参数/plan

### 1.3 验收（已完成）

```sh
# 单元 + fixture 集成测试：36 passed
JULIA_DEPOT_PATH=$PWD/.deps/depot julia --project -e 'using Pkg; Pkg.test()'

# 本地 fixture 包（不依赖 registry）
JULIA_DEPOT_PATH=$PWD/.deps/depot julia --project bin/pkgeval-win.jl \
  run --path test/fixtures/HelloPkg --julia current --root "$PWD/.test-root"
# -> PASS, ~5s

JULIA_DEPOT_PATH=$PWD/.deps/depot julia --project bin/pkgeval-win.jl \
  run --path test/fixtures/FailPkg --julia current --root "$PWD/.test-root"
# -> FAIL / test_failures, ~11s

JULIA_DEPOT_PATH=$PWD/.deps/depot julia --project bin/pkgeval-win.jl \
  run --package Example@0.5.5 --julia current --root "$PWD/.test-root"
# -> PASS, ~19s
```

### 1.4 M1 已知限制

- `:local` 后端只做超时/日志 kill，不限制内存/进程树；Windows 默认使用 `:jobobject`。
- `plan` 不解析 registry 最新版本；`version` 在 run 后从 `Pkg.dependencies()` 读回，`plan.json` 的 `resolved` 为 false（显式版本/本地路径除外）。
- 默认每作业全新 depot；首次运行需要下载 registry，之后从 `root/cache/depot` 复用。
- 不含 TestEnv；`Pkg.test` 的预编译时间计入测试时长。
- `--json` 对 `run` 尚未导出额外格式（`run.json` 始终写）。

## 2. M2：Job Object + 批量（主体已实现）

- [x] `win32/jobobject.jl`：CreateJobObject/limits/accounting/terminate
- [x] `win32/process.jl`：CreateProcessW suspended + assign + resume，stdout/stderr 重定向
- [x] `JobObjectBackend`：内存/进程数/时间/日志/非活动检测
- [x] 批量队列/`--jobs`（并发已实现）
- [x] 重试 `--retry N`（只重试 `:fail`；crash/kill 不重试）
- [x] `--resume`（跳过已完成；`--retry-failed` 重跑未通过）
- [x] 清理：Job handle、工作目录重试基础（Job Object KILL_ON_JOB_CLOSE）
- [ ] 更强的残留检测
- [x] Windows 上 2 包 × 2 并发 + Job Object supervisor fixture 通过
- [x] 10 包 × 4 并发 soak
- [x] Linux 用 LocalBackend 跑同一套 fixture

### 2.1 M2 验收结果（Windows 11，Julia 1.10/1.11/1.13，经 WSL 调用）

```text
Julia 1.10.13 / 1.11.2 / 1.13.3（Windows 11）：Pkg.test() 44 passed each
HelloPkg   PASS
FailPkg    FAIL / test_failures
NoTestsPkg LOAD
Windows Job Object supervisor: 6 passed（timeout/log limit/inactivity）
2 packages × --jobs 2: 并发执行通过
FailPkg + --retry 1: 执行两次，结果 retries=1

10 包 × 4 并发（Windows 11 / Julia 1.13.3，--cache）：
  8 passed, 2 genuine failures, 0 infra errors
  ~4 min, no orphan Julia/cmd from the run
  slot cache ~83 MiB
```

`input_output` 仍为 0：Windows Job Object 的 `IoInfo` 是保留字段，后续用
`GetProcessIoCounters` + 进程树遍历补齐。

## 3. M3：可复现与缓存（主体已实现）

- [x] `plan` 解析精确版本（registry 中与当前 Julia 兼容的最新非 yanked 版本）
- [x] 记录 Julia commit、registry commit、host fingerprint（plan/run/summary）
- [x] `--cache` slot depot（`--clean-cache` 复位）
- [x] 全局环境隔离测试（`JULIA_*`/HOME/TMP 不泄漏，`~/.julia` 无新增）
- [ ] 完整依赖求解（当前只按 Julia compat 过滤；复杂包可能仍需 Pkg resolver）
- [x] 轻量缓存校验、低磁盘自动清理 slot、`--clean-cache`/`cache clean`
- [ ] 缓存内容哈希校验（当前只做可读性/可写性检查）

### 3.1 M3 验收结果

```text
Linux + Windows：Pkg.test() 60 passed（Windows 1.13.3）
plan --package Example -> 0.5.5，plan.json 含 registry_commit/host_fingerprint
run --cache 第二次 -> 4.6s（首次 16.9s）
全局 depot 隔离测试通过
```

## 4. 差分模式（已实现）

- [x] `PkgEvalWin.diff` / `pkgeval-win diff`
- [x] baseline 先运行并解析版本，candidate 使用同一组精确版本
- [x] classification：regression / new_skip / fixed / still_failing / unchanged / version_changed / infra
- [x] `diff.md` + `diff.json` + 退出码（0 无回归、1 有回归、2 infra）
- [x] 回归详情含 baseline/candidate 日志尾部
- [x] `--baseline-run RUN_DIR` 复用已完成的 baseline（手动指定）
- [x] 自动 baseline 缓存：按 Julia/registry/host/config/包内容哈希生成 key，原子写入 `cache/baselines/<key>`
- [x] `--refresh-baseline` / `--no-baseline-cache`
- [ ] baseline 缓存 TTL/容量淘汰

### 4.1 验收

```text
Linux：66 tests passed
Windows 1.13.3：72 tests passed
ConditionalPkg：baseline PASS -> candidate FAIL/test_failures，分类 regression，exit=1
同配置 diff -> unchanged，exit=0
```

## 5. 代码质量 / 重构

- [x] 代码评审文档：[`docs/code-review.md`](docs/code-review.md)
- [x] `run_job` 统一 `finally` 清理、UTF-8 日志截断、diff 缓存隔离、Julia 探测复用
- [ ] Backend 接口抽象
- [x] `job.jl` 拆分（result/jobenv/run/report）+ `format.jl` 去重
- [x] `DepotLayout` / `clean_julia_env` 统一环境策略
- [ ] 缓存跨进程锁
- [x] 自动 baseline 缓存

## 6. 后续（非 v1 必需）

- [ ] 容器后端
- [ ] `to_dataframe` / PkgEval 兼容视图
- [ ] agent skill（`skills/pkgeval-win/SKILL.md`）
- [ ] 全 registry / CI 农场

## 7. 已知取舍

- `plan` 现在解析 registry 精确版本；但只按 Julia compat 过滤，不做完整依赖求解，复杂包仍可能由 Pkg 在 run 时重新求解。
- `--julia <version>` 先查 juliaup 安装目录；找不到就报错并提示用 `current`/本地路径；不自动下载（避免 M1 引入安装器）。
- `:local` 只用 `kill(proc)`，不保证子树；Windows 的 `:jobobject` 用 `TerminateJobObject` 覆盖整棵树。
- 不引入 TestEnv：直接 `Pkg.test`，预编译时间计入测试。
