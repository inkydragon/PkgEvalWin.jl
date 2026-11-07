# PkgEvalWin.jl 架构设计

> 状态：设计讨论稿（v0.2），只讨论设计，不含实现  
> 日期：2026-11-06  
> 参考基线：本地 `~/jl/PkgEval.jl`（master `ee0b6e83`，含 i686 支持）  
> 关联讨论：[JuliaCI/PkgEval.jl#326 — Discussing a Windows backend for PkgEval](https://github.com/JuliaCI/PkgEval.jl/issues/326)  
> 实现状态：M1–M4（精确 plan/fingerprint、local/Job Object、并发/retry/resume、`--cache`、baseline/candidate 差分 + 自动 baseline 缓存）已落地；代码评审见 [`docs/code-review.md`](docs/code-review.md)，进度见 [`PLAN.md`](PLAN.md)。

## 设计输入（已确认）

| 维度 | 结论 | 对设计的影响 |
|---|---|---|
| 宿主 | **开发者 Windows 机器**（Windows 10/11；可能无管理员、无 Docker） | 不依赖容器/服务/驱动；默认低并发、保守资源上限；一条命令启动 |
| 包集合 | **手动提供**（CLI 参数或文件） | 不做全 registry 枚举/农场；registry 只用于解析 UUID/版本；不静默跳过用户显式指定的包 |
| 结果消费者 | **开发者阅读为主**，后续可能接现有工具链 | `summary.md` + 控制台表格 + 日志尾部优先；JSON/DataFrame 兼容作为可选输出，不先做重集成 |
| 威胁模型 | **污染控制 + 可复现性**，不是不可信代码隔离 | Job Object + 每作业目录 + 只读共享缓存；容器/VM/AppContainer 后置为可选 |
| 平台重点 | 先 x86_64 Windows | i686/ARM64 保留架构字段，v1 不承诺 |

这些输入把第一版从“持续农场”收敛为“开发者手里的可信评测器”：**能跑、结果可读、可复现、不污染本机**，比吞吐和强隔离优先。

---

## 0. 结论摘要

1. **做独立包，不做条件编译分支。** PkgEval.jl 的 Linux 假设不只在 `sandbox.jl`，还渗透在评测主循环、`/output` 协议、信号/资源统计、缓存回收和 Julia 安装逻辑里。把 `PkgEvalWin.jl` 作为独立包实现，共享**结果契约**和**运行协议**，比在 PkgEval 里加 `Sys.iswindows()` 干净得多；稳定后再反哺成 PkgEval 的 Windows backend。

2. **默认后端是 “Job Objects + 每作业目录”，不是 “每包一个 Windows 容器”。** 容器后端要有，但它是**强化隔离/可复现性**的可选后端；进程后端才是能在任意 Windows（包括无 Docker、无管理员权限的机器）上跑的核心。两个后端共用同一套调度、缓存、分类和结果模型。

3. **用 Julia 原生的多 depot 语义替代 overlayfs。** `JULIA_DEPOT_PATH = <可写作业 depot>;<只读层>`，让 Pkg 在只读层里“看见”注册表和 artifact，把新写入落到可写层。v1 默认每作业全新 depot、不提升；等 `--cache`/共享层启用时，再通过“成功后提升（promote）”逐步变热。这比在 Windows 上自己实现 CoW 文件系统务实得多。

4. **先正确性，后缓存。** 缓存分三级推进：每作业全新 depot → 每槽位稳定路径 depot → 只读共享 depot + 提升。不要在第一天就做全局共享缓存：Windows 的构建脚本写入、文件锁、pkgimage 重定位问题会先把正确性打穿。

5. **结果先给人看，再给机器读。** 第一版的主输出是 `summary.md` + 控制台表格：哪些包通过/失败、原因、日志尾部、复现命令、实际版本。JSON 是可选的机读副本；PkgEval DataFrame 兼容、Nanosoldier 接入等作为后续增量，不阻塞第一版。

6. **第一优先级是“开发者手动包集合的单包/小批量评测”，不是全生态或 PR 差分。** 用户显式给出包列表，工具负责解析版本、隔离运行、汇总结果；PR 差分是后续自然扩展，不是第一版的前置。

7. **默认面向开发者，agent 是可选入口。** 提供 `doctor / plan / run / collect` 四个非交互命令，JSON 可选、退出码稳定、默认有界；这同时让 AI agent 能安全调用，但不把“agent 优先”凌驾于开发者体验之上。

**对 issue 中“要不要先做每包一个 Windows 容器”的直接回答：**

- **不。** 初始宿主是开发者机器，通常没有 Docker，也不应要求管理员/虚拟化。容器后端保留为未来可选项，用于“环境固定/更强隔离”，而不是第一版依赖。
- 第一版用 **Job Objects + 每作业目录 + 只读共享缓存**：无管理员、无 Docker、无驱动，覆盖污染控制和资源 containment。
- 如果未来要做“可复现的 CI 农场”或跑不可信包，再引入容器后端；backend 接口从第一天留好，避免届时重写调度和结果层。

---

## 1. 问题、目标与非目标

### 1.1 为什么需要 Windows 信号

Julia 的 Linux 信号由 PkgEval/Nanosoldier 覆盖得比较好，但 Windows 是另一条独立的兼容性曲线：

- 动态库加载、DLL 搜索路径、MSVC/UCRT 运行时、`PATH` 长度；
- 文件锁（加载中的 DLL 不能删除/覆盖）、大小写不敏感、260 字符路径、保留文件名；
- 进程模型（无 `fork`、无 POSIX 信号、`Pkg.test` 会再起子 Julia）；
- 平台分支（`Sys.iswindows()`）、路径分隔符、CRLF、控制台编码；
- 大量包在 Windows 上“从来没跑过”，失败原因和 Linux 完全不同。

这些都是 Linux 上的绿/红信号无法替代的。

### 1.2 目标

| 目标 | 说明 |
|---|---|
| G1 手动包集合评测 | 单个或小批量；包名/版本/URL/本地路径由用户显式给出 |
| G2 开发者可读的结果 | `summary.md` + 控制台表格 + 失败日志尾部 + 复现命令 |
| G3 污染控制 | 每作业可写根、只读共享缓存；不写全局 depot/系统目录 |
| G4 可复现 | 记录 Julia commit、registry commit、解析后的包版本、host fingerprint；支持 `plan.json` 回放 |
| G5 开发者体验 | 一条命令；无管理员/无 Docker 也能跑；默认有界；失败可诊断 |
| G6 可扩展 | backend 与结果层留接口，未来可接容器、CI、现有工具链 |

### 1.3 非目标（v1）

- **不做全 registry 自动枚举/持续农场**。包集合由用户手动提供；全量扫描是后续模式。
- **不要求管理员权限、Docker、Windows 服务或内核驱动**。开发机默认没有这些。
- **不先做 DataFrame/Nanosoldier/数据库集成**。先让开发者能读；JSON 作为可选机读副本。
- **不做 Windows 上的 Julia 源码构建**。v1 只消费官方 release、nightly、PR/CI 构建或本地路径。
- **不承诺对抗恶意代码的安全沙箱**。威胁模型是污染控制 + 可复现性；强隔离后置。
- **不模拟 POSIX**。不提供 `fork`、信号、X11、`/proc` 的兼容层；依赖这些的包就应该在 Windows 上失败。
- **不做跨平台时长/内存的绝对可比**。Job Object 与 Linux cgroup 口径不同，只保证同平台内可比。
- **不在 v1 支持 GUI/交互式桌面测试**。

### 1.4 成功标准

- 在一台干净的开发机（无管理员、无 Docker）上，`pkgeval-win run --package Example --julia 1.12.7` 能一次跑通；
- 10 个手动包的运行结束后，开发者能在 `summary.md` 里 1 分钟内看懂“哪些失败、为什么、看哪段日志、怎么复现”；
- 同一命令重复运行（Julia/registry 未变时）得到相同的包版本与 status；
- 运行后全局 `~/.julia` 没有新增包/编译缓存，`root` 之外没有写入，退出后没有残留 Julia 进程；
- 50 包 × 4 并发的 soak 作为 stretch goal：无泄漏、基础设施错误可控。

### 1.5 整体方案对比

| 方案 | 做法 | 优点 | 缺点 | 结论 |
|---|---|---|---|---|
| A. 在 PkgEval 里加 Windows 分支 | `Sys.iswindows()` 分叉主循环/沙箱 | 单一代码库、结果天然一致 | Linux 假设遍布全栈；CI/依赖复杂化；回归风险高 | 不选 |
| B. WSL2 + Linux PkgEval | 在 Windows 上跑 WSL2，Linux Julia | 复用现有 Linux 后端 | 测的是 Linux Julia，不是 Windows 信号；WSL 与原生 Windows 的 DLL/路径/进程模型不同 | 不选（不是 Windows 后端） |
| C. 容器-only | 每包一个 Windows 容器 | 文件系统强隔离、环境固定 | 开发机通常无 Docker；版本匹配；启动/镜像成本 | 未来可选后端 |
| D. 独立包 + 可扩展后端 | 独立 `PkgEvalWin.jl`，Job Object 默认、容器未来可选 | 任意 Windows 可跑；污染控制；迭代独立 | 需要自己实现调度/指标/分类 | **选 D** |
| E. 薄包装 PkgEval 脚本 | 只写 Windows 启动器，复用 `scripts/evaluate.jl` | 起步快 | `/output`、`repr(Configuration)`、`/proc`、信号仍需改 | 作为 M1 过渡可以，不作为目标 |
| F. 全 registry 农场 | 自动枚举、持续跑、接 Nanosoldier | 覆盖广 | 开发机不适合；噪声/资源/维护成本高 | 非 v1 |

方案 D 的关键不是“重写一切”，而是把**可移植的部分（安装/预编译/测试协议）**和**平台相关的部分（隔离/资源/指标/分类）**分开；前者可以逐段移植，后者必须重写。

---

## 2. PkgEval.jl 现有架构（作为参考基线）

### 2.1 执行链

```
evaluate(configs, packages)
 ├─ get_packages(registry)                  # 枚举 registry 包，选最新未 yank 版本
 ├─ Job[config × package]，按依赖数排序     # 提高缓存复用
 ├─ ninstances 个 @async worker
 │   └─ evaluate_job → job_config           # skip/slow/blacklist 调整
 │       └─ evaluate_package
 │           ├─ workdir + 共享缓存挂载
 │           ├─ evaluate_script
 │           │   └─ sandboxed_julia → crun/OCI
 │           │       └─ scripts/evaluate.jl
 │           │           ├─ Pkg.add
 │           │           ├─ 预编译（TestEnv）
 │           │           ├─ load 或 Pkg.test
 │           │           └─ 写 /output/{installed,goal,version,duration,...}
 │           ├─ 超时 / 不活动 / 日志上限监控
 │           ├─ 退出码 + 日志模式 → status/reason
 │           ├─ rsync 把 packages/artifacts/compiled 提升回共享缓存
 │           └─ 清理 workdir
 └─ DataFrame(configuration, package, version, status, reason,
              duration, input_output, peak_rss, log)
```

关键文件与职责：

| 文件 | 职责 | Windows 可复用性 |
|---|---|---|
| `src/PkgEvalCore.jl` | `Configuration`、`Package`、校验、序列化 | 概念可复用，代码需重写/抽取 |
| `src/registry.jl` | registry 获取、包枚举、最新可安装版本 | 大部分可复用（纯 Julia + Pkg） |
| `src/rootfs.jl` | 下载/解包 rootfs artifact | 不需要 |
| `src/julia.jl` | release/nightly/staged/Buildkite/源码构建 | 下载逻辑可参考，平台映射需重写 |
| `src/sandbox.jl` | OCI 配置、overlay/bind、cgroup、Xvfb | 完全重写 |
| `src/evaluate.jl` | 调度、重试、超时、分类、缓存提升 | 调度/分类思想可复用，沙箱与指标重写 |
| `scripts/evaluate.jl` | 沙箱内的安装/预编译/测试协议 | 逻辑可移植，路径/信号/指标需改 |
| `src/utils.jl` | `/proc`、进程树、cgroup、mount | 用 Win32 API 重写 |

### 2.2 结果契约

PkgEval 的 DataFrame 列与语义：

| 列 | 语义 | Windows 对应 |
|---|---|---|
| `configuration` | 配置名 | 同名 |
| `package` | 包名 | 同名 |
| `version` | 实际安装版本（可能 missing） | 同名 |
| `status` | `:test/:load/:fail/:crash/:kill/:skip` | 同名 |
| `reason` | 细分原因（`missing` 或 Symbol） | 同名 + 扩展 tag |
| `duration` | 子进程 CPU 时间（秒） | Job Object 总 CPU 时间 |
| `input_output` | `/proc/pid/io` 的 rchar+wchar | Job/Object IO transfer bytes |
| `peak_rss` | cgroup `memory.peak` | `PeakJobMemoryUsed`（口径不同） |
| `log` | 截断后的完整日志 | 同名（CRLF/ANSI 规范化） |

`reason` 词表按严重性排序（crash → fail → kill → skip），分类优先级不能随意改，否则下游的“最严重原因”聚合会变。

### 2.3 为什么不能直接改 PkgEval

- `sandbox.jl` 生成 OCI 配置，依赖 user namespace、overlayfs、cgroup v2、`crun`；Windows 没有对应物。
- `evaluate_script` 依赖 `/proc` 做进程树、CPU、IO、非活动检测；依赖 POSIX 信号做 `SIGTERM/SIGKILL/SIGUSR1`。
- `evaluate_package` 把 `/output`、`/PkgEval.jl` 写成容器内绝对路径；Windows 上 `/output` 会解析到当前盘符根目录。
- `julia.jl` 用 ELF 头校验架构、用 `.tar.gz` 解包、用 `crun` 跑 Julia；Windows 是 PE + `.zip`/`.tar.gz`。
- `rootfs.jl`、`Xvfb`、`rr`、compiled sysimage 都深度绑定 Linux。
- 测试和 CI 也假设 Linux。

结论：**共享契约，不共享运行时**。可以把 `PkgEvalCore` 的 `Configuration`/`Package`/校验逻辑抽取成未来公共包，但不作为 v1 的前置依赖。

---

## 3. Windows 平台事实与约束

### 3.1 Linux 机制 → Windows 现实

| Linux 机制 | PkgEval 中的用途 | Windows 现实 | 设计后果 |
|---|---|---|---|
| user namespace + mount namespace | 每作业文件系统隔离 | 无等价轻量机制；Job Object 不管文件系统 | 每作业目录 + ACL；强隔离用容器 |
| overlayfs | rootfs/depot 写时复制 | 无原生 overlay；NTFS 硬链接不是 CoW；ReFS block clone 仅 Dev Drive | 多 depot 分层 + 拷贝/提升；容器层作为可选 CoW |
| cgroup v2 (`memory/pids/cpus`) | 内存、进程数、CPU 亲和、峰值 | Job Objects | 逐项映射，口径不同 |
| `/proc/<pid>/{stat,io,children}` | 进程树、CPU、IO、非活动 | Toolhelp32 / Job accounting / `GetProcessTimes` / `GetProcessIoCounters` | 重写指标采集 |
| `SIGTERM` / `SIGKILL` | 优雅/强制终止 | `GenerateConsoleCtrlEvent` 不可靠；`TerminateProcess` / `TerminateJobObject` | 默认强杀；不做优雅退出承诺 |
| `SIGUSR1` | 超时前 dump profile | 无 | 放弃；可选 WER/ProcDump |
| `rr` | 崩溃重放 | 无 | v1 不支持；可选 WER dump |
| Xvfb | 无头 GUI 测试 | 无 X11；Windows GUI 需要交互桌面 | v1 不承诺 GUI |
| `chmod` / uid/gid | 沙箱用户与权限 | ACL / integrity level / AppContainer | 用 ACL；安全边界另说 |
| ELF header | 架构校验 | PE header（`MZ` + `PE\0\0` + Machine） | 重写校验 |
| `/bin/sh` | 沙箱内辅助命令 | `cmd.exe` / PowerShell | 避免依赖 shell |
| `rsync` | 缓存提升 | `robocopy` / `CopyFile` / 原子 rename | 文件锁与重试 |

### 3.2 进程、信号与资源

- **没有 `fork`**：Julia 的 `Pkg.test` 通过 `CreateProcess` 起子 Julia；Job Object 默认让子进程继承，正好覆盖整棵进程树。
- **Job Object 是 Windows 容器资源控制的底层**：内存 `JOB_OBJECT_LIMIT_JOB_MEMORY`、进程数 `ActiveProcessLimit`、CPU 亲和 `JOB_OBJECT_LIMIT_AFFINITY`、`KILL_ON_JOB_CLOSE`。容器只是在这些之上又包了一层镜像/文件系统。
- **嵌套 Job 从 Windows 8 / Server 2012 起支持**：GitHub Actions runner 本身可能已在某个 Job 里，仍然可以给子进程建新 Job；父 Job 的限制会叠加。
- **WMI `Win32_Process.Create` 创建的子进程不会自动进入 Job**（微软文档明确说明）；这是进程后端的真实逃逸口，容器后端可缓解。
- **没有 POSIX 信号**：`Base.kill` 在 Windows 上是 `TerminateProcess`；`Pkg.test` 里依赖 `SIGINT`/`SIGTERM` 的测试在 Windows 上本来就会失败。
- **进程退出码是 32 位 NTSTATUS**：Julia 的 `proc.exitcode` 可能以有符号/无符号形式出现，需要按 `UInt32` 归一化后映射。

### 3.3 文件系统

- **没有 overlayfs**：不要试图在 NTFS 上“模拟” overlay；硬链接会让写入穿透到共享层，junction 只是重定向。
- **文件锁**：加载中的 DLL、打开的文件、杀毒软件扫描都会让删除/覆盖失败；清理必须“重试 + 改名到 trash + 延后删除”。
- **路径长度**：默认 260 字符；长路径需要注册表开关和程序支持；包内深层目录 + depot 路径很容易超限。**根目录尽量短**；开发机默认放用户目录，doctor 负责检查并提供短根建议。
- **大小写不敏感**：包名/文件名大小写冲突、`Project.toml` 与实际文件不一致会暴露问题；这是 Windows 信号的一部分。
- **保留名**：`CON`、`NUL`、`AUX`、`COM1`… 作为文件名会失败；解包第三方 artifact 时可能遇到。
- **CRLF / 编码**：日志统一 `\r\n → \n`；子进程可能输出 OEM 代码页，按 UTF-8 解码并替换非法字节；不要让编码问题污染分类。

### 3.4 Julia on Windows

- 官方发行版是 **`.zip`**（release/nightly），PR 预发布构建是 **`.tar.gz`**（见 §6.2）。
- 平台三元组：`x86_64-w64-mingw32`、`i686-w64-mingw32`；`Sys.ARCH` 为 `:x86_64` / `:i686` / `:aarch64`。
- `Base.julia_cmd()`、`Pkg.test`、`--check-bounds=yes`、`--pkgimages=existing`、`--heap-size-hint` 都可用。
- `Sys.maxrss()` 通过 libuv 的 `uv_getrusage` 实现，Windows 上可用，但只反映当前进程，不含子进程；**以 Job Object 统计为准**。
- `Pkg` 的多 depot 语义是关键：`find_installed` 会遍历所有 depot；registry 放在非主 depot 时按只读使用；`build_versions` 会构建整个闭包中带 `deps/build.jl` 的包（即使该包位于只读 depot）——所以**只读共享包仓库不能包含带 build 脚本的包**（见 §6.4）。
- pkgimage/`.ji` 缓存是否能在不同 depot 根路径间复用，取决于 Julia 版本；1.15 有 `@depot` 重定位机制，旧版本可能仍嵌绝对路径。**必须用实测门禁，不能假设。**

### 3.5 宿主画像：开发者机器

第一版的目标宿主是开发者的 Windows 10/11 机器，而不是服务器或 CI 农场：

- **权限**：可能没有管理员。不能依赖创建本地用户、修改 Defender 排除项、配置防火墙、启用 Windows 功能或安装内核驱动。
- **容器**：可能没有 Docker；即使有，也不应作为第一版前置。
- **资源**：常见 4–16 逻辑核、8–32 GiB 内存；开发者同时开着 IDE/浏览器；默认并发按 CPU/内存自动（最多 4）、内存上限 `min(8 GiB, 50% RAM)`、时间上限 30 分钟，允许显式覆盖。
- **电源/散热**：笔记本可能休眠、降频、合盖；长跑任务要能恢复/重跑，结果要记录中断。
- **安全软件**：Defender 实时扫描会放大文件锁和清理问题；doctor 只给建议，不强制改系统。
- **全局 Julia 环境**：开发者机器上通常已有 juliaup、`~/.julia`、`JULIA_*` 环境变量、startup 文件。**必须隔离**：使用独立 depot、独立 `HOME`/`USERPROFILE`/`TMP`，清理 `JULIA_PROJECT`/`JULIA_LOAD_PATH` 等继承变量，默认 `--startup-file=no`。
- **路径**：用户目录路径可能较长；默认 root 放在用户目录下，doctor 检查总路径长度，超过阈值时建议 `C:\pe`（需要一次管理员创建）。用户名含空格/非 ASCII 时也建议换短根，避免子进程/工具链的编码问题。
- **结果**：本地文件 + 控制台；不依赖服务/数据库；`--keep` 保留现场，默认成功作业清理、失败作业保留日志。

如果未来扩展到 CI/农场，复用同一个进程后端即可；容器后端是那一步的可选项，不是开发机的前置。

### 3.6 威胁模型

第一版明确按以下优先级设计：

1. **污染控制**（最高）：一个包的构建产物、depot 写入、临时文件不能污染另一个包，也不能写开发者的全局 `~/.julia`/系统目录。
2. **可复现性**：同一机器、同一 Julia commit、同一 registry 状态、同一包版本 → 同一结果；结果里记录足够 fingerprint 让开发者判断“为什么这次不一样”。
3. **资源 containment**：内存、进程数、时间、日志、磁盘不能拖垮开发机。
4. **安全性**（不在 v1 范围）：不运行不可信代码；需要时用容器/VM。

---

## 4. 总体架构

### 4.1 分层

```
┌──────────────────────────────────────────────────────────────┐
│ 入口层：CLI / Julia API / Agent Skill                        │
│   pkgeval-win doctor | plan | run | collect                  │
└──────────────────────────────┬───────────────────────────────┘
                               │ RunPlan / Config / Package[]
┌──────────────────────────────▼───────────────────────────────┐
│ 编排层：Scheduler                                            │
│   包枚举 · 版本钉定 · 依赖排序 · 槽位/并发 · 重试 · 跳过表   │
└──────────────────────────────┬───────────────────────────────┘
                               │ Job
┌──────────────────────────────▼───────────────────────────────┐
│ 作业层：JobRunner                                            │
│   工作目录 · depot 组装 · 环境变量 · 启动/监控/收集/清理     │
└───────────────┬──────────────────────────────┬───────────────┘
                │                              │
┌───────────────▼──────────────┐  ┌────────────▼───────────────┐
│ Backend：进程（Job Object）  │  │ Backend：Windows 容器      │
│  - 进程树/资源/指标          │  │  - 镜像/卷/网络/隔离       │
└───────────────┬──────────────┘  └────────────┬───────────────┘
                │                              │
┌───────────────▼──────────────────────────────▼───────────────┐
│ 沙箱内：runner/main.jl（只依赖 stdlib + Pkg）                │
│   activate → add → precompile → load/test → result.json      │
└──────────────────────────────┬───────────────────────────────┘
                               │ 结构化输出 + 日志 + 指标
┌──────────────────────────────▼───────────────────────────────┐
│ 结果层：Classifier + ResultStore                             │
│   status/reason/tags · summary.md · JSON · 日志（DataFrame 后续）│
└──────────────────────────────────────────────────────────────┘
```

### 4.2 组件职责

| 组件 | 职责 | 不做什么 |
|---|---|---|
| `CLI` | 参数解析、doctor、plan、run、collect | 不直接执行包代码 |
| `Scheduler` | 包/配置展开、版本钉定、并发槽位、重试、跳过 | 不关心沙箱实现 |
| `JobRunner` | 单作业生命周期、目录、depot、监控、清理 | 不做全局调度 |
| `Backend` | 创建隔离环境、启动进程/容器、采集指标、强杀 | 不做包管理 |
| `Runner` | 沙箱内安装/预编译/测试，写结构化结果 | 不解析日志做分类 |
| `Classifier` | 退出码 + 结构化结果 + 日志模式 → status/reason/tags | 不改写日志正文 |
| `ResultStore` | 汇总、summary、JSON、日志索引（DataFrame 后续） | 不重新执行 |
| `CacheManager` | 共享层提升、校验、清理、锁 | 不参与单作业失败判定 |

### 4.3 关键不变量

1. **一个作业 = 一个后端隔离单元 + 一个可写根 + 一棵进程树**；控制器进程绝不 `include`/执行被测包代码。
2. **结构化输出优先**：`installed/goal/version/stage` 从文件读，不靠日志猜；日志只用于失败细分和调试。
3. **共享层只读**：作业只能写自己的可写根；共享缓存的写入只发生在作业结束后的“提升”阶段，由控制器执行。
4. **每个限制都有能力检查**：后端不支持内存限制时，`doctor`/启动前就报错或显式降级，不静默忽略。
5. **清理幂等**：无论正常/超时/崩溃/Ctrl-C，作业目录、Job handle、容器、子进程都要能重复清理。
6. **可机读**：每个作业都有 `result.json`；每次运行都有 `run.json`；agent 不需要解析非结构化日志。

### 4.4 数据流（单作业）

```
Package + Config
  → 解析 Julia 安装（release/nightly/pr/local）
  → 获取 registry（只读共享或临时）
  → 分配 slot/workdir
  → 组装 JULIA_DEPOT_PATH / env
  → backend.prepare（Job Object 或 container）
  → 启动 runner/main.jl
  → 监控（时间/非活动/日志/内存/进程数）
  → runner 写 output/*.json
  → backend 收集 exit code + metrics
  → classifier
  → cache promote（成功/失败都按规则）
  → cleanup
  → Result
```

---

## 5. 核心设计决策

### D1：独立包，而不是 PkgEval 的 Windows 分支

**选项**：A) 在 PkgEval.jl 里加平台分支；B) fork 一份改；C) 独立 `PkgEvalWin.jl`，共享契约。

