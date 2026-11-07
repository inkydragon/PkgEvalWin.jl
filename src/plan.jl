struct PlanEntry
    package::Package
    resolved::Bool
    error::Union{Nothing,String}
end

struct Plan
    schema::String
    julia::JuliaInstall
    registry::String
    registry_commit::Union{Nothing,String}
    fingerprint::String
    packages::Vector{PlanEntry}
    path::String
end

function plan_entry_dict(entry::PlanEntry)
    dict = package_dict(entry.package)
    dict["resolved"] = entry.resolved
    entry.error === nothing || (dict["resolution_error"] = entry.error)
    return dict
end

function plan_dict(plan::Plan)
    return Dict{String,Any}(
        "schema" => plan.schema,
        "julia" => Dict{String,Any}(
            "spec" => plan.julia.spec,
            "version" => string(plan.julia.version),
            "commit" => plan.julia.commit,
            "path" => plan.julia.path,
            "arch" => plan.julia.arch,
        ),
        "registry" => plan.registry,
        "registry_commit" => plan.registry_commit,
        "host_fingerprint" => plan.fingerprint,
        "packages" => plan_entry_dict.(plan.packages),
    )
end

function resolver_script()
    return joinpath(dirname(@__DIR__), "runner", "resolve.jl")
end

function registry_cache(config::WinConfiguration)
    return joinpath(abspath(config.root), "cache", "depot")
end

function registry_present(config::WinConfiguration)
    dir = registry_cache(config)
    return isdir(joinpath(dir, "registries", "General")) ||
           isfile(joinpath(dir, "registries", "General.toml"))
end

function registry_commit(config::WinConfiguration)
    toml = joinpath(registry_cache(config), "registries", "General.toml")
    if !isfile(toml)
        tree = joinpath(registry_cache(config), "registries", "General")
        isfile(joinpath(tree, "Registry.toml")) || return nothing
        return path_content_hash(tree)
    end
    data = try
        TOML.parsefile(toml)
    catch
        return nothing
    end
    value = get(data, "git-tree-sha1", nothing)
    return value === nothing ? nothing : String(value)
end

"""
    ensure_registry(config, julia) -> Bool

Make sure a General registry exists in the per-root cache depot.  This is the
only network operation `plan` may perform; it installs no packages.
"""
function _locked_ensure_registry(config::WinConfiguration, julia::JuliaInstall)
    registry_present(config) && return true
    env = resolver_env(config, julia)
    log_path = joinpath(abspath(config.root), "cache", "registry-bootstrap.log")
    mkpath(dirname(log_path))
    cmd = `$(julia.path) --startup-file=no --color=no -e "using Pkg; Pkg.Registry.add(\"General\")"`
    result = try
        run_captured(cmd; env, dir=abspath(config.root), log_path,
                     timeout=180, log_limit=2^20)
    catch err
        @warn "could not bootstrap the General registry" exception=err
        return false
    end
    if result.exitcode != 0 || !registry_present(config)
        @warn "could not bootstrap the General registry; versions will be resolved at run time" log=log_path
        return false
    end
    return true
end

function resolver_env(config::WinConfiguration, julia::JuliaInstall)
    env = clean_julia_env()
    depots = String[registry_cache(config)]
    append!(depots, julia_share_depots(julia))
    env["JULIA_DEPOT_PATH"] = join(depots, depot_separator())
    env["JULIA_PKG_PRECOMPILE_AUTO"] = "0"
    env["JULIA_NUM_THREADS"] = "1"
    return env
end

function _resolvable(pkg::Package)
    return pkg.path === nothing && pkg.url === nothing && pkg.rev === nothing
end

