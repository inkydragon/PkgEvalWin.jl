# PkgEvalWin.jl 实现计划

> 依据：[`DESIGN.md`](DESIGN.md) v0.2（开发机、手动包列表、summary 优先、污染控制 + 可复现性）。
> 状态：M1 实施中。本文件是执行清单，设计背景以 DESIGN.md 为准。

## 0. 原则

- 先做**一个能手工验证的闭环**，再扩展并发/缓存/Windows 专用隔离；
- 每一步都有一个可执行验收命令；
- 默认不要求管理员权限、Docker、全局 depot 写入；
- Windows 专用代码用 `Sys.iswindows()` 隔离，非 Windows 上跳过；
- 不在 v1 引入 DataFrames/HTTP；只用 stdlib + JSON3。

## 1. M1：可运行的单包/小批量切片（当前）

### 1.1 仓库与骨架

- [x] `git init`、`.gitignore`（`.deps/`、测试 depot、运行目录、Manifest）
- [x] `Project.toml`：stdlib + JSON3，Julia 1.10+
- [ ] `src/PkgEvalWin.jl` 模块入口
- [ ] `src/configuration.jl`：`WinConfiguration`、effective limits、校验
- [ ] `src/packages.jl`：`Package`、`name[@version]`/`key=value` 解析
- [ ] `src/julia.jl`：current / 本地路径 / juliaup 版本定位
- [ ] `src/runner.jl`：job 生命周期、目录、env、进程、日志
- [ ] `src/classifier.jl`：exit code + 日志 → status/reason/tags
- [ ] `src/summary.jl`：`summary.md` + 控制台表格
- [ ] `src/plan.jl`：解析包列表、写 `plan.json`
- [ ] `src/cli.jl` + `bin/pkgeval-win.jl`：doctor/plan/run/collect
- [ ] `runner/main.jl`：沙箱内安装/预编译/测试协议

### 1.2 运行与结果

- [ ] 每次运行创建 `runs/<id>/`（runs 可配置到 root）
- [ ] 每作业创建 `jobs/<id>/`：depot/home/tmp/work/output/logs
- [ ] 作业环境隔离：`JULIA_DEPOT_PATH`、`HOME`/`USERPROFILE`、`TMP`、清理 `JULIA_PROJECT`/`JULIA_LOAD_PATH`
- [ ] 子进程超时/日志上限（M1 用本地进程 + 轮询；Windows Job Object 在 M2）
- [ ] 失败分类：install/precompile/test/crash/timeout
- [ ] `result.json`（内部契约）+ `summary.md` + `logs/<pkg>.log`
- [ ] 退出码：0 全通过、1 有失败、2 基础设施、3 参数/plan

### 1.3 验收

```sh
# 单元测试
JULIA_DEPOT_PATH=$PWD/.deps/depot julia --project -e 'using Pkg; Pkg.test()'

# 本地 fixture 包（不依赖 registry）
julia --project bin/pkgeval-win.jl run --path test/fixtures/HelloPkg --julia current

# summary 可读；失败 fixture 分类正确
julia --project bin/pkgeval-win.jl run --path test/fixtures/FailPkg --julia current
```

## 2. M2：Job Object + 批量（下一步）

- [ ] `win32/jobobject.jl`：CreateJobObject/limits/accounting/terminate
- [ ] `win32/process.jl`：CreateProcessW suspended + assign + resume，stdout/stderr 重定向
- [ ] `JobObjectBackend`：内存/进程数/时间/日志/非活动检测
- [ ] 批量队列/`--jobs`/重试/`--resume`
- [ ] 清理：Job handle、工作目录重试、残留检测
- [ ] Windows 上 10 包 × 4 并发验收；Linux 用 LocalBackend 跑同一套 fixture

## 3. M3：可复现与缓存（后续）

- [ ] `plan` 解析精确版本（registry），`run --plan` 钉定
- [ ] 记录 Julia commit、registry commit、host fingerprint
- [ ] `--cache` slot depot、缓存校验/清理
- [ ] `--resume`、`--retry-failed`
- [ ] 全局环境隔离测试（跑前跑后 `~/.julia` 无变化）

## 4. 后续（非 v1 必需）

- [ ] `diff`（baseline/candidate）
- [ ] 容器后端
- [ ] `to_dataframe` / PkgEval 兼容视图
- [ ] agent skill（`skills/pkgeval-win/SKILL.md`）
- [ ] 全 registry / CI 农场

## 5. 已知取舍（M1）

- `plan` 先记录请求的 spec；精确版本在 `run` 后从 `Pkg.dependencies()` 读回，`plan.json` 标 `resolved=false`；M3 再做真正的解析钉定。
- `--julia <version>` 先查 juliaup 安装目录；找不到就报错并提示用 `current`/本地路径；不自动下载（避免 M1 引入安装器）。
- M1 的 `LocalBackend` 只用 `kill(proc)`，不保证子树；Windows 上 M2 用 Job Object 覆盖。
- 不引入 TestEnv：直接 `Pkg.test`，预编译时间计入测试。
