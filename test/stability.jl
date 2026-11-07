using JSON3
const PW = PkgEvalWin

@testset "stability policies and validation" begin
    logs = joinpath(FIXTURES, "logs")
    @test PW.classify(; exitcode=UInt32(1), log=read(joinpath(logs, "IntervalArithmetic.txt"), String))[2] == :network
    status, reason, tags = PW.classify(; exitcode=UInt32(1), log=read(joinpath(logs, "JuliaInterpreter.txt"), String))
    @test status == :fail && reason == :test_failures && :precompile in tags
    @test PW.classify(; exitcode=UInt32(139), installed=false, log="")[1] == :crash
    @test PW.classify(; exitcode=UInt32(1), log="ReadOnlyMemoryError")[2] == :unknown
    for cfg in (WinConfiguration(time_limit=Inf), WinConfiguration(inactivity_limit=NaN),
                WinConfiguration(min_free_gb=Inf), WinConfiguration(registry="other"),
                WinConfiguration(env=["=bad"]), WinConfiguration(env=["BAD\0=x"]))
        @test_throws ArgumentError validate_config(cfg)
    end
    for args in (["run", "--jobs", "oops"], ["run", "--retry", "-1"],
                 ["run", "--jobs", "1", "--jobs", "2"], ["cache", "--time-limit", "1s"],
                 ["run", "--retry-failed"], ["run", "--root", ""],
                 ["diff", "--refresh-baseline", "--no-baseline-cache"],
                 ["run", "--memory", "999999999999999999999999TiB"])
        @test PW.main(args) == 3
    end
    opts, flags = PW.parse_cli(["--min-free-gb", "3", "--log-limit", "2MiB", "--process-limit", "7", "--inactivity-limit", "9s"])
    cfg = PW.config_from_opts(opts, flags)
    @test cfg.min_free_gb == 3 && cfg.log_limit == 2^21 && cfg.process_limit == 7 && cfg.inactivity_limit == 9
    @test_throws ArgumentError PW.result_from_dict(Dict("schema" => "pkgeval-win-result/1"), ".")
    mktempdir() do dir
        path = joinpath(dir, "unicode.log")
        write(path, "头"^1000 * "尾"^1000)
        log = PW.bounded_log(path, 256)
        @test isvalid(log) && sizeof(log) <= 256
        @test occursin("头", log) && occursin("尾", log)
    end
end

@testset "cumulative activity" begin
    base = ActivitySample(0., 0., 0, missing)
    state = PW.ActivityState(ActivitySample(0., missing, 0, missing), ActivitySample[])
    for i in 1:100
        # Each 0.02 CPU increment is below the old per-sample 0.1 threshold.
        sample = ActivitySample(i * 0.5, i * 0.02, 0, missing)
        @test !PW.check_activity!(state, sample, default_inactivity_check, :testing, "x", 4.)
    end
    state = PW.ActivityState(base, ActivitySample[])
    for i in 1:100
        @test !PW.check_activity!(state, ActivitySample(Float64(i), missing, i, missing), default_inactivity_check, :testing, "x", 4.)
    end
    @test default_inactivity_check(InactivityContext(ActivitySample(5., missing, 0, missing), [], base, :testing, "x", 4.))
    @test_throws ErrorException PW.check_activity!(state, base, c -> error("broken"), :testing, "x", 4.)
    @test_throws ErrorException PW.check_activity!(state, base, c -> nothing, :testing, "x", 4.)
end

@testset "local supervisor policy and hard limits" begin
    mktempdir() do dir
        log = joinpath(dir, "log")
        cmd = `$(Base.julia_cmd()) --startup-file=no -e 'sleep(60)'`
        r = PW.run_captured(cmd; log_path=log, timeout=0.5, inactivity_check=c -> false)
        @test r.timed_out
        @test ismissing(r.io_bytes)
        @test_throws ErrorException PW.run_captured(cmd; log_path=log, inactivity_check=c -> error("policy"))
    end
end

