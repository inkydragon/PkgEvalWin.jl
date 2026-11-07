# Usage

Run commands from the repository checkout. Examples use `julia --project
bin/pkgeval-win.jl`; there is no required globally installed CLI wrapper.

## Setup and Julia selection

```sh
julia --project -e 'using Pkg; Pkg.instantiate()'
julia --project bin/pkgeval-win.jl doctor --root .pkgevalwin --json
```

Controller dependency installation uses the invoking Julia environment. The
separate job depots described in [Architecture](architecture.md) apply to the
evaluated packages.

`--julia` accepts `current` (the default), a local executable, an installation
directory, or an already installed version found through juliaup. Automatic
release, nightly, and PR downloads are not implemented. To evaluate a nightly
or local build, pass its executable path.

The target architecture is probed from the executable. A 64-bit Windows
controller can evaluate 32-bit (`i686`) Julia: pass the 32-bit executable
path with `--julia`. The API also accepts `arch="i686"` to require that
architecture. Other cross-architecture combinations are unsupported. Job
Object limits are enforced by the 64-bit controller; a 32-bit process still
has its own address-space limits.

## Package inputs

```sh
julia --project bin/pkgeval-win.jl run --package Example@0.5.5 --root .pkgevalwin
julia --project bin/pkgeval-win.jl run --path test/fixtures/HelloPkg --root .pkgevalwin
julia --project bin/pkgeval-win.jl run --packages-file validation/soak-packages.txt --jobs 4 --root .pkgevalwin
```

Repeat `--package`, `--path`, or `--packages-file` to combine inputs. Package
names must be unique across the request. A package file contains one spec per
line; blank lines and comments are ignored:

```text
# Explicit package selection
Example@0.5.5
JSON
MyPkg path="C:\work\My Pkg"
OtherPkg rev=main url=https://github.com/owner/OtherPkg.jl
```

Specs support `name[@version]` and `uuid`, `rev`, `url`, and `path` keys.
`--rev` and `--url` supply defaults for packages passed through `--package`.
Local paths use `Pkg.develop`; other sources use `Pkg.add`.
Even local-source packages can require registry or dependency downloads.

## Plan, run, and collect

```sh
julia --project bin/pkgeval-win.jl plan --package Example --root .pkgevalwin --json
julia --project bin/pkgeval-win.jl run --plan .pkgevalwin/plans/PLAN_FILE.json --root .pkgevalwin
julia --project bin/pkgeval-win.jl collect --run .pkgevalwin/runs/RUN_ID --only failed
```

Replace `PLAN_FILE.json` and `RUN_ID` with the generated names. Planning selects
UUIDs and the latest non-yanked registry versions compatible with the selected
Julia. It does not solve the full dependency graph. Resolution errors are
recorded in the plan; evaluation can proceed with unresolved entries and let
Pkg attempt installation. Only the default General registry setting is
supported.

`--no-resolve` skips the registry version-selection step for `plan` or a new
`run`. It does not make installation or testing offline. `run --plan` reads the
package entries from the plan and creates a new execution plan; it does not
restore configuration or running processes from that file.

`--goal load` imports packages instead of calling `Pkg.test`. A test request
also falls back to loading when the installed package has no `test/runtests.jl`.
`Pkg.test` manages its own precompilation, which counts toward the time limit.

Use `--json` on `doctor`, `plan`, `run`, `diff`, or `cache` for machine-readable
output. `collect` prints results and log tails; it has no JSON mode.

## Resource options

These execution options are supported by `run` and `diff`; `doctor` accepts
resource settings for preflight checks. Resource enforcement differs by
backend, as shown in [Architecture](architecture.md#supervision).

| Option | Default | Meaning |
|---|---|---|
| `--jobs N` | `0` (automatic) | Concurrent package-worker limit |
| `--threads N` | `1` | Julia and BLAS thread settings for jobs |
| `--time-limit DURATION` | `30m` | Per-attempt wall-clock limit |
| `--memory SIZE` | `0` (automatic) | Windows Job memory limit |
| `--process-limit N` | `256` | Windows Job active-process limit |
| `--log-limit SIZE` | `1MiB` | Captured-log size limit |
| `--inactivity-limit DURATION` | `300s` | Default inactivity threshold |
| `--min-free-gb N` | `2` | Free-space threshold in GiB for clearing slot depots |

Automatic concurrency is at least one and at most four, constrained by CPU
count and one worker per 4 GiB of total RAM. Automatic memory is
`max(1 GiB, min(8 GiB, total RAM / 2))` per job, not a shared batch budget.
There is no aggregate memory admission check across all workers.

Byte sizes accept `B`, `KiB`, `MiB`, `GiB`, and `TiB`; durations accept seconds,
minutes, or hours (`s`, `m`, `h`). Values must be finite and within range.
Single-value options cannot be repeated. Unknown, conflicting, and inapplicable
options are rejected before jobs start.

Other run controls are `--retry N`, `--resume DIR`, `--retry-failed`, `--cache`,
`--clean-cache`, `--keep`, and `--name NAME`. See [Recovery and caches](recovery-and-cache.md)
for their behavior. There are no implemented `--registry`, `--env`,
`--julia-arg`, `--skip-known-bad`, `--follow`, or precompile switches; use the
[Julia API](api.md) for environment entries and test Julia arguments.

## Compare Julia installations

```sh
julia --project bin/pkgeval-win.jl diff --baseline current --candidate "C:\JuliaCandidate\bin\julia.exe" --package Example --root .pkgevalwin
```

Baseline and candidate run in sequence, with package concurrency within each
run. Candidate requests are pinned to the package versions in the baseline
report. Both sides use fresh writable depots, even if `--cache` was supplied.
Actual installed versions and result changes are reported separately.

Automatic baseline result reuse is enabled by default. `--refresh-baseline`
forces a new baseline; `--no-baseline-cache` disables automatic reuse.
`--baseline-run DIR` explicitly selects an existing report instead of
`--baseline` and package inputs. See [cache rules](recovery-and-cache.md#baseline-result-cache).

## Exit codes

| Code | Meaning |
|---|---|
| `0` | All packages passed; for diff, no regression or infrastructure error |
| `1` | Package failure, crash, or termination; for diff, a regression or new skip |
| `2` | Reported infrastructure error or failed doctor error check |
| `3` | Argument, planning, or uncaught command error |

Warnings do not make doctor fail. An error before a report exists is handled
by the command error path, so not every infrastructure problem returns `2`.
For diff, unchanged failures can return `0`; inspect the report for their details.