**决定**：C。

**理由**：

- Linux 假设是“结构性”的，不是几个 `if` 能隔离的；分支会让 PkgEval 的 Linux CI 和依赖变复杂。
- Windows 需要自己的进程监督、缓存分层、指标口径和失败分类，迭代节奏不同。
- 独立包可以只依赖 stdlib + Pkg + 少量跨平台库，不必引入 `crun_jll`、`rsync_jll`、rootfs artifact。
- 结果词表和 runner 协议可以对齐，稳定后再做 backend 抽象。

**后果**：调度/分类会有重复代码；用 fixture/契约测试控制漂移，等结果契约稳定后再抽公共 core。

### D2：后端抽象，进程后端优先

**选项**：A) 只做 Job Object；B) 只做容器；C) 抽象 backend，先进程后容器。

**决定**：C。

**理由**：

- 只做 Job Object：v1 的污染控制够用，但未来 CI/不可信代码需要更强隔离。
- 只做容器：开发机通常没有 Docker；容器版本匹配和启动开销也不适合“跑几个包看看”。
- 抽象成本很低（一个 interface + capability 表），却能让同一套调度/结果复用。

**后果**：v1 只实现 `LocalBackend`（调试用）和 `JobObjectBackend`；`ContainerBackend` 留接口，未来按需实现。

