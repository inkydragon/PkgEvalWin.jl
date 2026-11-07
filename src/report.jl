function load_run_results(run_dir::AbstractString)
    results = Dict{String,Result}()
    root = joinpath(run_dir, "attempts")
    if isdir(root)
        for package_dir in readdir(root; join=true)
            isdir(package_dir) || continue
            for attempt_dir in sort(readdir(package_dir; join=true))
                path = joinpath(attempt_dir, "result.json")
                isfile(path) || continue
                result = result_from_dict(JSON3.read(read(path, String)), run_dir)
                results[result.package] = result
            end
        end
    elseif isfile(joinpath(run_dir, "run.json"))
        data = JSON3.read(read(joinpath(run_dir, "run.json"), String))
        for entry in data["results"]
            result = result_from_dict(entry, run_dir)
            results[result.package] = result
        end
    end
    return results
end

function load_run_report(run_dir::AbstractString, config::WinConfiguration)
    run_dir = abspath(run_dir)
    plan_path = joinpath(run_dir, "plan.json")
    isfile(plan_path) || throw(ArgumentError("plan.json not found in $run_dir"))
    run_path = joinpath(run_dir, "run.json")
    if isfile(run_path)
        data = JSON3.read(read(run_path, String))
        json_value(data, "schema", "") == "pkgeval-win-run/2" || throw(ArgumentError("unsupported run protocol; old data preserved"))
    else
        data = JSON3.read(read(plan_path, String))
        json_value(data, "schema", "") == "pkgeval-win-plan/2" || throw(ArgumentError("unsupported plan protocol; old data preserved"))
    end
    packages = packages_from_plan(plan_path)
    by_name = load_run_results(run_dir)
    results = [get(by_name, pkg.name, Result(configuration=config.name, package=pkg.name,
        status=:error, reason=:not_started, infra=true)) for pkg in packages]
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
