#!/usr/bin/env julia
# PkgEvalWin in-job runner.  It intentionally depends only on stdlib + Pkg so
# it can run in a minimal Julia installation and in a future container.

using Pkg
using TOML

function write_result(dir::AbstractString, name::AbstractString, value)
    open(joinpath(dir, name), "w") do io
        print(io, value)
    end
    return nothing
end

function package_version(name::AbstractString)
    for (_, info) in Pkg.dependencies()
        if info.name == name
            return info.version === nothing ? nothing : string(info.version)
        end
    end
    return nothing
end

function has_tests(name::AbstractString)
    src = Base.find_package(name)
    src === nothing && return false
    runtests = normpath(joinpath(dirname(src), "..", "test", "runtests.jl"))
    return isfile(runtests)
end

function install_package(pkg::AbstractDict)
    if haskey(pkg, "path")
        Pkg.develop(; path=String(pkg["path"]))
        return
    end
    spec = Pkg.Types.PackageSpec(name=String(pkg["name"]))
    haskey(pkg, "uuid") && (spec.uuid = Base.UUID(String(pkg["uuid"])))
    haskey(pkg, "version") && (spec.version = VersionNumber(String(pkg["version"])))
    haskey(pkg, "url") && (spec.url = String(pkg["url"]))
    haskey(pkg, "rev") && (spec.rev = String(pkg["rev"]))
    Pkg.add(spec)
    return
end

function main(args)
    length(args) == 1 || error("usage: julia main.jl <job.toml>")
    job = TOML.parsefile(args[1])
    output_dir = String(job["output_dir"])
    work_dir = String(job["work_dir"])
    mkpath(output_dir)
    mkpath(work_dir)
    pkg = job["package"]
    name = String(pkg["name"])
    goal = Symbol(get(job, "goal", "test"))
    installed = false
    started = time()

    write_result(output_dir, "installed", "false")
    try
        Pkg.activate(; temp=true)
        install_package(pkg)
        installed = true
        write_result(output_dir, "installed", "true")

        version = package_version(name)
        version === nothing || write_result(output_dir, "version", version)

        if goal == :test && !has_tests(name)
            goal = :load
            write_result(output_dir, "goal", "load")
        end
        write_result(output_dir, "goal", string(goal))

        if goal == :load
            Core.eval(Main, Meta.parse("using " * name))
        else
            julia_args = collect(String, get(job, "julia_args", Any[]))
            any(arg -> startswith(arg, "--check-bounds"), julia_args) ||
                pushfirst!(julia_args, "--check-bounds=yes")
            Pkg.test(name; julia_args=Cmd(julia_args))
        end

        write_result(output_dir, "duration", string(time() - started))
        exit(0)
    catch err
        installed || write_result(output_dir, "installed", "false")
        write_result(output_dir, "duration", string(time() - started))
        showerror(stderr, err, catch_backtrace())
        println(stderr)
        exit(1)
    end
end

main(ARGS)