### D3：隔离模型：Job Object + 每作业目录，安全沙箱后置

**决定**：

- 每个作业一个 Job Object：内存、进程数、CPU 亲和、`KILL_ON_JOB_CLOSE`、禁止 breakaway。
- 每个作业一个目录树（home/depot/tmp/work/output/logs），ACL/只读属性防误写；这不是安全边界。
- 启用缓存时，共享层只读；作业不能写。
- 容器/AppContainer/restricted token 是未来可选项，不作为 v1 默认。

**理由**：这是开发机上“无管理员、无驱动、无虚拟化”条件下最可靠的组合；也是 Windows 容器内部使用的机制。

**后果**：v1 不承诺文件系统/网络的安全隔离；文档和 doctor 要明确说清楚。

### D4：用多 depot 分层替代 overlayfs

**决定**：`JULIA_DEPOT_PATH = <writable>;<readonly-shared>`，分三级成熟度推进（见 §6.4）。

**理由**：

- Julia/Pkg 原生支持多 depot：读路径遍历所有 depot，写路径落第一个。
- registry 放非主 depot 时按只读使用，正好避免每作业更新 registry。
- artifact 是内容寻址的，天然适合只读共享。
- 包源码的 build 脚本会写入，所以带 `deps/build.jl` 的包不能进只读共享层。
- pkgimage 是否可跨路径复用取决于版本，先用“每槽位稳定路径”规避。

**后果**：需要“提升/校验/清理”逻辑；需要一条规则决定哪些包可共享（见 §6.4.3）。

### D5：进程监督用纯 Julia + Win32 ccall，原生 helper 作为后备

**选项**：A) 纯 Julia `ccall`；B) Rust/C# supervisor；C) PowerShell 包装。

**决定**：A 为 v1；如果 ccall 的稳定性/可维护性不达标，再引入 B。

**理由**：

- 不引入额外工具链，包可以在任意装有 Julia 的 Windows 上运行。
- 需要的能力（`CreateJobObject`、`SetInformationJobObject`、`CreateProcessW`、`QueryInformationJobObject`、`TerminateJobObject`）都是稳定的 Win32 API。
- PowerShell 启动慢、引号/编码坑多，不适合做核心。

**后果**：需要仔细处理结构体布局、命令行 quoting、句柄继承；用 fixture 做压力测试。

### D6：结构化 runner 协议，而不是 `repr(Configuration)`

**决定**：控制器写 `job.toml`，runner 用 stdlib `TOML` 读取；`plan.json`/`result.json` 由控制器用 JSON3 写。

**理由**：

- PkgEval 用 `repr(Configuration)` 传参，要求沙箱内有同版本的 `PkgEvalCore`；Windows runner 不应依赖被测包外的任何包。
- job 文件用 TOML，因为它是 Julia stdlib，runner 不需要 JSON3 或任何额外包；外部的 plan/result 仍用 JSON，方便工具链消费。
- 避免 `Meta.parse`/`eval` 的安全与兼容问题。

**后果**：runner 需要自己的小逻辑；与 PkgEval 的脚本不能直接共用，但可以逐段移植。

### D7：Julia 获取：current / release / nightly / PR / 本地路径；源码构建后置

**决定**：见 §6.2。PR 构建用 GitHub API 解析 head SHA + `julialang-ephemeral-pr` 的 `windows-x86_64.tar.gz`；release/nightly 用官方 `.zip`。

**理由**：覆盖开发者常用的“release/nightly/PR 构建/本地构建”，且不需要 MSVC 工具链；PR 差分模式后续再基于同一套来源实现。

### D8：失败分类：保持 PkgEval 词表，Windows 特有原因进 `tags`

**决定**：`status/reason` 不变；新增 `tags`（如 `:dll_missing`、`:path_too_long`、`:file_locked`、`:windows_unsupported`）。

**理由**：下游聚合按 `status/reason`；新增 reason 会破坏兼容。`tags` 可以多值、可扩展。

### D9：先手动列表，后差分/全量

**决定**：v1 只做“用户显式给包”的 `run`；`diff`（baseline/candidate）和全 registry 是后续模式。

**理由**：开发机的首要问题是“我关心的这几个包在这个 Julia 上怎么样”；差分/全量需要稳定的基线、缓存和调度，先把单包/小批量做扎实。

### D10：Developer-first CLI，agent 可选

**决定**：`doctor / plan / run / collect` 四个命令；默认输出 `summary.md` + 控制台表格；JSON 可选；稳定退出码；默认有界；可 `--resume`。

**理由**：结果首先给开发者读；agent 是同一套 CLI 的消费者，不是另一套接口。先让人类好用，agent 自然可用。

---

## 6. 详细设计

### 6.1 配置模型

```julia
Base.@kwdef struct WinConfiguration
    name::String = "unnamed"

    # Julia 来源
    julia::String = "current"          # current / release / nightly / pr<number> / <sha> / 本地路径
    julia_args::Vector{String} = String[]
    arch::String = "x86_64"            # x86_64；aarch64 留待后续

    # registry：只用于解析 UUID/版本，不做全量枚举
    registry::String = "master"

    # 后端：v1 只支持 :local / :jobobject；容器留接口
    backend::Symbol = :jobobject       # :local / :jobobject
    container_image::Union{Nothing,String} = nothing   # 未来
    container_isolation::Symbol = :process             # 未来

    # 文件系统与缓存
    # 默认放在用户目录下；doctor 会检查总路径长度，过长时建议改到 C:\pe
    root::String = joinpath(homedir(), ".pkgevalwin")
    slot::Union{Nothing,Int} = nothing
    cache_mode::Symbol = :fresh        # :fresh（默认，污染最小）/ :slot（显式启用热缓存）
    shared_depot::Union{Nothing,String} = nothing      # 未来

    # 运行环境
    env::Vector{String} = String[]
    cpus::Vector{Int} = Int[]
    threads::Int = 1

    # 目标与限制（开发机保守默认）
    goal::Symbol = :test               # :test / :load
    precompile::Bool = true
    log_limit::Int64 = 2^20            # 1 MiB
    time_limit::Float64 = 30*60
    memory_limit::Int64 = 0            # 0 = auto: min(8 GiB, 50% 物理内存)
    process_limit::Int = 256
    inactivity_limit::Float64 = 300
    network::Symbol = :inherit         # 未来：:inherit / :none（仅容器）
    keep_workdir::Bool = false
end
```

包集合不在 `WinConfiguration` 里：它是 `run/evaluate` 的显式参数（`Package` 向量），避免把“配置”和“这一次要跑什么”混在一起。

`memory_limit=0` 表示按机器自动：`min(8 GiB, 50% 物理内存)`；`plan`/`doctor` 会显示 effective limits，实际值写进结果。

与 PkgEval `Configuration` 的差异及理由：

| PkgEval 字段 | Windows 处理 |
|---|---|
| `rootfs` | 删除；宿主 OS 即环境，容器镜像另行指定 |
| `uid/gid/user/group/home` | 删除；用 `root` 下目录 + ACL |
| `xvfb` | 删除；v1 不支持 X11 |
| `rr` | 删除；v1 不支持 |
| `compiled` | 删除；v1 不做 sysimage 模式 |
| `swap_limit` | 删除；Windows Job Object 无 swap 控制 |
| `buildflags/buildcommands` | 删除；v1 不做源码构建 |
| `julia_install_dir/julia_binary` | 不暴露；由安装缓存/容器布局内部决定 |

校验前置：`validate(config)` 在下载/建目录前检查 arch、backend 能力（v1 只有 Local/JobObject）、内存/进程/时间上下限、root 路径长度/可写/磁盘、Julia 来源是否可解析。

### 6.2 Julia 安装获取

| 来源 | 解析方式 | 产物 | 备注 |
|---|---|---|---|
| `current`（默认） | 复用启动 PkgEvalWin 的 Julia（`Base.julia_cmd()`/`Sys.BINDIR`） | 本地安装 | 不下载；版本就是当前运行的版本 |
| release `1.12.7` | `versions.json`；构造 `bin/winnt/x64/julia-1.12.7-win64.zip` | `.zip` | 官方文件条目历史上多为 `.exe`，但 zip 端点存在；以 HEAD/下载校验为准 |
| `stable` | `versions.json` 最新正式版 | `.zip` | 排除 prerelease |
| `nightly` | `julia-latest-win64.zip` | `.zip` | 用 `x-amz-meta-build-commit` 记录 commit |
| `pr<number>` | GitHub API 取 head SHA；`julialang-ephemeral-pr` 的 `bin/<sha>/julia-<sha10>-windows-x86_64.tar.gz` | `.tar.gz` | 回退到 legacy `bin/windows/x86_64/julia-pr<n>-windows-x86_64.tar.gz` |
| `<sha>` | 先查 PR/ephemeral；再查 Buildkite artifact；否则明确报错 | 视来源 | v1 至少支持 PR head SHA 与本地构建 |
| 本地路径 | 直接使用 | 目录 | `doctor` 校验 `bin/julia.exe` |

实现要点：

- **`current`**：直接使用 `Sys.BINDIR` 指向的安装（不复制、不下载）；适合“就在当前 Julia 上看看这几个包”。
- **PE 校验**：`MZ` + `e_lfanew` 指向 `PE\0\0`；Machine `0x8664`（x64）、`0x14c`（x86）、`0xAA64`（ARM64）。
- **解包**：`.zip` 用 7z/`Expand-Archive`；`.tar.gz` 用 `Tar`/7z；顶层目录重命名到安装缓存。
- **缓存**：按 `(source, commit, variant, arch)` 存 `<root>\cache\julia\<hash>`；校验 SHA/ETag/commit；损坏时删除重下。
- **优先 juliaup**：如果机器上已有 juliaup 和对应版本/PR channel，直接解析其安装路径，避免重复下载；没有再用官方 zip/tar.gz。`--julia` 同时接受本地路径。
- **运行校验**：`julia.exe --startup-file=no -e 'print(VERSION, ":", Sys.ARCH, ":", Sys.WORD_SIZE)'`，在 Job Object 中运行，避免挂死。
- **bounds-check pkgimages**：如果对应构建提供 `.checkbounds.tar.gz` 配套包，合并；否则第一次预编译 stdlib，接受成本。
- **源码构建**：v1 明确不支持；`doctor` 给出“请提供本地构建或 CI 构建”的提示。
- **老版本 release**：如果 `.zip` 端点不存在，回退到官方 `.exe /S` 静默安装，或明确报错；不要猜压缩格式。
- **GitHub API**：PR/commit 解析优先用 `GITHUB_TOKEN`（无 token 时受 60 次/小时限制，doctor 提示）。

### 6.3 包集合与 registry

**包集合由用户显式提供，不做全量枚举。** registry 仍然需要，但只承担四件事：名称→UUID、版本解析、依赖求解、最新未 yank 版本查询。

内部 `Package` 字段：`name / uuid / version / url / rev / path`；`path` 走 `Pkg.develop`，其余走 `Pkg.add`。

#### 6.3.1 CLI 输入

```text
# 单个/多个包
pkgeval-win run --julia 1.12.7 --package Example --package JSON

# 文件（推荐；一行一个，支持注释和版本）
pkgeval-win run --julia 1.12.7 --packages-file packages.txt

# 本地开发包
pkgeval-win run --julia 1.12.7 --path C:\work\MyPkg

# 指定版本/分支/URL
pkgeval-win run --julia 1.12.7 --package Example@0.5.5
pkgeval-win run --julia 1.12.7 --package Example --rev main
pkgeval-win run --julia 1.12.7 --package Example --url https://github.com/JuliaLang/Example.jl
```

`packages.txt` 格式：

```text
# 一行一个；空行和 # 注释忽略
Example
JSON@0.21.4
MyPkg path=C:\work\MyPkg
SomePkg rev=main url=https://github.com/owner/SomePkg.jl
Quoted path="C:\work\My Pkg"
```

