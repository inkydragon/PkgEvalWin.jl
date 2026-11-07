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
- diff regression/unchanged classification (`ConditionalPkg` fixture).

`Pkg.test` on Windows uses the `:jobobject` backend by default; on Linux it
uses `:local`. Locally verified on Windows 11 with Julia 1.10.13, 1.11.2 and
1.13.3 (72 tests each). The same code is exercised by the GitHub Actions matrix
in `.github/workflows/test.yml` (`windows-latest` and `ubuntu-latest`, Julia
1.10 and 1.12).

If `julia.exe` is not on the Windows PATH, invoke it through PowerShell:

```sh
/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe \
  -NoProfile -Command '& "D:\env\julia\.julia\juliaup\julia-1.13.3+0.x64.w64.mingw32\bin\julia.exe" --version'
```
