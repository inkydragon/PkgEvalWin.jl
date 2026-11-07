using PkgEvalWin, Test, JSON3
const PW=PkgEvalWin
@testset "cache and resource contracts" begin
    cfg=WinConfiguration(root=mktempdir())
    pkg=package_from_path(joinpath(@__DIR__, "fixtures", "NoTestsPkg"))
    key(c; kwargs...) = PW.baseline_cache_key(c, [pkg]; kwargs...)
    @test key(cfg; jobs=1) != key(cfg; jobs=2)
    @test key(WinConfiguration(cfg; julia_args=["a,b"])) != key(WinConfiguration(cfg; julia_args=["a", "b"]))
    @test key(WinConfiguration(cfg; env=["X=a,Y=b"])) != key(WinConfiguration(cfg; env=["X=a", "Y=b"]))
    @test PW.main(["run", "--retry", string(typemax(Int))]) == 3
    @test_throws ArgumentError evaluate(cfg, [pkg]; retry=typemax(Int))
    mktempdir() do root
        cfg=WinConfiguration(;root,jobs=1,goal=:load)
        report=evaluate(cfg, [pkg]; jobs=2, resolve_versions=false)
        @test PW.is_success(only(report.results))
        @test report.config.jobs == 2
        path=only(readdir(joinpath(report.run_dir,"invocations");join=true))
        data=JSON3.read(read(path,String))
        @test data["jobs"] == 2 && data["retry_budget"] == 0
    end
end
@testset "UTF-8 byte budgets" begin
    for text in ("头尾", "a头b", "💖💖"), limit in 0:10
        prefix=PW.utf8_prefix(text,limit)
        suffix=PW.utf8_suffix(text,limit)
        @test isvalid(prefix) && sizeof(prefix) <= limit && startswith(text,prefix)
        @test isvalid(suffix) && sizeof(suffix) <= limit && endswith(text,suffix)
        @test sizeof(PW.log_tail(text;max_bytes=limit)) <= limit
    end
end