语法：`name[@version]` 后跟可选的 `key=value`（`rev/url/path/uuid`）；值含空格时用双引号。复杂场景直接用 `--package` 重复传入，避免发明完整配置语言。

#### 6.3.2 解析与钉定

- `plan` 解析每个条目：UUID、可用版本、Julia 兼容性；输出 `plan.json`（含精确版本、registry commit、Julia commit、host fingerprint）。当前只按 registry 的 Julia compat 过滤，不做完整依赖求解。
- `run --plan` 使用 `plan.json` 里的精确版本；重新执行 `plan` 才会重新解析。这样“同一条命令跑两次”不会因为 registry 更新而悄悄换版本。

`plan.json` 示例：

```json
{
  "schema": "pkgeval-win-plan/1",
  "julia": {"spec": "1.12.7", "version": "1.12.7", "commit": "..."},
  "registry_commit": "2026-11-01",
  "packages": [
    {"name": "Example", "uuid": "7876af07-...", "version": "0.5.5", "source": "registry"},
    {"name": "MyPkg", "uuid": "...", "path": "C:\\work\\MyPkg", "git_commit": "..."}
  ]
}
```
- 本地路径包用 `Pkg.develop(path=...)` 安装（不是 `Pkg.add`），不钉版本，但记录路径、git commit（如果有）、`Project.toml` 哈希；结果里标注 `version=missing` 或 `path`。
- 解析失败（包不存在、版本无 Windows 兼容、依赖不可解）在运行前报错，不进入沙箱；错误信息给出可用版本/替代建议。

#### 6.3.3 跳过表与时间乘数

- **显式请求的包默认不跳过**。即使用户请求的包在 `windows_skip` 列表里，也只打印警告（原因/来源），仍然运行；`--skip-known-bad` 才跳过。
- `slow` 时间乘数仍然生效（Windows 上预编译/启动更慢）；用户可用 `--time-limit` 覆盖。
- `Packages.toml` 的 `windows_skip` 是“建议列表”，不是静默黑名单；它服务于“我不知道该跑什么”的场景，而不是“我明确要跑这个包”的场景。
- `_jll` 不自动过滤：用户显式列出的 JLL 就测；全量模式（未来）再决定默认策略。

#### 6.3.4 registry 获取

- 优先 `JULIA_PKG_SERVER` 下载 registry 压缩包；失败回退 GitHub checkout；缓存到 `root\cache\registries\<hash>`，只读。
- 启动时记录 registry 的 tree hash/commit；结果里写 `registry_commit`，便于复现。
- 支持 `--registry <path>` 指向本地 registry checkout（开发 registry 时用）。

### 6.4 Depot、缓存与文件系统布局

#### 6.4.1 目录布局

```
<root>\                                 # 默认 %USERPROFILE%\.pkgevalwin；可改到 C:\pe
├─ cache\
│  ├─ julia\<source-hash>\              # 解包后的 Julia 安装
│  ├─ registries\<hash>\General\        # 只读 registry
│  └─ downloads\                        # 压缩包缓存
├─ shared\                               # 可选（--cache / 未来）
│  └─ depot\                            # 只读共享 depot
│     ├─ registries\General\
│     ├─ artifacts\<hash>\
│     ├─ compiled\v1.x\
│     └─ packages\<Name>\<slug>\        # 仅“无 build.jl”的包
├─ slots\                                # 可选（cache_mode=:slot）
│  └─ <n>\                              # 每个并发槽位一个稳定路径
│     ├─ depot\                         # 可写，跨作业保留
│     ├─ home\
│     ├─ tmp\
│     └─ trash\                         # 待删除（文件锁释放后）
└─ jobs\
   └─ <id>\
      ├─ job.toml
      ├─ logs\stdout.log / stderr.log
      ├─ output\                        # runner 写结构化结果
      ├─ work\                          # 测试临时目录
      └─ result.json
```

- **`root` 尽量短**：默认 `%USERPROFILE%\.pkgevalwin`（约 20–30 字符），doctor 检查“root + 最深包路径”的长度；超过阈值时建议 `C:\pe`（需要一次管理员创建）。路径长度是 Windows 上最常见的“非包原因失败”。
- 默认 `cache_mode=:fresh`：作业 depot 在 `jobs\<id>\depot`，结束即删；共享层只含 registry/artifacts（只读）。
- 显式 `--cache` 才使用 `slots\<n>\depot`（稳定路径，利于 pkgimage 复用）或未来的 `shared\depot`。
- `TMP`/`TEMP` 指向作业内 `tmp`，避免包写宿主临时目录；`HOME`/`USERPROFILE` 指向作业 `home`。

#### 6.4.2 缓存成熟度

| 级别 | depot 布局 | 隔离 | 复用 | 适用阶段 |
|---|---|---|---|---|
| L0 `:fresh` | `jobs/<id>/depot` 全新 | 最强（作业间无共享可写状态） | 仅共享只读 registry/artifacts | **v1 默认**，污染控制优先 |
| L1 `:slot` | `slots/<n>/depot` 跨作业保留 | 中（同槽位串行复用） | 包、artifact、compiled 随槽位变热 | `--cache` 显式启用（M3） |
| L2 `:shared` | `jobs/<id>/depot` + `shared/depot` 只读 | 强（共享层只读） | 跨槽位共享 | 未来 CI/农场；需要提升与门禁 |

**为什么 L1 的稳定路径重要**：pkgimage/`.ji` 缓存里可能记录源文件路径；不同作业的 depot 根路径不同会让缓存失效或触发重编译。`slots/<n>/depot` 在槽位生命周期内路径不变，规避了这个问题。容器后端则使用固定的容器内路径，天然稳定。

#### 6.4.3 只读共享包仓库的规则

Pkg 的行为（以 Pkg.jl 源码为准）：

- `find_installed` 遍历**所有** depot，找到即用；
- `download_source` 对已存在的包跳过下载；
- `build_versions` 会为闭包中所有带 `deps/build.jl` 的包执行构建，**即使该包位于只读 depot**。

因此未来的 L2（以及任何只读共享层）的共享包仓库必须遵守：

1. **只放没有 `deps/build.jl` 的包**。带 build 脚本的包永远安装在可写层（作业或槽位），在可写层构建。
2. 包目录按 `Name/<version_slug>` 内容寻址；提升时目标已存在则跳过。
3. 提升前验证：包目录完整、无 `.pid`/锁文件、无未完成的临时文件；提升用“同卷临时目录 + rename”，避免半成品。
4. 如果某个“无 build.jl”的包在预编译时写自己的源码目录（已知有这种情况），只读层会让它失败；把它加入 `not_shareable` 列表，后续作业改为可写层安装。用失败日志 + 目录 mtime 检测。
5. 共享层 ACL 设为只读（`icacls ... /deny` 或只给读权限）；同用户仍可改 ACL，所以这只是“防误写”，不是安全边界。

#### 6.4.4 pkgimage / compiled 缓存

- L0：不共享，每作业冷编译；最稳；**v1 默认**。
- L1：随槽位保留；路径稳定；显式 `--cache` 时的热缓存。
- L2：共享只读 `compiled`；作业启动时 Julia 会在所有 depot 的 `compiled/vX.Y` 中查找，找到即加载，新生成的写可写层；未来 CI/农场。
- **门禁**：在目标 Julia 版本上跑一个“跨路径复用”测试：
  1. 在路径 A 预编译包；
  2. 把 `compiled` 复制到路径 B 的共享 depot；
  3. 在路径 B 的作业中加载，确认没有 “Recompiling stale cache”；
  4. 若失败，L2 只共享 artifacts/packages，不共享 compiled，或改用容器固定路径。
- 不要用 `--compiled-modules=no` 来“解决”缓存问题；那会改变被测行为。

#### 6.4.5 提升（promote）算法

**v1 默认 `:fresh` 不做提升**：作业结束即删除 depot，最干净。只有启用 `--cache`/未来的共享层时，才执行下面的提升；此时无论成功失败（PkgEval 也会保留失败作业装好的包/artifact）：

1. 在作业 depot 中扫描 `packages/`、`artifacts/`、`compiled/`。
2. `packages`：跳过带 `deps/build.jl` 的目录；跳过 `not_shareable`；其余按 `Name/slug` 逐项提升。
3. `artifacts`：按 hash 目录提升；已存在则校验后跳过。
4. `compiled`：仅在 L2 且门禁通过时提升；`--ignore-existing` 语义（不覆盖已有文件）。
5. 提升使用全局 `storage_lock`（进程内）+ 文件锁（跨进程）；失败只告警，不影响作业结果。
6. 定期校验/清理：artifact 哈希校验、损坏隔离、按 LRU/磁盘下限清理；不要删正在被挂载的目录。

#### 6.4.6 为什么不选其他方案

| 方案 | 结论 | 原因 |
|---|---|---|
| NTFS 硬链接农场 | 不用 | 写入会穿透共享副本；包 build 会污染 |
| junction/symlink 指向共享包 | 不用 | 同上；symlink 还需要权限/开发者模式 |
| 每作业安装闭包（v1） | 默认 | 只装本次需要的包，结束即删；I/O 可控，污染最小 |
| ProjFS 用户态 overlay | 未来 | 需要启用 Windows 功能 + 管理员；复杂度高 |
| ReFS block clone | 优化项 | 仅 Dev Drive/ReFS；托管 runner 通常 NTFS |
| 容器可写层 | 容器后端 | 真正的 CoW，但每包启动成本高 |

### 6.5 后端接口

```julia
abstract type AbstractBackend end

struct JobSpec
    id::String
    workdir::String
    command::Cmd
    env::Dict{String,String}
    cwd::String
    limits::Limits          # memory / processes / time / log / cpus
    mounts::Vector{Mount}   # 容器后端使用；进程后端忽略
end

struct RawExecution
    exitcode::UInt32
    timed_out::Bool
    log_limited::Bool
    inactive::Bool
    metrics::Metrics        # cpu_time, peak_memory, io_bytes, wall_time
    backend_error::Union{Nothing,String}
end

capabilities(::AbstractBackend) -> (;
    filesystem_isolation::Symbol,   # :none / :directory / :container
    network_isolation::Bool,
    memory_limit::Bool,
    process_limit::Bool,
    cpu_affinity::Bool,
    requires_admin::Bool,
    requires_docker::Bool,
    startup_latency::Float64,
)

prepare(backend, spec) -> Handle
execute(backend, handle) -> RawExecution
cleanup(backend, handle)
```

`capabilities` 用于：

- `doctor` 报告；
- `validate(config)` 在启动前拒绝不支持的组合；
- 结果里记录后端能力，便于解释差异。

后端选择：

- `:local`：无隔离，仅调试/受信任环境；也用于 CI 里跑 fixture。
- `:jobobject`：默认，v1 的生产后端。
- `:container`：未来；需要 Docker；镜像/隔离模式显式配置。
- 未来：`:appcontainer`、`:sandboxie`、`:vm`。

### 6.6 进程后端（Job Objects）

#### 6.6.1 启动序列

```
CreateJobObjectW(NULL, NULL)
  → SetInformationJobObject(ExtendedLimitInformation, limits)
  → SetInformationJobObject(JobObjectBasicUIRestrictions, ui_limits)   # 可选
  → CreateProcessW(julia.exe, cmdline, ..., CREATE_SUSPENDED |
                   CREATE_NEW_PROCESS_GROUP | CREATE_UNICODE_ENVIRONMENT,
                   STARTUPINFOEX with:
                     - std handles → logs/stdout.log, stderr.log
                     - PROC_THREAD_ATTRIBUTE_JOB_LIST = [job]   # Win10 1607+
                     - PROC_THREAD_ATTRIBUTE_HANDLE_LIST = std handles only)
  → AssignProcessToJobObject(job, process)   # 若未用 JOB_LIST
  → ResumeThread
  → 轮询 WaitForSingleObject(process, 1000) + QueryInformationJobObject
  → 结束：GetExitCodeProcess / TerminateJobObject / CloseHandle
```

- `PROC_THREAD_ATTRIBUTE_JOB_LIST` 可以在创建时就把进程放进 Job，避免“子进程先跑再 assign”的竞态；不支持时退回 `CREATE_SUSPENDED` + `AssignProcessToJobObject` + `ResumeThread`。
- **不要**设置 `JOB_OBJECT_LIMIT_BREAKAWAY_OK` / `SILENT_BREAKAWAY_OK`：默认让所有子进程继承，才能覆盖 `Pkg.test` 的整棵树。
- 设置 `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`：控制器崩溃/退出时，OS 自动杀掉整棵树。

#### 6.6.2 限制映射

