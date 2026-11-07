# Windows Job Object + CreateProcessW supervisor.
#
# This file is loaded on every platform (the struct/ccall definitions are
# harmless), but the entry point refuses to run off Windows.  The batch-file
# indirection keeps stdout/stderr redirection and Windows command-line quoting
# out of the controller; the batch file runs inside the job object.

const CREATE_SUSPENDED = UInt32(0x00000004)
const CREATE_UNICODE_ENVIRONMENT = UInt32(0x00000400)
const CREATE_NO_WINDOW = UInt32(0x08000000)

const JOB_OBJECT_LIMIT_PROCESS_MEMORY = UInt32(0x00000100)
const JOB_OBJECT_LIMIT_JOB_MEMORY = UInt32(0x00000200)
const JOB_OBJECT_LIMIT_ACTIVE_PROCESS = UInt32(0x00000008)
const JOB_OBJECT_LIMIT_AFFINITY = UInt32(0x00000010)
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = UInt32(0x00002000)

const JOB_OBJECT_BASIC_ACCOUNTING_INFORMATION = 1
const JOB_OBJECT_EXTENDED_LIMIT_INFORMATION = 9

const WAIT_OBJECT_0 = UInt32(0)

struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    PerProcessUserTimeLimit::Int64
    PerJobUserTimeLimit::Int64
    LimitFlags::UInt32
    MinimumWorkingSetSize::Csize_t
    MaximumWorkingSetSize::Csize_t
    ActiveProcessLimit::UInt32
    Affinity::Csize_t
    PriorityClass::UInt32
    SchedulingClass::UInt32
end

struct IO_COUNTERS
    ReadOperationCount::UInt64
    WriteOperationCount::UInt64
    OtherOperationCount::UInt64
    ReadTransferCount::UInt64
    WriteTransferCount::UInt64
    OtherTransferCount::UInt64
end

struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    BasicLimitInformation::JOBOBJECT_BASIC_LIMIT_INFORMATION
    IoInfo::IO_COUNTERS
    ProcessMemoryLimit::Csize_t
    JobMemoryLimit::Csize_t
    PeakProcessMemoryUsed::Csize_t
    PeakJobMemoryUsed::Csize_t
end

struct JOBOBJECT_BASIC_ACCOUNTING_INFORMATION
    TotalUserTime::Int64
    TotalKernelTime::Int64
    ThisPeriodTotalUserTime::Int64
    ThisPeriodTotalKernelTime::Int64
    TotalPageFaultCount::UInt32
    TotalProcesses::UInt32
    ActiveProcesses::UInt32
    TotalTerminatedProcesses::UInt32
end

struct STARTUPINFOW
    cb::UInt32
    lpReserved::Ptr{UInt16}
    lpDesktop::Ptr{UInt16}
    lpTitle::Ptr{UInt16}
    dwX::UInt32
    dwY::UInt32
    dwXSize::UInt32
    dwYSize::UInt32
    dwXCountChars::UInt32
    dwYCountChars::UInt32
    dwFillAttribute::UInt32
    dwFlags::UInt32
    wShowWindow::UInt16
    cbReserved2::UInt16
    lpReserved2::Ptr{UInt8}
    hStdInput::Ptr{Cvoid}
    hStdOutput::Ptr{Cvoid}
    hStdError::Ptr{Cvoid}
end

struct PROCESS_INFORMATION
    hProcess::Ptr{Cvoid}
    hThread::Ptr{Cvoid}
    dwProcessId::UInt32
    dwThreadId::UInt32
end

function _last_error()
    return ccall((:GetLastError, "kernel32"), UInt32, ())
end

function _wide(s::AbstractString)
    out = transcode(UInt16, String(s))
    push!(out, 0x0000)
    return out
end

function _env_block(env::Dict{String,String})
    entries = ["$(key)=$(value)" for (key, value) in env]
    sort!(entries; by=uppercase)
    block = UInt16[]
    for entry in entries
        append!(block, transcode(UInt16, entry))
        push!(block, 0x0000)
    end
    push!(block, 0x0000)
    return block
