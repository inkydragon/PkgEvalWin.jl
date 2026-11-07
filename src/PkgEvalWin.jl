module PkgEvalWin

using Dates
using JSON3
using Pkg
using Random
using SHA
using TOML
using UUIDs

include("configuration.jl")
include("locking.jl")
include("packages.jl")
include("julia.jl")
include("activity.jl")
include("process.jl")
include("win32.jl")
include("classifier.jl")
include("job.jl")
include("plan.jl")
include("cache.jl")
include("baseline.jl")
include("format.jl")
include("summary.jl")
include("evaluate.jl")
include("diff.jl")
include("doctor.jl")
include("cli.jl")

export ClassificationContext, Classification, default_classifier,
       ActivitySample, InactivityContext, default_inactivity_check,
       WinConfiguration, Package, Plan, Result, RunReport,
       effective_memory_limit, effective_jobs, validate_config,
       parse_package_spec, packages_from_file, package_from_path,
       plan_packages, print_plan, evaluate, evaluate_job,
       doctor, DiffReport, diff_exitcode, print_diff_summary, main

end # module