"""
    resolve_packages(config, julia, packages) -> (packages, errors)

Resolve registry package names to UUID and the latest compatible non-yanked
version.  Explicit versions are preserved; local paths and URL/rev packages
are left untouched.
"""
function resolve_packages(config::WinConfiguration, julia::JuliaInstall,
                          packages::Vector{Package})
    names = unique([pkg.name for pkg in packages if _resolvable(pkg) && pkg.version === nothing])
    isempty(names) && return packages, Dict{String,String}()
    registry_present(config) || return packages, Dict{String,String}()

    dir = joinpath(abspath(config.root), "cache", "resolutions", new_run_id())
    mkpath(dir)
    input = joinpath(dir, "input.toml")
    output = joinpath(dir, "output.toml")
    open(input, "w") do io
        TOML.print(io, Dict("schema" => "pkgeval-win-resolve/2", "packages" => names))
    end
    env = resolver_env(config, julia)
    cmd = `$(julia.path) --startup-file=no --color=no $(resolver_script()) $(input) $(output)`
    result = try
        run_captured(cmd; env, dir, log_path=joinpath(dir, "resolve.log"),
                     timeout=120, log_limit=2^20)
    catch err
        @warn "registry resolution failed; leaving versions unresolved" exception=err
        return packages, Dict(name => "registry resolution failed; evidence: $dir" for name in names)
    end
    if result.exitcode != 0 || !isfile(output)
        @warn "registry resolution failed; leaving versions unresolved" log=joinpath(dir, "resolve.log")
        return packages, Dict(name => "registry resolution failed; evidence: $dir" for name in names)
    end

    data = TOML.parsefile(output)
    get(data, "schema", "") == "pkgeval-win-resolve/2" || throw(ArgumentError("unsupported resolver protocol; evidence: $dir"))
    resolved = get(data, "results", Dict{String,Any}())
    errors = Dict{String,String}()
    updated = Package[]
    for pkg in packages
        entry = get(resolved, pkg.name, nothing)
        if entry === nothing
            push!(updated, pkg)
        elseif get(entry, "resolved", false) == true
            version = pkg.version === nothing ? VersionNumber(String(entry["version"])) : pkg.version
            uuid = UUID(String(entry["uuid"]))
            push!(updated, Package(; name=pkg.name, uuid, version,
                                   url=pkg.url, rev=pkg.rev, path=pkg.path))
        else
            errors[pkg.name] = String(get(entry, "error", "resolution failed"))
            push!(updated, pkg)
        end
    end
    return updated, errors
end

function host_fingerprint(config::WinConfiguration, julia::JuliaInstall,
                          registry_commit_value::Union{Nothing,String})
    parts = String[
        Sys.MACHINE,
        string(Sys.KERNEL),
        string(Sys.ARCH),
        gethostname(),
        string(Sys.CPU_THREADS),
        string(Int64(Sys.total_memory())),
        string(julia.version),
        julia.commit,
        something(registry_commit_value, "none"),
        string(config.backend),
    ]
    return bytes2hex(sha256(join(parts, '\0')))
end

"""
    plan_packages(config, packages; plan_path, resolve=true) -> Plan

Resolve registry versions (unless `resolve=false`), record the Julia/registry
identity and a host fingerprint, and write `plan.json`.
"""
function _locked_plan_packages(config::WinConfiguration, packages::Vector{Package};
                       plan_path::AbstractString, resolve::Bool=true,
                       julia::Union{Nothing,JuliaInstall}=nothing)
    validate_config(config)
    isempty(packages) && throw(ArgumentError("no packages requested"))
    julia = julia === nothing ? resolve_julia(config) : julia

    needs_registry = any(pkg -> _resolvable(pkg) && pkg.version === nothing, packages)
    if resolve && needs_registry
        ensure_registry(config, julia)
    end
    errors = Dict{String,String}()
    if resolve && needs_registry && registry_present(config)
        packages, errors = resolve_packages(config, julia, packages)
    end

    registry_commit_value = registry_commit(config)
    fingerprint = host_fingerprint(config, julia, registry_commit_value)
    entries = PlanEntry[]
    for pkg in packages
        resolved = pkg.version !== nothing || pkg.path !== nothing
        push!(entries, PlanEntry(pkg, resolved, get(errors, pkg.name, nothing)))
    end
    plan = Plan("pkgeval-win-plan/2", julia, config.registry, registry_commit_value,
                fingerprint, entries, abspath(plan_path))
    write_json(plan.path, plan_dict(plan))
    return plan
end

function print_plan(io::IO, plan::Plan)
    println(io, "Julia: ", plan.julia.version, " (", plan.julia.spec, ", ", plan.julia.arch, ")")
    println(io, "Registry: ", plan.registry, " @ ", something(plan.registry_commit, "unknown"))
    println(io, "Host fingerprint: ", plan.fingerprint)
    println(io, "Packages (", length(plan.packages), "):")
    for entry in plan.packages
        pkg = entry.package
        version = pkg.version === nothing ? (pkg.path === nothing ? "latest" : "path") : string(pkg.version)
        suffix = entry.resolved ? "" : " (unresolved)"
        entry.error === nothing || (suffix *= " [" * entry.error * "]")
        println(io, "  - ", pkg.name, " ", version, suffix)
    end
    println(io, "Plan: ", plan.path)
    return nothing
end

plan_packages(config::WinConfiguration, args...; kwargs...) = with_root_lock(config; wait=true) do
    _locked_plan_packages(config, args...; kwargs...)
end

ensure_registry(config::WinConfiguration, args...; kwargs...) = with_root_lock(config; wait=true) do
    _locked_ensure_registry(config, args...; kwargs...)
end
