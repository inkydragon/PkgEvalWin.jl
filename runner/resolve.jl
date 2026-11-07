#!/usr/bin/env julia
# Resolve package names to UUID + latest compatible non-yanked version using
# the registry in JULIA_DEPOT_PATH.  No packages are installed here.

using Pkg
using TOML

function registry_info_for(reg, entry)
    if hasmethod(Pkg.Registry.registry_info, Tuple{typeof(reg), typeof(entry)})
        return Pkg.Registry.registry_info(reg, entry)
    else
        return Pkg.Registry.registry_info(entry)
    end
end

function julia_compatible(info, version)
    if isdefined(Pkg.Registry, :query_compat_for_version) &&
       isdefined(Pkg.Registry, :JULIA_UUID)
        spec = Pkg.Registry.query_compat_for_version(info, version, Pkg.Registry.JULIA_UUID)
        spec === nothing && return true
        return VERSION in spec
    end
    return true
end

function main(args)
    length(args) == 2 || error("usage: julia resolve.jl <input.toml> <output.toml>")
    input = TOML.parsefile(args[1])
    get(input, "schema", "") == "pkgeval-win-resolve/2" || error("unsupported resolver protocol")
    names = String.(get(input, "packages", String[]))
    registries = Pkg.Registry.reachable_registries()
    results = Dict{String,Any}()
    for name in names
        best = nothing  # (version, uuid)
        for reg in registries
            for (uuid, entry) in reg.pkgs
                entry.name == name || continue
                info = registry_info_for(reg, entry)
                for (version, version_info) in info.version_info
                    version_info.yanked && continue
                    julia_compatible(info, version) || continue
                    if best === nothing || version > best[1] ||
                       (version == best[1] && uuid < best[2])
                        best = (version, uuid)
                    end
                end
            end
        end
        if best === nothing
            results[name] = Dict("resolved" => false,
                                 "error" => "no compatible non-yanked version found")
        else
            results[name] = Dict("resolved" => true,
                                 "uuid" => string(best[2]),
                                 "version" => string(best[1]))
        end
    end
    temp = args[2] * ".tmp"
    open(temp, "w") do io
        TOML.print(io, Dict("schema" => "pkgeval-win-resolve/2", "results" => results))
    end
    Base.Filesystem.rename(temp, args[2])
end

main(ARGS)
