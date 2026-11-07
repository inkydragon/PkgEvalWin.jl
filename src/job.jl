Base.@kwdef struct Result
    configuration::String
    package::String
    version::Union{Missing,VersionNumber} = missing
    status::Symbol
    reason::Union{Missing,Symbol} = missing
    tags::Vector{Symbol} = Symbol[]
    duration::Float64 = 0.0
    wall_duration::Float64 = 0.0
    input_output::Int64 = 0
    peak_rss::Int64 = 0
    exitcode::UInt32 = UInt32(0)
    log::String = ""
    log_path::Union{Missing,String} = missing
    infra::Bool = false
    retries::Int = 0
end

Base.@kwdef struct RunReport
    run_dir::String
    summary_path::String
    plan_path::String
    packages::Vector{Package}
    results::Vector{Result}
    started_at::DateTime
    finished_at::DateTime
    config::WinConfiguration
    julia::JuliaInstall
    fingerprint::String
    registry_commit::Union{Nothing,String}
end

is_success(r::Result) = !r.infra && r.status in (:test, :load)
is_infra(r::Result) = r.infra || r.status == :error

function report_exitcode(report::RunReport)
    any(is_infra, report.results) && return 2
    all(is_success, report.results) && return 0
    return 1
end

function safe_name(name::AbstractString)
    cleaned = replace(String(name), r"[^A-Za-z0-9_.-]" => "_")
    return isempty(cleaned) ? "pkg" : cleaned
end

function new_run_id()
    return Dates.format(now(), "yyyymmdd-HHMMSS") * "-" * randstring(6)
end

function read_text(path::AbstractString)
    isfile(path) || return nothing
    return strip(read(path, String))
end

function read_bool(path::AbstractString)
    text = read_text(path)
    text === nothing && return missing
    lower = lowercase(text)
    lower == "true" && return true
    lower == "false" && return false
    return missing
end

function read_version(path::AbstractString)
    text = read_text(path)
    text === nothing && return missing
    value = tryparse(VersionNumber, startswith(text, "v") ? text[2:end] : text)
    return value === nothing ? missing : value
end

function read_float(path::AbstractString)
    text = read_text(path)
    text === nothing && return 0.0
    value = tryparse(Float64, text)
    return value === nothing ? 0.0 : value
end

"""
    job_env(config, job_dir) -> Dict{String,String}

Build a clean environment for the job.  The important part is that the
developer's global depot/startup settings do not leak in: the job gets its own
depot, home, temp and AppData directories.
"""
function job_depot(config::WinConfiguration, job_dir::AbstractString,
                   slot::Union{Nothing,Int})
    return config.cache_mode == :slot && slot !== nothing ?
        joinpath(abspath(config.root), "slots", string(slot), "depot") :
        joinpath(job_dir, "depot")
end