| 需求 | Job Object 设置 | 注意 |
|---|---|---|
| 内存上限 | `JOB_OBJECT_LIMIT_JOB_MEMORY` + `JobMemoryLimit` | 限制的是**提交内存**，不是 working set；Julia 可能以 `OutOfMemoryError`/NTSTATUS 失败，而非被“OOM kill” |
| 单进程内存 | `JOB_OBJECT_LIMIT_PROCESS_MEMORY` + `ProcessMemoryLimit` | 可选；与 job 上限独立 |
| 进程数 | `ActiveProcessLimit` | 超限时 `CreateProcess` 失败；测试会报错，需要 tag |
| CPU 亲和 | `JOB_OBJECT_LIMIT_AFFINITY` + `Affinity` | 只覆盖一个 processor group（>64 核需要 group-aware，v1 文档化限制） |
| 优先级 | `PriorityClass` | 可选，默认不改 |
| 时间上限 | 控制器定时器 + `TerminateJobObject` | Job 自带 `PerJobUserTimeLimit` 也可选，但 wall-clock 语义更直观 |
| 日志上限 | 轮询日志文件大小 + 杀进程 + 截断 | 文件重定向比 pipe 简单，见 §6.6.4 |
| 非活动 | 轮询 `TotalUserTime+TotalKernelTime` 与 `IoInfo` 增量 | 睡眠/等锁的测试会被判非活动，和 Linux 行为一致 |
| 峰值内存 | `PeakJobMemoryUsed` / `PeakProcessMemoryUsed` | 文档说 `PeakJobMemoryUsed` 是“当前关联进程”的峰值；已退出子进程可能不计入，需在结果里注明 |
| CPU 时间 | `TotalUserTime + TotalKernelTime`（100ns） | 包含已退出进程，适合 `duration` |
| IO 字节 | `IoInfo.ReadTransferCount + WriteTransferCount`（或 `GetProcessIoCounters` 汇总） | 与 Linux `rchar+wchar` 口径不同，不可跨平台比较 |

建议同时给 Julia 传 `--heap-size-hint=<0.75 * effective_memory_limit>`，让 GC 在撞上 Job 硬上限前更积极；这不是必须，但能减少“硬 OOM 直接 abort”的噪声。

#### 6.6.3 指标采集

```julia
# 伪代码
acct = QueryInformationJobObject(job, JobObjectBasicAccountingInformation)
ext  = QueryInformationJobObject(job, JobObjectExtendedLimitInformation)
cpu  = (acct.TotalUserTime + acct.TotalKernelTime) / 1e7
io   = ext.IoInfo.ReadTransferCount + ext.IoInfo.WriteTransferCount
peak = ext.PeakJobMemoryUsed
```

- `duration` 用 `cpu`；另存 `wall_duration`。
- `peak_rss` 用 `peak`；若为 0，回退到 runner 自报的 `Sys.maxrss()`（仅当前进程）。
- `input_output` 用 `io`；若为 0/不可用，回退到 runner 自报的 `GetProcessIoCounters` 汇总。
- 每次轮询记录 `ActiveProcesses`、`TotalProcesses`，用于诊断“进程风暴”。

#### 6.6.4 输出捕获：文件重定向 vs 管道

**决定：v1 用文件重定向。**

- `CreateProcessW` 的 `STARTUPINFO` 指定 `hStdOutput`/`hStdError` 为作业目录中的文件句柄，`STARTF_USESTDHANDLES`。
- 好处：不需要把 Win32 pipe 包成 Julia `IO`；控制器崩溃后日志还在；实现简单；`Pkg`/C 库的缓冲行为最终都会 flush。
- 代价：不能实时流式读取；用 1s 轮询文件大小实现 log limit；`--follow` 用 tail 实现。
- 注意：子进程可能继承其他可继承句柄；用 `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` 只允许 std handles。

如果后续需要实时输出，再改成匿名管道 + `uv_pipe_open`，但不要在 v1 同时做两套。

#### 6.6.5 终止与清理

```
正常退出：WaitForSingleObject → GetExitCodeProcess → 读日志/结果 → 关闭 job handle
超时/日志/非活动：TerminateJobObject(job, KILL_EXIT_CODE) → 等待 → 关闭
Ctrl-C：对所有活动 job 调 TerminateJobObject → 等待 → 清理
```

- 先尝试 `GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid)`（可选），2–5 秒后仍存活则强杀；v1 可以直接强杀，避免控制台事件的不确定性。
- 关闭 job handle 后，`KILL_ON_JOB_CLOSE` 会兜底。
- 删除作业目录：先 `chmod`/ACL 放宽，再重试 `rm`；失败则 `move` 到 `slots\<n>\trash\<id>`，下次启动清理。
- 记录 `orphan` 检查：作业结束后 `QueryInformationJobObject` 的 `ActiveProcesses` 应为 0；不为 0 则告警并强杀。

#### 6.6.6 限制与已知问题

- **WMI 逃逸**：`Win32_Process.Create` 创建的子进程不进 Job；无法在进程后端完全阻止。需要强隔离时用容器。
- **服务/计划任务**：包如果注册 Windows 服务或计划任务，可能逃出 Job；这类包应加入 Windows skip 列表。
- **嵌套 Job 的父限制**：CI runner 的 Job 可能已经限制了内存/进程数；子 Job 只能更严，不能更宽。
- **>64 逻辑核**：`Affinity` 是单 group 掩码；v1 在 `doctor` 里检测并提示，不做 group-aware 调度。
- **Job handle 泄漏**：每个作业必须 `CloseHandle`；用 RAII/finally，soak 测试检查句柄数。

### 6.7 容器后端（未来可选）

#### 6.7.1 定位

容器后端解决两个进程后端解决不了的问题：

1. **文件系统强隔离**：容器可写层是真正的 CoW，作业结束即丢弃；
2. **环境一致性**：镜像固定 OS/运行时/Julia，减少“宿主差异”噪声。

它不解决“每包启动成本”，所以默认按**每作业一个容器**实现，但允许后续演进为“每槽位长驻容器 + 内部 Job Object”。

#### 6.7.2 镜像

```dockerfile
# 以 windows-2022 为例；windows-2025 用 ltsc2025
FROM mcr.microsoft.com/windows/servercore:ltsc2022

# 可选：VC++ 运行库、Git、7z
# Julia 推荐从宿主机只读挂载（见下），这样同一镜像可服务所有 Julia 版本；
# 也可以按 Julia 版本烤进镜像，但不要同时维护两份。
WORKDIR C:\work
```

- 镜像按 Julia 版本/commit 打 tag，并记录 digest；结果里写 digest。
- 镜像体积大（servercore 基础 ~5 GB 量级），CI 要预热/缓存；不要把“拉镜像”算进单包时间。
- 镜像内不放 registry/包缓存；通过只读卷挂载，保持镜像通用。
- Julia 可以烤进镜像，也可以像下面这样从宿主机只读挂载；二选一，不要同时维护两份。

#### 6.7.3 运行

```text
docker run --name pe-<id> --label pkgeval.job=<id> --isolation=process
  --memory <bytes> --cpus <n>
  -v C:\pe\jobs\<id>:C:\work
  -v C:\pe\slots\<n>\depot:C:\pe\depot
  -v C:\pe\shared:C:\pe\shared:ro
  -v C:\pe\cache\julia\<hash>:C:\julia:ro
  -e JULIA_DEPOT_PATH=C:\pe\depot;C:\pe\shared
  -e PKGEVAL_OUTPUT=C:\work\output
  --network <default|none>
  <image> C:\julia\bin\julia.exe C:\work\runner.jl C:\work\job.toml
```

- **固定容器内路径**（`C:\pe\depot`）让 pkgimage 缓存跨作业可复用。
- 挂载 per-slot 可写 depot：容器层丢弃，但槽位缓存保留；兼顾隔离与热缓存。
- `--network none` 仅适用于“依赖已预热、可离线安装”的场景；首次安装需要网络。v1 默认 `default`，把网络隔离列为后续能力。
- `--pids-limit` 在 Windows 容器上没有与 Linux cgroup 对等的稳定开关；进程数限制由容器内 runner 自己建 Job Object，或接受不限制。
- Docker CLI 退出码 125（daemon/参数错误）必须映射为**基础设施错误**，不能算包失败；126/127 也要区分。
- 容器清理：不要用 `--rm` 后才发现要读日志；默认保留容器，`docker logs`/`docker cp` 后再 `docker rm -f`。启动时按 label 清理上次残留。

#### 6.7.4 版本匹配矩阵

| 宿主 | 可用隔离 | 镜像 |
|---|---|---|
| Windows Server 2022 | process | `ltsc2022` |
| Windows Server 2025 | process | `ltsc2025` |
| Windows 11 Pro/Enterprise | process（预览）/ Hyper-V | 对应 Server 镜像；Hyper-V 需启用 |
| Windows 11 Home | 通常不支持容器 | 不推荐 |
| GitHub `windows-2022` | process（Docker + 缓存镜像） | `ltsc2022` |
| GitHub `windows-2025` | process | `ltsc2025` |

`doctor` 检查：`docker info` 的 `OSType`、`Isolation`、宿主 build、镜像 digest；不匹配时拒绝启动或提示 `--isolation=hyperv`（并说明托管 runner 不支持）。

#### 6.7.5 何时用容器

- 需要强隔离（第三方/不受信包）；
- 需要固定宿主环境做回归对比；
- CI 上已有稳定 Docker + 镜像缓存；
- 能接受每作业 1–3 秒以上的启动开销。

否则优先 Job Object 后端。

#### 6.7.6 其他 Windows 隔离方案

| 方案 | 优点 | 问题 | 结论 |
|---|---|---|---|
| Windows Sandbox | 系统自带、一次性桌面 | 仅 Pro/Enterprise；交互式登录；启动慢；难自动化 | 不作为后端 |
| Sandboxie-Plus | 用户态应用沙箱、无需 VM | 内核驱动；许可证；Julia JIT/子进程兼容性未知；CI 安装复杂 | 实验后端（未来） |
| AppContainer | 系统能力、无需管理员 | 文件系统/网络默认拒绝；JIT/DLL/子进程/ACL 兼容性风险高 | 实验后端（未来） |
| Hyper-V VM | 最强隔离、可快照 | 分钟级启动；托管 runner 不支持嵌套虚拟化；镜像管理重 | 自托管/未来 |
| WSL2 | 复用 Linux 后端 | 测的是 Linux Julia，不是 Windows 信号 | 非目标 |

### 6.8 沙箱内 runner 协议

#### 6.8.1 `job.toml`

```toml
schema = "pkgeval-win-job/1"
id = "20261106-191500-abc123"
goal = "test"
precompile = true
julia_args = ["--check-bounds=yes"]

# Windows paths use literal TOML strings to avoid backslash escaping.
output_dir = 'C:\pe\jobs\20261106-191500-abc123\output'
work_dir   = 'C:\pe\jobs\20261106-191500-abc123\work'

[package]
name = "Example"
uuid = "7876af07-990d-54b4-ab0e-23690620f79a"
version = "0.5.5"
```

TOML 是 Julia stdlib，runner 因此在最小 Julia 安装和未来容器里都不需要额外依赖；`plan.json`/`result.json` 只在控制器侧用 JSON3。

#### 6.8.2 输出

`output/` 下：

| 文件 | 内容 |
|---|---|
| `installed` | `true/false` |
| `goal` | 实际目标 `:test` / `:load`（无测试时降级） |
| `version` | 安装到的版本（缺失则 missing） |
| `stage.toml` | 各阶段状态/耗时/错误类型（可选） |
| `result.json` | runner 视角的最终结果（可选，控制器以 exit code + 上述文件为准） |
| `seal_graph.toml` 等 | v1 不需要；为未来 seal/derive 预留 |

`stage.toml` 示例：

```toml
[install]
ok = true
seconds = 3.2

[precompile]
ok = true
seconds = 41.7

[test]
ok = false
seconds = 12.1
kind = "test_failures"
```

#### 6.8.3 runner 规则

- **只依赖 stdlib + Pkg**，不 `using PkgEvalWin`；这样它能在最小 Julia 安装和容器里跑。
- 所有路径来自 `job.toml`/env，不写死 `/output`、`/PkgEval.jl`。
- 安装：`Pkg.activate(; temp=true)` → `Pkg.add(spec)`；失败写 `installed=false` 并退出非零。
- 版本：从 `Pkg.dependencies()` 取；stdlib 特殊处理（不可指定版本）。
- 无测试：`Base.find_package` + 检查 `test/runtests.jl`，没有则降级 `:load`。
- 预编译：v1 默认直接 `Pkg.test`，让 Pkg 自己处理测试环境（预编译时间计入测试，接受这点误差）；如果 job depot 里能低成本安装 `TestEnv`，再启用“测试依赖预编译”，匹配 `Pkg.test` 的 CLI flags（`--check-bounds=yes`、inline）。
- 测试：`Pkg.test(name; julia_args)`；`--pkgimages=existing` 等由控制器传入。
- 退出码：0 成功；非零失败；具体分类由控制器做，但 runner 可在 `stage.json` 里给出 `kind` 帮助。
- 日志：直接写 stdout/stderr；不要自己截断（控制器负责）。
- 不修改 `JULIA_DEPOT_PATH` 之外的目录；不写注册表/系统目录。

#### 6.8.4 与 PkgEval `scripts/evaluate.jl` 的差异

| 项 | PkgEval | PkgEvalWin |
|---|---|---|
| 配置传递 | `repr(Configuration)` + `eval` | `job.toml`（stdlib TOML） |
| 输出路径 | `/output` | `job.output_dir` |
| runner 位置 | 挂载 `/PkgEval.jl` | 复制/挂载到作业目录 |
| 依赖 | 沙箱内 `PkgEvalCore` | 无，纯 stdlib |
| 指标 | 读 `/proc`、cgroup | 控制器 Job Object；runner 只报阶段耗时 |
| 信号 | `SIGTERM/SIGKILL/SIGUSR1` | 控制器强杀 Job |
| 测试环境 | `Pkg.activate(; temp=true)` | 相同 |
| TestEnv | 必需 | 可选；v1 不硬依赖，避免额外包 |

