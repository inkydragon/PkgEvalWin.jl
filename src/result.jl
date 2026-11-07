Base.@kwdef struct Result
    configuration::String
    package::String
    version::Union{Missing,VersionNumber} = missing
    status::Symbol
    reason::Union{Missing,Symbol} = missing
    tags::Vector{Symbol} = Symbol[]
    duration::Float64 = 0.0
    wall_duration::Float64 = 0.0
    input_output::Union{Missing,Int64} = missing
    peak_job_memory::Union{Missing,Int64} = missing
    exitcode::UInt32 = UInt32(0)
    log::String = ""
    log_path::Union{Missing,String} = missing
    infra::Bool = false
    retries::Int = 0
    retryable::Bool = false
    phase::Symbol = :starting
    termination::Union{Nothing,Symbol} = nothing
    evidence_path::Union{Nothing,String} = nothing
end

Base.@kwdef struct RunReport
    run_dir::String
    summary_path::String
    plan_path::String
    packages::Vector{Package}
    results::Vector{Result}
    started_at::DateTime
    finished_at::DateTime
    config::WinConfiguration
    julia::JuliaInstall
    fingerprint::String
    registry_commit::Union{Nothing,String}
end

is_success(r::Result) = !r.infra && r.status in (:test, :load)
is_infra(r::Result) = r.infra || r.status == :error

function report_exitcode(report::RunReport)
    any(is_infra, report.results) && return 2
    all(is_success, report.results) && return 0
    return 1
end

function result_dict(result::Result)
    return Dict{String,Any}(
        "schema" => "pkgeval-win-result/2",
        "configuration" => result.configuration,
        "package" => result.package,
        "version" => result.version === missing ? nothing : string(result.version),
        "status" => string(result.status),
        "reason" => result.reason === missing ? nothing : string(result.reason),
        "tags" => string.(result.tags),
        "duration" => result.duration,
        "wall_duration" => result.wall_duration,
        "input_output" => ismissing(result.input_output) ? nothing : result.input_output,
        "peak_job_memory" => ismissing(result.peak_job_memory) ? nothing : result.peak_job_memory,
        "exitcode" => Int64(result.exitcode),
        "log_path" => result.log_path === missing ? nothing : result.log_path,
        "infra" => result.infra,
        "retries" => result.retries,
        "retryable" => result.retryable,
        "phase" => string(result.phase),
        "termination" => result.termination === nothing ? nothing : string(result.termination),
        "evidence_path" => result.evidence_path,
    )
end

function json_value(data, key, default=nothing)
    return haskey(data, key) ? data[key] : default
end

function result_from_dict(data, run_dir::AbstractString)
    json_value(data, "schema", "") == "pkgeval-win-result/2" || throw(ArgumentError("unsupported result schema; old data has been preserved"))
    status = Symbol(String(data["status"]))
    reason_value = json_value(data, "reason", nothing)
    reason = reason_value === nothing ? missing : Symbol(String(reason_value))
    version_value = json_value(data, "version", nothing)
    version = version_value === nothing ? missing : VersionNumber(String(version_value))
    tags = Symbol.(String.(collect(json_value(data, "tags", String[]))))
    log_name = json_value(data, "log_path", nothing)
    log = ""
    if log_name !== nothing
        log_path = joinpath(run_dir, "logs", String(log_name))
        isfile(log_path) && (log = bounded_log(log_path))
    end
    return Result(;
        configuration=String(json_value(data, "configuration", "unnamed")),
        package=String(data["package"]),
        version, status, reason, tags,
        duration=Float64(json_value(data, "duration", 0.0)),
        wall_duration=Float64(json_value(data, "wall_duration", 0.0)),
        input_output=json_value(data, "input_output", nothing) === nothing ? missing : Int64(data["input_output"]),
        peak_job_memory=json_value(data, "peak_job_memory") === nothing ? missing : Int64(data["peak_job_memory"]),
        exitcode=UInt32(json_value(data, "exitcode", 0)),
        log,
        log_path=log_name === nothing ? missing : String(log_name),
        infra=Bool(json_value(data, "infra", false)),
        retries=Int(json_value(data, "retries", 0)),
        retryable=Bool(json_value(data, "retryable", false)),
        phase=Symbol(String(json_value(data, "phase", "starting"))),
        termination=json_value(data, "termination") === nothing ? nothing : Symbol(String(data["termination"])),
        evidence_path=json_value(data, "evidence_path") === nothing ? nothing : String(data["evidence_path"]),
    )
end

function write_json(path::AbstractString, value)
    mkpath(dirname(path))
    tmp = path * ".tmp-" * randstring(8)
    open(tmp, "w") do io
        JSON3.pretty(io, value)
    end
    Base.Filesystem.rename(tmp, path)
    return path
end
