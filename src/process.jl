struct ProcessResult
    exitcode::UInt32
    timed_out::Bool
    log_limited::Bool
    inactive::Bool
    wall_time::Float64
    cpu_time::Float64
    peak_memory::Int64
    io_bytes::Union{Missing,Int64}
    log::String
    backend_error::Union{Nothing,String}
end

function as_u32(code)
    return UInt32(Int64(code) & 0xffffffff)
end

"""
    kill_process_tree(proc)

Best-effort termination of the direct child and, on Windows, its process tree.
The Job Object backend provides real tree-wide enforcement; this is the
local-backend fallback for Windows.
"""
function kill_process_tree(proc)
    if !Sys.iswindows()
        try
            ccall(:kill, Cint, (Cint, Cint), -getpid(proc), 9)
        catch
        end
    end
    if Sys.iswindows()
        try
            run(pipeline(`taskkill /PID $(getpid(proc)) /T /F`, stdout=devnull, stderr=devnull))
            return
        catch
            # fall through to the direct kill
        end
    end
    try
        kill(proc)
    catch
    end
    return nothing
end

"""
    run_captured(cmd; env, dir, log_path, timeout, log_limit) -> ProcessResult

Run a child process with stdout/stderr redirected to `log_path`, enforcing a
wall-clock timeout and a log-size limit by polling.

This is the local backend: it kills the direct child (and, on Windows, uses
`taskkill /T` as a best effort).  The Job Object backend is used on Windows for
whole-tree termination and job accounting.
"""
function run_captured(cmd::Cmd; env::Dict{String,String}=copy(ENV),
                      dir::AbstractString=pwd(), log_path::AbstractString,
                      timeout::Real=1800, log_limit::Integer=2^20,
                      inactivity_limit::Real=300, inactivity_check=default_inactivity_check,
                      phase_provider=() -> :starting, on_start=proc -> nothing)
    mkpath(dirname(log_path))
    io = open(log_path, "w")
    proc = nothing
    timed_out = false
    log_limited = false
    started = monotime()
    activity = ActivityState()
    inactive = false
    child_pid = nothing
    try
        fullcmd = Cmd(setenv(cmd, env); dir=dir, ignorestatus=true, detach=!Sys.iswindows())
        pipeline_cmd = pipeline(fullcmd, stdout=io, stderr=io)
        proc = run(pipeline_cmd; wait=false)
        child_pid = getpid(proc)
        on_start(proc)
        while true
            running = try
                process_running(proc)
            catch
                false
            end
            running || break
            if monotime() - started > timeout
                timed_out = true
                kill_process_tree(proc)
                break
            end
            if filesize(log_path) > log_limit
                log_limited = true
                kill_process_tree(proc)
                break
            end
            sample = ActivitySample(monotime(), missing, filesize(log_path), missing)
            if check_activity!(activity, sample, inactivity_check, phase_provider(), log_path, inactivity_limit)
                inactive = true
                kill_process_tree(proc)
                break
            end
            sleep(0.2)
        end
    finally
        if proc !== nothing
            if !Sys.iswindows() && child_pid !== nothing
                ccall(:kill, Cint, (Cint, Cint), -child_pid, 9)
            end
            kill_process_tree(proc)
            status = timedwait(() -> !(try process_running(proc) catch; false end), 5.0)
            if status == :timed_out
                kill_process_tree(proc)
            end
            try
                wait(proc)
            catch
            end
        end
        close(io)
    end

    log_limited |= isfile(log_path) && filesize(log_path) > log_limit
    log = bounded_log(log_path, log_limit)
    return ProcessResult(proc === nothing ? UInt32(1) : as_u32(proc.exitcode),
                         timed_out, log_limited, inactive, monotime() - started,
                         0.0, 0, missing, log, nothing)
end

# A birth marker avoids terminating a reused PID during recovery.
function local_process_identity(pid)
    Sys.islinux() || return nothing
    path = "/proc/$pid/stat"
    isfile(path) || return nothing
    text = read(path, String)
    fields = split(text[findlast(')', text)+2:end])
    return Dict("pid" => Int(pid), "start_ticks" => fields[20])
end

function cleanup_interrupted_process(evidence)
    path = joinpath(evidence, "local-process.json")
    isfile(path) || return
    recorded = JSON3.read(read(path, String), Dict{String,Any})
    pid = Int(recorded["pid"])
    current = local_process_identity(pid)
    if current !== nothing && current == recorded
        ccall(:kill, Cint, (Cint, Cint), -pid, 9)
    end
end
