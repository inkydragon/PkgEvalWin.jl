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
    text = String(log)
    start = 1
    count = 0
    for i in lastindex(text):-1:firstindex(text)
        if text[i] == '\n'
            count += 1
            if count >= lines
                start = nextind(text, i)
                break
            end
        end
        start = i
    end
    tail = String(text[start:end])
    if sizeof(tail) > max_bytes
        bytes = Vector{UInt8}(codeunits(tail))
        tail = String(bytes[end-max_bytes+1:end])
    end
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

    if installed === false
        return (:skip, :uninstallable, tags)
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

    # Log-based refinement, roughly in PkgEval's priority order.
    if occursin("OutOfMemoryError", text) || occursin("ReadOnlyMemoryError", text) ||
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