@testset "attempts, recovery and strategy injection" begin
    mktempdir() do root
        cfg = WinConfiguration(; root, goal=:load, min_free_gb=0.)
        pkg = package_from_path(joinpath(FIXTURES, "NoTestsPkg"))
        contexts = ClassificationContext[]
        classifier = c -> begin
            push!(contexts, c)
            c.attempt == 1 ? Classification(:fail, :network, [:transient], true) : default_classifier(c)
        end
        report = evaluate(cfg, [pkg]; retry=1, classifier, resolve_versions=false)
        saved_opts, saved_flags = PW.parse_cli(["--resume", report.run_dir, "--jobs", "2"])
        saved = PW.resume_config_from_opts(saved_opts, saved_flags)
        @test saved.goal == :load && saved.root == root && saved.jobs == 2
        r = only(report.results)
        @test PW.is_success(r) && r.retries == 1
        @test length(contexts) == 2
        @test all(c -> isabspath(c.log_path) && isdir(c.evidence_path), contexts)
        @test isfile(joinpath(report.run_dir, "attempts", pkg.name, "000001", "result.json"))
        @test isfile(joinpath(report.run_dir, r.evidence_path, "Manifest.toml"))
        @test !PW.cacheable_run(report)
        # Summary loss cannot erase committed attempts.
        rm(joinpath(report.run_dir, "run.json"))
        @test PW.is_success(only(PW.load_run_report(report.run_dir, cfg).results))
        @test PW.main(["collect", "--run", report.run_dir]) == 0
        resumed = evaluate(cfg, [pkg]; resume_dir=report.run_dir, classifier, resolve_versions=false)
        @test only(resumed.results).retries == 1 && length(contexts) == 2
        @test_throws ArgumentError evaluate(WinConfiguration(cfg; time_limit=4.), [pkg]; resume_dir=report.run_dir)
        # Simulate an incomplete attempt with its durable start and live phase evidence.
        previous_start = JSON3.read(read(joinpath(report.run_dir, "attempts", pkg.name, "000002", "started.json"), String), Dict{String,Any})
        previous_start["attempt"] = 3
        dest = joinpath(report.run_dir, "attempts", pkg.name, "000003")
        PW.write_json(joinpath(dest, "started.json"), previous_start)
        recovered = evaluate(cfg, [pkg]; resume_dir=report.run_dir, resolve_versions=false)
        @test only(recovered.results).retries == 3
        interrupted = JSON3.read(read(joinpath(dest, "result.json"), String))
        @test interrupted["reason"] == "interrupted"
        failpkg = package_from_path(joinpath(FIXTURES, "FailPkg"))
        invalid_success = evaluate(WinConfiguration(cfg; goal=:test), [failpkg]; classifier=c -> Classification(:test, missing, [], false), resolve_versions=false)
        @test only(invalid_success.results).reason == :policy
        # Policy failures retain evidence and never consume the retry budget.
        for classifier in (c -> error("classifier broke"), c -> nothing,
                           c -> Classification(:bogus, missing, [], false))
            report = evaluate(cfg, [pkg]; retry=2, classifier, resolve_versions=false)
            r = only(report.results)
            @test r.reason == :policy && !r.retryable && r.retries == 0
            @test isfile(joinpath(report.run_dir, r.evidence_path, "policy-error.json"))
        end
        report = evaluate(cfg, [pkg]; retry=1, classifier=c -> Classification(:fail, :network, [], true), resolve_versions=false)
        @test only(report.results).retries == 1
        manual = evaluate(cfg, [pkg]; resume_dir=report.run_dir, retry_failed=true, resolve_versions=false)
        @test PW.is_success(only(manual.results)) && only(manual.results).retries == 2
        report = evaluate(cfg, [pkg]; inactivity_check=c -> error("broken"), retry=1, resolve_versions=false)
        @test only(report.results).reason == :policy && only(report.results).retries == 0
    end
end

