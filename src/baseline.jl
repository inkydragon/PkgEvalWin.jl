import FileWatching

"""
    baseline_cache_root(config) -> String

Per-root cache of completed baseline runs used by `diff`.
"""
baseline_cache_root(config::WinConfiguration) =
    joinpath(abspath(config.root), "cache", "baselines")

function path_content_hash(path::AbstractString)
    isdir(path) || return "missing"
    files = String[]
    for (root, _, names) in walkdir(path)
        for name in names
            file = joinpath(root, name)
            rel = relpath(file, path)
            occursin(r"(^|[\\/])\.git([\\/]|$)", rel) && continue
            push!(files, file)
        end
    end
    sort!(files)
    digest = SHA.SHA2_256_CTX()
    for file in files
        SHA.update!(digest, codeunits(relpath(file, path)))
        SHA.update!(digest, UInt8[0])
        SHA.update!(digest, read(file))
    end
    return bytes2hex(SHA.digest!(digest))
end

function package_identity(pkg::Package)
    parts = String[pkg.name,
                   pkg.uuid === nothing ? "-" : string(pkg.uuid),
                   pkg.version === nothing ? "-" : string(pkg.version),
                   pkg.url === nothing ? "-" : pkg.url,
                   pkg.rev === nothing ? "-" : pkg.rev,
                   pkg.path === nothing ? "-" : pkg.path]
    pkg.path === nothing || push!(parts, path_content_hash(pkg.path))
    return join(parts, "|")
end

"""
    baseline_cache_key(config, packages; julia=resolve_julia(config)) -> String

Stable key for a baseline run: Julia identity, registry tree hash, host
identity, result-affecting settings, and the requested packages (including a
content hash for local path packages).
"""
function baseline_cache_key(config::WinConfiguration, packages::Vector{Package};
                            julia::Union{Nothing,JuliaInstall}=nothing, retry::Integer=0,
                            jobs::Integer=effective_jobs(config))
    julia = julia === nothing ? resolve_julia(config) : julia
    parts = String[
        "schema=pkgeval-win-baseline/2;protocol=2;policy=2",
        "julia=$(julia.spec)|$(julia.version)|$(julia.commit)|$(julia.arch)",
        "registry=$(something(registry_commit(config), "none"))",
        "host=$(host_identity(config))",
        "backend=$(config.backend)",
        "goal=$(config.goal)",
        "julia_args=$(JSON3.write(config.julia_args))",
        "env=$(JSON3.write(config.env))",
        "threads=$(config.threads)",
        "jobs=$jobs",
        "log_limit=$(config.log_limit)",
        "retry=$retry",
        "cache_mode=$(config.cache_mode)",

        "time_limit=$(config.time_limit)",
        "memory_limit=$(effective_memory_limit(config))",
        "process_limit=$(config.process_limit)",
        "inactivity_limit=$(config.inactivity_limit)",
    ]
    for pkg in sort(packages; by=pkg -> pkg.name)
        push!(parts, "pkg=" * package_identity(pkg))
    end
    return bytes2hex(sha256(join(parts, '\0')))
end

function cached_baseline_report(cache_dir::AbstractString, config::WinConfiguration,
                                packages::Vector{Package}, key::AbstractString)
    isfile(joinpath(cache_dir, "complete.json")) || return nothing
    meta = try
        JSON3.read(read(joinpath(cache_dir, "complete.json"), String))
    catch err
        throw(ArgumentError("invalid baseline metadata; data preserved: $(sprint(showerror, err))"))
    end
    json_value(meta, "schema", "") == "pkgeval-win-baseline/2" || throw(ArgumentError("unsupported baseline protocol; data preserved"))
    String(json_value(meta, "key", "")) == key || return nothing
    report = try
        load_run_report(cache_dir, config)
    catch err
        err isa ArgumentError && occursin("unsupported", sprint(showerror, err)) && rethrow()
        return nothing
    end
    names = Set(String(result.package) for result in report.results)
    all(pkg -> pkg.name in names, packages) || return nothing
    any(r -> is_infra(r) || r.retryable || (r.reason === :network || r.reason === :time_limit), report.results) && return nothing
    return report
end

