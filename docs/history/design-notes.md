# Initial design notes

The original November 2026 design targeted developer Windows machines, explicit
package lists, readable reports, and control of accidental contamination.
Its PkgEval reference checkout was recorded as `ee0b6e83`; the associated
conversation was [PkgEval issue #326](https://github.com/JuliaCI/PkgEval.jl/issues/326).
These notes preserve the reasoning while the [architecture guide](../architecture.md)
describes what is actually implemented.

## Decisions and their current interpretation

| Initial direction | Rationale and current scope |
|---|---|
| Independent package | Keep Windows process/depot behavior separate from PkgEval's Linux sandbox runtime; share familiar result concepts first. |
| Job Objects before containers | A small developer-selected run should not require Docker or a container image. Container code and a general backend interface were proposed, not delivered. |
| Separate runner | Pkg and stdlib-only TOML input lets the selected Julia execute without importing the controller package. |
| Per-attempt directories | Home, temp, work and depot settings reduce accidental contamination; they do not restrict arbitrary user-level filesystem access. |
| Julia depot layering | Start with fresh writable depots; opt-in stable slots can retain warm caches. Shared package/artifact/compiled promotion remains deferred. |
| Julia plus Win32 calls | Avoid a separate native supervisor toolchain; the implementation owns process creation, limits, accounting, termination, and handles. |
| Structured evidence | Installation markers, goals, phases, raw exits, and archived manifests support classification and recovery without relying only on logs. |
| Familiar status vocabulary | Preserve test/load/fail/skip/crash/kill outcomes and add reasons/tags; protocol 2 also represents infrastructure/policy errors. |
| Explicit package selection | Do not infer that a package should be skipped or launch a registry-wide run. Diff was subsequently implemented for selected packages. |
| Readable reports first | Console/Markdown reports and JSON form one interface for people and scripts; external integrations are deferred. |

## Alternatives considered

Adding platform branches throughout PkgEval or wrapping its Linux evaluation
scripts would retain assumptions about OCI, paths, signals, and resource
accounting. WSL evaluates Linux Julia rather than providing the native Windows
signal. Container-only execution would add setup and image-management work
before the core developer workflow was useful.

Windows containers, AppContainer, Sandboxie, filesystem overlays, and virtual
machines were discussed as future isolation options. No platform-support
matrix or performance promise from those sketches is a current project
capability. A future implementation needs its own platform checks and evidence.

## Cache ideas still requiring evidence

The original design proposed promoting verified packages, artifacts, and
compiled caches into a shared layer. It highlighted build-script writes,
source-directory writes during precompilation, file locking, and source-path
sensitivity as risks. Stable slot paths were the smaller first step.

Before introducing promotion, validate source/build behavior and cross-path
compiled-cache reuse on each target Julia version. Do not treat hard links as
copy-on-write isolation or assume a new cache layer is correct because package
loading happened to succeed once. Current cache behavior is documented in
[Recovery and caches](../recovery-and-cache.md).

## Retired sketches

The old design included placeholder backend types, container recipes,
precompile stages, skip/slow tables, download APIs, protocol-1 examples,
compressed/anonymized logs, and proposed doctor checks for system settings.
They were sketches rather than implemented contracts. Current docs omit those
examples instead of presenting them as supported commands. Complete originals
remain available through the [history commands](README.md).

## Original reference links

These links are retained for background; their inclusion is not a fresh audit
of external APIs, container availability, or hosted-runner guarantees.

- [PkgEval.jl](https://github.com/JuliaCI/PkgEval.jl)
- [PkgEval Windows-backend discussion](https://github.com/JuliaCI/PkgEval.jl/issues/326)
- [Windows Job Objects](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects)
- [Extended Job limit information](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_extended_limit_information)
- [Basic Job accounting information](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_basic_accounting_information)
- [Windows container resource controls](https://learn.microsoft.com/en-us/virtualization/windowscontainers/manage-containers/resource-controls)
- [Windows container version compatibility](https://learn.microsoft.com/en-us/virtualization/windowscontainers/deploy-containers/version-compatibility)
- [GitHub-hosted runners](https://docs.github.com/en/actions/using-github-hosted-runners/about-github-hosted-runners)
- [Windows 2022 runner image](https://github.com/actions/runner-images/blob/main/images/windows/Windows2022-Readme.md)
- [Julia release metadata](https://julialang-s3.julialang.org/bin/versions.json)
- [Julia Windows nightly download](https://julialangnightlies-s3.julialang.org/bin/winnt/x64/julia-latest-win64.zip)
- [juliaup](https://github.com/JuliaLang/juliaup)
- [Pkg.jl](https://github.com/JuliaLang/Pkg.jl)
- [Julia code loading](https://github.com/JuliaLang/julia/blob/master/base/loading.jl)
- [AppContainer isolation](https://learn.microsoft.com/en-us/windows/win32/secauthz/appcontainer-isolation)
- [Windows path-length limitations](https://learn.microsoft.com/en-us/windows/win32/fileio/maximum-file-path-limitation)