function job_env(config::WinConfiguration, job_dir::AbstractString, julia::JuliaInstall;
                slot::Union{Nothing,Int}=nothing)
    depot = job_depot(config, job_dir, slot)
    home = joinpath(job_dir, "home")
    tmp = joinpath(job_dir, "tmp")
    appdata = joinpath(home, "AppData", "Roaming")
    localappdata = joinpath(home, "AppData", "Local")
    for dir in (depot, home, tmp, appdata, localappdata)
        mkpath(dir)
    end

    env = Dict{String,String}()
    for (key, value) in ENV
        if startswith(key, "JULIA_") && key != "JULIA_PKG_SERVER"
            continue
        end
        env[key] = value
    end

    # Reuse a registry cache across jobs (read-only, in a separate depot).
    # Pkg treats a registry in a non-primary depot as already installed, so a
    # developer pays the registry download once per machine instead of once
    # per package.
    registry_cache = joinpath(abspath(config.root), "cache", "depot")
    mkpath(joinpath(registry_cache, "registries"))
    depots = String[depot]
    registry_present = isdir(joinpath(registry_cache, "registries", "General")) ||
                       isfile(joinpath(registry_cache, "registries", "General.toml"))
    registry_present && push!(depots, registry_cache)

    # Keep the Julia installation's share depots (stdlib sources and their
    # pkgimages) on the load path.  Without them a fresh job depot forces Pkg
    # to precompile stdlibs such as Pkg/Test for every single package.
    append!(depots, julia_share_depots(julia))

    env["JULIA_DEPOT_PATH"] = join(depots, Sys.iswindows() ? ";" : ":")
    env["JULIA_PKG_PRECOMPILE_AUTO"] = "0"
    env["JULIA_NUM_THREADS"] = string(config.threads)
    env["JULIA_CPU_THREADS"] = string(config.threads)
    env["OPENBLAS_NUM_THREADS"] = string(config.threads)
    env["JULIA_PKGEVAL"] = "true"
    env["PKGEVAL"] = "true"
    env["CI"] = "true"
    env["PYTHON"] = ""
    env["R_HOME"] = "*"

    env["HOME"] = home
    env["USERPROFILE"] = home
    env["TMP"] = tmp
    env["TEMP"] = tmp
    env["TMPDIR"] = tmp
    env["APPDATA"] = appdata
    env["LOCALAPPDATA"] = localappdata

    for flag in config.env
        eq = findfirst('=', flag)
        eq === nothing && throw(ArgumentError("env entry must be KEY=VALUE: $(repr(flag))"))
        key = String(flag[1:prevind(flag, eq)])
        value = String(flag[nextind(flag, eq):end])
        env[key] = value
    end
    return env
end

function package_dict(pkg::Package)
    result = Dict{String,Any}("name" => pkg.name)
    pkg.uuid === nothing || (result["uuid"] = string(pkg.uuid))
    pkg.version === nothing || (result["version"] = string(pkg.version))
    pkg.url === nothing || (result["url"] = pkg.url)
    pkg.rev === nothing || (result["rev"] = pkg.rev)
    pkg.path === nothing || (result["path"] = pkg.path)
    return result
end

function write_job_file(path::AbstractString, config::WinConfiguration,
                        pkg::Package, output_dir::AbstractString, work_dir::AbstractString)
    data = Dict{String,Any}(
        "schema" => "pkgeval-win-job/1",
        "id" => basename(dirname(output_dir)),
        "goal" => string(config.goal),
        "precompile" => config.precompile,
        "output_dir" => output_dir,
        "work_dir" => work_dir,
        "julia_args" => config.julia_args,
        "package" => package_dict(pkg),
    )
    open(path, "w") do io
        TOML.print(io, data)
    end
    return path
end

function runner_script()
    return joinpath(dirname(@__DIR__), "runner", "main.jl")
end

const registry_lock = ReentrantLock()

function capture_registry(depot::AbstractString, root::AbstractString)
    src = joinpath(depot, "registries")
    isdir(src) || return nothing
    dst = joinpath(abspath(root), "cache", "depot", "registries")
    lock(registry_lock) do
        try
            mkpath(dst)
            cp(src, dst; force=true)
        catch err
            @warn "could not update registry cache" exception=err
        end
    end
    return nothing
end

function result_dict(result::Result)
    return Dict{String,Any}(
        "schema" => "pkgeval-win-result/1",
        "configuration" => result.configuration,
        "package" => result.package,
        "version" => result.version === missing ? nothing : string(result.version),
        "status" => string(result.status),
        "reason" => result.reason === missing ? nothing : string(result.reason),
        "tags" => string.(result.tags),
        "duration" => result.duration,
        "wall_duration" => result.wall_duration,
        "input_output" => result.input_output,
        "peak_rss" => result.peak_rss,
        "exitcode" => Int64(result.exitcode),
        "log_path" => result.log_path === missing ? nothing : result.log_path,
        "infra" => result.infra,
        "retries" => result.retries,
    )
