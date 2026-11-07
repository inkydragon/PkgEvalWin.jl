using PkgEvalWin
root, run_dir, marker = ARGS
cfg = WinConfiguration(; root, jobs=1, env=["PKGEVAL_PAUSE_MARKER=" * marker])
packages = [package_from_path(joinpath(@__DIR__, "fixtures", name)) for name in ("NoTestsPkg", "SlowPkg")]
evaluate(cfg, packages; run_dir, resolve_versions=false)
