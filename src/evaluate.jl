"""
    evaluate(config, packages; jobs=effective_jobs(config), retry=0, run_dir=nothing)

Run the requested packages and return a `RunReport`.  Up to `jobs` asynchronous
workers run concurrently; each job has its own directory, depot and Job Object,
with optional per-worker slot reuse. `retry` allows at most that many extra
attempts for transient failures, each with a fresh writable depot.
"""
function _evaluate(config::WinConfiguration, packages::Vector{Package};
                  jobs::Integer=effective_jobs(config), retry::Integer=0,
                  run_dir::Union{Nothing,String}=nothing,
                  resume_dir::Union{Nothing,String}=nothing,
                  retry_failed::Bool=false, resolve_versions::Bool=true,
                  classifier=default_classifier, inactivity_check=default_inactivity_check)
    validate_config(config)
    isempty(packages) && throw(ArgumentError("no packages requested"))
    length(unique(p.name for p in packages)) == length(packages) || throw(ArgumentError("duplicate package names"))
    jobs > 0 || throw(ArgumentError("jobs must be positive"))
    0 <= retry < typemax(Int) || throw(ArgumentError("retry must be non-negative and smaller than typemax(Int)"))
    jobs <= typemax(Int) || throw(ArgumentError("jobs overflows Int"))
    config = WinConfiguration(config; jobs=Int(jobs))
    ensure_cache_space(config)
    for problem in validate_cache(config)
        @warn "cache check: $problem"
    end

    julia = resolve_julia(config)
    started_at = now()
    previous = Dict{String,Result}()
    if resume_dir !== nothing
        run_dir = abspath(resume_dir)
        isdir(run_dir) || throw(ArgumentError("run directory not found: $run_dir"))
        plan_path = joinpath(run_dir, "plan.json")
        isfile(plan_path) || throw(ArgumentError("plan.json not found in $run_dir"))
        validate_resume(run_dir, config, julia, packages)
        recover_interrupted!(run_dir, config)
        previous = load_run_results(run_dir)
        registry_commit_value = registry_commit(config)
        fingerprint = host_fingerprint(config, julia, registry_commit_value)
    else
        run_dir = run_dir === nothing ? joinpath(abspath(config.root), "runs", new_run_id()) :
                                        abspath(run_dir)
        plan_path = joinpath(run_dir, "plan.json")
        plan = plan_packages(config, packages; plan_path, resolve=resolve_versions,
                             julia)
        for entry in plan.packages
            entry.error === nothing ||
                @warn "could not resolve package version" package=entry.package.name error=entry.error
        end
        packages = [entry.package for entry in plan.packages]
        fingerprint = plan.fingerprint
        registry_commit_value = plan.registry_commit
    end
    mkpath(joinpath(run_dir, "jobs"))
    mkpath(joinpath(run_dir, "logs"))
    mkpath(joinpath(run_dir, "results"))

    metadata = execution_identity(config, julia, packages)
    resume_dir === nothing && write_json(joinpath(run_dir, "execution.json"), metadata)
    write_json(joinpath(run_dir, "invocations", new_run_id() * ".json"),
        Dict("schema" => "pkgeval-win-invocation/2", "started_at" => string(started_at),
             "jobs" => jobs, "retry_budget" => retry, "retry_failed" => retry_failed,
             "custom_classifier" => classifier !== default_classifier,
             "custom_inactivity_check" => inactivity_check !== default_inactivity_check))
    results = Vector{Result}(undef, length(packages))
    print_lock = ReentrantLock()

    function run_one(i::Int, attempt::Int, slot::Union{Nothing,Int})
        pkg = packages[i]
        lock(print_lock) do
            println(stderr, "[", i, "/", length(packages), "] ", pkg.name,
                    attempt == 1 ? " ..." : " retry ...")
        end
        result = try
            run_job(config, pkg, run_dir, julia; attempt, slot, classifier, inactivity_check)
        catch err
            err isa InterruptException && rethrow()
            log = "job failed to execute: $(sprint(showerror, err))\n"
            evidence = joinpath(run_dir, "attempts", safe_name(pkg.name), lpad(string(attempt), 6, '0'))
            log_name = "host-" * safe_name(pkg.name) * "-" * string(attempt) * ".log"
            write(joinpath(run_dir, "logs", log_name), log)
            write_json(joinpath(evidence, "host-error.json"), Dict("error" => log))
            r = Result(; configuration=config.name, package=pkg.name,
                   status=:error, reason=:runner, infra=true, log, log_path=log_name,
                   evidence_path=relpath(evidence, run_dir), exitcode=UInt32(1),
                   termination=:backend, retries=attempt - 1)
            write_json(joinpath(evidence, "result.json"), result_dict(r))
            r
        end
        write_json(joinpath(run_dir, "results", safe_name(pkg.name) * ".json"), result_dict(result))
        results[i] = result
        lock(print_lock) do
            println(stderr, "[", i, "/", length(packages), "] ", pkg.name, " -> ",
                    status_label(result), result.reason === missing ? "" : " (" * string(result.reason) * ")")
        end
    end

    function run_indices(indices, attempt::Int)
        isempty(indices) && return
        nworkers = min(Int(jobs), length(indices))
        if nworkers == 1
            slot = config.cache_mode == :slot ? 1 : nothing
            for i in indices
                run_one(Int(i), next_attempt(run_dir, packages[i]), slot)
            end
        else
            queue = Channel{Int}(length(indices))
            for i in indices
                put!(queue, Int(i))
            end
            close(queue)
            @sync for worker in 1:nworkers
                let slot_value = config.cache_mode == :slot ? worker : nothing
                    @async for i in queue
                        run_one(i, next_attempt(run_dir, packages[i]), slot_value)
                    end
                end
            end
        end
    end

    pending = trues(length(packages))
    if !isempty(previous)
        for (i, pkg) in enumerate(packages)
            prev = get(previous, pkg.name, nothing)
            prev === nothing && continue
            if prev.reason !== :interrupted && (!retry_failed || is_success(prev))
                results[i] = prev
                pending[i] = false
            end
        end
    end

    run_indices(findall(pending), 1)
    for attempt in 2:(retry + 1)
        failed = findall(i -> pending[i] && !is_success(results[i]) && results[i].retryable,
                         eachindex(results))
        isempty(failed) && break
        @warn "retrying failed package(s)" count=length(failed) attempt
        sleep(min(30, 2.0^(attempt - 2)))
        run_indices(failed, attempt)
    end

    finished_at = now()
    summary_path = joinpath(run_dir, "summary.md")
    report = RunReport(; run_dir, summary_path, plan_path, packages, results,
                       started_at, finished_at, config, julia, fingerprint,
                       registry_commit=registry_commit_value)
    write_summary(report)
    write_run_json(report)
    return report
