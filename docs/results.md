# Results and runner protocol

Console output and `summary.md` are the human-facing reports. `run.json`,
`diff.json`, and attempt records provide structured data. Logs are ordinary
uncompressed files; bounded excerpts preserve the beginning and end, replace
invalid UTF-8, and normalize CRLF. Raw logs are not promised to be anonymized.

## Run layout

```text
root/
  locks/root.pid
  cache/
    depot/registries/
    resolutions/<id>/             # Resolver input, output, and log
    baselines/<key>/              # Published baseline run
  plans/plan-<id>.json
  slots/<worker>/depot/           # Optional writable cache
  runs/<id>/
    plan.json
    execution.json
    invocations/<id>.json
    attempts/<package>/<number>/
      started.json
      job.toml
      Project.toml               # When created by installation
      Manifest.toml              # When created by installation
      output/
        phase
        installed
        goal
        version
        duration
        exception                # On runner error
      result.json
    logs/<attempt>.log
    results/<package>.json
    jobs/<attempt>/               # Removed unless kept or cleanup fails
    locks/run.pid
    run.json
    summary.md
  diffs/<id>/
    diff.json
    diff.md
```

Package names are made filesystem-safe and attempt directories are numbered.
Output markers can be absent if execution stops before the runner writes
them; the host result still records its observed phase. Optional
host/backend/policy error files live with their attempt evidence;
Linux attempts can also include a process birth marker for recovery cleanup.
Paths in native Windows JSON may use backslashes. Preserve the original
platform context when reading copied evidence on another OS.

Attempt records are the recovery authority. `results/` and the run summaries
are derived views. Evidence is archived and the attempt result is committed
before the work directory is removed. [Recovery](recovery-and-cache.md)
describes interrupted attempts and identity checks.

## Schemas

| Record | Schema |
|---|---|
| Runner request | `pkgeval-win-job/2` |
| Registry resolver input and output | `pkgeval-win-resolve/2` |
| Plan | `pkgeval-win-plan/2` |
| Execution identity | `pkgeval-win-execution/2` |
| Invocation | `pkgeval-win-invocation/2` |
| Attempt start | `pkgeval-win-attempt/2` |
| Result | `pkgeval-win-result/2` |
| Run summary | `pkgeval-win-run/2` |
| Diff summary | `pkgeval-win-diff/2` |
| Baseline completion metadata | `pkgeval-win-baseline/2` |

Readers reject unsupported versions instead of migrating or deleting old
records. There is no protocol-1 compatibility mode.

The runner depends only on Pkg and stdlib modules. It reads a TOML job file
containing `schema`, `id`, `goal`, `output_dir`, `work_dir`, `julia_args`, and a
`package` table (`name` plus optional `uuid`, `version`, `url`, `rev`, `path`).
It activates `work_dir`, installs the package, and executes the actual goal.
It writes scalar output markers using atomic replacement:

```text
starting -> installing -> testing or loading -> finished
```

An exception leaves the last execution phase in place and writes its phase,
type, and summary to `output/exception`. A forced termination may leave only
host-observed phase/termination evidence. Precompilation inside `Pkg.test`
is part of `testing`, not a separately resumable stage.

Resolver requests contain a schema and package-name list. Responses contain
the same schema and a `results` table with either UUID/version or a resolution
error per name. Inputs, outputs, and logs remain under `cache/resolutions/`.

## Result fields and metrics

`Result` includes package/configuration labels, actual version, `status`,
`reason`, `tags`, timing, resource statistics, raw `exitcode`, a log excerpt and
path, `infra`, `retries`, `retryable`, `phase`, `termination`, and `evidence_path`.
Optional values such as an unknown version or unavailable metric serialize to
JSON `null`. Log paths are names relative to the run's `logs/` directory;
evidence paths are relative to the run directory.

| Field | Meaning |
|---|---|
| `duration` | Job CPU time when positive/available; otherwise the runner's elapsed duration |
| `wall_duration` | Supervisor-observed wall time |
| `peak_job_memory` | Windows peak Job memory; `missing` on local runs; not RSS |
| `input_output` | Currently `missing` on both backends |
| `retries` | Absolute attempt number minus one, including earlier invocations |
| `phase`, `exitcode`, `termination` | Raw evidence independent of policy status/reason |
| `infra` | Infrastructure/policy error marker |

Do not compare `duration` as CPU time across backends or interpret missing
I/O as zero activity. Polling can let a raw log exceed its threshold before
termination; bounded reading limits the excerpt held by the controller.

## Diff results

Each entry has a result status (`regression`, `new_skip`, `fixed`,
`still_failing`, `unchanged`, or `infra`) and a separate `version_changed`
Boolean. A version change never replaces a failure/regression classification.
Both actual versions and each side's result/log remain available.

Baseline and candidate execute sequentially with fresh depots. Host identities
and fingerprints are reported to help interpret comparisons, without claiming
that different hosts or dependency manifests are equivalent.
