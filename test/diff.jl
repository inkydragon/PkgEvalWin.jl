@testset "diff mode" begin
    mktempdir() do root
        baseline = WinConfiguration(; name="baseline", julia="current", root, jobs=1)
        candidate = WinConfiguration(; name="candidate", julia="current", root, jobs=1,
                                     env=["PKGEVAL_FAIL=1"])
        pkg = package_from_path(joinpath(FIXTURES, "ConditionalPkg"))
        report = PkgEvalWin.diff(baseline, candidate, [pkg]; jobs=1)
        @test length(report.entries) == 1
        @test report.entries[1].status == :regression
        @test !report.baseline_cache_hit
        @test diff_exitcode(report) == 1
        @test isfile(report.markdown_path)
        @test isfile(report.json_path)

        reused = PkgEvalWin.diff(baseline, candidate, [pkg]; jobs=1,
                                 baseline_run=report.baseline.run_dir)
        @test reused.entries[1].status == :regression

        same = PkgEvalWin.diff(baseline, baseline, [pkg]; jobs=1)
        @test same.entries[1].status == :unchanged
        @test same.baseline_cache_hit
        @test diff_exitcode(same) == 0

        refreshed = PkgEvalWin.diff(baseline, candidate, [pkg]; jobs=1,
                                    refresh_baseline=true)
        @test !refreshed.baseline_cache_hit
        @test refreshed.entries[1].status == :regression
    end
end
