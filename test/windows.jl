function with_windows_testdir(f)
    dir = mktempdir(; cleanup=false)
    try
        f(dir)
    finally
        PW.remove_jobdir(dir)
    end
end

if Sys.iswindows()
    @testset "Windows Job Object supervisor" begin
        with_windows_testdir() do dir
            config = WinConfiguration(; julia="current", root=dir, backend=:jobobject)
            julia = PkgEvalWin.resolve_julia(config)
            env = PkgEvalWin.job_env(config, dir, julia)
            dummy = joinpath(dir, "job.toml")
            write(dummy, "schema = \"dummy\"\n")

            slow = joinpath(dir, "slow.jl")
            write(slow, "println(\"slow\")\nflush(stdout)\nsleep(3600)\n")
            log = joinpath(dir, "slow.log")
            result = PkgEvalWin.run_jobobject(julia.path, slow, dummy, log;
                env, dir, timeout=2, log_limit=100_000, inactivity_limit=300)
            @test result.timed_out
            @test result.exitcode == UInt32(0xdead)
            @test occursin("slow", result.log)

            flood = joinpath(dir, "flood.jl")
            write(flood, "while true; println(\"x\"^1000); end\n")
            log = joinpath(dir, "flood.log")
            result = PkgEvalWin.run_jobobject(julia.path, flood, dummy, log;
                env, dir, timeout=20, log_limit=4096, inactivity_limit=300)
            @test result.log_limited
            @test sizeof(result.log) <= 4096

            log = joinpath(dir, "sleep.log")
            result = PkgEvalWin.run_jobobject(julia.path, slow, dummy, log;
                env, dir, timeout=30, log_limit=100_000, inactivity_limit=2)
            @test result.inactive
        end
    end
end

if Sys.iswindows()
    @testset "Windows Job Object resource and cleanup paths" begin
        with_windows_testdir() do dir
            julia = PW.resolve_julia(WinConfiguration(root=dir))
            dummy = joinpath(dir, "job.toml")
            write(dummy, "")
            function launch(code; kwargs...)
                case_dir = mktempdir(dir)
                script = joinpath(case_dir, "case.jl")
                write(script, code)
                PW.run_jobobject(julia.path, script, dummy, joinpath(case_dir, "case.log");
                    dir=case_dir, timeout=30, inactivity_limit=20, kwargs...)
            end
            memory = launch("sleep(1); a = Vector{UInt8}[]; while true; push!(a, ones(UInt8, 32*1024*1024)); end"; memory_limit=512*1024*1024)
            @test memory.exitcode != 0 && !memory.timed_out
            @test ismissing(memory.io_bytes)
            processes = launch("using Base: julia_cmd; p = run(`\$(julia_cmd()) -e 'sleep(60)'`; wait=false); wait(p)"; process_limit=1)
            @test processes.exitcode != 0 && !processes.timed_out
            policy = launch("sleep(60)"; inactivity_check=c -> error("broken"))
            @test occursin("policy error", something(policy.backend_error, ""))
            # Descendants must disappear on timeout and on policy exceptions.
            for policy in (c -> false, c -> error("broken"))
                case_dir = mktempdir(dir)
                child_pid = joinpath(case_dir, "child.pid")
                rm(child_pid; force=true)
                child = joinpath(case_dir, "child.jl")
                write(child, "write($(repr(child_pid)), string(getpid())); sleep(60)")
                script = joinpath(case_dir, "tree.jl")
                write(script, "using Base: julia_cmd; run(`\$(julia_cmd()) $(repr(child))`; wait=false); sleep(60)")
                check = c -> isfile(child_pid) ? policy(c) : false
                result = PW.run_jobobject(julia.path, script, dummy, joinpath(case_dir, "tree.log");
                    dir=case_dir, timeout=15, inactivity_check=check)
                @test isfile(child_pid)
                if isfile(child_pid)
                    pid = parse(UInt32, read(child_pid, String))
                    @test timedwait(() -> !PW.FileWatching.Pidfile.isvalidpid("", pid), 10.) == :ok
                else
                    @info "descendant startup failed" result read(script, String) read(child, String)
                end
            end
        end
    end
end