### 6.9 资源、超时与指标

| 维度 | 采集 | 强制 | 备注 |
|---|---|---|---|
| 时间 | 控制器 `time()` | 定时器 → `TerminateJobObject` | 含安装+预编译+测试；PkgEval 的 `time_limit` 也是总时长 |
| CPU | Job `TotalUserTime+KernelTime` | 不做 CPU 配额（v1） | `duration` |
| 内存 | `PeakJobMemoryUsed` | `JobMemoryLimit` | 口径与 cgroup 不同 |
| 进程数 | `ActiveProcesses` | `ActiveProcessLimit` | 超限 → 测试失败/tag |
| IO | `IoInfo` | 不强制 | 仅统计 |
| 日志 | 文件大小轮询 | 超限杀进程+截断 | 保留完整日志到 `.log.gz`，`log` 列截断 |
| 非活动 | CPU/IO 增量 | 超时杀进程 | 默认 300s；预编译/长安装可能误判，按阶段调整 |
| 磁盘 | `GetDiskFreeSpaceExW` | 低于下限清理/拒绝 | 作业目录大小采样 |

**时间语义**：PkgEval 的 `duration` 是 CPU 时间，`time_limit` 是 wall clock；Windows 保持同样区分，另加 `wall_duration`。

**非活动检测的坑**：Windows 上 Julia 可能在等待子进程/网络/文件锁，CPU 和 IO 都不动；300s 默认值对大多数包够用，但对大型预编译可能太短。设计：预编译阶段用更长的窗口（如 900s），测试阶段 300s；或按 `stage.json` 心跳更新。v1 先统一 300s，用 `slow` 乘数/配置覆盖。

### 6.10 失败分类

#### 6.10.1 退出码

| 退出码（UInt32） | 含义 | status/reason |
|---|---|---|
| `0` | 成功 | `:test` / `:load` |
| `1` | Julia 测试失败/一般错误 | `:fail` + 日志细分 |
| `0xC0000005` | Access violation | `:crash/:segfault` |
| `0xC0000409` | Fail-fast / stack buffer overrun | `:crash/:abort` |
| `0xC00000FD` | Stack overflow | `:crash` + tag `:stack_overflow` |
| `0xC0000135` | DLL not found | `:fail/:binary_dependency` |
| `0xC0000139` | Entry point not found | `:fail/:binary_dependency` |
| `0xC0000017` | No memory | `:kill/:resource_limit` |
| `0xC0000142` | DLL init failed | `:fail/:binary_dependency` |
| 控制器强杀码（自定义） | 超时/日志/非活动/取消 | `:kill` + 对应 `:time_limit` / `:log_limit` / `:inactivity` |
| Docker 125/126/127 | 基础设施/命令错误 | 基础设施错误，不算包 |

实现：先按 `UInt32(exitcode)` 归一化；若 Julia 返回有符号值，用 `reinterpret`/`% UInt32`。

#### 6.10.2 日志模式（Windows 增补）

| 模式 | reason/tag |
|---|---|
| `could not load library` / `The specified module could not be found` / `DLLNotFoundException` | `:binary_dependency` |
| `The filename or extension is too long` / `ENAMETOOLONG` | `:fail` + tag `:path_too_long` |
| `Access is denied` / `Permission denied` / `EACCES` | `:fail` + tag `:permission_denied` |
| `being used by another process` / `EBUSY` | `:fail` + tag `:file_locked` |
| `OutOfMemoryError` / `cannot allocate memory` | `:kill/:resource_limit` 或 `:crash` + tag `:oom` |
| `StackOverflowError` | `:crash` + tag `:stack_overflow` |
| `not supported on this platform` / `Sys.iswindows` 分支报错 | `:fail` + tag `:windows_unsupported` |
| `Could not resolve host` / `connection refused` / `SSL` / `timed out` | `:fail/:network` |
| `Package ... does not have ... in its dependencies` | `:fail/:missing_dependency` |
| `Package ... not found in current path` | `:fail/:missing_package` |
| `Failed to precompile` | `:fail/:precompile` |
| `Method overwriting is not permitted` | `:fail/:method_overwriting` |
| `Test Failed` / `Some tests did not pass` + `0 errored` | `:fail/:test_failures` |
| `Error During Test` | `:fail/:test_errors` |

保留 PkgEval 的日志覆盖规则：如果日志里有 `Testing completed after`，即使被 kill 也覆盖为成功；`Loading completed after` 同理；`(Loading|Testing) failed after` 覆盖为 fail。

#### 6.10.3 分类顺序

1. 后端/基础设施错误（Docker 125、Job 创建失败、磁盘满）→ 运行级 `RunError`，不写成包结果。
2. 控制器主动 kill（超时/日志/非活动/取消）→ `:kill` + 原因。
3. 退出码映射（crash / 资源 / DLL）。
4. 结构化 `installed=false` → `:skip/:uninstallable`。
5. 日志模式（按 PkgEval 优先级）。
6. 默认 `:fail/:unknown`。
7. 覆盖规则（测试完成/失败标记）。

**基础设施错误与包失败必须分开**：否则 Windows runner 的 Docker/磁盘问题会污染“包兼容性”数据。

### 6.11 调度、重试与跳过

- API：`evaluate(config, packages; jobs, retry, plan)`，`packages` 由调用方显式给出；不调用 `get_packages` 枚举 registry。
- 版本：`plan` 阶段解析并钉定精确版本；`run` 默认使用 `plan.json`，`--latest` 才重新解析。多配置时按所有配置都兼容的版本取交集；若做不到，在 plan 阶段报错，不静默换版本。
- 排序：依赖数降序（先跑依赖多的，暖缓存）；失败则 shuffle。
- 并发：默认 `max(1, min(4, Sys.CPU_THREADS, floor(RAM/4GiB)))`；每个槽位一个作业；`--jobs` 覆盖。内存准入 `effective_memory_limit * jobs <= 0.7 * host`；超了拒绝启动并提示降低 `--jobs`/`--memory`。
- CPU 亲和：默认不绑定（开发机还有其他程序）；`--pin-cpus` 才启用。`threads` 默认 1，避免和 IDE/浏览器抢核。
- 重试：默认只重试 `:fail` 一次；`--retry N` 覆盖；crash/kill 不重试（与 PkgEval 一致）；重试使用全新 depot（`cache_mode=:fresh`），避免缓存污染。
- 跳过：显式请求的包**默认不跳过**；如果在 `windows_skip` 列表里只打印警告和原因。`--skip-known-bad` 才跳过。
- 断点续跑：`--resume results.json`，按 `(configuration, package, version)` 跳过已完成；`--retry-failed` 只重跑失败。
- 取消：Ctrl-C → 停止取新作业 → 终止所有活动 Job → 汇总已完成的；已完成的 `result.json` 保留。
- 进度：控制台显示“完成/总数 + 当前包 + ETA”；`--json-progress` 输出行分隔 JSON（agent/脚本可选）。

`blacklist`/`important`/`_jll` 这类 PkgEval 农场策略不在 v1：包是用户手选的，工具没有资格替用户决定“这个包不重要”。

### 6.12 结果模型

**输出优先级**（开发机场景）：

1. 控制台摘要 + `summary.md`：人读，默认；
2. 每包日志文件：排障；
3. `--json`：可选的 `run.json`/汇总导出，供脚本/后续集成（每个作业内部的 `result.json` 始终写，作为控制器契约）；
4. PkgEval 兼容 DataFrame：后续增量，不阻塞 v1。

#### 6.12.1 单作业结果

```json
{
  "schema": "pkgeval-win-result/1",
  "id": "20261106-191500-abc123",
  "configuration": "release",
  "package": "Example",
  "version": "0.5.5",
  "status": "test",
  "reason": null,
  "tags": [],
  "duration": 12.34,
  "wall_duration": 45.6,
  "input_output": 12345678,
  "peak_rss": 734003200,
  "exitcode": 0,
  "backend": "jobobject",
  "julia": {"spec": "1.12.7", "version": "1.12.7", "commit": "..."},
  "registry_commit": "...",
  "host": {"os": "Windows 11", "build": "26100", "arch": "x86_64"},
  "stages": {"install": {"ok": true, "seconds": 3.2}, "...": {}},
  "log": "...truncated...",
  "log_path": "logs/Example.log.gz",
  "retries": 0
}
```

#### 6.12.2 运行级结果

```json
{
  "schema": "pkgeval-win-run/1",
  "run_id": "...",
  "started_at": "...",
  "finished_at": "...",
  "configs": [{"name": "release", "julia": "1.12.7"}],
  "packages": ["Example", "..."],
  "host": {"fingerprint": "..."},
  "backend_capabilities": {"memory_limit": true, "filesystem_isolation": "directory"},
  "counts": {"test": 80, "fail": 12, "crash": 3, "kill": 2, "skip": 3},
  "results": ["results/Example.json"]
}
```

`host.fingerprint` 由 OS build、arch、CPU 数、内存、Julia commit、registry commit、backend 类型/镜像 digest 等字段哈希得到；差分时如果 fingerprint 不同，报告要显式标注“环境不同”。

#### 6.12.3 PkgEval 兼容视图（后续）

第一版不引入 DataFrames 依赖；等 JSON schema 稳定、确实有人消费时，再提供 `to_dataframe`/PkgEval 兼容视图：

```julia
DataFrame(
  configuration = ...,
  package = ...,
  version = ...,
  status = ...,
  reason = ...,
  duration = ...,
  input_output = ...,
  peak_rss = ...,
  log = ...,
)
```

额外列通过 `metadata`/单独 JSON 提供，不破坏 `PkgEval` 消费者的 `select`/`groupby`。

#### 6.12.4 日志

- 每作业 `logs/<package>.log.gz` 存捕获到的完整日志（通常略超 `log_limit` 即被杀）；`log` 字段截断到 `log_limit`。
- 规范化：`\r\n → \n`；去掉 ANSI；把 `<root>\jobs\<id>`、`<root>\slots\<n>` 替换为 `<workdir>`/`<depot>`；把用户名替换为 `<user>`（便于分享/对比）。
- 保留失败阶段的关键尾部（最后 200 行）在 `summary` 里，agent 不用解压全部日志。
- 磁盘保护：如果日志文件因缓冲/编码原因超过 `log_limit * 10`，仍强杀并截断；正常情况下 log limit 在 `log_limit` 附近生效。

#### 6.12.5 `summary.md`（第一版的主界面）

```markdown
# PkgEvalWin run 2026-11-06 21:30

Julia 1.12.7 (commit abc1234) · registry 2026-11-01 · Windows 11 26100 · 8 jobs

## 结果

| 包 | 版本 | 状态 | 原因 | 墙钟 | 峰值内存 | 日志 |
|---|---|---|---|---|---|---|
| Example | 0.5.5 | ✅ test | | 42s | 310 MB | logs/Example.log.gz |
| Foo | 0.3.1 | ❌ fail | test_failures | 1m12s | 1.2 GB | logs/Foo.log.gz |
| Bar | 1.0.0 | 💥 crash | segfault | 8s | 220 MB | logs/Bar.log.gz |

3 packages: 1 passed, 1 failed, 1 crashed. 0 infra errors.

## 失败详情

### Foo (test_failures)
复现：`pkgeval-win run --julia 1.12.7 --package Foo@0.3.1`
日志尾部：
...
```

- 默认只把失败/崩溃/超时的日志尾部放进 summary；通过包的详情折叠或省略。
- 每个失败条目都带**可复制的复现命令**和实际解析版本。
- 结尾列“环境提示”：长路径未开启、Defender 开启、root 路径长度、是否使用了缓存。

#### 6.12.6 退出码

| 码 | 含义 |
|---|---|
| 0 | 所有请求的包都通过（`test`/`load`） |
| 1 | 有包失败/崩溃/超时（结果仍然有效） |
| 2 | 基础设施错误（无法启动 Julia、磁盘满、Job 创建失败） |
| 3 | 参数/plan/预检失败（包不存在、版本不可解、root 不可写） |

### 6.13 Doctor / 预检

`pkgeval-win doctor [--json]` 在开发机上检查（不要求管理员/Docker）：

| 检查 | 失败后果 |
|---|---|
| Windows 版本/edition/build | 记录 fingerprint；不阻断 |
| 管理员权限 | 仅记录；不要求 |
| `root` 路径长度/可写/磁盘 | 拒绝启动或建议换短根 |
| 长路径开关 | 警告；建议短根 |
| 内存/CPU | 计算安全 `--jobs` 建议 |
| Julia 来源/版本/PE | 拒绝对应配置 |
| registry 可达性/缓存 | 警告/回退 |
| 全局 `JULIA_*`/startup/depot | 警告；运行时会隔离 |
| Defender 实时扫描/排除项 | 警告（性能/文件锁） |
| 残留进程/临时目录 | 提供 `--cleanup` |
| Docker/容器 | 仅在显式请求容器后端时检查 |
| 网络/代理/包服务器 | 记录 |