end

function json_value(data, key, default=nothing)
    return haskey(data, key) ? data[key] : default
end

function result_from_dict(data, run_dir::AbstractString)
    status = Symbol(String(data["status"]))
    reason_value = json_value(data, "reason", nothing)
    reason = reason_value === nothing ? missing : Symbol(String(reason_value))
    version_value = json_value(data, "version", nothing)
    version = version_value === nothing ? missing : VersionNumber(String(version_value))
    tags = Symbol.(String.(collect(json_value(data, "tags", String[]))))
    log_name = json_value(data, "log_path", nothing)
    log = ""
    if log_name !== nothing
        log_path = joinpath(run_dir, "logs", String(log_name))
        isfile(log_path) && (log = String(read(log_path)))
    end
    return Result(;
        configuration=String(json_value(data, "configuration", "unnamed")),
        package=String(data["package"]),
        version, status, reason, tags,
        duration=Float64(json_value(data, "duration", 0.0)),
        wall_duration=Float64(json_value(data, "wall_duration", 0.0)),
        input_output=Int64(json_value(data, "input_output", 0)),
        peak_rss=Int64(json_value(data, "peak_rss", 0)),
        exitcode=UInt32(json_value(data, "exitcode", 0)),
        log,
        log_path=log_name === nothing ? missing : String(log_name),
        infra=Bool(json_value(data, "infra", false)),
        retries=Int(json_value(data, "retries", 0)),
    )
end

function load_run_results(run_dir::AbstractString)
    path = joinpath(run_dir, "run.json")
    isfile(path) || throw(ArgumentError("run.json not found in $run_dir"))
    data = JSON3.read(read(path, String))
    results = Dict{String,Result}()
    for entry in data["results"]
        result = result_from_dict(entry, run_dir)
        results[result.package] = result
    end
    return results
end

function load_run_report(run_dir::AbstractString, config::WinConfiguration)
    run_dir = abspath(run_dir)
    data = JSON3.read(read(joinpath(run_dir, "run.json"), String))
    plan_path = joinpath(run_dir, "plan.json")
    isfile(plan_path) || throw(ArgumentError("plan.json not found in $run_dir"))
    packages = packages_from_plan(plan_path)
    results = sort(collect(values(load_run_results(run_dir))); by=r -> r.package)
    julia_data = data["julia"]
    julia = JuliaInstall("",
                         VersionNumber(String(json_value(julia_data, "version", "0.0.0"))),
                         String(json_value(julia_data, "commit", "")),
                         String(json_value(julia_data, "arch", string(Sys.ARCH))),
                         String(json_value(julia_data, "spec", "unknown")))
    fingerprint = String(json_value(data, "host_fingerprint", "unknown"))
    registry = json_value(data, "registry_commit", nothing)
    return RunReport(; run_dir, summary_path=joinpath(run_dir, "summary.md"),
                     plan_path, packages, results,
                     started_at=now(), finished_at=now(), config, julia,
                     fingerprint,
                     registry_commit=registry === nothing ? nothing : String(registry))
end

function write_json(path::AbstractString, value)
    mkpath(dirname(path))
    open(path, "w") do io
        JSON3.pretty(io, value)
    end
    return path
end

function truncate_log(log::AbstractString, limit::Integer)
    sizeof(log) <= limit && return String(log)
    # Never cut a UTF-8 code point: thisind returns the start of the
    # character containing the byte at `limit`.
    cut = thisind(log, min(Int(limit), ncodeunits(log)))
    return String(SubString(log, 1, cut))
end

