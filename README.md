# PkgEvalWin.jl

Evaluate explicitly selected Julia packages on Windows. PkgEvalWin runs each
package in a separate Julia process and produces a console summary, Markdown
report, JSON results, and logs.

On Windows, the default backend uses Job Objects for resource limits and
process-tree cleanup. Fresh writable depots are the default. This is process
and depot isolation, not a security sandbox for untrusted code.

## Quick start

Requires Julia 1.10 or later. Run from a checkout of this repository:

```sh
julia --project -e 'using Pkg; Pkg.instantiate()'
julia --project bin/pkgeval-win.jl doctor --root .pkgevalwin
julia --project bin/pkgeval-win.jl run --package Example --root .pkgevalwin
```

Read `.pkgevalwin/runs/<id>/summary.md` for the result. Julia builds must already
be installed; use `--julia` to select an executable, installation directory,
or a version available through juliaup.

## Documentation

- [Usage and CLI options](docs/usage.md)
- [Julia API and policy hooks](docs/api.md)
- [Results and runner protocol](docs/results.md)
- [Recovery, retries, and caches](docs/recovery-and-cache.md)
- [Architecture](docs/architecture.md)
- [Testing and validation](docs/testing.md)
- [Documentation index](docs/README.md)
