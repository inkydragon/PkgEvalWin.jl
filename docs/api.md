# Julia API

Select an installed candidate path before running the diff example.

```julia
using PkgEvalWin

config = WinConfiguration(; julia="current", root=".pkgevalwin", jobs=2)
packages = [Package(; name="Example", version=v"0.5.5")]
report = evaluate(config, packages; retry=0)

# A single package returns Result instead of RunReport.
result = evaluate_job(config, packages[1])

candidate = WinConfiguration(config; name="candidate", julia="C:/JuliaCandidate/bin/julia.exe")
comparison = PkgEvalWin.diff(config, candidate, packages)
```

`PkgEvalWin.diff` is qualified because it is not exported. `RunReport` contains
packages, results, Julia/configuration metadata, the run directory, and summary
and plan paths. `DiffReport` contains both reports and comparison entries.

## Configuration

| Field | Default | Purpose |
|---|---|---|
| `name` | `"unnamed"` | Configuration label |
| `julia` | `"current"` | Installed Julia selection |
| `julia_args` | `String[]` | Arguments passed to the Julia subprocess launched by `Pkg.test` |
| `arch` | `"auto"` | Probe the target executable; an explicit architecture must match. x64 Windows controllers also support `i686` targets |
| `registry` | `"master"` | Existing default General-registry semantics; other values rejected |
| `backend` | Windows: `:jobobject`; otherwise `:local` | Supervisor selection |
| `root` | `joinpath(homedir(), ".pkgevalwin")` | State and cache directory |
| `cache_mode` | `:fresh` | `:fresh` or opt-in `:slot` depots |
| `min_free_gb` | `2.0` | Slot-cleanup free-space threshold |
| `env` | `String[]` | Explicit job environment entries, `KEY=VALUE` |
| `jobs`, `threads` | `0`, `1` | Worker limit (`0` = automatic), thread settings |
| `goal` | `:test` | `:test` or `:load` |
| `log_limit` | `2^20` | Log bytes |
| `time_limit` | `1800.0` | Wall-clock seconds per attempt |
| `memory_limit` | `0` | Job memory bytes (`0` = automatic) |
| `process_limit` | `256` | Job active-process limit |
| `inactivity_limit` | `300.0` | Default inactivity seconds |
| `keep_workdir` | `false` | Retain work directories after results are committed |

`validate_config`, `effective_jobs`, and `effective_memory_limit` expose the
same checks and automatic-limit calculations used for execution. See
[Usage](usage.md#resource-options) for formulas and backend limits. There is
no `precompile` configuration field; `Pkg.test` manages precompilation.

`Package` accepts `name`, `uuid`, `version`, `url`, `rev`, and `path`.
`package_from_path`, `parse_package_spec`, and `packages_from_file` construct
package inputs. `plan_packages(config, packages; plan_path, resolve=true)`
returns a `Plan` and writes its JSON representation.

`evaluate` also accepts `jobs`, `retry`, `run_dir`, `resume_dir`, `retry_failed`,
`resolve_versions`, `classifier`, and `inactivity_check`. `evaluate_job` forwards
these keywords. `PkgEvalWin.diff` forwards the same policy functions to its
executed runs; its controls include `jobs`, `retry`, `dir`, `baseline_run`,
`refresh_baseline`, and `use_baseline_cache`. Explicit baseline reports are
loaded rather than reclassified.

## Classification

```julia
function classify_attempt(context::ClassificationContext)
    # Inspect context or delegate to the built-in policy.
    return default_classifier(context)
end

report = evaluate(config, packages; classifier=classify_attempt)
```

The callable runs in the host and returns
`Classification(status, reason, tags, retryable)`:

- `status::Symbol`: `:test`, `:load`, `:fail`, `:skip`, `:crash`, `:kill`, or `:error`;
- `reason::Union{Missing,Symbol}` and `tags::Vector{Symbol}`: nonempty symbols when supplied;
- `retryable::Bool`: whether an unsuccessful result can consume an automatic retry.

A nonzero exit, backend error, or supervisor termination cannot be classified
as success. The default classifier also requires installed/finished runner
records for success. Exceptions and invalid policy returns produce
non-retryable `:error` / `:policy` results, with evidence retained.

`ClassificationContext` supplies:

| Fields | Evidence |
|---|---|
| `package`, `julia`, `attempt` | Resolved request, Julia installation, absolute attempt number |
| `requested_goal`, `actual_goal`, `installed` | Requested/actual test or load target and install marker |
| `phase`, `exception` | Last runner phase and exception summary |
| `exitcode`, `timed_out`, `log_limited`, `inactive`, `backend_error` | Raw execution outcome |
| `log_path`, `log`, `evidence_path` | Absolute paths and a bounded log excerpt |
| `wall_duration`, `cpu_time`, `peak_job_memory`, `io_bytes` | Elapsed time and available statistics |

The default policy prioritizes explicit test failures over child precompile
diagnostics, preserves precompile tags, recognizes clone/network timeouts,
and checks crash exits before uninstallability. `ReadOnlyMemoryError` is not
OOM evidence. Unidentified failures remain `:unknown`; classification is a
heuristic, so raw evidence is retained independently.

## Inactivity

```julia
function check_inactivity(context::InactivityContext)::Bool
    return default_inactivity_check(context)
end

report = evaluate(config, packages; inactivity_check=check_inactivity)
```

Return `true` to request inactivity termination. Returning `false` does not
disable the supervisor's other limits, subject to backend capabilities.
An exception or non-Boolean return terminates the attempt and records a
non-retryable policy error.

`ActivitySample` has `time::Float64` (monotonic seconds), cumulative
`cpu_time::Union{Missing,Float64}`, `log_bytes::Int64`, and
`io_bytes::Union{Missing,Int64}`. Missing statistics are `missing`, not zero.
`InactivityContext` contains `current`, at most 64 recent samples in `history`,
the activity `baseline`, `phase`, an absolute `log_path`, and `threshold`.

The default policy treats log growth or at least 0.1 seconds of cumulative CPU
growth since the activity baseline as progress. It requests termination when
there is no such progress for more than the threshold. Each attempt has its
own baseline and history. Reserved Job Object I/O fields are not activity
signals; the local backend's CPU/I/O samples are unavailable.

These are trusted host callbacks. Keep them prompt: a blocking callback can
delay host polling and other workers.

Custom classifiers or inactivity callables disable automatic baseline result
caching, even if they wrap a default function. No function serialization or
policy hash is used. See [Recovery and caches](recovery-and-cache.md).