end

mutable struct JobHandle
    handle::Ptr{Cvoid}
end

function create_job()
    handle = ccall((:CreateJobObjectW, "kernel32"), Ptr{Cvoid},
                   (Ptr{Cvoid}, Ptr{UInt16}), C_NULL, C_NULL)
    handle == C_NULL && error("CreateJobObjectW failed (error $(Int(_last_error())))")
    return JobHandle(handle)
end

function close_job(job::JobHandle)
    if job.handle != C_NULL
        ccall((:CloseHandle, "kernel32"), Int32, (Ptr{Cvoid},), job.handle)
        job.handle = C_NULL
    end
    return nothing
end

function configure_job(job::JobHandle; memory_limit::Integer=0,
                       process_limit::Integer=0, affinity::Integer=0)
    flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    memory = memory_limit > 0 ? UInt64(memory_limit) : UInt64(0)
    if memory > 0
        flags |= JOB_OBJECT_LIMIT_JOB_MEMORY
    end
    active = process_limit > 0 ? UInt32(process_limit) : UInt32(0)
    if active > 0
        flags |= JOB_OBJECT_LIMIT_ACTIVE_PROCESS
    end
    mask = affinity > 0 ? Csize_t(affinity) : Csize_t(0)
    if mask > 0
        flags |= JOB_OBJECT_LIMIT_AFFINITY
    end

    basic = JOBOBJECT_BASIC_LIMIT_INFORMATION(0, 0, flags, 0, 0, active, mask, 0, 0)
    extended = JOBOBJECT_EXTENDED_LIMIT_INFORMATION(basic, IO_COUNTERS(0, 0, 0, 0, 0, 0),
                                                    0, memory, 0, 0)
    ok = ccall((:SetInformationJobObject, "kernel32"), Int32,
               (Ptr{Cvoid}, Int32, Ref{JOBOBJECT_EXTENDED_LIMIT_INFORMATION}, UInt32),
               job.handle, JOB_OBJECT_EXTENDED_LIMIT_INFORMATION, Ref(extended), sizeof(extended))
    ok != 0 || error("SetInformationJobObject failed (error $(Int(_last_error())))")
    return nothing
end

function assign_job(job::JobHandle, process::Ptr{Cvoid})
    ok = ccall((:AssignProcessToJobObject, "kernel32"), Int32,
               (Ptr{Cvoid}, Ptr{Cvoid}), job.handle, process)
    ok != 0 || error("AssignProcessToJobObject failed (error $(Int(_last_error())))")
    return nothing
end

function terminate_job(job::JobHandle, code::UInt32=UInt32(0xdead))
    ccall((:TerminateJobObject, "kernel32"), Int32,
          (Ptr{Cvoid}, UInt32), job.handle, code)
    return nothing
end

function query_accounting(job::JobHandle)
    info = Ref{JOBOBJECT_BASIC_ACCOUNTING_INFORMATION}()
    ok = ccall((:QueryInformationJobObject, "kernel32"), Int32,
               (Ptr{Cvoid}, Int32, Ref{JOBOBJECT_BASIC_ACCOUNTING_INFORMATION}, UInt32, Ptr{Cvoid}),
               job.handle, JOB_OBJECT_BASIC_ACCOUNTING_INFORMATION, info, sizeof(info), C_NULL)
    ok != 0 || return nothing
    return info[]
end

function query_extended(job::JobHandle)
    info = Ref{JOBOBJECT_EXTENDED_LIMIT_INFORMATION}()
    ok = ccall((:QueryInformationJobObject, "kernel32"), Int32,
               (Ptr{Cvoid}, Int32, Ref{JOBOBJECT_EXTENDED_LIMIT_INFORMATION}, UInt32, Ptr{Cvoid}),
               job.handle, JOB_OBJECT_EXTENDED_LIMIT_INFORMATION, info, sizeof(info), C_NULL)
    ok != 0 || return nothing
    return info[]
end

