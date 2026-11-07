# Job execution is split into small units:
# - result.jl: Result/RunReport and JSON conversion
# - jobenv.jl: depot layout, clean environment, registry cache
# - run.jl: one job lifecycle
# - report.jl: loading previous run reports
include("result.jl")
include("jobenv.jl")
include("run.jl")
include("report.jl")
