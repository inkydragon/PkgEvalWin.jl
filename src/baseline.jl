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
                            julia::Union{Nothing,JuliaInstall}=nothing)
    julia = julia === nothing ? resolve_julia(config) : julia
    parts = String[
        "schema=pkgeval-win-baseline/1",
        "julia=$(julia.spec)|$(julia.version)|$(julia.commit)|$(julia.arch)",
        "registry=$(something(registry_commit(config), "none"))",
        "host=$(host_identity(config))",
        "backend=$(config.backend)",
        "goal=$(config.goal)",
        "julia_args=$(join(sort(config.julia_args), ','))",
        "env=$(join(sort(config.env), ','))",
        "threads=$(config.threads)",
        "precompile=$(config.precompile)",
        "time_limit=$(config.time_limit)",
        "memory_limit=$(config.memory_limit)",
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
    catch
        return nothing
    end
    String(json_value(meta, "key", "")) == key || return nothing
    report = try
        load_run_report(cache_dir, config)
    catch
        return nothing
    end
    names = Set(String(result.package) for result in report.results)
    all(pkg -> pkg.name in names, packages) || return nothing
    any(is_infra, report.results) && return nothing
    return report
end

"""
    baseline_cached_report(config, packages; jobs, retry, refresh=false)

Return `(report, cache_hit, key)`.  A completed, non-infra baseline is stored
under `root/cache/baselines/<key>` and reused by later diffs.  The cache write
is atomic (temporary run directory + rename) and guarded by a per-key pid lock.
"""
function baseline_cached_report(config::WinConfiguration, packages::Vector{Package};
                                jobs::Integer=effective_jobs(config),
                                retry::Integer=0,
                                refresh::Bool=false)
    julia = resolve_julia(config)
    key = baseline_cache_key(config, packages; julia)
    root = baseline_cache_root(config)
    mkpath(root)
    cache_dir = joinpath(root, key)
    lock_path = cache_dir * ".lock"
    return FileWatching.Pidfile.mkpidlock(lock_path; stale_age=3600) do
        if !refresh
            cached = cached_baseline_report(cache_dir, config, packages, key)
            cached === nothing || return (cached, true, key)
        end

        tmp = cache_dir * ".tmp-" * randstring(6)
        mkpath(tmp)
        report = try
            evaluate(config, packages; jobs, retry, run_dir=tmp)
        catch
            rm(tmp; recursive=true, force=true)
            rethrow()
        end

        if any(is_infra, report.results)
            rm(tmp; recursive=true, force=true)
            return (report, false, key)
        end

        # A first baseline may seed the shared registry cache.  Recompute the
        # key after the run so the stored entry matches the next lookup.
        stored_key = baseline_cache_key(config, packages; julia)
        stored_dir = joinpath(root, stored_key)
        meta = Dict{String,Any}(
            "schema" => "pkgeval-win-baseline/1",
            "key" => stored_key,
            "created_at" => string(now()),
            "julia" => Dict("version" => string(julia.version),
                            "commit" => julia.commit,
                            "spec" => julia.spec),
            "registry_commit" => registry_commit(config),
            "packages" => [pkg.name for pkg in packages],
        )
        write_json(joinpath(tmp, "complete.json"), meta)
        try
            rm(stored_dir; recursive=true, force=true)
            mv(tmp, stored_dir)
            return (load_run_report(stored_dir, config), false, stored_key)
        catch err
            @warn "could not store baseline cache" cache_dir=stored_dir exception=err
            return (report, false, key)
        end
    end
end