function create_suspended_process(application::AbstractString, command_line::AbstractString,
                                 env::Dict{String,String}, cwd::AbstractString)
    app = _wide(application)
    cmdline = _wide(command_line)
    envblock = _env_block(env)
    directory = _wide(cwd)
    startup = Ref(STARTUPINFOW(sizeof(STARTUPINFOW), C_NULL, C_NULL, C_NULL,
                               0, 0, 0, 0, 0, 0, 0, 0, 0, 0, C_NULL,
                               C_NULL, C_NULL, C_NULL))
    process_info = Ref(PROCESS_INFORMATION(C_NULL, C_NULL, 0, 0))
    flags = CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW
    ok = GC.@preserve app cmdline envblock directory startup process_info begin
        ccall((:CreateProcessW, "kernel32"), Int32,
              (Ptr{UInt16}, Ptr{UInt16}, Ptr{Cvoid}, Ptr{Cvoid}, Int32, UInt32,
               Ptr{UInt16}, Ptr{UInt16}, Ref{STARTUPINFOW}, Ref{PROCESS_INFORMATION}),
              pointer(app), pointer(cmdline), C_NULL, C_NULL, 0, flags,
              pointer(envblock), pointer(directory), startup, process_info)
    end
    ok != 0 || error("CreateProcessW failed (error $(Int(_last_error())))")
    info = process_info[]
    return (; process=info.hProcess, thread=info.hThread,
            pid=Int(info.dwProcessId), tid=Int(info.dwThreadId))
end

function resume_thread(thread::Ptr{Cvoid})
    result = ccall((:ResumeThread, "kernel32"), UInt32, (Ptr{Cvoid},), thread)
    result == UInt32(0xffffffff) &&
        error("ResumeThread failed (error $(Int(_last_error())))")
    return nothing
end

function wait_process(process::Ptr{Cvoid}, milliseconds::Integer)
    return ccall((:WaitForSingleObject, "kernel32"), UInt32,
                 (Ptr{Cvoid}, UInt32), process, UInt32(milliseconds))
end

function exit_code(process::Ptr{Cvoid})
    code = Ref{UInt32}(0)
    ok = ccall((:GetExitCodeProcess, "kernel32"), Int32,
               (Ptr{Cvoid}, Ref{UInt32}), process, code)
    ok != 0 || error("GetExitCodeProcess failed (error $(Int(_last_error())))")
    return code[]
end

function close_handle(handle::Ptr{Cvoid})
    handle == C_NULL || ccall((:CloseHandle, "kernel32"), Int32, (Ptr{Cvoid},), handle)
    return nothing
end

function terminate_process(process::Ptr{Cvoid}, code::UInt32=UInt32(1))
    process == C_NULL || ccall((:TerminateProcess, "kernel32"), Int32,
                               (Ptr{Cvoid}, UInt32), process, code)
    return nothing
end

function write_windows_batch(path::AbstractString, julia_path::AbstractString,
                             runner::AbstractString, job_file::AbstractString,
                             log_path::AbstractString)
    open(path, "w") do io
        println(io, "@echo off")
        println(io, "setlocal")
        println(io, "\"", julia_path, "\" --startup-file=no --history-file=no --color=no \"",
                runner, "\" \"", job_file, "\" > \"", log_path, "\" 2>&1")
        println(io, "exit /b %ERRORLEVEL%")
    end
    return path
end