"""
    baseline_cached_report(config, packages; jobs, retry, refresh=false)

Return `(report, cache_hit, key)`.  A completed, non-infra baseline is stored
under `root/cache/baselines/<key>` and reused by later diffs.  The cache write
is atomic (temporary run directory + rename) and guarded by the root PID lock.
"""
function _baseline_cached_report(config::WinConfiguration, packages::Vector{Package};
                                jobs::Integer=effective_jobs(config),
                                retry::Integer=0,
                                refresh::Bool=false, classifier=default_classifier,
                                inactivity_check=default_inactivity_check)
    0 < jobs <= typemax(Int) || throw(ArgumentError("invalid jobs"))
    0 <= retry < typemax(Int) || throw(ArgumentError("invalid retry budget"))
    config = WinConfiguration(config; jobs=Int(jobs))
    julia = resolve_julia(config)
    ensure_registry(config, julia)
    key = baseline_cache_key(config, packages; julia, retry, jobs)
    root = baseline_cache_root(config)
    mkpath(root)
    cache_dir = joinpath(root, key)
    lock_path = cache_dir * ".lock"
    return (function ()
        if !refresh
            cached = cached_baseline_report(cache_dir, config, packages, key)
            cached === nothing || return (cached, true, key)
        end

        tmp = cache_dir * ".tmp-" * randstring(6)
        mkpath(tmp)
        report = try
            evaluate(config, packages; jobs, retry, run_dir=tmp, classifier, inactivity_check)
        catch
            rethrow()
        end

        if !cacheable_run(report)
            return (report, false, key)
        end

        # A first baseline may seed the shared registry cache.  Recompute the
        # key after the run so the stored entry matches the next lookup.
        stored_key = baseline_cache_key(config, packages; julia, retry, jobs)
        stored_dir = joinpath(root, stored_key)
        meta = Dict{String,Any}(
            "schema" => "pkgeval-win-baseline/2",
            "key" => stored_key,
            "created_at" => string(now()),
            "julia" => Dict("version" => string(julia.version),
                            "commit" => julia.commit,
                            "spec" => julia.spec),
            "registry_commit" => registry_commit(config),
            "packages" => [pkg.name for pkg in packages],
        )
        write_json(joinpath(tmp, "complete.json"), meta)
        backup = stored_dir * ".old-" * randstring(6)
        moved = false
        try
            ispath(stored_dir) && mv(stored_dir, backup)
            publish_baseline_directory(tmp, stored_dir)
            moved = true
            published = load_run_report(stored_dir, config)
            ispath(backup) && rm(backup; recursive=true, force=true)
            return (published, false, stored_key)
        catch err
            @warn "could not store baseline cache" cache_dir=stored_dir exception=err
            if moved
                return (load_run_report(stored_dir, config), false, stored_key)
            end
            ispath(backup) && !ispath(stored_dir) && mv(backup, stored_dir)
            return (report, false, key)
        end
    end)()
end

function baseline_cached_report(config::WinConfiguration, packages::Vector{Package}; classifier=default_classifier, inactivity_check=default_inactivity_check, kwargs...)
    with_root_lock(config) do
        if classifier !== default_classifier || inactivity_check !== default_inactivity_check
            @info "baseline result cache disabled: custom classifier or inactivity policy has no stable cache identity"
            options = Dict(kwargs)
            pop!(options, :refresh, nothing)
            return (evaluate(config, packages; classifier, inactivity_check, options...), false, nothing)
        end
        _baseline_cached_report(config, packages; classifier, inactivity_check, kwargs...)
    end
end

function cacheable_run(report)
    any(r -> is_infra(r) || r.retryable || (r.reason === :network || r.reason === :time_limit), report.results) && return false
    root = joinpath(report.run_dir, "attempts")
    for (dir, _, files) in walkdir(root)
        "result.json" in files || continue
        r = result_from_dict(JSON3.read(read(joinpath(dir, "result.json"), String)), report.run_dir)
        (is_infra(r) || r.retryable || (r.reason === :network || r.reason === :time_limit)) && return false
    end
    return true
end

# Kept separate so publication failures can be fault-injected in a test subprocess.
publish_baseline_directory(source::String, destination::String) = Base.Filesystem.rename(source, destination)
