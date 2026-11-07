# PkgEvalWin.jl

在 Windows 上运行 PkgEval 风格包评测的独立实现。

当前处于**设计阶段**，尚未开始实现。目标宿主是开发者 Windows 机器；包集合由用户手动提供；结果面向开发者阅读。

- [架构设计（中文）](DESIGN.md)
- [Issue #326 回复草稿（英文）](docs/issue-326-response.md)

## 设计要点

- 独立包，不与 PkgEval.jl 的 Linux 运行时耦合；结果词表/字段尽量对齐；
- 默认后端：Job Objects + 每作业目录，无管理员/无 Docker 也能跑；
- 用 `JULIA_DEPOT_PATH` 多 depot 分层替代 overlayfs；默认每作业全新 depot；
- 输出以 `summary.md` + 控制台表格 + 日志尾部为主，JSON 可选；
- 记录 Julia/registry commit、精确包版本和 host fingerprint，保证可复现；
- v1 只做手动包列表；差分、容器、PkgEval/Nanosoldier 集成作为后续；
- CLI：`doctor / plan / run / collect`。
