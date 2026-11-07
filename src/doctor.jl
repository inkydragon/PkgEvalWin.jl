struct Check
    name::String
    ok::Bool
    level::String
    detail::String
end

function check_dict(check::Check)
    return Dict{String,Any}("name" => check.name, "ok" => check.ok,
                            "level" => check.level, "detail" => check.detail)
end

function can_write_dir(dir::AbstractString)
    try
        mkpath(dir)
        probe = joinpath(dir, ".pkgevalwin-write-test-" * randstring(6))
        open(probe, "w") do io
            print(io, "ok")
        end
        rm(probe; force=true)
        return true
    catch
        return false
    end
end

"""
    doctor(config; json=false) -> Vector{Check}

Fast, side-effect-light preflight for a developer machine.  Only checks that
block a run are errors; Docker and admin-only capabilities are intentionally
not required.
"""
function doctor(config::WinConfiguration; json::Bool=false)
    validate_config(config)
    checks = Check[]

    push!(checks, Check("os", true, "info",
        string(Sys.MACHINE, " / ", Sys.KERNEL, " / Windows=", Sys.iswindows())))
    push!(checks, Check("julia_request", true, "info", config.julia))

    julia = try
        resolve_julia(config)
    catch err
        push!(checks, Check("julia", false, "error", sprint(showerror, err)))
        nothing
    end
    if julia !== nothing
        push!(checks, Check("julia", true, "info",
            string(julia.version, " (", julia.arch, ", ", julia.commit, ") at ", julia.path)))
    end

    root = abspath(expanduser(config.root))
    if can_write_dir(root)
        push!(checks, Check("root", true, "info", root))
    else
        push!(checks, Check("root", false, "error", "not writable: $root"))
    end

    root_length = length(root)
    if root_length > 150
        push!(checks, Check("path_length", false, "warn",
            "root is $root_length chars; deep packages may hit MAX_PATH; consider --root C:\\pe"))
    else
        push!(checks, Check("path_length", true, "info", "root is $root_length chars"))
    end

    total = Int64(Sys.total_memory())
    push!(checks, Check("resources", true, "info",
        string(Sys.CPU_THREADS, " CPUs, ", Base.format_bytes(total), " RAM; ",
               "jobs=", effective_jobs(config), ", memory=",
               Base.format_bytes(effective_memory_limit(config)))))

    inherited = sort([key for key in keys(ENV) if startswith(key, "JULIA_") &&
                      key != "JULIA_PKG_SERVER"])
    if isempty(inherited)
        push!(checks, Check("julia_env", true, "info", "no inherited JULIA_* variables"))
    else
        push!(checks, Check("julia_env", false, "warn",
            "will be cleared for jobs: " * join(inherited, ", ")))
    end

    backend_ok = config.backend == :local || (config.backend == :jobobject && Sys.iswindows())
    backend_detail = if config.backend == :local
        "local backend: no OS-level memory/process limits"
    elseif config.backend == :jobobject && Sys.iswindows()
        "Job Object backend: memory/process limits and process-tree termination"
    else
        "unsupported backend $(config.backend)"
    end
    push!(checks, Check("backend", backend_ok, backend_ok ? "info" : "error", backend_detail))

    cache = try
        cache_info(config)
    catch err
        nothing
    end
    if cache !== nothing
        floor = Int64(512) * MIB
        push!(checks, Check("disk_space", cache.free_bytes >= floor,
            cache.free_bytes >= floor ? "info" : "error",
            "hard floor 512 MiB; cleanup threshold $(config.min_free_gb) GiB"))
        push!(checks, Check("cache", true, "info",
            string(cache.slot_count, " slot depots, ", Base.format_bytes(cache.slot_bytes),
                   "; free ", Base.format_bytes(cache.free_bytes))))
    end

    if json
        payload = Dict{String,Any}("ok" => !any(c -> !c.ok && c.level == "error", checks),
                                   "checks" => check_dict.(checks),
                                   "suggestions" => String[])
        println(JSON3.write(payload))
    else
        for check in checks
            marker = check.ok ? "ok  " : (check.level == "error" ? "FAIL" : "warn")
            println(marker, "  ", rpad(check.name, 14), check.detail)
        end
    end
    return checks
end
