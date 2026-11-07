# Recovery, retries, and caches

## Resume

```sh
julia --project bin/pkgeval-win.jl run --resume .pkgevalwin/runs/RUN_ID --jobs 2
julia --project bin/pkgeval-win.jl run --resume .pkgevalwin/runs/RUN_ID --retry-failed --retry 1
```

Replace `RUN_ID` with the existing run name. The CLI reloads saved execution
settings and reads packages from its plan. The API uses
`evaluate(config, packages; resume_dir=..., retry_failed=..., retry=...)` and
validates the caller's supplied configuration and package identities.

Completed final results are skipped, including failures unless
`retry_failed=true` was requested. An attempt with a start record but no final
result becomes `interrupted`; that package restarts from installation.
Recovery does not restore a Julia process, task, or partially completed
`Pkg.test`. Committed attempts can rebuild reports when `run.json` is missing.

Resume validates package identity (including local-source contents), Julia
identity, and execution-affecting settings. Worker count and the current
invocation's retry budget/manual retry selection can change. Name and workdir
retention are not execution-identity fields. Configuration mismatches and
unsupported old formats fail explicitly, preserving the original records.

## Automatic and manual retries

`--retry N` allows at most N additional attempts **in this invocation**; the
default is zero. A resumed invocation receives its own budget. Attempts retain
absolute numbering across invocations, and every attempt has its own workdir
and log. Retries use a fresh writable depot rather than a potentially damaged
slot. Delays are 1, 2, 4, 8, 16, then 30 seconds, capped at 30; waiting can be
interrupted.

The default classifier marks network errors, timeouts during `testing` or
`loading`, and explicit transient launch/I/O errors as retryable. Assertions,
dependency conflicts, crashes, OOM, log limits, unknown failures, and policy
errors are not automatically retried by the built-in policy. A custom
classifier controls its own `retryable` decisions.

`--resume --retry-failed` manually reruns all unsuccessful packages regardless
of their automatic retry classification. It preserves earlier attempts. The
summary shows total attempt counts and successful results that passed after a
retry. Invocation records retain concurrency, retry budget, and policy flags.

## Cross-process locks

Runs, planning, registry preparation, cache validation, and cache mutation use
an exclusive root PID lock at `root/locks/root.pid`. Other runs wait and print
a waiting message. Manual cache cleanup fails immediately if the root is busy.
A diff holds root locks through the complete baseline/candidate cycle;
internal calls reuse locks owned by their current task.

Resume also exclusively locks `runs/<id>/locks/run.pid`, rejecting a second
recovery of the same run. A live process does not lose its lock merely because
it has been running a long time. Dead PID locks can be recovered after a
liveness check. Different roots can run concurrently; packages within one run
still use multiple workers.

## Writable depot caches

Fresh writable depots are the default. `run --cache` opts into per-worker slot
depots at `root/slots/<worker>/depot`. Jobs using one slot run sequentially;
its stable path preserves warm package and compiled caches. Home and temporary
directories remain per attempt. There is no content-hash verification or
shared promotion of installed packages/artifacts.

```sh
julia --project bin/pkgeval-win.jl cache --root .pkgevalwin --json
julia --project bin/pkgeval-win.jl cache --root .pkgevalwin --clean
julia --project bin/pkgeval-win.jl cache --root .pkgevalwin --clean --all
```

`--clean` removes slot depots. `--clean --all` also removes the shared depot's
package/compiled/artifact/scratch/log caches and the entire baseline-cache
tree, including retained temporary baseline runs and their evidence. Copy any
baseline evidence you need before using `--clean --all`. Run records under
`root/runs/` remain. `run --clean-cache` clears slots before evaluation.
Below `--min-free-gb`, execution attempts slot cleanup; below the hard 512 MiB
floor, it refuses to start. Cleanup does not remove juliaup installations or
the developer's normal Julia depot.

## Baseline result cache

This is separate from slot-depot reuse. Diff automatically reuses completed
baselines under `root/cache/baselines/<key>` unless disabled or refreshed.
Registry preparation precedes the final key calculation. Keys include Julia,
registry and host identities, package identities/local-source hashes, ordered
Julia arguments/environment entries, effective resources and concurrency,
log limits, retry budget, and protocol/built-in policy versions.

Runs containing transient or infrastructure attempts are excluded, even if a
later attempt passes. Their raw runs and evidence remain available. Custom
classification or inactivity functions disable automatic reuse because no
function serialization or policy hash is defined. Explicit `--baseline-run`
reuse is still an intentional caller choice.

Publication uses a temporary run directory and completion metadata. Replacing
a cache entry backs up the previous directory and restores it when publication
fails; returned reports point to retained directories. Unsupported cached
formats produce an explicit error without deleting their contents. TTL and
capacity eviction are not implemented.
