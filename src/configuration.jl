"""
    WinConfiguration(; kwargs...)

Settings for a PkgEvalWin run.  The package list is *not* part of the
configuration; it is passed explicitly to `plan`/`evaluate`.
"""
Base.@kwdef struct WinConfiguration
    name::String = "unnamed"

    # Julia source: "current", a local installation directory/executable,
    # a version string (resolved through juliaup), or a future remote spec.
    julia::String = "current"
    julia_args::Vector{String} = String[]
    arch::String = "auto"

    # Registry is only used for UUID/version resolution; PkgEvalWin never
    # enumerates the whole registry in v1.
    registry::String = "master"

    # Windows defaults to the Job Object backend; other platforms use the
    # plain local backend.
    backend::Symbol = Sys.iswindows() ? :jobobject : :local

    # Filesystem and cache
    root::String = joinpath(homedir(), ".pkgevalwin")
    cache_mode::Symbol = :fresh
    min_free_gb::Float64 = 2.0

    # Environment and resources
    env::Vector{String} = String[]
    jobs::Int = 0                  # 0 = auto
    threads::Int = 1

    # Goals and limits
    goal::Symbol = :test
    log_limit::Int64 = 2^20        # 1 MiB
    time_limit::Float64 = 30 * 60
    memory_limit::Int64 = 0        # 0 = auto: min(8 GiB, 50% RAM)
    process_limit::Int = 256
    inactivity_limit::Float64 = 300
    keep_workdir::Bool = false
end

function WinConfiguration(config::WinConfiguration; kwargs...)
    overrides = Dict{Symbol,Any}(kwargs)
    values = Dict{Symbol,Any}()
    for field in fieldnames(WinConfiguration)
        values[field] = get(overrides, field, getfield(config, field))
        delete!(overrides, field)
    end
    isempty(overrides) ||
        throw(ArgumentError("unknown configuration fields: $(join(keys(overrides), ", "))"))
    return WinConfiguration(; values...)
end

const GIB = Int64(2)^30
const MIB = Int64(2)^20

"""
    effective_memory_limit(config) -> Int64

Resolve the automatic memory limit.  The default is deliberately
conservative for developer machines: at most 8 GiB and at most half of the
physical memory.
"""
function effective_memory_limit(config::WinConfiguration)
    config.memory_limit > 0 && return config.memory_limit
    total = Int64(Sys.total_memory())
    return max(Int64(1) * GIB, min(Int64(8) * GIB, total ÷ 2))
end

"""
    effective_jobs(config) -> Int

Resolve the automatic job count.  At most four, and at most one job per
4 GiB of physical memory so a laptop does not swap itself to death.
"""
function effective_jobs(config::WinConfiguration)
    config.jobs > 0 && return config.jobs
    by_cpu = max(1, Sys.CPU_THREADS)
    by_mem = max(1, Int(Int64(Sys.total_memory()) ÷ (4 * GIB)))
    return min(4, by_cpu, by_mem)
end

supported_target_arch(arch::AbstractString) = arch == string(Sys.ARCH) ||
    (Sys.iswindows() && Sys.ARCH == :x86_64 && arch == "i686")

function validate_config(config::WinConfiguration)
    isempty(strip(config.julia)) && throw(ArgumentError("julia must not be empty"))
    config.goal in (:test, :load) ||
        throw(ArgumentError("unsupported goal $(config.goal); expected :test or :load"))
    config.backend in (:local, :jobobject) ||
        throw(ArgumentError("unsupported backend $(config.backend); expected :local or :jobobject"))
    config.backend == :jobobject && !Sys.iswindows() &&
        throw(ArgumentError("the :jobobject backend is only available on Windows"))
    config.cache_mode in (:fresh, :slot) ||
        throw(ArgumentError("unsupported cache_mode $(config.cache_mode); expected :fresh or :slot"))
    (config.arch == "auto" || supported_target_arch(config.arch)) ||
        throw(ArgumentError("target architecture $(config.arch) is not supported on $(Sys.MACHINE)"))
    config.registry == "master" || throw(ArgumentError("only the default registry is supported"))
    for (name, value) in ((:time_limit, config.time_limit), (:inactivity_limit, config.inactivity_limit), (:min_free_gb, config.min_free_gb))
        isfinite(value) || throw(ArgumentError("$name must be finite"))
    end
    config.inactivity_limit > 0 || throw(ArgumentError("inactivity_limit must be positive"))
    config.min_free_gb * GIB < typemax(Int64) || throw(ArgumentError("min_free_gb overflows"))
    for entry in config.env
        occursin(r"^[A-Za-z_][A-Za-z0-9_]*=", entry) && !occursin('\0', entry) ||
            throw(ArgumentError("invalid environment entry: $(repr(entry))"))
    end
    config.time_limit > 0 || throw(ArgumentError("time_limit must be positive"))
    config.log_limit > 0 || throw(ArgumentError("log_limit must be positive"))
    config.memory_limit >= 0 || throw(ArgumentError("memory_limit must be non-negative"))
    config.process_limit <= typemax(UInt32) || throw(ArgumentError("process_limit overflows Windows DWORD"))
    config.process_limit > 0 || throw(ArgumentError("process_limit must be positive"))
    config.threads >= 1 || throw(ArgumentError("threads must be at least 1"))
    config.jobs >= 0 || throw(ArgumentError("jobs must be non-negative"))
    config.min_free_gb >= 0 || throw(ArgumentError("min_free_gb must be non-negative"))
    isempty(strip(config.root)) && throw(ArgumentError("root must not be empty"))
    occursin('\0', config.root) && throw(ArgumentError("root must not contain NUL"))
    length(abspath(config.root)) > 220 &&
        @warn "root path is long; Windows packages may hit MAX_PATH" root=config.root
    return config
end

function Base.show(io::IO, config::WinConfiguration)
    print(io, "WinConfiguration(", repr(config.name), ", julia=", repr(config.julia),
          ", backend=", repr(config.backend), ", root=", repr(config.root), ")")
end

function Base.show(io::IO, ::MIME"text/plain", config::WinConfiguration)
    println(io, "PkgEvalWin configuration '", config.name, "' (")
    println(io, "  julia:       ", config.julia)
    println(io, "  backend:     ", config.backend)
    println(io, "  root:        ", config.root)
    println(io, "  goal:        ", config.goal)
    println(io, "  cache:       ", config.cache_mode)
    println(io, "  jobs:        ", effective_jobs(config), " (configured: ", config.jobs, ")")
    println(io, "  memory:      ", Base.format_bytes(effective_memory_limit(config)),
            " (configured: ", config.memory_limit == 0 ? "auto" : Base.format_bytes(config.memory_limit), ")")
    println(io, "  time limit:  ", config.time_limit, "s")
    print(io, ")")
end
