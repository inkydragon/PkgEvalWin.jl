# Architecture

PkgEvalWin is an independent evaluator for developer-selected package lists.
It shares familiar result vocabulary with PkgEval, without depending on its
Linux sandbox runtime. The current implementation uses a host scheduler, a
separate Julia runner, and Windows Job Objects.

```mermaid
flowchart TD
    Input[CLI or Julia API] --> Scheduler[Plan and concurrent workers]
    Scheduler --> Job[Attempt directory and environment]
    Job --> Supervisor[Job Object or local supervisor]
    Supervisor --> Runner[Independent Julia runner]
    Runner --> Install[Pkg.add or Pkg.develop]
    Install --> Goal[Pkg.test or import]
    Runner --> Evidence[Phases, exceptions, project, manifest, log]
    Supervisor --> Raw[Exit and resource observations]
    Evidence --> Policy[Host classification policy]
    Raw --> Policy
    Policy --> Attempt[Durable attempt result]
    Attempt --> Summary[Run and diff summaries]
```

## Responsibilities

| Source | Responsibility |
|---|---|
| [configuration.jl](../src/configuration.jl), [packages.jl](../src/packages.jl) | Settings, validation, explicit package inputs |
| [julia.jl](../src/julia.jl), [plan.jl](../src/plan.jl) | Installed Julia discovery, registry version selection, fingerprints |
| [evaluate.jl](../src/evaluate.jl) | Workers, retries, invocation records, package-level resume |
| [run.jl](../src/run.jl), [jobenv.jl](../src/jobenv.jl) | Attempt lifecycle, depot layout, environment, evidence archiving |
| [process.jl](../src/process.jl), [win32.jl](../src/win32.jl) | Process supervision and termination |
| [activity.jl](../src/activity.jl), [classifier.jl](../src/classifier.jl) | Host policy interfaces and built-in policies |
| [locking.jl](../src/locking.jl), [cache.jl](../src/cache.jl), [baseline.jl](../src/baseline.jl) | PID locks, cache maintenance, baseline publication |
| [result.jl](../src/result.jl), [report.jl](../src/report.jl), [summary.jl](../src/summary.jl), [diff.jl](../src/diff.jl) | Results, loading, presentation, comparisons |
| [runner/main.jl](../runner/main.jl), [runner/resolve.jl](../runner/resolve.jl) | Standalone stdlib/Pkg execution and registry lookup |

Backend dispatch is currently an explicit branch in `run_job`. A general
backend framework and container implementation are not present.

## Environment and depots

Each attempt gets its own work, home, temporary, and AppData directories.
The runner starts with startup and history files disabled. Inherited
`JULIA_*` settings are removed except `JULIA_PKG_SERVER`; job-specific depot,
thread, and test settings are then supplied. Explicit `config.env` entries
are applied afterward.

The depot stack contains the writable attempt or slot depot, the root's
registry-cache depot when present, and the selected Julia installation's
share depots. It excludes the developer's normal user depot. Default attempts
use fresh writable depots; opt-in slots reuse packages, artifacts, and compiled
files in stable paths. There is no shared package/artifact promotion service.

These choices reduce accidental contamination. Packages retain the invoking
user's filesystem and network permissions; environment redirection does not
prevent arbitrary writes or provide a security sandbox.

## Supervision

| Capability | Windows `:jobobject` | `:local` |
|---|---|---|
| Default platform | Windows | Other platforms |
| Time, log, inactivity checks | Yes | Yes |
| Memory and process-count limits | Job limits | Unavailable |
| Descendant cleanup | Job termination and kill-on-close | Best effort: process groups on Unix, `taskkill /T` on Windows |
| CPU accounting | Job accounting | Unavailable in activity samples |
| Peak memory | Peak Job memory | Unavailable |
| I/O accounting | `missing` | `missing` |

The Windows supervisor creates a suspended process, assigns it to a configured
Job Object, and resumes it. A batch file redirects the runner's stdout/stderr
to its attempt log. Time, log, and inactivity limits are polled; memory and
active-process limits are enforced by the Job Object. Cleanup terminates the
job, waits for its members, and closes handles. Work-directory deletion retries
transient Windows access/busy errors.

Both supervisors call the same inactivity-policy entry point, using monotonic
time and per-attempt sampling state. Classification also runs in the host,
after execution. Policy functions never enter the runner protocol.

## Reproducibility boundary

Plans and execution records retain Julia identity, registry identity, package
requests, local-source content identity, and execution settings. Attempt
manifests record what Pkg actually installed. These records support inspection
and reruns; they do not pin the operating system, network services, or every
external dependency. A plan is version selection, not a solved dependency lock.
See [Results](results.md) and [Recovery and caches](recovery-and-cache.md).
