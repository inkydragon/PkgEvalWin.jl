"""
    evaluate(config, packages; jobs=effective_jobs(config), run_dir=nothing)

Run the requested packages and return a `RunReport`.  This M1 slice runs
packages sequentially; the `jobs` value is recorded and reported, and will be
used by the batch scheduler in M2.
"""
function evaluate(config::WinConfiguration, packages::Vector{Package};
                  jobs::Integer=effective_jobs(config), run_dir::Union{Nothing,String}=nothing)
    validate_config(config)
    isempty(packages) && throw(ArgumentError("no packages requested"))
    jobs > 0 || throw(ArgumentError("jobs must be positive"))
    if jobs > 1
        @warn "this slice runs packages sequentially; --jobs will be honored by the M2 scheduler" jobs
    end

    julia = resolve_julia(config)
    started_at = now()
    run_dir = run_dir === nothing ? joinpath(abspath(config.root), "runs", new_run_id()) :
                                    abspath(run_dir)
    mkpath(joinpath(run_dir, "jobs"))
    mkpath(joinpath(run_dir, "logs"))
    mkpath(joinpath(run_dir, "results"))

    plan_path = joinpath(run_dir, "plan.json")
    plan = plan_packages(config, packages; plan_path)

    results = Result[]
    for (i, pkg) in enumerate(packages)
        println(stderr, "[", i, "/", length(packages), "] ", pkg.name, " ...")
        result = try
            run_job(config, pkg, run_dir, julia)
        catch err
            log = "job failed to execute: $(sprint(showerror, err))\n"
            Result(; configuration=config.name, package=pkg.name,
                   status=:error, reason=:runner, infra=true, log)
        end
        push!(results, result)
        println(stderr, "[", i, "/", length(packages), "] ", pkg.name, " -> ",
                status_label(result), result.reason === missing ? "" : " (" * string(result.reason) * ")")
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
