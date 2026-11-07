# Draft response for issue #326

Historical discussion draft retained from the initial design. Proposed APIs,
backends, and platform assumptions below are not current implementation
promises. See [Architecture](../architecture.md), [Roadmap](../roadmap.md), and
[Usage](../usage.md) for the maintained interface.

> This is a draft discussion comment, not a final decision. It is intentionally
> concrete about the Windows constraints and the proposed first milestone, so
> that the thread can converge on scope before implementation starts.

---

Thanks for opening this. I agree that PkgEval should stay Linux-first, and that
a separate `PkgEvalWin.jl` is the right place for the Windows signal. I spent
some time mapping the Linux mechanisms in PkgEval onto Windows and wrote up a
full architecture draft; here is the short version, including a concrete answer
to the "should we start with one Docker container per package?" question.

## Initial scope

The first target is a **developer's Windows machine**, not a CI farm:

- Windows 10/11, possibly without admin rights and without Docker;
- the package set is **passed explicitly** (CLI or a small text file), not
  enumerated from the registry;
- the main output is for a **human**: a `summary.md` and a console table with
  status, reason, a log tail and a rerun command; JSON is an optional
  machine-readable copy;
- the threat model is **contamination and reproducibility**, not running
  untrusted code.

That scope is deliberately narrower than the eventual PR/CI use case. The point
is to make the tool usable by the people who hit Windows package failures first;
a reproducible farm can reuse the same runner and result model later.

## What PkgEval actually relies on

PkgEval is not just "crun plus a rootfs". The Linux assumptions show up in
several places:

- OCI/crun, user namespaces, overlayfs, cgroup v2 for memory/pids/CPU;
- `/proc` for the process tree, CPU time, I/O bytes and inactivity detection;
- POSIX signals (`SIGTERM`, `SIGKILL`, `SIGUSR1` for profile dumps);
- `/output` and `/PkgEval.jl` as absolute in-container paths;
- ELF checks and `.tar.gz` Julia builds;
- Xvfb and `rr`;
- `rsync` for promoting caches back into shared storage.

Porting this behind `Sys.iswindows()` would touch most of `evaluate.jl`,
`sandbox.jl`, `julia.jl` and the test suite. A separate package with a shared
result contract is cheaper to maintain and lets the Windows side iterate
without destabilising Linux CI.

## The proposal in one picture

```
CLI (agent-friendly)
  → scheduler (manual package list, versions, retries)
    → job runner (workdir, depot, env, limits)
      → backend: Job Objects (default) | Windows container (optional)
        → runner/main.jl (stdlib + Pkg only)
          → install → precompile → load/test
      → metrics + classifier
    → summary / logs (JSON optional; DataFrame later)
```

The important part is the backend seam: the scheduler, cache handling, failure
classification and result schema are shared; only isolation and resource
accounting differ.

## Job Objects as the default backend

For this scope, a job object gives us most of what cgroups give PkgEval:

- `JOB_OBJECT_LIMIT_JOB_MEMORY` for the memory cap;
- `ActiveProcessLimit` for the process cap;
- `JOB_OBJECT_LIMIT_AFFINITY` for CPU pinning;
- `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` so a controller crash cannot leave a
  Julia tree behind;
- accounting for CPU time (`TotalUserTime + TotalKernelTime`, including
  terminated processes) and peak committed memory (`PeakJobMemoryUsed`);
- child processes inherit the job by default, which covers `Pkg.test`'s child
  Julia.

It is available on every supported Windows, needs no admin rights, no Docker
and no kernel driver. It does not isolate the filesystem or the network — that
is the job of the per-job directory/depot layout, and only later an optional
container. Job objects also have a real escape hatch: children created through
WMI's `Win32_Process.Create` are not associated with the job. That is acceptable
for "avoid accidental contamination", but not for running untrusted code.

## Replacing overlayfs with depot layering

Julia's depot mechanism already behaves like a read-only lower layer plus a
writable upper layer:

- `JULIA_DEPOT_PATH = <writable job/slot depot>;<read-only shared depot>`;
- `find_installed` looks through all depots, so packages and artifacts in the
  shared depot are found without copying;
- a registry placed in a non-primary depot is used as-is, so it does not need
  to be updated per job;
- new writes go to the first depot.

The subtlety is build scripts. Pkg's `build_versions` builds every package in
the closure that has `deps/build.jl`, even if the package lives in a read-only
depot. So the shared package store must contain only packages without build
scripts; everything with a build script is installed and built in the writable
layer. This is also why I would stage the cache work:

