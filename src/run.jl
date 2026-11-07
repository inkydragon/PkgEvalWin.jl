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
