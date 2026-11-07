struct PlanEntry
    package::Package
    resolved::Bool
end

struct Plan
    schema::String
    julia::JuliaInstall
    registry::String
    packages::Vector{PlanEntry}
    path::String
end

function plan_entry_dict(entry::PlanEntry)
    dict = package_dict(entry.package)
    dict["resolved"] = entry.resolved
    return dict
end

function plan_dict(plan::Plan)
    return Dict{String,Any}(
        "schema" => plan.schema,
        "julia" => Dict{String,Any}(
            "spec" => plan.julia.spec,
            "version" => string(plan.julia.version),
            "commit" => plan.julia.commit,
            "path" => plan.julia.path,
            "arch" => plan.julia.arch,
        ),
        "registry" => plan.registry,
        "packages" => plan_entry_dict.(plan.packages),
    )
end

"""
    plan_packages(config, packages; plan_path) -> Plan

Record the requested package specs and the resolved Julia.  M1 does not
install packages during planning, so a package without an explicit version is
marked `resolved=false`; the actual version is recorded after the run.  Exact
registry resolution is an M3 task.
"""
function plan_packages(config::WinConfiguration, packages::Vector{Package};
                       plan_path::AbstractString)
    validate_config(config)
    isempty(packages) && throw(ArgumentError("no packages requested"))
    julia = resolve_julia(config)
    entries = PlanEntry[]
    for pkg in packages
        resolved = pkg.version !== nothing || pkg.path !== nothing
        push!(entries, PlanEntry(pkg, resolved))
    end
    plan = Plan("pkgeval-win-plan/1", julia, config.registry, entries, abspath(plan_path))
    write_json(plan.path, plan_dict(plan))
    return plan
end

function print_plan(io::IO, plan::Plan)
    println(io, "Julia: ", plan.julia.version, " (", plan.julia.spec, ", ", plan.julia.arch, ")")
    println(io, "Registry: ", plan.registry)
    println(io, "Packages (", length(plan.packages), "):")
    for entry in plan.packages
        pkg = entry.package
        version = pkg.version === nothing ? (pkg.path === nothing ? "latest" : "path") : string(pkg.version)
        resolved = entry.resolved ? "" : " (resolved at run)"
        println(io, "  - ", pkg.name, " ", version, resolved)
    end
    println(io, "Plan: ", plan.path)
    return nothing
end
