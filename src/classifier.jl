const REASON_MESSAGES = Dict{Symbol,String}(
    :abort => "the process was aborted",
    :segfault => "a segmentation fault happened",
    :stack_overflow => "the process overflowed its stack",
    :internal => "an internal error was encountered",
    :gc_corruption => "GC corruption was detected",
    :precompile => "package fails to precompile",
    :method_overwriting => "illegal method overwrites during precompilation",
    :test_failures => "package has test failures",
    :test_errors => "package tests unexpectedly errored",
    :binary_dependency => "package requires a missing binary dependency",
    :missing_dependency => "package is missing a package dependency",
    :missing_package => "package is using an unknown package",
    :network => "networking-related issues were detected",
    :path_too_long => "a path exceeded the Windows path limit",
    :permission_denied => "the package was denied access to a file",
    :file_locked => "a file was locked by another process",
    :windows_unsupported => "the package does not support Windows",
    :oom => "the test process ran out of memory",
    :resource_limit => "test process exceeded a resource limit",
    :time_limit => "test duration exceeded the time limit",
    :log_limit => "test log exceeded the size limit",
    :inactivity => "tests became inactive",
    :uninstallable => "package could not be installed",
    :unsupported => "package is not supported by this Julia version",
    :unknown => "there were unidentified errors",
)

reason_message(reason::Symbol) = get(REASON_MESSAGES, reason, "unknown reason")

function log_tail(log::AbstractString; lines::Integer=40, max_bytes::Integer=16_000)
    text = collect(eachline(IOBuffer(String(log))))
    isempty(text) && return ""
    first_line = max(1, length(text) - Int(lines) + 1)
    tail = join(text[first_line:end], "\n")
    # The cap is for display; count characters so we never cut a UTF-8 code point.
    tail = utf8_suffix(tail, max_bytes)
    return tail
end

"""
    classify(; exitcode, log, timed_out, log_limited, installed, goal)

Turn a finished job into `(status, reason, tags)`.  This follows PkgEval's
vocabulary; Windows-specific root causes are added to `tags` instead of
inventing new reasons.
"""
function classify(; exitcode::UInt32, log::AbstractString,
                  timed_out::Bool=false, log_limited::Bool=false,
                  inactive::Bool=false,
                  installed::Union{Bool,Missing}=missing,
                  goal::Symbol=:test)
    tags = Symbol[]
    text = String(log)

    if timed_out
        return (:kill, :time_limit, tags)
    elseif log_limited
        return (:kill, :log_limit, tags)
    elseif inactive
        return (:kill, :inactivity, tags)
    end


    # Windows NTSTATUS values and their POSIX-ish counterparts.
    if exitcode == 0xC0000005 || exitcode == 139
        return (:crash, :segfault, tags)
    elseif exitcode == 0xC0000409 || exitcode == 134
        return (:crash, :abort, tags)
    elseif exitcode == 0xC00000FD || exitcode == 132
        push!(tags, :stack_overflow)
        return (:crash, :stack_overflow, tags)
    elseif exitcode == 0xC0000017
        push!(tags, :oom)
        return (:kill, :resource_limit, tags)
    elseif exitcode == 0xC0000135 || exitcode == 0xC0000142
        return (:fail, :binary_dependency, tags)
    end

    if exitcode == 0
        return (goal, missing, tags)
    end

    # Final test conclusions take precedence over child precompilation diagnostics.
    occursin("Failed to precompile", text) && push!(tags, :precompile)
    if occursin("Test Failed", text) || (occursin("Some tests did not pass", text) && occursin("0 errored", text))
        return (:fail, :test_failures, tags)
    elseif occursin("Error During Test", text) || occursin("Some tests did not pass", text)
        return (:fail, :test_errors, tags)
    end
    filter!(!=(:precompile), tags)
    if occursin(r"(?i)could not resolve host|connection refused|resolving timed out|temporary failure in name resolution|failed to connect|操作超时|giterror.*(?:timeout|network)|operation (?:too slow|timed out)|connection (?:reset|timed out)|HTTP/.*while requesting", text)
        return (:fail, :network, tags)
    end
    # Log-based refinement.
    if occursin("OutOfMemoryError", text) ||
       occursin("cannot allocate memory", text)
        push!(tags, :oom)
        return (:kill, :resource_limit, tags)
    elseif occursin("StackOverflowError", text)
        push!(tags, :stack_overflow)
        return (:crash, :stack_overflow, tags)
    elseif occursin("GC error (probable corruption)", text)
        return (:crash, :gc_corruption, tags)
    elseif occursin("Internal error:", text)
        return (:crash, :internal, tags)
    elseif installed === false
        return (:skip, :uninstallable, tags)
    elseif occursin("Failed to precompile", text)
        return (:fail, :precompile, tags)
    elseif occursin("Method overwriting is not permitted", text)
        return (:fail, :method_overwriting, tags)
    elseif occursin("Some tests did not pass", text) && occursin("0 errored", text)
        return (:fail, :test_failures, tags)
    elseif occursin("Test Failed", text)
        return (:fail, :test_failures, tags)
    elseif occursin("Error During Test", text)
        return (:fail, :test_errors, tags)
    elseif occursin("could not load library", text) ||
           occursin("cannot open shared object file", text) ||
           occursin("The specified module could not be found", text)
        return (:fail, :binary_dependency, tags)
    elseif occursin("The filename or extension is too long", text) ||
           occursin("ENAMETOOLONG", text)
        push!(tags, :path_too_long)
        return (:fail, :path_too_long, tags)
    elseif occursin("Access is denied", text) || occursin("Permission denied", text) ||
           occursin("EACCES", text)
        push!(tags, :permission_denied)
        return (:fail, :permission_denied, tags)
    elseif occursin("being used by another process", text) || occursin("EBUSY", text)
        push!(tags, :file_locked)
        return (:fail, :file_locked, tags)
    elseif occursin("not supported on this platform", text) ||
           occursin("Sys.iswindows", text) && occursin("ERROR", text)
        push!(tags, :windows_unsupported)
        return (:fail, :windows_unsupported, tags)
    elseif occursin("Package ", text) && occursin(" does not have ", text) &&
           occursin(" in its dependencies", text)
        return (:fail, :missing_dependency, tags)
    elseif occursin("Package ", text) && occursin(" not found in current path", text)
        return (:fail, :missing_package, tags)
    elseif occursin("Could not resolve host", text) ||
           occursin("connection refused", text) ||
           occursin("Resolving timed out", text) ||
           occursin("Temporary failure in name resolution", text) ||
           occursin("HTTP/", text) && occursin("while requesting", text)
        return (:fail, :network, tags)
    end

    return (:fail, :unknown, tags)