输出示例：

```json
{
  "ok": true,
  "checks": [
    {"name": "path_length", "ok": true, "level": "info", "detail": "root=C:\\Users\\me\\.pkgevalwin (27 chars); longest planned path ~ 210"},
    {"name": "julia_env", "ok": false, "level": "warn", "detail": "JULIA_PROJECT is set; it will be cleared for jobs"},
    {"name": "long_paths", "ok": false, "level": "warn", "detail": "LongPathsEnabled=0; deep packages may fail"}
  ],
  "suggestions": ["Use --root C:\\pe to shorten paths", "Close other memory-heavy apps or lower --jobs"]
}
```

### 6.14 CLI 契约与 Agent Skill（可选）

第一版 CLI：

```text
pkgeval-win doctor  [--json]
pkgeval-win plan    --julia <spec> (--package NAME | --packages-file FILE | --path DIR) [--json plan.json]
pkgeval-win run     --plan plan.json [--jobs N] [--json] [--keep]
pkgeval-win collect --run <run-dir> [--only failed] [--out logs/]
pkgeval-win cache   [--clean] [--all] [--json]
pkgeval-win diff    --baseline SPEC --candidate SPEC --packages-file FILE
```

- `diff`（baseline/candidate）作为后续命令，不进入 v1 必需路径。
- `run` 也支持直接传 `--package/--packages-file/--path`，内部先隐式 `plan`。
- `collect` 默认从 `run` 目录读 `summary.md`/结果；`--json` 时从 `run.json` 读。

Agent skill 是可选薄层，不改变核心契约。如果提供 `skills/pkgeval-win/SKILL.md`，至少包含：

- **触发场景**：在 Windows 开发机上跑指定包、验证某个 Julia 版本/PR 的 Windows 兼容性、收集失败日志。
- **必做**：先 `doctor`；再 `plan`；把 plan 给用户确认（尤其是版本/包数）；再 `run`；读 `summary.md`。
- **默认有界**：最多 10 个包、30 分钟、1 GiB 日志；超过要用户确认。
- **禁止**：不要绕过 `doctor`/plan 跑不可信包；不要修改系统目录；不要静默改包版本。
- **输出约定**：命令、退出码、run 目录、失败摘要（包/原因/日志尾部）。

退出码见 §6.12.6。

---

## 7. 端到端流程

### 7.1 单包

```
pkgeval-win run --package Example --julia 1.12.7
  → doctor（缓存结果）
  → plan：解析 UUID/版本/依赖，写 plan.json
  → 解析/复用 Julia 安装
  → 获取 registry（只读）
  → 创建 jobs/<id>/ 与 job.toml
  → Job Object（内存/进程/时间；默认不绑核）
  → julia.exe runner\main.jl job.toml
      → Pkg.add(Example)
      → 预编译（Pkg.test 内建；可选 TestEnv）
      → Pkg.test(Example)
      → 写 output/*
  → 控制器读 output + exit code + Job metrics
  → 分类 → 日志 + 结果 + summary
  → 默认删除作业目录；失败日志保留；--keep 保留现场
```

### 7.2 批量

```
plan（解析手动包列表/版本钉定/依赖排序）
  → 队列 + N 个 worker（默认 min(4, CPU)）
      → 每个 worker: 取作业 → 单包流程 → 结果入队
  → 失败重试一次（fresh depot）
  → 汇总：counts、按 reason 分组、慢包、基础设施错误
  → summary.md（主输出）+ 可选 run.json + 日志索引
```

### 7.3 差分（已实现）

```
diff --baseline release --candidate pr123 --packages packages.txt
  → 先跑 baseline（可复用历史结果）
  → 再跑 candidate（同包版本、同配置）
  → 比较 (package, version) 的 status/reason
  → 分类：new_failure / fixed / still_failing / infra
  → summary.md：回归列表 + 日志尾部 + 复现命令
```

差分的关键：**同一包版本**。实现上先跑 baseline，再把 baseline 解析出的精确版本作为 candidate 的 pin；如果 candidate 仍解析到不同版本，报告标注 `version_changed`，不要把依赖升级误判为 PR 回归。`--baseline-run` 可以复用手动保留的 baseline 运行结果；默认的自动 baseline 缓存按 Julia/registry/host/config/包内容哈希命中 `cache/baselines/<key>`，并原子写入。

---

## 8. 目录结构与 API

```
PkgEvalWin.jl/
├─ Project.toml
├─ README.md
├─ DESIGN.md
├─ docs/
│  └─ issue-326-response.md
├─ src/
│  ├─ PkgEvalWin.jl
│  ├─ configuration.jl
│  ├─ julia.jl                 # current/release/nightly/pr/local 获取
│  ├─ registry.jl              # registry 解析（UUID/版本，不枚举）
│  ├─ depot.jl                 # depot 分层、提升、校验、清理
│  ├─ scheduler.jl             # evaluate / 重试 / 队列
│  ├─ jobrunner.jl             # 单作业生命周期
│  ├─ classifier.jl            # 退出码 + 日志 → status/reason/tags
│  ├─ results.jl               # summary / JSON（DataFrame 后续）
│  ├─ diff.jl                  # baseline/candidate 差分
│  ├─ cache.jl                 # 缓存统计/校验/清理
│  ├─ doctor.jl
│  ├─ backends/
│  │  ├─ abstract.jl
│  │  ├─ local.jl
│  │  ├─ jobobject.jl
│  │  └─ container.jl          # 未来占位
│  └─ win32/
│     ├─ job.jl                # CreateJobObject / limits / accounting
│     ├─ process.jl            # CreateProcessW / handles / wait
│     ├─ filesystem.jl         # ACL / 长路径 / 清理
│     └─ metrics.jl            # CPU/IO/memory
├─ runner/
│  ├─ main.jl                  # 只依赖 stdlib + Pkg
│  └─ README.md
├─ bin/
│  └─ pkgeval-win.jl
├─ skills/                     # 可选
│  └─ pkgeval-win/SKILL.md
└─ test/
   ├─ runtests.jl
   ├─ fixtures/                # 见 §11
   ├─ conformance.jl           # 各后端同一套断言
   └─ soak.jl
```

公共 API：

```julia
using PkgEvalWin

config = WinConfiguration(; julia="1.12.7", backend=:jobobject)
packages = [Package(; name="Example"), Package(; name="JSON", version=v"0.21.4")]

report = evaluate(config, packages; jobs=4)   # 返回 RunReport
result = evaluate_job(config, packages[1])    # 单作业

# 差分
# report = PkgEvalWin.diff(baseline_config, candidate_config, packages; jobs=4)
```

返回：`RunReport`（含 `Vector{Result}`、summary 路径、日志索引、基础设施错误）；PkgEval 兼容 DataFrame 作为后续 `to_dataframe`。

v1 依赖尽量少：stdlib（`Pkg`、`TOML`、`Dates`、`Random`、`UUIDs`、`SHA`、`Downloads`）+ `JSON3` 用于 `plan.json`/`result.json`；job 文件用 TOML，不引入 DataFrames/HTTP。

---

## 9. 里程碑与验收

| 阶段 | 交付 | 验收（可执行） |
|---|---|---|
| M0 规格 | 本文 + fixture 列表 + `plan.json` schema + doctor 检查表 | 设计评审通过；schema/术语定稿 |
| M1 单包 | `plan` + `:local` 后端 + runner + summary/日志 | 开发机上 `run --package Example` 通过；失败 fixture 分类正确；summary 可读 |
| M2 手动批量 | 队列/`--jobs`/重试 + Job Object + 清理 | 10 包、`--jobs 4`、无管理员/无 Docker；无残留进程；summary 完整 |
| M3 可复现 | `plan.json` 钉定 + fingerprint + `--resume` + 全局 env 隔离 | 同命令两次版本/status 一致；全局 `~/.julia` 无新增；`--resume` 跳过已完成 |
| M4 缓存（已实现） | `--cache` slot depot + 校验/清理 | 第二轮明显加速；`--clean-cache` 可复位；无跨作业污染 |
| M5 差分（已实现） | `diff` + baseline 复用 + 可选容器后端 | 对真实 PR 产出可复现回归报告；容器 conformance 若做则通过 |
| M6 集成（未开始） | 稳定 JSON schema + `to_dataframe` + agent skill | 一个外部消费者/agent 能按文档完成 10 包任务 |

每个里程碑都必须有**可执行的验收命令**，不能只写“实现完成”。M1–M4 + diff 已实现；M5 的容器部分与 M6 按实际需求推进。

### 9.1 第一个可运行切片的实现顺序

1. `Project.toml` + `WinConfiguration`/`Package` + 路径/限制校验（不跑任何东西）。
2. `plan`：解析 `--package/--packages-file/--path`，查 registry，写 `plan.json`；先在控制台打印解析结果。
3. `runner/main.jl`：读 `job.toml`，`Pkg.activate(temp=true)` → `Pkg.add` → `Pkg.test`，写 `output/*`。
4. `LocalBackend`：直接起 Julia（不建 Job），打通 `job.toml` → 日志 → `result.json`。
5. `summary.md` + 控制台表格：先让结果可读，再谈资源限制。
6. `JobObjectBackend`：在 Local 的同一接口下加 Job Object、超时/日志/内存限制和清理。
7. 再逐步加入 `--cache`、`diff`、容器、DataFrame 集成（`--cache` 与 `diff` 已实现）。

这个顺序保证每一步都有一个能手工验证的产物，而不是先搭一个“完整但跑不起来”的框架。

---

## 10. 风险与缓解

| 风险 | 影响 | 缓解 |
|---|---|---|
| Windows 文件锁/Defender 导致清理失败 | 磁盘增长、后续作业失败 | 重试 + trash + 排除项（可选）+ 定期清理；doctor 检查 |
| 笔记本休眠/降频/合盖 | 作业中断、计时失真 | 作业可重跑；记录中断；`--time-limit` 保守；支持 `--resume` |
| 全局 `JULIA_*`/startup/`~/.julia` 污染 | 结果不可复现、污染开发环境 | 独立 depot/HOME/TMP；清理继承的 `JULIA_PROJECT`/`JULIA_LOAD_PATH`；`--startup-file=no` |
| 内存限制语义与 Linux 不同 | OOM 分类不稳 | 用 `--heap-size-hint`；同时看退出码/日志/Job 峰值；tag `:oom` |
| pkgimage 跨路径不可复用 | 缓存无效、变慢 | L1 稳定槽位路径；容器固定路径；门禁测试 |
| 带 build.jl 的包写入只读共享层 | 安装失败 | 共享层排除 build 包；`not_shareable`；失败重试到可写层 |
| 路径过长 | 解包/编译失败 | 默认用户目录 + doctor 长度检查；可选短根 `C:\pe`；tag `:path_too_long` |
| Job Object 逃逸（WMI/服务） | 资源泄漏 | 文档化；容器后端（未来）；避免跑会注册服务的包 |
| 磁盘空间不足 | 作业失败、缓存损坏 | 启动前检查；失败作业日志限额；`--clean` |
| 包在 Windows 上大面积失败 | 结果噪声 | 每个失败都给 reason/日志尾部；known-bad 只警告不静默跳过 |
| GUI/X11 包 | 必然失败 | 文档说明；用户可显式排除 |
| 编码/CRLF 污染分类 | 误判 | 统一 UTF-8/CRLF 规范化；fixture 覆盖 |
| 32/64 位、ARM64 | 覆盖不全 | v1 x86_64；PE 校验预留 arch；后续扩展 |

---

## 11. 测试策略

### 11.1 Fixture 包

| fixture | 行为 | 期望 |
|---|---|---|
| `WinHello` | 简单 `@test true` | `:test` |
| `WinFail` | `@test false` | `:fail/:test_failures` |
| `WinError` | `error("boom")` | `:fail/:test_errors` |
| `WinNoTests` | 无 `test/runtests.jl` | `:load` |
| `WinHang` | `sleep(3600)` | `:kill/:inactivity` 或 `:time_limit` |
| `WinLogFlood` | 无限打印 | `:kill/:log_limit` |
| `WinOOM` | 分配大数组 | `:kill/:resource_limit` 或 `:fail` + tag `:oom` |
| `WinSpawnStorm` | 递归起子进程 | 进程数限制；无残留 |
| `WinCrash` | `ccall(:abort)` / 非法指令 | `:crash/:abort` 或 `:segfault` |
| `WinDLLMissing` | `ccall((:no_such, "no_such.dll"), ...)` | `:fail/:binary_dependency` |
| `WinPathLong` | 创建深层路径 | tag `:path_too_long` |
| `WinFileLock` | 打开文件不关，尝试删除 | tag `:file_locked` |
| `WinBuild` | `deps/build.jl` 写文件 | 可写层成功；`--cache` 时不提升带 build 的包 |
| `WinPrecompileWrite` | 预编译时写源码目录 | v1 可写层正常；启用共享层时 `not_shareable` 不提升 |
| `WinStdlib` | 标准库包 | 正确处理 |
| `WinGlobalEnv` | 依赖全局 `JULIA_PROJECT`/`~/.julia` | 运行后全局环境无变化；作业内可见正确 depot |

### 11.2 后端 conformance

同一组 fixture 在 `:local` / `:jobobject` 上跑（`:container` 未来加入），断言：