"""
    run_job(config, pkg, run_dir, julia; attempt=1, slot=nothing) -> Result

Run one package in a fresh job directory and classify the outcome.  The job
directory is removed in `finally` unless `config.keep_workdir` is set; slot
depots are reused when `config.cache_mode == :slot`.
"""
function run_job(config::WinConfiguration, pkg::Package, run_dir::AbstractString,
                 julia::JuliaInstall; attempt::Int=1,
                 slot::Union{Nothing,Int}=nothing)
    job_id = safe_name(pkg.name) * "-" * randstring(6)
    job_dir = joinpath(run_dir, "jobs", job_id)
    output_dir = joinpath(job_dir, "output")
    work_dir = joinpath(job_dir, "work")
    job_file = joinpath(job_dir, "job.toml")
    log_name = safe_name(pkg.name) * "-" * job_id * ".log"
    log_path = joinpath(run_dir, "logs", log_name)
    depot = job_depot(config, job_dir, slot)

    try
        for dir in (job_dir, output_dir, work_dir, dirname(log_path))
            mkpath(dir)
        end
        write_job_file(job_file, config, pkg, output_dir, work_dir)
        env = job_env(config, job_dir, julia; slot)

        process = if config.backend == :jobobject
            run_jobobject(julia.path, runner_script(), job_file, log_path;
                          env, dir=work_dir, timeout=config.time_limit,
                          log_limit=config.log_limit,
                          memory_limit=effective_memory_limit(config),
                          process_limit=config.process_limit,
                          inactivity_limit=config.inactivity_limit)
        else
            cmd = `$(julia.path) --startup-file=no --history-file=no --color=no $(runner_script()) $(job_file)`
            run_captured(cmd; env, dir=work_dir, log_path,
                         timeout=config.time_limit, log_limit=config.log_limit)
        end

        if process.backend_error !== nothing
            result = Result(; configuration=config.name, package=pkg.name,
                            status=:error, reason=:runner, infra=true,
                            log="backend error: " * process.backend_error * "\n" * process.log,
                            wall_duration=process.wall_time,
                            log_path=missing, retries=attempt - 1)
        else
            installed = read_bool(joinpath(output_dir, "installed"))
            goal_text = read_text(joinpath(output_dir, "goal"))
            goal = goal_text === nothing ? config.goal :
                   (goal_text == "load" ? :load : :test)
            version = read_version(joinpath(output_dir, "version"))
            duration = read_float(joinpath(output_dir, "duration"))

            status, reason, tags = classify(; exitcode=process.exitcode, log=process.log,
                                            timed_out=process.timed_out,
                                            log_limited=process.log_limited,
                                            inactive=process.inactive,
                                            installed=installed, goal=goal)

            if installed === missing && !process.timed_out && !process.log_limited &&
               process.exitcode != 0 && isempty(strip(process.log))
                status = :error
                reason = :runner
                infra = true
            else
                infra = false
            end

            log = truncate_log(process.log, config.log_limit)
            duration = process.cpu_time > 0 ? process.cpu_time : duration
            result = Result(; configuration=config.name, package=pkg.name,
                            version, status, reason, tags,
                            duration, wall_duration=process.wall_time,
                            input_output=process.io_bytes,
                            peak_rss=process.peak_memory,
                            exitcode=process.exitcode,
                            log, log_path=log_name, infra, retries=attempt - 1)
        end

        try
            write_json(joinpath(job_dir, "result.json"), result_dict(result))
        catch err
            @warn "could not write job result" exception=err
        end
        return result
    catch err
        log = "job failed to execute: $(sprint(showerror, err))\n"
        result = Result(; configuration=config.name, package=pkg.name,
                        status=:error, reason=:runner, infra=true,
                        log, wall_duration=0.0, log_path=missing,
                        retries=attempt - 1)
        try
            write_json(joinpath(job_dir, "result.json"), result_dict(result))
        catch
        end
        return result
    finally
        try
            capture_registry(depot, config.root)
        catch err
            @warn "could not update registry cache" exception=err
        end
        if !config.keep_workdir
            try
                rm(job_dir; recursive=true, force=true)
            catch err
                @warn "could not remove job directory" job_dir exception=err
            end
        end
    end
end
