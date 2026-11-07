function print_console_summary(report::RunReport; io::IO=stdout)
    results = report.results
    println(io, "Run: ", report.run_dir)
    println(io, "Julia: ", report.julia.version, " (", report.julia.spec, ")")
    println(io)
    header = ("PACKAGE", "VERSION", "STATUS", "REASON", "TIME")
    rows = [(r.package, version_label(r), status_label(r), reason_label(r),
             format_seconds(r.wall_duration)) for r in results]
    widths = [maximum(textwidth, [header[i]; [row[i] for row in rows]]) for i in 1:5]
    println(io, join([rpad(header[i], widths[i]) for i in 1:5], "  "))
    println(io, join([repeat("-", widths[i]) for i in 1:5], "  "))
    for row in rows
        println(io, join([rpad(row[i], widths[i]) for i in 1:5], "  "))
    end
    println(io)
    passed = count(is_success, results)
    failed = count(r -> !is_success(r) && !is_infra(r), results)
    infra = count(is_infra, results)
    println(io, "$(length(results)) packages: $passed passed, $failed failed, $infra infrastructure errors")
    println(io, "Summary: ", report.summary_path)
    return nothing
end

function rerun_command(report::RunReport, pkg::Package)
    parts = String["pkgeval-win", "run", "--julia", report.julia.spec, "--root", report.config.root]
    if pkg.path !== nothing
        push!(parts, "--path", pkg.path)
    else
        spec = pkg.name
        pkg.version === nothing || (spec *= "@" * string(pkg.version))
        push!(parts, "--package", spec)
        pkg.rev === nothing || push!(parts, "--rev", pkg.rev)
        pkg.url === nothing || push!(parts, "--url", pkg.url)
    end
    return join(parts, " ")
end

function write_summary(report::RunReport)
    path = joinpath(report.run_dir, "summary.md")
    passed = count(is_success, report.results)
    failed = count(r -> !is_success(r) && !is_infra(r), report.results)
    infra = count(is_infra, report.results)

    open(path, "w") do io
        println(io, "# PkgEvalWin run ", basename(report.run_dir))
        println(io)
        println(io, "- Julia: `", report.julia.version, "` (`", report.julia.spec, "`, commit `",
                report.julia.commit, "`)")
        println(io, "- Host: `", Sys.MACHINE, "` / `", Sys.KERNEL, "` / ",
                Base.format_bytes(Int64(Sys.total_memory())), " RAM")
        println(io, "- Backend: `", report.config.backend, "`")
        println(io, "- Cache: `", report.config.cache_mode, "`")
        println(io, "- Root: `", report.config.root, "`")
        println(io, "- Host fingerprint: `", report.fingerprint, "`")
        println(io, "- Registry commit: `", something(report.registry_commit, "unknown"), "`")
        println(io, "- Started: ", report.started_at, " · Finished: ", report.finished_at)
        println(io)
        println(io, "## Result")
        println(io)
        println(io, "| Package | Version | Status | Reason | Time | Log | Attempts |")
        println(io, "|---|---|---|---|---|---|---|")
        for result in report.results
            log = result.log_path === missing ? "" : "[log](logs/" * String(result.log_path) * ")"
            println(io, "| ", result.package, " | ", version_label(result), " | ", status_label(result),
                    " | ", reason_label(result), " | ", format_seconds(result.wall_duration), " | ", log, " | ", result.retries + 1, is_success(result) && result.retries > 0 ? " (passed after retry)" : "", " |")
        end
        println(io)
        println(io, "**", length(report.results), " packages: ", passed, " passed, ",
                failed, " failed, ", infra, " infrastructure errors.**")
        println(io)

        if any(r -> !is_success(r), report.results)
            println(io, "## Failure details")
            println(io)
            for (pkg, result) in zip(report.packages, report.results)
                is_success(result) && continue
                println(io, "### ", result.package, " — ", status_label(result),
                        (result.reason === missing ? "" : " / " * string(result.reason)))
                println(io)
                if !isempty(result.tags)
                    println(io, "Tags: ", join(("`" * string(t) * "`" for t in result.tags), ", "))
                    println(io)
                end
                println(io, "Reproduce: `", rerun_command(report, pkg), "`")
                println(io)
                if !isempty(strip(result.log))
                    println(io, "```text")
                    print(io, log_tail(result.log; lines=40))
                    println(io, "```")
                    println(io)
                end
            end
        end

        println(io, "## Environment notes")
        println(io)
        println(io, "- Writable depots: ", report.config.cache_mode == :slot ? "per-worker slots; retries use fresh depots." : "fresh per attempt.")
        println(io, "- The host global Julia depot is excluded; this is process/depot isolation, not a security sandbox.")
        println(io, "- Requested jobs: ", effective_jobs(report.config),
                " concurrent workers.")
        println(io, "- Memory and process limits: ", report.config.backend == :jobobject ? "enforced by Windows Job Objects." : "unavailable on the local backend.")
        println(io, "- Memory accounting is peak Job memory, not RSS; unavailable I/O metrics are missing.")
        println(io, "- Effective memory limit: ", Base.format_bytes(effective_memory_limit(report.config)))
        println(io)
    end
    return path
end

function write_run_json(report::RunReport)
    path = joinpath(report.run_dir, "run.json")
    data = Dict{String,Any}(
        "schema" => "pkgeval-win-run/2",
        "run_id" => basename(report.run_dir),
        "started_at" => string(report.started_at),
        "finished_at" => string(report.finished_at),
        "backend" => string(report.config.backend),
        "cache_mode" => string(report.config.cache_mode),
        "root" => report.config.root,
        "julia" => Dict{String,Any}(
            "spec" => report.julia.spec,
            "version" => string(report.julia.version),
            "commit" => report.julia.commit,
            "arch" => report.julia.arch),
        "host_fingerprint" => report.fingerprint,
        "registry_commit" => report.registry_commit,
        "packages" => package_dict.(report.packages),
        "results" => result_dict.(report.results),
        "counts" => Dict{String,Any}(
            "total" => length(report.results),
            "passed" => count(is_success, report.results),
            "failed" => count(r -> !is_success(r) && !is_infra(r), report.results),
            "infra" => count(is_infra, report.results)),
    )
    write_json(path, data)
    return path
end