1. fresh depot per job, which is the **default** (correctness and no
   contamination first);
2. an opt-in per-slot depot with a stable path (warm packages and pkgimages;
   pkgimage caches may embed source paths, so path stability matters);
3. a future shared read-only depot plus promotion of verified
   packages/artifacts/caches (after a cross-path cache test on the target Julia
   versions).

Trying to do (3) on day one is how you get flaky results that look like
package failures.

## Answer to the Docker question

I would **not** start with "one Windows container per package". For the initial
developer-machine scope it is the wrong first dependency.

Reasons:

- **Availability.** Job objects work everywhere. Windows containers need
  Docker, a matching host/image version for process isolation, and a machine
  that is set up for them. Developer machines usually are not; assuming Docker
  would make the tool unusable for the people it is meant for first.
- **Cost.** Server Core images are multi-GB; container creation, layer
  management and volume mounts add latency. For "run ten packages and show me
  what broke", that is a lot of machinery for very little gain.
- **Capabilities.** Windows containers support `--memory` and `--cpus`, but
  there is no stable equivalent of Linux's `--pids-limit`; process-tree
  containment still comes back to job objects.
- **What containers actually buy us.** A real copy-on-write filesystem and a
  pinned OS image. Those matter for a future reproducible CI/regression farm,
  so the backend seam should exist — but the container implementation is a
  later milestone, not the first one.

The combination I would aim for is: **container for environment consistency
and strong isolation; job object for per-package resource limits and cleanup**.
They are complementary, not alternatives.

## Iteration path

This is a slightly revised version of the path in the issue comment:

0. **Spec + fixtures + `doctor`.** Define the result schema, the job protocol
   and the backend interface. Fixture packages for pass/fail/hang/OOM/
   DLL-missing/build-script/path-length/crash.
1. **Readable CLI.** `doctor`, `plan`, `run`, `collect`; `summary.md`, log
   tails, stable exit codes, bounded defaults, no interactive prompts. It can
   run in a plain directory with no isolation at this stage.
2. **Single-package runner.** `Pkg.add` → precompile → `Pkg.test`, structured
   output instead of parsing logs, logs captured to files.
3. **Job Object backend.** Memory/process/time/log limits, accounting,
   crash/exit-code mapping, no orphaned processes; no admin/Docker required.
4. **Batch + retries + resume.** A manually supplied list, 2–4 jobs on a
   developer machine, skip-on-warning rather than silent skipping.
5. **Reproducibility.** `plan.json` with exact versions, Julia/registry
   commits, host fingerprint, isolated `JULIA_*`/HOME/TMP, `--resume`.
6. **Optional cache.** Slot-stable depot behind `--cache`; shared read-only
   layer only after a cache gate.
7. **Later:** differential PR mode, container backend, conformance suite,
   upstream integration.

## Why the CLI should be agent-friendly

The issue mentions asking AI agents to run this. That only works if the
contract is machine-readable and bounded: one command, JSON output, a fixed
exit code, a summary that names the failing package and the reason, and
defaults that cannot accidentally launch a thousand-package run. A skill on
top of a stable CLI is a thin layer added later; a skill on top of ad-hoc shell
commands is just a faster way to produce noise.

## Questions for the thread

The initial scope is now clear: developer machines, explicit package lists,
human-readable results, contamination/reproducibility. The remaining questions
are narrower:

1. Which Windows versions should be supported first: Windows 11 only, Windows
   10 22H2 as well, or also Server (for a later CI mode)?
2. Julia acquisition: prefer reusing juliaup-installed versions, or download
   and cache ourselves? Should `pr<number>` and local builds be supported from
   day one?
3. Package list format: is a plain text file (one `name[@version]` per line)
   enough, or should it be TOML/JSON to carry `rev/url/path`?
4. Defaults: are `--jobs 4`, 8 GiB memory, 30 minutes sensible for a developer
   laptop? Should they scale with the machine?
5. Cache: is `--cache` opt-in enough, or do we need per-package-set caches?
6. `summary.md`: is the table + failure details + rerun command + log tail
   enough, or do people want HTML/terminal colors?
7. Future integration: which tool is most likely to consume the JSON first
   (Nanosoldier, a dashboard, a PR comment bot)?
8. How should `windows_skip` be maintained, and is "warn but don't skip" the
   right default for explicitly requested packages?

I am happy to turn the design into a concrete spec with interfaces and
acceptance tests before any implementation lands, if that is useful for the
thread.
