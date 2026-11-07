# Validation record

These are dated observations, not guarantees for a different Julia build,
package version, host, or later source revision. Documentation cleanup does
not rerun the package benchmarks.

## Stability refactor: 2026-11-07

The recorded local validation used Julia 1.13.3 on Linux and native Windows.
PowerShell 7.6.9 drove the Windows commands.

| Check | Recorded outcome |
|---|---|
| Linux package suite snapshot | Passed, exit `0`, 350 visible assertions |
| Native Windows package suite snapshot | Passed, exit `0`, 365 visible assertions |
| Policy contracts | 15 passed |
| Final cache/resource and UTF-8 contracts | 107 passed on each platform |
| Resolver protocol/evidence contracts | 12 passed on each platform |
| Old cached-format preservation contracts | 8 passed on each platform |
| Windows supervisor resource/cleanup checks | 14 passed |

Counts belong to their recorded snapshots; they are not a single total for the
current test entry point. Full suites and follow-up targeted checks ran at
different stages. The configured Julia 1.10/1.12 CI matrix was not run as part
of this local validation.

### Four-package nightly run

Native Windows Julia `1.15.0-DEV.448`, commit
`6b6a1feef0397053504cd58824c5a4cf90eacd00`; concurrency 4; retry budget 0;
no real-package baseline run.

| Package | Version | Result |
|---|---|---|
| IntervalArithmetic | 1.0.12 | Passed |
| SetRounding | 0.2.1 | Passed |
| JuliaInterpreter | 0.12.2 | `fail` / `test_failures`, with `precompile` tag |
| IRTools | 0.4.25 | Passed |

JuliaInterpreter reported 2 code-coverage test failures, 0 errored tests, and a
child precompile diagnostic. The final test conclusion was kept as the primary
reason. This run had no network failures or infrastructure errors. All four
attempts had readable phase/result/log and project/manifest evidence, and the
post-run census found no validation processes left behind.

Nightly execution used a frozen source snapshot. The final resolver/cache
format guards changed `runner/resolve.jl`, `src/plan.jl`, and `src/baseline.jl`
after that snapshot. They passed separate checks on both platforms; the final
resolver selected the identical four package identities. Nine execution,
supervision, configuration, result, and classification source files matched
the nightly snapshot.

### Evidence availability

On the validation workspace, ignored local artifacts are stored under
`.pkgevalwin/validation/stability-20261107/`:

- `verification.json`: outcomes and source-snapshot boundaries;
- `source-hashes.json`, `final-source-hashes.json`: runtime source identities;
- `nightly/`: reports, logs, invocation and attempt records;
- `final-plan.json`: final resolver identities;
- test logs, PowerShell transcripts, and process censuses.

These files are not distributed in a clean checkout. The maintained
[tests](testing.md) provide reproduction commands; Git history preserves the
implementation that produced the records. The stability implementation was
split into commits `674140d`, `43397e3`, `4aa0889`, and `1b5c814`; `aea8ac9`
recorded its documentation.

## x64 controller with i686 Julia: 2026-11-07

Native Windows Julia 1.13.3 (x64) drove Julia 1.13.3 (i686). The focused
cross-architecture suite passed 29 assertions: executable probing, explicit
architecture validation, package testing with a 32-bit word-size assertion,
package-level resume, Job Object resource limits, and descendant cleanup on
timeout and policy exceptions. A further 2 assertions verified juliaup
selection of explicit i686 and default x64 installations. Candidate-failure
regressions passed 8 assertions each on Linux and Windows. The process-limit
check confirmed runner startup and compared child startup at limits 3 and 2.
Linux and native
Windows full suites exited `0` before these review fixes; the targeted suites
were rerun after the fixes. The final process census found only the
pre-existing user Julia session. Local logs and source identities are retained
under `.pkgevalwin/validation/crossarch-20261107/` (ignored by Git).

The package fixture had no external dependencies and used a local registry
stub to avoid network bootstrap. These checks cover the controller/runner
boundary, not general compatibility of third-party packages with i686. No
32-bit controller was tested. Reproduction is described in
[Native Windows testing](windows-testing.md#32-bit-julia-targets-from-a-64-bit-controller).

## Earlier milestones

The superseded M1-M4 plan recorded a ten-package, four-worker Windows soak on
Julia 1.13.3: 8 passes, 2 package failures, no infrastructure errors, and no
reported orphan processes. The input list remains in
[validation/soak-packages.txt](../validation/soak-packages.txt). Treat those as
historical observations, not current coverage or a rerun of protocol 2.

The earlier IntervalArithmetic clone timeout and JuliaInterpreter mixed
precompile/test-failure logs are represented by minimal diagnostic excerpts in
`test/fixtures/logs/` for classification regression checks. A historical network
failure does not imply the later nightly run had the same outcome.