@testset "cache key order and diff outcome" begin
    cfg = WinConfiguration(root=mktempdir())
    pkg = package_from_path(joinpath(FIXTURES, "NoTestsPkg"))
    key(c; kwargs...) = PW.baseline_cache_key(c, [pkg]; kwargs...)
    @test key(WinConfiguration(cfg; julia_args=["a", "b"])) != key(WinConfiguration(cfg; julia_args=["b", "a"]))
    @test key(cfg) != key(WinConfiguration(cfg; log_limit=123))
    @test key(cfg) != key(cfg; retry=1)
    a = Result(configuration="a", package="P", status=:test, version=v"1")
    b = Result(configuration="b", package="P", status=:fail, version=v"2")
    @test PW.diff_status(a, b) == :regression
    @test PW.DiffEntry("P", a, b, :regression, "version changed").version_changed
end

@testset "cross-process root locking" begin
    mktempdir() do root
        project = dirname(@__DIR__)
        worker = joinpath(@__DIR__, "lock_worker.jl")
        command(dir, mode) = `$(Base.julia_cmd()) --startup-file=no --project=$project $worker $dir $mode`
        log = open(joinpath(root, "workers.log"), "w")
        holders = Base.Process[]
        try
            holder = run(pipeline(command(root, "hold"); stdout=log, stderr=log); wait=false)
            push!(holders, holder)
            @test timedwait(() -> isfile(joinpath(root, "held")), 45.) == :ok
            waiter = run(pipeline(command(root, "enter"); stdout=log, stderr=log); wait=false)
            push!(holders, waiter)
            cleaner = run(pipeline(command(root, "clean"); stdout=log, stderr=log); wait=false)
            push!(holders, cleaner)
            wait(cleaner)
            @test success(cleaner)
            @test !isfile(joinpath(root, "entered"))
            # Another root can enter while this root is held.
            other = joinpath(root, "other")
            run(pipeline(command(other, "enter"); stdout=log, stderr=log))
            @test isfile(joinpath(other, "entered"))
            kill(holder)
            wait(holder)
            @test timedwait(() -> !process_running(waiter), 30.) == :ok
            wait(waiter)
            @test success(waiter) && isfile(joinpath(root, "entered"))
            # Same-run recovery is rejected promptly.
            cfg = WinConfiguration(; root)
            handle = PW.acquire_pidlock(joinpath(root, "run", "locks", "run.pid"))
            try
                @test_throws ArgumentError evaluate(cfg, [package_from_path(joinpath(FIXTURES, "NoTestsPkg"))]; resume_dir=joinpath(root, "run"))
            finally
                close(handle)
            end
        finally
            for proc in holders
                process_running(proc) && kill(proc)
            end
            close(log)
        end
    end
end

@testset "host termination and package-level recovery" begin
    mktempdir() do root
        run_dir = joinpath(root, "recovery")
        marker = joinpath(root, "paused")
        project = dirname(@__DIR__)
        worker = joinpath(@__DIR__, "recovery_worker.jl")
        log = open(joinpath(root, "host.log"), "w")
        proc = run(pipeline(`$(Base.julia_cmd()) --startup-file=no --project=$project $worker $root $run_dir $marker`; stdout=log, stderr=log); wait=false)
        try
            ready = timedwait(() -> isfile(marker) || !process_running(proc), 120.)
            @test ready == :ok && isfile(marker)
            childpid = parse(UInt32, read(marker, String))
            kill(proc, Sys.iswindows() ? Base.SIGTERM : Base.SIGKILL)
            wait(proc)
            cfg = WinConfiguration(; root, jobs=1, env=["PKGEVAL_PAUSE_MARKER=" * marker])
            packages = [package_from_path(joinpath(FIXTURES, name)) for name in ("NoTestsPkg", "SlowPkg")]
            report = evaluate(cfg, packages; resume_dir=run_dir, resolve_versions=false)
            @test all(PW.is_success, report.results)
            @test report.results[1].retries == 0
            @test report.results[2].retries == 1
            @test timedwait(() -> !PW.FileWatching.Pidfile.isvalidpid("", childpid), 10.) == :ok
        finally
            process_running(proc) && kill(proc)
            close(log)
        end
    end
end

@testset "baseline evidence and publication failures" begin
    mktempdir() do root
        project = dirname(@__DIR__)
        worker = joinpath(@__DIR__, "cache_worker.jl")
        run(`$(Base.julia_cmd()) --startup-file=no --project=$project $worker $root`)
        @test true # worker assertions also fail the process on any mismatch
    end
end
