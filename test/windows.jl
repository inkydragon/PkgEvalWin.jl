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

# Opt-in: the test driver must be x64; only the evaluated Julia is 32-bit.
if Sys.iswindows() && Sys.ARCH == :x86_64 && haskey(ENV, "PKGEVALWIN_TEST_X86_JULIA")
    @testset "x64 controller with i686 Julia" begin
        with_windows_testdir() do dir
            target = ENV["PKGEVALWIN_TEST_X86_JULIA"]
            config = WinConfiguration(; julia=target, root=joinpath(dir, "root"),
                arch="i686", jobs=1, min_free_gb=0., time_limit=120.)
            # Local fixtures need no registry packages; avoid network bootstrap.
            registry = mkpath(joinpath(config.root, "cache", "depot", "registries", "General"))
            write(joinpath(registry, "Registry.toml"),
                """
                name = "General"
                uuid = "23338594-aafe-5451-b93e-139f81909106"
                [packages]
                """)
            @test validate_config(config) isa WinConfiguration
            @test PW.resolve_julia(config).arch == "i686"
            @test PW.resolve_julia(WinConfiguration(config; arch="auto")).arch == "i686"
            @test_throws ArgumentError PW.resolve_julia(WinConfiguration(config; arch="x86_64"))
            pkgdir = joinpath(dir, "HelloPkg")
            cp(joinpath(FIXTURES, "HelloPkg"), pkgdir)
            open(joinpath(pkgdir, "test", "runtests.jl"), "a") do io
                println(io, "\n@test Sys.ARCH == :i686\n@test Sys.WORD_SIZE == 32")
            end
            report = evaluate(config, [package_from_path(pkgdir)]; resolve_versions=false)
            @test report.julia.arch == "i686"
            @test only(report.results).status == :test
            @test Sys.WORD_SIZE == 64
            resumed = evaluate(config, [package_from_path(pkgdir)];
                resume_dir=report.run_dir, resolve_versions=false)
            @test only(resumed.results).log_path == only(report.results).log_path
            @test resumed.julia.arch == "i686"
            # Exercise the same Windows limits and exceptional cleanup on x86.
            dummy = joinpath(dir, "job.toml")
            write(dummy, "")
            for (name, code, limits) in (
                ("timeout", "sleep(60)", (; timeout=2)),
                ("memory", "a=Vector{UInt8}[]; while true; push!(a, ones(UInt8, 32*1024*1024)); end", (; memory_limit=512*1024*1024)),
                ("policy", "sleep(60)", (; inactivity_check=c -> error("x86 policy"))))
                case_dir = mkdir(joinpath(dir, name))
                script = joinpath(case_dir, "case.jl")
                write(script, code)
                result = PW.run_jobobject(target, script, dummy, joinpath(case_dir, "case.log");
                    dir=case_dir, limits...)
                @test result.exitcode != 0
                name == "memory" && @test !result.timed_out
                name == "timeout" && @test result.timed_out
                name == "policy" && @test occursin("policy error", something(result.backend_error, ""))
            end
            # cmd.exe + the x86 runner fit; only the additional child is denied.
            for process_limit in (3, 2)
                case_dir = mktempdir(dir)
                started = joinpath(case_dir, "runner.started")
                child_started = joinpath(case_dir, "child.started")
                child = joinpath(case_dir, "child.jl")
                write(child, "@assert Sys.WORD_SIZE == 32; write($(repr(child_started)), \"started\")")
                script = joinpath(case_dir, "process.jl")
                write(script, "@assert Sys.WORD_SIZE == 32; write($(repr(started)), \"started\"); run(`\$(Base.julia_cmd()) $(repr(child))`)")
                result = PW.run_jobobject(target, script, dummy, joinpath(case_dir, "process.log");
                    dir=case_dir, timeout=30, process_limit)
                @test isfile(started)
                @test !result.timed_out
                @test result.backend_error === nothing
                @test (result.exitcode == 0) == (process_limit == 3)
                @test isfile(child_started) == (process_limit == 3)
            end
            for policy in (c -> false, c -> error("x86 descendant policy"))
                case_dir = mktempdir(dir)
                pid_file = joinpath(case_dir, "child.pid")
                child = joinpath(case_dir, "child.jl")
                write(child, "@assert Sys.WORD_SIZE == 32; write($(repr(pid_file)), string(getpid())); sleep(60)")
                script = joinpath(case_dir, "tree.jl")
                write(script, "run(`\$(Base.julia_cmd()) $(repr(child))`; wait=false); sleep(60)")
                check = c -> isfile(pid_file) ? policy(c) : false
                PW.run_jobobject(target, script, dummy, joinpath(case_dir, "tree.log");
                    dir=case_dir, timeout=15, inactivity_check=check)
                @test isfile(pid_file)
                if isfile(pid_file)
                    pid = parse(UInt32, read(pid_file, String))
                    @test timedwait(() -> !PW.FileWatching.Pidfile.isvalidpid("", pid), 10.) == :ok
                end
            end
        end
    end
end
