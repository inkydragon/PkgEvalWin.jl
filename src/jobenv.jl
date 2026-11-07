"""
    DepotLayout

Filesystem view of one job: the writable depot plus HOME/TMP/AppData and the
resulting read-only depot stack.
"""
struct DepotLayout
    depot::String
    home::String
    tmp::String
    appdata::String
    localappdata::String
    depots::Vector{String}
end

function job_depot(config::WinConfiguration, job_dir::AbstractString,
                   slot::Union{Nothing,Int})
    return config.cache_mode == :slot && slot !== nothing ?
        joinpath(abspath(config.root), "slots", string(slot), "depot") :
        joinpath(job_dir, "depot")
end

function depot_layout(config::WinConfiguration, job_dir::AbstractString,
                      julia::JuliaInstall; slot::Union{Nothing,Int}=nothing)
    depot = job_depot(config, job_dir, slot)
    home = joinpath(job_dir, "home")
    tmp = joinpath(job_dir, "tmp")
    appdata = joinpath(home, "AppData", "Roaming")
    localappdata = joinpath(home, "AppData", "Local")

    registry_cache = joinpath(abspath(config.root), "cache", "depot")
    depots = String[depot]
    registry_present = isdir(joinpath(registry_cache, "registries", "General")) ||
                       isfile(joinpath(registry_cache, "registries", "General.toml"))
    registry_present && push!(depots, registry_cache)
    append!(depots, julia_share_depots(julia))

    return DepotLayout(depot, home, tmp, appdata, localappdata, depots)
end

"""
    clean_julia_env() -> Dict{String,String}

Copy the process environment but remove inherited `JULIA_*` settings.  The
only exception is `JULIA_PKG_SERVER`, which is a mirror configuration rather
than a global package/depot setting.
"""
function clean_julia_env()
    env = Dict{String,String}()
    for (key, value) in ENV
        if startswith(key, "JULIA_") && key != "JULIA_PKG_SERVER"
            continue
        end
        env[key] = value
    end
    return env
end

"""
    job_env(config, job_dir, julia; slot=nothing) -> Dict{String,String}

Build a clean environment for the job.  The developer's global depot/startup
settings do not leak in: the job gets its own depot, home, temp and AppData
directories.
"""
function job_env(config::WinConfiguration, job_dir::AbstractString, julia::JuliaInstall;
                slot::Union{Nothing,Int}=nothing)
    layout = depot_layout(config, job_dir, julia; slot)
    for dir in (layout.depot, layout.home, layout.tmp, layout.appdata, layout.localappdata)
        mkpath(dir)
    end

    env = clean_julia_env()
    env["JULIA_DEPOT_PATH"] = join(layout.depots, depot_separator())
    env["JULIA_PKG_PRECOMPILE_AUTO"] = "0"
    env["JULIA_NUM_THREADS"] = string(config.threads)
    env["JULIA_CPU_THREADS"] = string(config.threads)
    env["OPENBLAS_NUM_THREADS"] = string(config.threads)
    env["JULIA_PKGEVAL"] = "true"
    env["PKGEVAL"] = "true"
    env["CI"] = "true"
    env["PYTHON"] = ""
    env["R_HOME"] = "*"

    env["HOME"] = layout.home
    env["USERPROFILE"] = layout.home
    env["TMP"] = layout.tmp
    env["TEMP"] = layout.tmp
    env["TMPDIR"] = layout.tmp
    env["APPDATA"] = layout.appdata
    env["LOCALAPPDATA"] = layout.localappdata

    for flag in config.env
        eq = findfirst('=', flag)
        eq === nothing && throw(ArgumentError("env entry must be KEY=VALUE: $(repr(flag))"))
        key = String(flag[1:prevind(flag, eq)])
        value = String(flag[nextind(flag, eq):end])
        env[key] = value
    end
    return env
end

const registry_lock = ReentrantLock()

function capture_registry(depot::AbstractString, root::AbstractString)
    src = joinpath(depot, "registries")
    isdir(src) || return nothing
    dst = joinpath(abspath(root), "cache", "depot", "registries")
    lock(registry_lock) do
        try
            # Once the shared cache is seeded, keep it as the source of truth.
            # Overwriting it with a job-local copy changes the registry tree
            # hash after a baseline key has been computed and defeats the
            # baseline cache.
            if ispath(joinpath(dst, "General")) || isfile(joinpath(dst, "General.toml"))
                return
            end
            mkpath(dst)
            cp(src, dst; force=true)
        catch err
            @warn "could not update registry cache" exception=err
        end
    end
    return nothing
end
