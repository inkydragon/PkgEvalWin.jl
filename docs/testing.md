# Testing

Install controller dependencies and run the package suite from the checkout:

```sh
julia --project -e 'using Pkg; Pkg.instantiate(); Pkg.test()'
```

The default backend is `:jobobject` on Windows and `:local` elsewhere. Native
Windows checks are conditional, so Linux passes alone do not validate Windows
memory limits, process limits, or Job Object cleanup. See
[Windows testing](windows-testing.md) for PowerShell and WSL commands and the
[validation record](validation.md) for dated observations.

## Coverage

| Area | Tests and fixtures |
|---|---|
| Package parsing and environment | `test/runtests.jl`, HelloPkg, NoTestsPkg |
| Deterministic failure and diff | FailPkg, ConditionalPkg, `test/diff.jl` |
| Classifier regressions and policy contracts | `test/stability.jl`, `test/policy_contracts.jl`, diagnostic excerpts |
| Activity and local supervision | Cumulative CPU, slow log growth, silence/missing metrics, hard timeout, policy exceptions |
| Persistence and retries | Archived attempts, missing summaries, changed configurations, transient retries, manual retries |
| Forced host termination | SlowPkg and `test/recovery_worker.jl` |
| Cross-process locking | `test/lock_worker.jl`; shared-root waiting, cleanup rejection, dead holder, distinct roots |
| Baseline safety | `test/cache_worker.jl`, publication failure injection, retained failures, custom policies |
| CLI, resources, UTF-8 | `test/final_contracts.jl` and stability argument checks |
| Resolver and cache versions | `test/resolver_contracts.jl`, `test/cache_protocol_contracts.jl` |
| Windows supervision | `test/windows.jl`: timeout, log/inactivity, memory/process caps, descendants, policy-error cleanup |

Diagnostic files in `test/fixtures/logs/` are regression evidence, not
English-language documentation. Their original error wording is intentional.

Individual contract files can be run with `julia --project test/FILE.jl`.
`test/stability.jl` expects the `FIXTURES` constant set by `test/runtests.jl`;
worker scripts are subprocess helpers, not standalone suite entry points.
Tests involving Pkg may access the network even for local fixtures.

## CI and manual runs

The [CI workflow](../.github/workflows/test.yml) defines Ubuntu and Windows
jobs for Julia 1.10 and 1.12. A configured matrix is not evidence that a
particular commit has passed those jobs.

For a manually selected larger run, the historical ten-package list is
[validation/soak-packages.txt](../validation/soak-packages.txt). Use explicit
limits and keep its results separate from the fixture suite. Report network,
infrastructure, resource, and package-test outcomes separately; a package
failure is not automatically a numerical failure.
