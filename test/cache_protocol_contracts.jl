using PkgEvalWin, Test, JSON3
const PW=PkgEvalWin
@testset "old cached formats are preserved" begin
    mktempdir() do root
        cfg=WinConfiguration(;root)
        packages=[Package(name="P")]
        complete=joinpath(root,"complete.json")
        function check_preserved(path)
            before=read(path)
            @test_throws ArgumentError PW.cached_baseline_report(root,cfg,packages,"key")
            @test read(path)==before
        end
        PW.write_json(complete,Dict("schema"=>"pkgeval-win-baseline/1","key"=>"key"))
        check_preserved(complete)
        write(complete,"invalid-json")
        check_preserved(complete)
        PW.write_json(complete,Dict("schema"=>"pkgeval-win-baseline/2","key"=>"key"))
        PW.write_json(joinpath(root,"plan.json"),Dict("schema"=>"pkgeval-win-plan/2","packages"=>[Dict("name"=>"P")]))
        runfile=joinpath(root,"run.json")
        PW.write_json(runfile,Dict("schema"=>"pkgeval-win-run/1"))
        check_preserved(runfile)
        PW.write_json(runfile,Dict("schema"=>"pkgeval-win-run/2","results"=>[Dict("schema"=>"pkgeval-win-result/1")]))
        check_preserved(runfile)
    end
end
