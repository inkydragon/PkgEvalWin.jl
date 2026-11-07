function safe_name(name::AbstractString)
    cleaned = replace(String(name), r"[^A-Za-z0-9_.-]" => "_")
    cleaned == name || (cleaned *= "-" * first(bytes2hex(sha256(name)), 8))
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
        "schema" => "pkgeval-win-job/2",
        "id" => basename(dirname(output_dir)),
        "goal" => string(config.goal),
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

truncate_log(log::AbstractString, limit::Integer) = utf8_prefix(log, limit)

"""
    run_job(config, pkg, run_dir, julia; attempt=1, slot=nothing) -> Result

Run one package in a fresh job directory and classify the outcome.  The job
directory is removed in `finally` unless `config.keep_workdir` is set; slot
depots are reused when `config.cache_mode == :slot`.
"""
function run_job(config::WinConfiguration, pkg::Package, run_dir::AbstractString,
                 julia::JuliaInstall; attempt::Int=1,
                 slot::Union{Nothing,Int}=nothing, classifier=default_classifier,
                 inactivity_check=default_inactivity_check)
    attempt > 1 && (slot = nothing)
    job_id = safe_name(pkg.name) * "-" * string(attempt) * "-" * randstring(6)
    job_dir = joinpath(run_dir, "jobs", job_id)
    evidence = joinpath(run_dir, "attempts", safe_name(pkg.name), lpad(string(attempt), 6, '0'))
    ispath(evidence) && error("attempt already exists: $evidence")
    mkpath(evidence)
    output_dir = joinpath(job_dir, "output")
    work_dir = joinpath(job_dir, "work")
    job_file = joinpath(job_dir, "job.toml")
    log_name = job_id * ".log"
    log_path = joinpath(run_dir, "logs", log_name)
    for dir in (job_dir, output_dir, work_dir, dirname(log_path))
        mkpath(dir)
    end
    write_json(joinpath(evidence, "started.json"), Dict("schema" => "pkgeval-win-attempt/2", "package" => package_dict(pkg), "attempt" => attempt, "job_dir" => job_dir, "log_path" => log_name))
    phase_provider = () -> Symbol(something(read_text(joinpath(output_dir, "phase")), "starting"))
    result = try
        write_job_file(job_file, config, pkg, output_dir, work_dir)
        env = job_env(config, job_dir, julia; slot)
        process = if config.backend == :jobobject
            run_jobobject(julia.path, runner_script(), job_file, log_path;
                env, dir=work_dir, timeout=config.time_limit, log_limit=config.log_limit,
                memory_limit=effective_memory_limit(config), process_limit=config.process_limit,
                inactivity_limit=config.inactivity_limit, inactivity_check, phase_provider)
        else
            cmd = `$(julia.path) --startup-file=no --history-file=no --color=no $(runner_script()) $(job_file)`
            run_captured(cmd; env, dir=work_dir, log_path, timeout=config.time_limit,
                log_limit=config.log_limit, inactivity_limit=config.inactivity_limit,
                inactivity_check, phase_provider, on_start=proc -> begin
                    identity = local_process_identity(getpid(proc))
                    identity === nothing || write_json(joinpath(evidence, "local-process.json"), identity)
                end)
        end
        goal_text = read_text(joinpath(output_dir, "goal"))
        context = ClassificationContext(; package=pkg, julia, attempt,
            requested_goal=config.goal, actual_goal=goal_text == "load" ? :load : config.goal,
            installed=read_bool(joinpath(output_dir, "installed")), phase=phase_provider(),
            exception=read_text(joinpath(output_dir, "exception")),
            exitcode=process.exitcode, timed_out=process.timed_out,
            log_limited=process.log_limited, inactive=process.inactive,
            backend_error=process.backend_error, log_path=abspath(log_path), log=process.log,
            evidence_path=abspath(evidence), wall_duration=process.wall_time,
            cpu_time=config.backend == :local ? missing : process.cpu_time,
            peak_job_memory=config.backend == :local ? missing : process.peak_memory,
            io_bytes=process.io_bytes)
        policy_error = nothing
        c = try
            checked_classification(classifier, context)
        catch err
            err isa InterruptException && rethrow()
            policy_error = sprint(showerror, err)
            Classification(:error, :policy, Symbol[], false)
        end
        if process.backend_error !== nothing && occursin("policy error", process.backend_error)
            c = Classification(:error, :policy, Symbol[], false)
        end
        policy_error === nothing || write_json(joinpath(evidence, "policy-error.json"), Dict("error" => policy_error))
        process.backend_error === nothing || write_json(joinpath(evidence, "backend-error.json"), Dict("error" => process.backend_error))
        termination = process.timed_out ? :time_limit : process.log_limited ? :log_limit : process.inactive ? :inactivity : process.backend_error !== nothing ? :backend : nothing
        Result(; configuration=config.name, package=pkg.name,
            version=read_version(joinpath(output_dir, "version")), status=c.status, reason=c.reason,
            tags=c.tags, retryable=c.retryable, phase=context.phase, termination,
            evidence_path=relpath(evidence, run_dir), duration=process.cpu_time > 0 ? process.cpu_time : read_float(joinpath(output_dir, "duration")),
            wall_duration=process.wall_time, input_output=process.io_bytes,
            peak_job_memory=context.peak_job_memory, exitcode=process.exitcode,
            log=process.log, log_path=log_name, infra=c.status == :error, retries=attempt-1)
    catch err
        err isa InterruptException && rethrow()
        message = sprint(showerror, err)
        open(log_path, "a") do io
            println(io, "host error: ", message)
        end
        write_json(joinpath(evidence, "host-error.json"), Dict("error" => message))
        Result(; configuration=config.name, package=pkg.name, status=:error,
            reason=occursin("policy error", message) ? :policy : :runner, infra=true,
            retryable=!occursin("policy error", message) && transient_io_error(message),
            phase=phase_provider(), evidence_path=relpath(evidence, run_dir),
            termination=occursin("policy error", message) ? :policy : :backend,
            exitcode=UInt32(1), log=bounded_log(log_path, config.log_limit), log_path=log_name, retries=attempt-1)
    end
    # Archive evidence and commit the attempt before any destructive cleanup.
    for name in ("job.toml", "output", "work")
        source = joinpath(job_dir, name)
        if name == "work"
            for file in ("Project.toml", "Manifest.toml")
                isfile(joinpath(source, file)) && cp(joinpath(source, file), joinpath(evidence, file); force=true)
            end
        elseif ispath(source)
            cp(source, joinpath(evidence, name); force=true)
        end
    end
    write_json(joinpath(evidence, "result.json"), result_dict(result))
    capture_registry(job_depot(config, job_dir, slot), config.root)
    if !config.keep_workdir
        try
            remove_jobdir(job_dir)
        catch err
            @warn "could not clean job directory" job_dir exception=err
        end
    end
    return result
end

function remove_jobdir(path::AbstractString)
    for attempt in 1:6
        try
            rm(path; recursive=true, force=true)
            return nothing
        catch err
            retry = Sys.iswindows() && err isa Base.IOError &&
                err.code in (Base.UV_EACCES, Base.UV_EBUSY, Base.UV_EPERM)
            (!retry || attempt == 6) && rethrow()
            sleep(0.1 * 2.0^(attempt - 1))
        end
    end
end
