"""
    evaluate(config, packages; jobs=effective_jobs(config), run_dir=nothing)

Run the requested packages and return a `RunReport`.  The M2 scheduler uses
up to `jobs` asynchronous workers; each job has its own directory, depot and
Job Object, so the jobs do not share writable state.
"""
function evaluate(config::WinConfiguration, packages::Vector{Package};
                  jobs::Integer=effective_jobs(config), run_dir::Union{Nothing,String}=nothing)
    validate_config(config)
    isempty(packages) && throw(ArgumentError("no packages requested"))
    jobs > 0 || throw(ArgumentError("jobs must be positive"))

    julia = resolve_julia(config)
    started_at = now()
    run_dir = run_dir === nothing ? joinpath(abspath(config.root), "runs", new_run_id()) :
                                    abspath(run_dir)
    mkpath(joinpath(run_dir, "jobs"))
    mkpath(joinpath(run_dir, "logs"))
    mkpath(joinpath(run_dir, "results"))

    plan_path = joinpath(run_dir, "plan.json")
    plan_packages(config, packages; plan_path)

    results = Vector{Result}(undef, length(packages))
    print_lock = ReentrantLock()
    function run_one(i)
        pkg = packages[i]
        lock(print_lock) do
            println(stderr, "[", i, "/", length(packages), "] ", pkg.name, " ...")
        end
        result = try
            run_job(config, pkg, run_dir, julia)
        catch err
            log = "job failed to execute: $(sprint(showerror, err))\n"
            Result(; configuration=config.name, package=pkg.name,
                   status=:error, reason=:runner, infra=true, log)
        end
        results[i] = result
        lock(print_lock) do
            println(stderr, "[", i, "/", length(packages), "] ", pkg.name, " -> ",
                    status_label(result), result.reason === missing ? "" : " (" * string(result.reason) * ")")
        end
    end

    nworkers = min(Int(jobs), length(packages))
    if nworkers == 1
        for i in eachindex(packages)
            run_one(i)
        end
    else
        queue = Channel{Int}(length(packages))
        for i in eachindex(packages)
            put!(queue, i)
        end
        close(queue)
        @sync for _ in 1:nworkers
            @async for i in queue
                run_one(i)
            end
        end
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