- status/reason/tags 一致（允许后端能力差异）；
- 清理后无残留进程/Job；
- 指标存在且单调合理（peak > 0，duration > 0）；
- 日志规范化一致；
- 限制触发时 `timed_out/log_limited/inactive` 标志正确。

### 11.3 开发机 soak

- 30–50 个手动包 × 4 并发 × 2 轮（典型开发机）；
- 记录：成功率、基础设施错误率、p50/p95 时长、磁盘增长、缓存命中、句柄数、残留进程；
- 目标：无泄漏；第二轮在 `--cache` 下明显加速；基础设施错误可控。
- 100+ × 8 作为未来 CI/农场的 stretch，不作为 v1 验收门槛。

### 11.4 正确性与可复现性

- 选 10 个包，手工 `Pkg.test` 对照 `PkgEvalWin` 的 status；
- 同一条 `run --plan` 重复两次，确认版本/status/registry commit 一致；
- 确认作业前后全局 `~/.julia` 与系统临时目录没有新增；
- 对已知 Windows 回归的 Julia PR，确认未来的 `diff` 能报出（M5）。

### 11.5 测试矩阵

- Windows 10 22H2、Windows 11 23H2/24H2（开发机）；
- 无管理员权限、无 Docker、Defender 开启的“最差环境”；
- Julia 1.10 LTS、1.12、nightly；
- 可选：未来 CI 的 `windows-2022/2025` 与自托管 runner。

---

## 12. 与 PkgEval.jl 的集成路径

### 12.1 短期（M0–M3）：独立

- `PkgEvalWin.jl` 不依赖 `PkgEval.jl`；
- `windows_skip`/`slow` 是建议表，不追求与上游 `Packages.toml` 完全同步；
- 结果先保证开发者可读；JSON schema 稳定后再谈严格兼容；
- 用 fixture 防止行为漂移。

### 12.2 中期（M4+）：结果层集成

- 等 JSON schema 稳定后，提供 `to_dataframe`/PkgEval 兼容视图；
- 或在 PkgEval 的 DataFrame 里加 `platform` 列，合并 Windows/Linux 结果；
- 不需要改 PkgEval 运行时。

### 12.3 长期：backend 抽象

如果 Windows 后端稳定，提议 PkgEval.jl 做以下重构：

```julia
# PkgEval.jl
abstract type AbstractBackend end
evaluate_job(backend::AbstractBackend, config, pkg) -> Result
```

- 把 `Configuration` 的公共字段抽到 `PkgEvalCore`；
- Linux 后端封装现有 `sandbox.jl`/`evaluate.jl`；
- `PkgEvalWin` 实现 `WindowsBackend`；
- `evaluate` 按 `Sys.iswindows()` 或显式 `backend` 选择。

**不要**在 PkgEvalWin 稳定前推动这个重构；先用结果契约证明兼容。

---

## 13. 开放问题

已确认：宿主是开发机；包集合手动提供；结果先给开发者读；威胁模型是污染控制 + 可复现性。仍需确认：

1. **Windows 版本范围**：只 Windows 11，还是也要 Windows 10 22H2？是否需要 Windows Server（未来 CI）？
2. **Julia 获取偏好**：优先复用 juliaup 已安装版本，还是自己下载并缓存？是否要支持 `pr<number>`/本地构建？
3. **包列表格式**：纯文本一行一个是否够用？是否需要 TOML/JSON 承载 `version/rev/url/path` 等字段？
4. **默认限制**：自动并发（最多 4）、`min(8 GiB, 50% RAM)`、30 分钟是否符合开发机预期？`--jobs/--memory/--time-limit` 的覆盖方式是否够用？
5. **缓存策略**：默认 `:fresh`，`--cache` 是否足够？是否需要“按包集合”维度的缓存？
6. **summary 内容**：当前设计（表格 + 失败详情 + 复现命令 + 日志尾部）是否够用？是否需要 HTML/终端彩色输出？
7. **后续集成**：最可能接的是 Nanosoldier、看板、还是 PR 评论机器人？这决定 JSON schema 的稳定点。
8. **skip 表维护**：`windows_skip` 由谁维护、多久更新一次？是否接受“只警告不跳过”？
9. **runner 脚本复用**：移植 PkgEval 的 `scripts/evaluate.jl`（fork）还是重写？许可证/同步成本如何？
10. **架构范围**：只 x86_64，还是也要 i686/ARM64？

---

## 14. 对 issue #326 的讨论要点

### 14.1 我同意什么

- PkgEval 保持 Linux-only 是合理的；Windows 是独立信号，不应把 Linux 主线拖进跨平台泥潭。
- 新包 `PkgEvalWin.jl` 是正确的起点；稳定后再考虑作为 PkgEval 的 Windows backend。
- 初始宿主是开发者机器、包集合手动提供、结果先给人读；这决定了第一版应优先“能跑、可读、可复现”，而不是农场吞吐。
- “让 AI agent 去跑”是现实需求，但前提是**一条命令 + 机读结果 + 有界资源**；否则 agent 只会制造更多噪声。

### 14.2 对“先做每包一个 Windows 容器”的回答

**不建议第一版做容器，尤其当初始宿主是开发者机器时。** 具体理由：

1. **可用性**：开发机通常没有 Docker；Windows 容器还需要版本匹配的镜像。Job Objects 在所有受支持 Windows 上都有，且不需要管理员/驱动。
2. **成本**：servercore 镜像数 GB；每包容器启动 + 镜像层 + 卷挂载，对“跑 10 个包看看”的开发场景是过度设计。
3. **能力**：Windows 容器有 `--memory`/`--cpus`，但没有与 Linux `--pids-limit` 对等的稳定开关；进程树清理最终仍靠 Job Object。
4. **收益**：容器真正解决的是“文件系统 CoW + 环境一致性”，这两点对未来的**可复现回归农场**有价值，所以它是 M5+ 的可选目标，不是 v1 的前置。
5. **组合最优**：如果未来做 CI，容器负责环境/强隔离，Job Object 负责单包资源/进程树；两者不是替代关系。

| 维度 | Job Object（进程后端） | Windows 容器 |
|---|---|---|
| 文件系统隔离 | 每作业目录 + ACL；不是安全边界 | 容器可写层 CoW；强 |
| 网络隔离 | 无（v1） | 可 `--network none`（安装阶段需网络） |
| 内存/CPU | 原生 Job 限制 | Docker 映射到 HCS/Job，能力受版本影响 |
| 进程数 | `ActiveProcessLimit` | 无与 Linux `--pids-limit` 对等的稳定开关 |
| 启动开销 | 与直接起 Julia 接近 | 容器创建/启动约 1–3s+，不含镜像拉取 |
| 前置条件 | 任意受支持 Windows | Docker + 宿主/镜像版本匹配 |
| CI 可用性 | 任意受支持 Windows | 未来；托管 runner 非稳定契约 |
| 吞吐（100+ 包） | 高 | 中/低（每包一个容器时） |
| 调试 | 直接看目录/日志 | `docker logs` / `docker cp` / 容器内 shell |
| 适用 | **v1 默认、开发机** | 未来 CI、强隔离、固定环境 |

如果未来目标是“在 CI 上快速拿到 PR 的 Windows 结果”，容器-first 也能跑通；但架构上仍应把 backend 抽象出来，避免被 Docker 绑死。

### 14.3 建议的迭代路径（对应 issue 评论）

1. **可读的 CLI**：`doctor/plan/run/collect`，summary + 日志；单包/小批量，无隔离也能用。
2. **可靠 runner**：Job Object + 内存/进程/时间/日志上限 + 清理。
3. **可复现**：`plan.json` 钉定版本、记录 Julia/registry commit、隔离全局环境。
4. **批量**：手动列表 + 并发 + 重试 + 断点续跑。
5. **可选缓存**：`--cache` slot depot，验证无污染后再谈共享层。
6. **后续**：差分、容器、AppContainer/Sandboxie/Hyper-V、Nanosoldier 集成；用 conformance 套件保证行为一致。

### 14.4 希望社区反馈的问题

已确认：宿主是开发机；包集合手动提供；结果先给开发者读；威胁模型是污染控制 + 可复现性。希望继续讨论：

- 需要支持哪些 Windows 版本（10/11/Server）？
- Julia 版本获取偏好：juliaup 复用 vs 自己下载？是否需要 `pr<number>`？
- 包列表格式（纯文本 vs TOML/JSON）和默认限制（jobs/内存/时间）。
- summary 的内容和风格是否满足开发者阅读？
- 未来最可能接哪个工具链（Nanosoldier/看板/PR 机器人）？
- `windows_skip` 列表由谁维护？是否接受“只警告不跳过”？
- 是否愿意参与 runner 脚本移植/测试？

（可直接使用的英文回复草稿见 [`docs/issue-326-response.md`](docs/issue-326-response.md)。）

---

## 附录 A：Linux → Windows 移植清单

| PkgEval 代码/机制 | Windows 替代 | 备注 |
|---|---|---|
| `rootfs.jl` + Debian/Fedora | 宿主 Windows / 容器镜像 | v1 宿主即环境 |
| `build_oci_config` | Job Object + CreateProcessW | 或 Docker |
| `OverlayMount` | 多 depot + 可写层 | 无内核 overlay |
| `BindMount` | 目录/Junction/容器卷 | 只读共享用 ACL |
| cgroup memory/pids/cpus | Job Object limits | 口径不同 |
| `process_tree` / `/proc` | Toolhelp32 / Job accounting | 无 `/proc` |
| `recursive_kill` | `TerminateJobObject` | 强杀 |
| `cpu_time` / `io_bytes` | Job accounting / `GetProcessIoCounters` | 统计口径不同 |
| `peak_rss` (cgroup) | `PeakJobMemoryUsed` | 不含 page cache |
| `SIGUSR1` profile | 无 | 放弃 |
| Xvfb | 无 | GUI 不支持 |
| `rr` | 无 | 可选 WER dump |
| ELF 校验 | PE 校验 | Machine 字段 |
| `.tar.gz` rootfs/Julia | `.zip` / `.tar.gz` | 7z/Tar |
| `rsync` 提升 | `robocopy`/`CopyFile` + rename | 文件锁重试 |
| `/output` | `PKGEVAL_OUTPUT` | runner 读 JSON |
| `/PkgEval.jl` | 作业目录内 runner | 不挂载仓库 |
| `chmod` | `icacls`/ACL | 安全边界有限 |
| `LANG=C.UTF-8` | 代码页/UTF-8 捕获 | 子进程可能 OEM |
| `readlink`/symlink | Junction/无 | 包内 symlink 可能失败 |

## 附录 B：退出码与日志速查

| 现象 | 判定 |
|---|---|
| `0xC0000005` / `signal (11): Segmentation fault` | crash/segfault |
| `0xC0000409` / `signal (6): Abort` | crash/abort |
| `0xC00000FD` / `StackOverflowError` | crash/stack_overflow |
| `0xC0000135` / `could not load library` | fail/binary_dependency |
| `0xC0000017` / `OutOfMemoryError` | kill/resource_limit |
| `The filename or extension is too long` | fail + `:path_too_long` |
| `Access is denied` | fail + `:permission_denied` |
| `being used by another process` | fail + `:file_locked` |
| `Test Failed` + `0 errored` | fail/test_failures |
| `Error During Test` | fail/test_errors |
| `Testing completed after` | 覆盖为成功（若被 kill） |
| `(Loading 或 Testing) failed after` | 覆盖为 fail |

## 附录 C：参考资料

- [PkgEval.jl](https://github.com/JuliaCI/PkgEval.jl) / [issue #326](https://github.com/JuliaCI/PkgEval.jl/issues/326)
- [Windows Job Objects](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects)
- [JOBOBJECT_EXTENDED_LIMIT_INFORMATION](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_extended_limit_information)
- [JOBOBJECT_BASIC_ACCOUNTING_INFORMATION](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_basic_accounting_information)
- [Windows 容器资源控制](https://learn.microsoft.com/en-us/virtualization/windowscontainers/manage-containers/resource-controls)
- [Windows 容器版本兼容性](https://learn.microsoft.com/en-us/virtualization/windowscontainers/deploy-containers/version-compatibility)
- [GitHub 托管 runner](https://docs.github.com/en/actions/using-github-hosted-runners/about-github-hosted-runners)
- [Windows 2022 runner 镜像（Docker/缓存镜像）](https://github.com/actions/runner-images/blob/main/images/windows/Windows2022-Readme.md)
- [Julia versions.json](https://julialang-s3.julialang.org/bin/versions.json)
- [Julia Windows nightly](https://julialangnightlies-s3.julialang.org/bin/winnt/x64/julia-latest-win64.zip)
- [juliaup（PR 构建 staging 路径）](https://github.com/JuliaLang/juliaup)
- [Pkg.jl（多 depot / build 逻辑）](https://github.com/JuliaLang/Pkg.jl)
- [Julia loading.jl（缓存重定位）](https://github.com/JuliaLang/julia/blob/master/base/loading.jl)
- [AppContainer isolation](https://learn.microsoft.com/en-us/windows/win32/secauthz/appcontainer-isolation)
- [Windows 最大路径长度](https://learn.microsoft.com/en-us/windows/win32/fileio/maximum-file-path-limitation)
