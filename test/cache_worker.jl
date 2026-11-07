using PkgEvalWin
using Test
const PW = PkgEvalWin
root = only(ARGS)
cfg = WinConfiguration(; root, goal=:load)
pkg = package_from_path(joinpath(@__DIR__, "fixtures", "NoTestsPkg"))
first_report, hit, key = PW.baseline_cached_report(cfg, [pkg])
@test !hit
@test isfile(joinpath(first_report.run_dir, "complete.json"))
# Inject only the filesystem publication failure, after the run is committed.
@eval PW publish_baseline_directory(source::String, destination::String) = error("injected publication failure")
report, hit, newkey = PW.baseline_cached_report(cfg, [pkg]; refresh=true)
@test !hit && key == newkey
@test isdir(report.run_dir)
@test isfile(report.summary_path)
@test isfile(joinpath(report.run_dir, "logs", only(report.results).log_path))
@test isfile(joinpath(first_report.run_dir, "complete.json"))
# A supervisor timeout must keep its raw run and remain outside the result cache.
failed, hit, _ = PW.baseline_cached_report(WinConfiguration(cfg; time_limit=0.01), [pkg])
@test !hit && isdir(failed.run_dir)
@test !PW.cacheable_run(failed)
@test isfile(joinpath(failed.run_dir, only(failed.results).evidence_path, "result.json"))
@test !isfile(joinpath(failed.run_dir, "complete.json"))
custom, hit, customkey = PW.baseline_cached_report(cfg, [pkg]; classifier=c -> default_classifier(c))
@test !hit && customkey === nothing && PW.is_success(only(custom.results))
