struct JuliaInstall
    path::String
    version::VersionNumber
    commit::String
    arch::String
    spec::String
end

function Base.show(io::IO, j::JuliaInstall)
    print(io, "JuliaInstall(", j.version, ", ", repr(j.spec), ", ", repr(j.path), ")")
end

julia_exe_name() = Sys.iswindows() ? "julia.exe" : "julia"
depot_separator() = Sys.iswindows() ? ";" : ":"


function _julia_executable(path::AbstractString)
    path = abspath(expanduser(path))
    isfile(path) && return path
    isdir(path) || return nothing
    candidate = joinpath(path, "bin", julia_exe_name())
    isfile(candidate) && return candidate
    candidate = joinpath(path, julia_exe_name())
    isfile(candidate) && return candidate
    return nothing
end

function _juliaup_roots()
    roots = String[]
    haskey(ENV, "JULIAUP_DEPOT_PATH") && push!(roots, ENV["JULIAUP_DEPOT_PATH"])
    push!(roots, joinpath(homedir(), ".julia", "juliaup"))
    return unique(filter(isdir, roots))
end

function _find_juliaup(spec::AbstractString)
    spec = startswith(spec, "v") ? spec[2:end] : spec
    for root in _juliaup_roots()
        entries = try
            readdir(root)
        catch
            continue
        end
        matches = filter(name -> startswith(name, "julia-" * spec), entries)
        sort!(matches; rev=true)
        for name in matches
            exe = _julia_executable(joinpath(root, name))
            exe === nothing || return exe
        end
    end
    return nothing
end

function _probe_julia(path::AbstractString)
    code = "print(VERSION, \"|\", Sys.ARCH, \"|\", Base.GIT_VERSION_INFO.commit)"
    cmd = `$(path) --startup-file=no --color=no -e $code`
    out = try
        read(cmd, String)
    catch err
        throw(ArgumentError("failed to run Julia at $(path): $(sprint(showerror, err))"))
    end
    parts = split(strip(out), '|')
    length(parts) == 3 ||
        throw(ArgumentError("unexpected version probe output from $(path): $(repr(out))"))
    return (; version=VersionNumber(parts[1]), arch=String(parts[2]), commit=String(parts[3]))
end

"""
    resolve_julia(config) -> JuliaInstall

Resolve `config.julia` to a concrete executable.  v1 supports:

- `current`: the Julia running PkgEvalWin;
- a local installation directory or executable;
- a version string installed through juliaup (e.g. `1.12.7`).

Remote release/nightly/PR downloads are a later milestone; the error message
tells the user to pass a local path or use juliaup.
"""
function julia_share_depots(julia::JuliaInstall)
    install = dirname(dirname(julia.path))
    return [candidate for candidate in (joinpath(install, "share", "julia"),
                                        joinpath(install, "local", "share", "julia"))
            if isdir(candidate)]
end

function host_identity(config::WinConfiguration)
    return string(Sys.MACHINE, "|", Sys.KERNEL, "|", Sys.ARCH, "|", gethostname(),
                  "|", Sys.CPU_THREADS, "|", Int64(Sys.total_memory()), "|", config.backend)
end

function resolve_julia(config::WinConfiguration)
    spec = strip(config.julia)
    path = if spec == "current"
        joinpath(Sys.BINDIR, julia_exe_name())
    elseif ispath(spec)
        _julia_executable(spec)
    elseif spec in ("release", "nightly") || startswith(spec, "pr")
        throw(ArgumentError(
            "julia=$(spec) requires downloading a build, which this v1 slice does not do yet; " *
            "use julia=\"current\", a local path, or a version installed through juliaup"))
    else
        _find_juliaup(spec)
    end

    path === nothing &&
        throw(ArgumentError(
            "could not resolve julia=$(repr(config.julia)); pass --julia current, " *
            "a local julia directory/executable, or install that version with juliaup"))

    probe = _probe_julia(path)
    return JuliaInstall(path, probe.version, probe.commit, probe.arch, spec)
end
