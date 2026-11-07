using Test, PkgEvalWin

@testset "Julia installation selection tolerates broken candidates" begin
    mktempdir() do root
        function candidate(name)
            exe = joinpath(root, "julia-999.0.0-" * name, "bin", PkgEvalWin.julia_exe_name())
            mkpath(dirname(exe))
            write(exe, "")
            exe
        end
        broken = candidate("z-broken")
        valid = candidate("a-valid")
        probe = path -> path == broken ? throw(ArgumentError("broken candidate")) : (; arch=string(Sys.ARCH))
        @test PkgEvalWin._find_juliaup("999.0.0", string(Sys.ARCH); roots=[root], probe) == valid
        @test PkgEvalWin._find_juliaup("999.0.0"; roots=[root], probe) == valid
        rm(valid)
        err = try
            PkgEvalWin._find_juliaup("999.0.0"; roots=[root], probe)
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin(broken, sprint(showerror, err))
        @test occursin("broken candidate", sprint(showerror, err))
        @test_throws InterruptException PkgEvalWin._find_juliaup("999.0.0";
            roots=[root], probe=path -> throw(InterruptException()))
        @test PkgEvalWin._find_juliaup("missing"; roots=[root], probe) === nothing
        # Explicit executables still fail directly, rather than trying alternatives.
        @test_throws ArgumentError PkgEvalWin.resolve_julia(WinConfiguration(julia=broken))
    end
end
