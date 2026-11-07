"""
    evaluate(config, packages; jobs=effective_jobs(config), retry=0, run_dir=nothing)

Run the requested packages and return a `RunReport`.  Up to `jobs` asynchronous
workers run concurrently; each job has its own directory, depot and Job Object,
so jobs do not share writable state.  `retry` re-runs packages whose final
status is `:fail` (never crashes or kills) with a fresh job directory.
"""
function evaluate(config::WinConfiguration, packages::Vector{Package};
                  jobs::Integer=effective_jobs(config), retry::Integer=0,
                  run_dir::Union{Nothing,String}=nothing,
                  resume_dir::Union{Nothing,String}=nothing,
                  retry_failed::Bool=false)
    validate_config(config)
    isempty(packages) && throw(ArgumentError("no packages requested"))
    jobs > 0 || throw(ArgumentError("jobs must be positive"))
    retry >= 0 || throw(ArgumentError("retry must be non-negative"))

    julia = resolve_julia(config)
    started_at = now()
    previous = Dict{String,Result}()
    if resume_dir !== nothing
        run_dir = abspath(resume_dir)
        isdir(run_dir) || throw(ArgumentError("run directory not found: $run_dir"))
        plan_path = joinpath(run_dir, "plan.json")
        isfile(plan_path) || throw(ArgumentError("plan.json not found in $run_dir"))
        previous = load_run_results(run_dir)
    else
        run_dir = run_dir === nothing ? joinpath(abspath(config.root), "runs", new_run_id()) :
                                        abspath(run_dir)
        plan_path = joinpath(run_dir, "plan.json")
        plan_packages(config, packages; plan_path)
    end
    mkpath(joinpath(run_dir, "jobs"))
    mkpath(joinpath(run_dir, "logs"))
    mkpath(joinpath(run_dir, "results"))

    results = Vector{Result}(undef, length(packages))
    print_lock = ReentrantLock()

    function run_one(i::Int, attempt::Int)
        pkg = packages[i]
        lock(print_lock) do
            println(stderr, "[", i, "/", length(packages), "] ", pkg.name,
                    attempt == 1 ? " ..." : " retry ...")
        end
        result = try
            run_job(config, pkg, run_dir, julia; attempt)
        catch err
            log = "job failed to execute: $(sprint(showerror, err))\n"
            Result(; configuration=config.name, package=pkg.name,
                   status=:error, reason=:runner, infra=true, log,
                   retries=attempt - 1)
        end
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
            for i in indices
                run_one(Int(i), attempt)
            end
        else
            queue = Channel{Int}(length(indices))
            for i in indices
                put!(queue, Int(i))
            end
            close(queue)
            @sync for _ in 1:nworkers
                @async for i in queue
                    run_one(i, attempt)
                end
            end
        end
    end

    pending = trues(length(packages))
    if !isempty(previous)
        for (i, pkg) in enumerate(packages)
            prev = get(previous, pkg.name, nothing)
            prev === nothing && continue
            if !retry_failed || prev.status in (:test, :load)
                results[i] = prev
                pending[i] = false
            end
        end
    end

    run_indices(findall(pending), 1)
    for attempt in 2:(retry + 1)
        failed = findall(i -> pending[i] && !results[i].infra && results[i].status == :fail,
                         eachindex(results))
        isempty(failed) && break
        @warn "retrying failed package(s)" count=length(failed) attempt
        run_indices(failed, attempt)
    end

    finished_at = now()
    summary_path = joinpath(run_dir, "summary.md")
    report = RunReport(; run_dir, summary_path, plan_path, packages, results,
                       started_at, finished_at, config, julia)
    write_summary(report)
    write_run_json(report)
    return report
end

function evaluate_job(config::WinConfiguration, pkg::Package; kwargs...)
    report = evaluate(config, [pkg]; kwargs...)
    return only(report.results)
end
