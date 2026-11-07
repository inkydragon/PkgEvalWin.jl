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
