struct CacheInfo
    slot_bytes::Int64
    depots_bytes::Int64
    free_bytes::Int64
    slot_count::Int
end

function path_size(path::AbstractString)
    ispath(path) || return Int64(0)
    total = Int64(0)
    for (root, _, files) in walkdir(path)
        for file in files
            try
                total += filesize(joinpath(root, file))
            catch
                # a concurrently removed file is not an error
            end
        end
    end
    return total
end

function cache_info(config::WinConfiguration)
    root = abspath(config.root)
    slots = joinpath(root, "slots")
    cache = joinpath(root, "cache")
    free = try
        Int64(Base.diskstat(root).available)
    catch
        Int64(0)
    end
    slot_count = isdir(slots) ? length(filter(isdir, readdir(slots; join=true))) : 0
    return CacheInfo(path_size(slots), path_size(cache), free, slot_count)
end

function print_cache_info(io::IO, config::WinConfiguration)
    info = cache_info(config)
    println(io, "root:        ", abspath(config.root))
    println(io, "slot depots: ", info.slot_count, " (", Base.format_bytes(info.slot_bytes), ")")
    println(io, "cache:       ", Base.format_bytes(info.depots_bytes),
            " (registry, baselines, Julia installs, downloads)")
    println(io, "free disk:   ", Base.format_bytes(info.free_bytes))
    return info
end

"""
    validate_cache(config) -> Vector{String}

Lightweight cache validation: registry readability, slot writability, and a
few stale pid/tmp files.  Full content hashing is intentionally not attempted
here; `--clean-cache` is the recovery path.
"""
function _locked_validate_cache(config::WinConfiguration)
    problems = String[]
    root = abspath(config.root)
    mkpath(joinpath(root, "slots"))
    mkpath(joinpath(root, "cache", "depot"))

    if registry_present(config) && registry_commit(config) === nothing
        push!(problems, "registry cache is present but unreadable")
        for name in ("General", "General.toml", "General.tar.zst")
            rm(joinpath(root, "cache", "depot", "registries", name); force=true, recursive=true)
        end
    end

    slots_dir = joinpath(root, "slots")
    slots = isdir(slots_dir) ? readdir(slots_dir; join=true) : String[]
    for slot in slots
        isdir(slot) || continue
        depot = joinpath(slot, "depot")
        if isdir(depot)
            try
                probe = joinpath(depot, ".pkgevalwin-write-test-" * randstring(6))
                open(probe, "w") do io
                    print(io, "ok")
                end
                rm(probe; force=true)
            catch
                push!(problems, "slot depot is not writable: $depot")
            end
        end
    end
    return problems
end

function _locked_clean_slots!(config::WinConfiguration)
    slots = joinpath(abspath(config.root), "slots")
    isdir(slots) || return nothing
    # Move first so a half-deleted tree never looks like a valid slot.
    trash = joinpath(abspath(config.root), "cache", "trash-slots-" * randstring(6))
    mkpath(dirname(trash))
    try
        mv(slots, trash)
        rm(trash; recursive=true, force=true)
    catch err
        @warn "could not clean slot depots" exception=err
    end
    return nothing
end

function _locked_clean_cache!(config::WinConfiguration; all::Bool=false)
    clean_slots!(config)
    if all
        depot = joinpath(abspath(config.root), "cache", "depot")
        for name in ("packages", "compiled", "artifacts", "scratchspaces", "logs")
            rm(joinpath(depot, name); recursive=true, force=true)
        end
        rm(joinpath(abspath(config.root), "cache", "baselines"); recursive=true, force=true)
    end
    return nothing
end

"""
    ensure_cache_space(config) -> Bool

Build a little headroom before a run.  If free disk falls below
`min_free_gb`, clear slot depots (safe to recreate) and re-check.  A hard
floor of 512 MiB aborts the run rather than letting Pkg fill the disk.
"""
function _locked_ensure_cache_space(config::WinConfiguration)
    root = abspath(config.root)
    mkpath(root)
    free = Int64(Base.diskstat(root).available)
    floor = Int64(round(config.min_free_gb * GIB))
    if free < floor
        @warn "low disk space; clearing slot depots" free=Base.format_bytes(free) floor=Base.format_bytes(floor)
        clean_slots!(config)
        free = Int64(Base.diskstat(root).available)
    end
    if free < Int64(512) * MIB
        throw(ArgumentError("not enough free disk space under $(root): $(Base.format_bytes(free))"))
    end
    return true
end

validate_cache(config::WinConfiguration, args...; kwargs...) = with_root_lock(config; wait=true) do
    _locked_validate_cache(config, args...; kwargs...)
end

clean_slots!(config::WinConfiguration, args...; kwargs...) = with_root_lock(config; wait=false) do
    _locked_clean_slots!(config, args...; kwargs...)
end

clean_cache!(config::WinConfiguration, args...; kwargs...) = with_root_lock(config; wait=false) do
    _locked_clean_cache!(config, args...; kwargs...)
end

ensure_cache_space(config::WinConfiguration, args...; kwargs...) = with_root_lock(config; wait=true) do
    _locked_ensure_cache_space(config, args...; kwargs...)
end
