using PkgEvalWin, Test, TOML
const PW=PkgEvalWin
@testset "resolver protocol and durable evidence" begin
    mktempdir() do dir
        config=WinConfiguration(;root=dir)
        julia=PW.resolve_julia(config)
        input=joinpath(dir,"input.toml")
        output=joinpath(dir,"output.toml")
        for schema in ("pkgeval-win-resolve/2", "pkgeval-win-resolve/999", "")
            open(input,"w") do io
                TOML.print(io,Dict("schema"=>schema,"packages"=>String[]))
            end
            result=PW.run_captured(`$(julia.path) --startup-file=no $(PW.resolver_script()) $input $output`;
                log_path=joinpath(dir,"resolver.log"),timeout=60)
            if schema == "pkgeval-win-resolve/2"
                @test result.exitcode == 0
                @test TOML.parsefile(output)["schema"] == schema
            else
                @test result.exitcode != 0
                @test occursin("unsupported resolver protocol", result.log)
            end
        end
        invalid_job = PW.run_captured(`$(julia.path) --startup-file=no $(PW.runner_script()) $input`;
            log_path=joinpath(dir,"job-protocol.log"),timeout=60)
        @test invalid_job.exitcode != 0 && occursin("unsupported job protocol", invalid_job.log)
        invalid_plan=joinpath(dir,"invalid-plan.json")
        write(invalid_plan,"{\"schema\":\"pkgeval-win-plan/999\",\"packages\":[]}")
        @test_throws ArgumentError PW.packages_from_plan(invalid_plan)
        @test_throws ArgumentError PW.result_from_dict(Dict("schema"=>"pkgeval-win-result/999"),dir)
        # Supply a minimal local registry: resolution must require no network.
        registry=joinpath(dir,"cache","depot","registries","General")
        mkpath(registry)
        write(joinpath(registry,"Registry.toml"), "name = \"General\"\nuuid = \"23338594-aafe-5451-b93e-139f81909106\"\nrepo = \"https://invalid.invalid\"\n[packages]\n")
        plan=plan_packages(config,[Package(name="NoSuchPackage")]; plan_path=joinpath(dir,"plan.json"),resolve=true)
        @test only(plan.packages).error !== nothing
        evidence=only(readdir(joinpath(dir,"cache","resolutions");join=true))
        @test isfile(joinpath(evidence,"input.toml")) && isfile(joinpath(evidence,"output.toml")) && isfile(joinpath(evidence,"resolve.log"))
        @test TOML.parsefile(joinpath(evidence,"output.toml"))["schema"] == "pkgeval-win-resolve/2"
    end
end
