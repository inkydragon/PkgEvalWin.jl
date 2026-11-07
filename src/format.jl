function format_seconds(seconds::Real)
    seconds < 60 && return string(round(seconds; digits=1), "s")
    minutes = floor(Int, seconds / 60)
    rest = round(Int, seconds - minutes * 60)
    minutes < 60 && return string(minutes, "m", lpad(rest, 2, '0'), "s")
    hours = floor(Int, minutes / 60)
    return string(hours, "h", lpad(minutes % 60, 2, '0'), "m")
end

function status_label(result::Result)
    result.infra && return "ERROR"
    result.status == :test && return "PASS"
    result.status == :load && return "LOAD"
    result.status == :fail && return "FAIL"
    result.status == :crash && return "CRASH"
    result.status == :kill && return "KILL"
    result.status == :skip && return "SKIP"
    return uppercase(String(result.status))
end

function version_label(result::Result)
    result.version === missing && return "-"
    return string(result.version)
end

function reason_label(result::Result)
    result.infra && return result.reason === missing ? "infrastructure" : string(result.reason)
    result.reason === missing && return ""
    return string(result.reason)
end

function result_label(result::Result)
    result.infra && return "ERROR/" * (result.reason === missing ? "infra" : string(result.reason))
    reason = result.reason === missing ? "" : "/" * string(result.reason)
    return string(result.status, reason)
end
