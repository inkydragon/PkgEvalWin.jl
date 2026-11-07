# Running the tests on Windows from WSL

The development shell may be WSL while the target is native Windows Julia.
WSL can invoke the Windows `julia.exe` directly; the main gotcha is that the
WSL current directory is a UNC path (`\\wsl.localhost\...`), which `cmd.exe`
and some Windows tools do not support. Use a Windows-side checkout and Windows
paths for `--project`/`--path`.

```sh
WIN_JULIA=/mnt/d/env/julia/.julia/juliaup/julia-1.13.3+0.x64.w64.mingw32/bin/julia.exe
WIN_REPO=/mnt/d/env/julia/PkgEvalWin-test          # Windows: D:\env\julia\PkgEvalWin-test

# Copy the working tree to the Windows side (exclude Linux depots).
rsync -a --delete \
  --exclude=.git --exclude=.deps --exclude=.test-root --exclude=Manifest.toml \
  ./ "$WIN_REPO/"

# Run the native Windows test suite.
"$WIN_JULIA" --startup-file=no --project=D:/env/julia/PkgEvalWin-test \
  -e 'using Pkg; Pkg.instantiate(); Pkg.test()'
```

The suite covers:

- package spec parsing and configuration;
- local fixture evaluation (Hello/Fail/NoTests);
- Windows-only Job Object supervisor tests:
  - timeout (`TerminateJobObject`);
  - log limit;
  - inactivity detection;
  - memory/process limits, policy exceptions, and descendant cleanup;
- diff regression/unchanged classification (`ConditionalPkg` fixture);
- durable attempts, forced host termination, resume, retries, cross-process locks,
  cache publication failures, protocol rejection, and CLI/resource validation.

`Pkg.test` on Windows uses `:jobobject`; Linux uses `:local`. The stability
refactor passed package tests on Linux and native Windows with Julia 1.13.3,
plus targeted policy, cache, UTF-8, and protocol checks on both platforms.
PowerShell 7.6.9 drove the native validation.

The four-package nightly run used Julia 1.15.0-DEV.448 (`6b6a1fee`):
IntervalArithmetic, SetRounding, and IRTools passed; JuliaInterpreter reported
2 code-coverage test failures, retaining the child precompile diagnostic as a
tag. No real-package baseline ran. Attempt records, phases, logs, manifests,
and source hashes are retained locally under
`.pkgevalwin/validation/stability-20261107/`. No validation processes remained.

Nightly execution used a frozen source snapshot. Final resolver/cache protocol
guards were checked separately on both platforms, and the final resolver chose
the identical four package identities. See the local `verification.json` for
these validation boundaries.

The CI workflow defines Windows/Ubuntu jobs for Julia 1.10 and 1.12; those CI
jobs were not run as part of this local validation.

If `julia.exe` is not on the Windows PATH, invoke it through PowerShell:

```sh
/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe \
  -NoProfile -Command '& "D:\env\julia\.julia\juliaup\julia-1.13.3+0.x64.w64.mingw32\bin\julia.exe" --version'
```
