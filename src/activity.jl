monotime() = time_ns() / 1.0e9

struct ActivitySample
    time::Float64
    cpu_time::Union{Missing,Float64}
    log_bytes::Int64
    io_bytes::Union{Missing,Int64}
end

struct InactivityContext
    current::ActivitySample
    history::Vector{ActivitySample}
    baseline::ActivitySample
    phase::Symbol
    log_path::String
    threshold::Float64
end

function has_activity(a::ActivitySample, b::ActivitySample)
    a.log_bytes > b.log_bytes || (!ismissing(a.cpu_time) && !ismissing(b.cpu_time) && a.cpu_time - b.cpu_time >= 0.1)
end

default_inactivity_check(c::InactivityContext) =
    !has_activity(c.current, c.baseline) && c.current.time - c.baseline.time > c.threshold

mutable struct ActivityState
    baseline::ActivitySample
    history::Vector{ActivitySample}
end
ActivityState() = ActivityState(ActivitySample(monotime(), missing, 0, missing), ActivitySample[])

function check_activity!(state, sample, check, phase, path, threshold)
    if ismissing(state.baseline.cpu_time) && !ismissing(sample.cpu_time)
        b = state.baseline
        state.baseline = ActivitySample(b.time, sample.cpu_time, b.log_bytes, b.io_bytes)
    end
    context = InactivityContext(sample, copy(state.history), state.baseline, phase, abspath(path), Float64(threshold))
    value = try
        check(context)
    catch err
        err isa InterruptException && rethrow()
        error("inactivity policy error: " * sprint(showerror, err))
    end
    value isa Bool || error("inactivity policy error: expected Bool")
    has_activity(sample, state.baseline) && (state.baseline = sample)
    push!(state.history, sample)
    length(state.history) > 64 && popfirst!(state.history)
    return value
end

function utf8_prefix(text::AbstractString, limit::Integer)
    limit >= 0 || throw(ArgumentError("byte limit must be non-negative"))
    limit == 0 && return ""
    ncodeunits(text) <= limit && return String(text)
    stop = prevind(text, thisind(text, Int(limit) + 1))
    return String(SubString(text, 1, stop))
end

function utf8_suffix(text::AbstractString, limit::Integer)
    limit >= 0 || throw(ArgumentError("byte limit must be non-negative"))
    limit == 0 && return ""
    ncodeunits(text) <= limit && return String(text)
    start = ncodeunits(text) - Int(limit) + 1
    isvalid(text, start) || (start = nextind(text, start))
    return String(SubString(text, start))
end

function bounded_log(path::AbstractString, limit::Integer=16000)
    limit >= 0 || throw(ArgumentError("byte limit must be non-negative"))
    isfile(path) || return ""
    bytes = open(path, "r") do io
        n = filesize(path)
        marker = Vector{UInt8}(codeunits("\n... truncated ...\n"))
        budget = max(0, Int(limit) - length(marker))
        if n <= limit
            read(io, Int(n))
        else
            head = read(io, Int(budget ÷ 2))
            seek(io, n - budget ÷ 2)
            vcat(head, marker, read(io, Int(budget ÷ 2)))
        end
    end
    # Replace partial/invalid UTF-8 sequences with U+FFFD.
    text = replace(join(isvalid(c) ? c : '\ufffd' for c in String(bytes)), "\r\n" => "\n")
    return utf8_prefix(text, limit)
end
