if Sys.iswindows()
    @testset "Windows Job Object supervisor" begin
        mktempdir() do dir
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
