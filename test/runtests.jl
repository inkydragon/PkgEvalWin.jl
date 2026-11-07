using PkgEvalWin
using Test

const FIXTURES = joinpath(@__DIR__, "fixtures")

include("julia_selection.jl")
include("stability.jl")
include("policy_contracts.jl")
include("final_contracts.jl")
include("resolver_contracts.jl")
include("cache_protocol_contracts.jl")

@testset "package specs" begin
    pkg = parse_package_spec("Example@0.5.5")
    @test pkg.name == "Example"
    @test pkg.version == v"0.5.5"

    pkg = parse_package_spec("Foo rev=main url=https://github.com/o/Foo.jl")
    @test pkg.rev == "main"
    @test pkg.url == "https://github.com/o/Foo.jl"

    pkg = parse_package_spec("MyPkg path=\"C:\\work\\My Pkg\"")
    @test pkg.path == "C:\\work\\My Pkg"

    @test_throws ArgumentError parse_package_spec("")
    @test_throws ArgumentError parse_package_spec("Foo unknown=1")

    path = joinpath(FIXTURES, "HelloPkg")
    pkg = package_from_path(path)
    @test pkg.name == "HelloPkg"
    @test pkg.version == v"0.1.0"
end

@testset "configuration" begin
    config = WinConfiguration()
    @test config.julia == "current"
    @test config.arch == "auto"
    @test_throws ArgumentError validate_config(WinConfiguration(; arch="invalid"))
    @test PkgEvalWin.resolve_julia(config).arch == string(Sys.ARCH)
    @test_throws ArgumentError PkgEvalWin.resolve_julia(WinConfiguration(; arch="invalid"))
    @test config.goal == :test
    @test effective_jobs(config) >= 1
    @test effective_memory_limit(config) > 0
    @test_throws ArgumentError validate_config(WinConfiguration(; goal=:bogus))
    if Sys.iswindows()
        @test validate_config(WinConfiguration(; backend=:jobobject)) isa WinConfiguration
    else
        @test_throws ArgumentError validate_config(WinConfiguration(; backend=:jobobject))
    end
end

@testset "classifier" begin
    @test isequal(PkgEvalWin.classify(; exitcode=UInt32(0), log="ok"), (:test, missing, Symbol[]))
    @test isequal(PkgEvalWin.classify(; exitcode=UInt32(0xC0000005), log=""), (:crash, :segfault, Symbol[]))
    @test isequal(PkgEvalWin.classify(; exitcode=UInt32(1), log="Failed to precompile Foo"),
                   (:fail, :precompile, Symbol[]))
    status, reason, _ = PkgEvalWin.classify(; exitcode=UInt32(1),
                                            log="Test Failed\nSome tests did not pass (0 errored)")
    @test status == :fail
    @test reason in (:test_failures,)
    @test isequal(PkgEvalWin.classify(; exitcode=UInt32(1), log="", timed_out=true),
                   (:kill, :time_limit, Symbol[]))
    @test isequal(PkgEvalWin.classify(; exitcode=UInt32(1), log="", installed=false),
                   (:skip, :uninstallable, Symbol[]))
end

@testset "log tail" begin
    log = join(["line $i" for i in 1:100], "\n")
    tail = PkgEvalWin.log_tail(log; lines=3)
    @test occursin("line 98", tail)
    @test occursin("line 100", tail)
    @test !occursin("line 97", tail)
end

@testset "fixture evaluation" begin
    mktempdir() do root
        config = WinConfiguration(; julia="current", root, time_limit=300, jobs=1)

        hello = package_from_path(joinpath(FIXTURES, "HelloPkg"))
        report = evaluate(config, [hello]; jobs=1)
        @test length(report.results) == 1
        @test report.results[1].status == :test
        @test report.results[1].version == v"0.1.0"
        @test isfile(report.summary_path)
        @test isfile(joinpath(report.run_dir, "run.json"))
        @test isfile(joinpath(report.run_dir, "plan.json"))
        result = report.results[1]
        @test result.log_path !== missing
        @test isfile(joinpath(report.run_dir, "logs", result.log_path))

        # Resuming a completed run must not execute the package again.
        resumed = evaluate(config, [hello]; jobs=1, resume_dir=report.run_dir)
        @test resumed.run_dir == report.run_dir
        @test resumed.results[1].status == :test

        fail = package_from_path(joinpath(FIXTURES, "FailPkg"))
        report = evaluate(config, [fail]; jobs=1, retry=2)
        @test report.results[1].status == :fail
        @test report.results[1].reason == :test_failures
        @test report.results[1].retries == 0

        no_tests = package_from_path(joinpath(FIXTURES, "NoTestsPkg"))
        report = evaluate(config, [no_tests]; jobs=1)
        @test report.results[1].status == :load
    end
end

@testset "plan and environment isolation" begin
    mktempdir() do root
        config = WinConfiguration(; julia="current", root, jobs=1)
        julia = PkgEvalWin.resolve_julia(config)
        pkg = package_from_path(joinpath(FIXTURES, "HelloPkg"))
        plan_path = joinpath(root, "plan.json")
        plan = PkgEvalWin.plan_packages(config, [pkg]; plan_path, resolve=false)
        @test !isempty(plan.fingerprint)
        @test plan.registry_commit === nothing
        @test isfile(plan_path)

        jobdir = joinpath(root, "job")
        mkpath(jobdir)
        withenv("JULIA_PROJECT" => "C:\\global-project",
                "JULIA_LOAD_PATH" => "@",
                "JULIA_DEPOT_PATH" => "C:\\global-depot") do
            env = PkgEvalWin.job_env(config, jobdir, julia)
            @test startswith(env["JULIA_DEPOT_PATH"], joinpath(jobdir, "depot"))
            @test !occursin("global-depot", env["JULIA_DEPOT_PATH"])
            @test !haskey(env, "JULIA_PROJECT")
            @test env["HOME"] == joinpath(jobdir, "home")
        end

        fake_global = mktempdir()
        try
            withenv("JULIA_DEPOT_PATH" => fake_global,
                    "JULIA_PROJECT" => joinpath(root, "global-project")) do
                report = evaluate(config, [pkg]; jobs=1)
                @test report.results[1].status == :test
            end
            @test isempty(readdir(fake_global))
        finally
            rm(fake_global; recursive=true, force=true)
        end
    end
end

@testset "slot cache" begin
    mktempdir() do root
        config = WinConfiguration(; julia="current", root, jobs=1, cache_mode=:slot)
        report = evaluate(config, [package_from_path(joinpath(FIXTURES, "HelloPkg"))]; jobs=1)
        @test report.results[1].status == :test
        @test isdir(joinpath(root, "slots", "1", "depot"))
    end
end

@testset "cache maintenance" begin
    mktempdir() do root
        config = WinConfiguration(; root, min_free_gb=0.0)
        depot = joinpath(root, "slots", "1", "depot")
        mkpath(depot)
        write(joinpath(depot, "payload"), "x"^1024)
        info = PkgEvalWin.cache_info(config)
        @test info.slot_count == 1
        @test info.slot_bytes >= 1024
        @test isempty(PkgEvalWin.validate_cache(config))
        @test PkgEvalWin.ensure_cache_space(config)
        PkgEvalWin.clean_slots!(config)
        @test !isdir(joinpath(root, "slots", "1"))
    end
end

include("diff.jl")
include("windows.jl")
