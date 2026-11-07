# Native Windows testing

Use native Windows Julia to measure Windows behavior. Running Linux Julia in
WSL exercises the local backend instead of Windows Job Objects.

## PowerShell 7

Save the following as a PowerShell script, adjusting the checkout and Julia
paths to your installation:

```powershell
$ErrorActionPreference = 'Stop'
Set-Location 'D:\src\PkgEvalWin.jl'
$julia = 'D:\Julia\bin\julia.exe'
$PSVersionTable.PSVersion
& $julia --startup-file=no -e 'using InteractiveUtils; versioninfo(verbose=true)'
if ($LASTEXITCODE -ne 0) { throw 'Julia identity probe failed' }
& $julia --startup-file=no --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.test()'
$testExit = $LASTEXITCODE
Write-Output "Pkg.test exit code: $testExit"
exit $testExit
```

Record the executable identity, command, exit code, and stdout/stderr. For
longer validation, use `Start-Transcript`/`Stop-Transcript` and keep a separate
result directory for each run. Preserve a source hash list if deploying a copy
of the working tree.

## Launch from WSL

`cmd.exe` and some package tools cannot use a WSL UNC path as their working
directory. Copy into a dedicated Windows-side directory and have PowerShell
change to its Windows path before starting Julia.

```sh
# Choose a dedicated destination and adjust these example paths.
WIN_REPO=/mnt/d/src/PkgEvalWin.jl
mkdir -p "$WIN_REPO"
rsync -a --exclude=.git --exclude=.deps --exclude=.test-root \
  --exclude=.pkgevalwin --exclude=Manifest.toml ./ "$WIN_REPO/"
```

Save the script above as `D:\src\test-pkgevalwin.ps1`, then invoke
PowerShell 7 from WSL:

```sh
'/mnt/c/Program Files/PowerShell/7/pwsh.exe' -NoProfile -File 'D:\src\test-pkgevalwin.ps1'
```

If PowerShell 7 is installed through WindowsApps, use that installation's
`pwsh.exe` path instead. The copied checkout has its own dependency manifest;
do not reuse a Linux-generated manifest as an assumed Windows validation
control. Copying without deletion also avoids removing files from an existing
destination; use a fresh destination when you need an exact source snapshot.

## What to inspect

Run the complete suite, including the Windows-only supervisor cases listed in
[Testing](testing.md). Verify that an intentional FailPkg failure is reported
as a package result and that passing fixtures actually reach `finished`.

After a manual package run, read `summary.md` and each unsuccessful attempt's
phase, result, exception, and log. Check process cleanup against a process
census taken before the run; preserve unrelated Julia sessions. Account for
Windows file-handle release delays when checking workdir cleanup.

Use a short writable root if path warnings appear. Job Objects do not require
Docker and do not turn package evaluation into a security sandbox. Resource
statistics use peak Job memory, not RSS; unavailable I/O is `missing`.

Dated test counts and nightly package outcomes belong in the
[validation record](validation.md), rather than this workflow guide.

## 32-bit Julia targets from a 64-bit controller

Run the test driver with x64 Windows Julia and set the target executable:

```powershell
$env:PKGEVALWIN_TEST_X86_JULIA = 'D:\Julia32\bin\julia.exe'
& 'D:\Julia64\bin\julia.exe' --startup-file=no --project=. -e 'using Pkg; Pkg.test()'
exit $LASTEXITCODE
```

This opt-in suite checks target architecture detection, explicit architecture
mismatches, a package test asserting `Sys.WORD_SIZE == 32`, package-level
resume, and Job Object timeout, memory, process-count, and policy-error paths.
It also checks descendant cleanup after timeout and policy exceptions. The
controller remains 64-bit. This does not validate running PkgEvalWin inside 32-bit Julia.
