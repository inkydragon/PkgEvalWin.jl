struct ProcessResult
    exitcode::UInt32
    timed_out::Bool
    log_limited::Bool
    inactive::Bool
    wall_time::Float64
    cpu_time::Float64
    peak_memory::Int64
    io_bytes::Int64
    log::String
    backend_error::Union{Nothing,String}
end

function as_u32(code)
    return UInt32(Int64(code) & 0xffffffff)
end

"""
    kill_process_tree(proc)

Best-effort termination of the direct child and, on Windows, its process tree.
The real tree-wide enforcement comes with the Job Object backend (M2); this
keeps a timed-out M1 job from leaving a child test process behind on Windows.
"""
function kill_process_tree(proc)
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

This is the M1 local backend: it kills only the direct child.  The Windows Job
Object backend (M2) will terminate the whole process tree and collect job
accounting.
"""
function run_captured(cmd::Cmd; env::Dict{String,String}=copy(ENV),
                      dir::AbstractString=pwd(), log_path::AbstractString,
                      timeout::Real=1800, log_limit::Integer=2^20)
    mkpath(dirname(log_path))
    io = open(log_path, "w")
    proc = nothing
    timed_out = false
    log_limited = false
    started = time()
    try
        fullcmd = Cmd(setenv(cmd, env); dir=dir, ignorestatus=true)
        pipeline_cmd = pipeline(fullcmd, stdout=io, stderr=io)
        proc = run(pipeline_cmd; wait=false)
        while true
            running = try
                process_running(proc)
            catch
                false
            end
            running || break
            if time() - started > timeout
                timed_out = true
                kill_process_tree(proc)
                break
            end
            if filesize(log_path) > log_limit
                log_limited = true
                kill_process_tree(proc)
                break
            end
            sleep(0.2)
        end
    finally
        if proc !== nothing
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

    log = isfile(log_path) ? String(read(log_path)) : ""
    log = replace(log, "\r\n" => "\n")
    if sizeof(log) > log_limit
        # Byte-level truncation keeps the beginning.  The summary separately
        # asks for the tail when a failure needs debugging.
        bytes = Vector{UInt8}(codeunits(log))
        log = String(bytes[1:Int(log_limit)])
    end
    return ProcessResult(proc === nothing ? UInt32(1) : as_u32(proc.exitcode),
                         timed_out, log_limited, false, time() - started,
                         0.0, 0, 0, log, nothing)
end