end

Base.@kwdef struct ClassificationContext
    package::Package
    julia::Any
    attempt::Int
    requested_goal::Symbol
    actual_goal::Symbol
    installed::Union{Bool,Missing}
    phase::Symbol
    exception::Union{Nothing,String}
    exitcode::UInt32
    timed_out::Bool
    log_limited::Bool
    inactive::Bool
    backend_error::Union{Nothing,String}
    log_path::String
    log::String
    evidence_path::String
    wall_duration::Float64
    cpu_time::Union{Missing,Float64}
    peak_job_memory::Union{Missing,Int64}
    io_bytes::Union{Missing,Int64}
end

struct Classification
    status::Symbol
    reason::Union{Missing,Symbol}
    tags::Vector{Symbol}
    retryable::Bool
end

function default_classifier(c::ClassificationContext)
    c.backend_error === nothing || return Classification(:error, :runner, Symbol[], transient_io_error(c.backend_error))
    status, reason, tags = classify(; exitcode=c.exitcode, log=c.log,
        timed_out=c.timed_out, log_limited=c.log_limited, inactive=c.inactive,
        installed=c.installed, goal=c.actual_goal)
    if status in (:test, :load) && !(c.installed === true && c.phase === :finished)
        return Classification(:error, :protocol, tags, false)
    end
    if c.installed === missing && c.exitcode != 0 && isempty(strip(c.log)) && !(c.timed_out || c.log_limited || c.inactive) && status != :crash
        return Classification(:error, :runner, tags, false)
    end
    retryable = reason === :network || (c.timed_out && c.phase in (:testing, :loading))
    return Classification(status, reason, tags, retryable)
end

function checked_classification(classifier, context)
    c = classifier(context)
    c isa Classification || throw(ArgumentError("classifier must return Classification"))
    c.status in (:test, :load, :fail, :skip, :crash, :kill, :error) ||
        throw(ArgumentError("invalid classification status $(c.status)"))
    c.reason === missing || !isempty(string(c.reason)) || throw(ArgumentError("empty reason"))
    all(t -> !isempty(string(t)), c.tags) || throw(ArgumentError("empty tag"))
    if c.status in (:test, :load) && (context.exitcode != 0 || context.timed_out || context.log_limited || context.inactive || context.backend_error !== nothing)
        throw(ArgumentError("unsuccessful process cannot be classified as successful"))
    end
    return c
end

transient_io_error(text) = occursin(r"(?i)EAGAIN|ETIMEDOUT|temporarily unavailable|ERROR_SHARING_VIOLATION|sharing violation", text)
