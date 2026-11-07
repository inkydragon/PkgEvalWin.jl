# PkgEvalWin.jl

在 Windows 上运行 PkgEval 风格包评测的独立实现。目标宿主是开发者 Windows 机器；包集合由用户手动提供；结果面向开发者阅读。

**状态**：M1 可运行切片 + M2 Job Object 后端已实现（plan / run / 并发 / `--retry` / summary / doctor）。`--resume`、差分、容器尚未实现。

- [架构设计（中文）](DESIGN.md)
- [实现计划](PLAN.md)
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
```

结果在 `root/runs/<id>/summary.md`、`run.json` 和 `logs/` 下。

## 当前能力

- `doctor`：操作系统、Julia、root、路径长度、资源、继承的 `JULIA_*` 检查；
- `plan`：解析 `--package` / `--packages-file` / `--path`，写 `plan.json`；
- `run`：每作业独立 depot/home/tmp，`Pkg.add` 或 `Pkg.develop` → `Pkg.test`；Windows 默认 Job Object（内存/进程数/整棵进程树/超时/日志/非活动），`--jobs` 并发、`--retry N`；失败分类和 `summary.md`；
- `collect`：从 run 目录读取失败包和日志尾部；
- fixture：Hello/Fail/NoTests，覆盖 pass/fail/load。

## 已知限制（M2）

- `:local` 后端只强杀直接子进程，不限制内存/进程树；Windows 默认 `:jobobject`。
- `plan` 不解析 registry 最新版本；实际版本在 run 后记录，`resolved=false`。
- 默认每作业全新 depot；首次运行需要下载 registry，之后复用 `root/cache/depot`。
- 不包含 TestEnv；`Pkg.test` 的预编译时间计入测试时长。
- 还没有 `--resume`；`input_output` 目前为 0（Job Object 的 `IoInfo` 在 Windows 上不可用），后续用进程树 I/O 补齐。
- 容器、差分、DataFrame/Nanosoldier 集成、agent skill 都是后续工作。

Windows 测试方法见 [`docs/windows-testing.md`](docs/windows-testing.md)；已在 Windows 11 + Julia 1.10.13/1.11.2/1.13.3 上跑通 42 个测试。