end

function evaluate_job(config::WinConfiguration, pkg::Package; kwargs...)
    report = evaluate(config, [pkg]; kwargs...)
    return only(report.results)
end

function evaluate(config::WinConfiguration, packages::Vector{Package}; resume_dir=nothing, run_dir=nothing, kwargs...)
    validate_config(config)
    resume_dir !== nothing && run_dir !== nothing && throw(ArgumentError("choose run_dir or resume_dir"))
    for path in (run_dir, resume_dir)
        path === nothing || !isempty(strip(path)) || throw(ArgumentError("run paths must not be empty"))
    end
    retry_failed = get(kwargs, :retry_failed, false)
    retry_failed && resume_dir === nothing && throw(ArgumentError("retry_failed requires resume_dir"))
    if resume_dir !== nothing
        isdir(resume_dir) || throw(ArgumentError("run directory not found: $resume_dir"))
        target = abspath(resume_dir)
    else
        target = run_dir === nothing ? joinpath(abspath(config.root), "runs", new_run_id()) : abspath(run_dir)
        any(isfile(joinpath(target, file)) for file in ("execution.json", "plan.json", "run.json")) && throw(ArgumentError("run already exists; use resume_dir; existing data preserved"))
    end
    handle = acquire_pidlock(joinpath(target, "locks", "run.pid"); wait=false)
    try
        return with_root_lock(config) do
            _evaluate(config, packages; resume_dir, run_dir=target, kwargs...)
        end
    finally
        close(handle)
    end
end

function execution_identity(config, julia, packages)
    values = Dict(string(f) => getfield(config, f) for f in fieldnames(WinConfiguration)
                  if !(f in (:jobs, :keep_workdir, :name)))
    values["effective_memory_limit"] = effective_memory_limit(config)
    return Dict("schema" => "pkgeval-win-execution/2", "config" => values,
                "julia" => Dict("path" => julia.path, "version" => string(julia.version), "commit" => julia.commit, "arch" => julia.arch),
                "packages" => package_identity.(packages))
end

function validate_resume(dir, config, julia, packages)
    path = joinpath(dir, "execution.json")
    isfile(path) || throw(ArgumentError("unsupported run format: execution.json missing; old data preserved"))
    actual = JSON3.read(read(path, String), Dict{String,Any})
    expected = JSON3.read(JSON3.write(execution_identity(config, julia, packages)), Dict{String,Any})
    actual == expected || throw(ArgumentError("resume package, Julia or execution configuration mismatch"))
end

function next_attempt(dir, pkg)
    root = joinpath(dir, "attempts", safe_name(pkg.name))
    isdir(root) || return 1
    numbers = [something(tryparse(Int, name), 0) for name in readdir(root)]
    return isempty(numbers) ? 1 : maximum(numbers) + 1
end

function recover_interrupted!(dir, config)
    root = joinpath(dir, "attempts")
    isdir(root) || return
    for (path, _, files) in walkdir(root)
        "started.json" in files || continue
        "result.json" in files && continue
        started = JSON3.read(read(joinpath(path, "started.json"), String))
        json_value(started, "schema", "") == "pkgeval-win-attempt/2" || throw(ArgumentError("unsupported attempt protocol; data preserved"))
        cleanup_interrupted_process(path)
        name = String(started["package"]["name"])
        job = String(started["job_dir"])
        phase = Symbol(something(read_text(joinpath(job, "output", "phase")), "starting"))
        for file in ("job.toml", "output")
            ispath(joinpath(job, file)) && cp(joinpath(job, file), joinpath(path, file); force=true)
        end
        for file in ("Project.toml", "Manifest.toml")
            source = joinpath(job, "work", file)
            isfile(source) && cp(source, joinpath(path, file); force=true)
        end
        log_name = String(started["log_path"])
        result = Result(; configuration=config.name, package=name, status=:error,
            reason=:interrupted, infra=true, phase, termination=:interrupted,
            evidence_path=relpath(path, dir), log_path=log_name,
            log=bounded_log(joinpath(dir, "logs", log_name)), retries=Int(started["attempt"])-1)
        write_json(joinpath(path, "result.json"), result_dict(result))
    end
end