"""
    run_jobobject(julia_path, runner, job_file, log_path; env, dir, ...)

Run the in-job runner inside a Windows Job Object.  A small batch file invokes
Julia and redirects stdout/stderr; the batch process is created suspended,
assigned to the job, and then resumed.  All descendants (including the child
Julia started by `Pkg.test`) inherit the job.
"""
function run_jobobject(julia_path::AbstractString, runner::AbstractString,
                       job_file::AbstractString, log_path::AbstractString;
                       env::Dict{String,String}=copy(ENV),
                       dir::AbstractString=pwd(),
                       timeout::Real=1800, log_limit::Integer=2^20,
                       memory_limit::Integer=0, process_limit::Integer=0,
                       inactivity_limit::Real=300, inactivity_check=default_inactivity_check,
                       phase_provider=() -> :starting)
    Sys.iswindows() ||
        throw(ArgumentError("run_jobobject is only available on Windows"))

    bat = write_windows_batch(joinpath(dir, "run.bat"), julia_path, runner, job_file, log_path)
    comspec = get(ENV, "COMSPEC", joinpath(get(ENV, "SystemRoot", raw"C:\Windows"), "System32", "cmd.exe"))
    command_line = "\"$(comspec)\" /d /s /c \"\"$(bat)\"\""

    job = create_job()
    process = C_NULL
    thread = C_NULL
    timed_out = false
    log_limited = false
    inactive = false
    started = monotime()
    activity = ActivityState()
    last_cpu = 0.0
    acct = nothing
    ext = nothing
    try
        configure_job(job; memory_limit, process_limit)
        created = create_suspended_process(comspec, command_line, env, dir)
        process = created.process
        thread = created.thread
        assign_job(job, process)
        resume_thread(thread)
        close_handle(thread)
        thread = C_NULL

        while true
            rc = wait_process(process, 500)
            if rc == WAIT_OBJECT_0
                break
            elseif rc == UInt32(0xffffffff)
                error("WaitForSingleObject failed (error $(Int(_last_error())))")
            end
            if monotime() - started > timeout
                timed_out = true
                terminate_job(job)
                break
            end
            size = isfile(log_path) ? filesize(log_path) : 0
            if size > log_limit
                log_limited = true
                terminate_job(job)
                break
            end
            acct = query_accounting(job)
            ext = query_extended(job)
            cpu = acct === nothing ? missing : (acct.TotalUserTime + acct.TotalKernelTime) / 1.0e7
            ismissing(cpu) || (last_cpu = cpu)
            sample = ActivitySample(monotime(), cpu, Int64(size), missing)
            if check_activity!(activity, sample, inactivity_check, phase_provider(), log_path, inactivity_limit)
                inactive = true
                terminate_job(job)
                break
            end
            sleep(0.2)
        end

        # Let TerminateJobObject / normal exit settle before reading the code.
        wait_process(process, 5000)
        code = exit_code(process)
        log_limited |= isfile(log_path) && filesize(log_path) > log_limit
        acct = query_accounting(job)
        ext = query_extended(job)
        cpu = acct === nothing ? 0.0 : (acct.TotalUserTime + acct.TotalKernelTime) / 1.0e7
        io = missing # JOBOBJECT_EXTENDED_LIMIT_INFORMATION.IoInfo is reserved.
        peak = ext === nothing ? Int64(0) : Int64(ext.PeakJobMemoryUsed)
        log = bounded_log(log_path, log_limit)
        return ProcessResult(code, timed_out, log_limited, inactive,
                             monotime() - started, cpu, peak, io, log, nothing)
    catch err
        timed_out || terminate_job(job)
        # If assignment/resume failed, the process may not be in the job yet.
        terminate_process(process)
        process == C_NULL || wait_process(process, 5000)
        err isa InterruptException && rethrow()
        log = bounded_log(log_path, log_limit)
        raw_code = process == C_NULL ? UInt32(1) : exit_code(process)
        return ProcessResult(raw_code, timed_out, log_limited, inactive,
                             monotime() - started, last_cpu, 0, missing, log,
                             sprint(showerror, err))
    finally
        # TerminateJobObject is asynchronous. Keep the handle open until every
        # member has exited before callers archive/remove files.
        terminate_job(job)
        drained = timedwait(5.0; pollint=0.05) do
            accounting = query_accounting(job)
            accounting === nothing || accounting.ActiveProcesses == 0
        end
        close_handle(process)
        close_handle(thread)
        close_job(job)
        drained == :ok || error("Job Object cleanup timed out")
        # cmd may briefly keep the batch file open; do not let a temp-dir
        # cleanup race with that.
        try
            rm(bat; force=true)
        catch
        end
    end
end
