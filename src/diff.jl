struct DiffEntry
    package::String
    baseline::Result
    candidate::Result
    status::Symbol
    note::String
    version_changed::Bool
end

DiffEntry(package, baseline, candidate, status, note) =
    DiffEntry(package, baseline, candidate, status, note, !isequal(baseline.version, candidate.version))

struct DiffReport
    baseline::RunReport
    candidate::RunReport
    entries::Vector{DiffEntry}
    dir::String
    markdown_path::String
    json_path::String
    baseline_cache_hit::Bool
    baseline_cache_key::Union{Nothing,String}
end


function diff_status(baseline::Result, candidate::Result)
    (baseline.infra || candidate.infra) && return :infra
    b = is_success(baseline)
    c = is_success(candidate)
    if b && c
        return :unchanged
    elseif b && !c
        return candidate.status == :skip ? :new_skip : :regression
    elseif !b && c
        return :fixed
    else
        return :still_failing
    end
end

function _result_note(baseline::Result, candidate::Result)
    b = baseline.version === missing ? "-" : string(baseline.version)
    c = candidate.version === missing ? "-" : string(candidate.version)
    return b == c ? "version $b" : "version $b -> $c"
end

function compare_reports(baseline::RunReport, candidate::RunReport)
    by_name = Dict{String,Result}()
    for result in candidate.results
        by_name[result.package] = result
    end
    entries = DiffEntry[]
    for result in baseline.results
        cand = get(by_name, result.package, nothing)
        if cand === nothing
            push!(entries, DiffEntry(result.package, result,
                Result(; configuration=candidate.config.name, package=result.package,
                       status=:error, reason=:missing_result, infra=true,
                       log="candidate produced no result for this package\n"),
                :infra, "missing candidate result"))
        else
            push!(entries, DiffEntry(result.package, result, cand,
                                      diff_status(result, cand),
                                      _result_note(result, cand)))
        end
    end
    return entries
end

function _diff_link(diff_dir::AbstractString, report::RunReport, result::Result)
    result.log_path === missing && return "-"
    path = joinpath(report.run_dir, "logs", String(result.log_path))
    isfile(path) || return "-"
    rel = try
        relpath(path, diff_dir)
    catch
        path
    end
    return "[log](" * replace(rel, '\\' => '/') * ")"
end

function diff_counts(entries::Vector{DiffEntry})
    counts = Dict{Symbol,Int}()
    for entry in entries
        counts[entry.status] = get(counts, entry.status, 0) + 1
    end
    return counts
end

function write_diff_markdown(report::DiffReport)
    counts = diff_counts(report.entries)
    open(report.markdown_path, "w") do io
        println(io, "# PkgEvalWin diff")
        println(io)
        println(io, "- Baseline: Julia `", report.baseline.julia.version, "` (`",
                report.baseline.julia.spec, "`, commit `", report.baseline.julia.commit, "`)")
        println(io, "- Candidate: Julia `", report.candidate.julia.version, "` (`",
                report.candidate.julia.spec, "`, commit `", report.candidate.julia.commit, "`)")
        println(io, "- Baseline fingerprint: `", report.baseline.fingerprint, "`")
        println(io, "- Candidate fingerprint: `", report.candidate.fingerprint, "`")
        identity = host_identity(report.baseline.config) == host_identity(report.candidate.config)
        println(io, "- Same host identity: `", identity, "`")
        println(io, "- Baseline cache: `", report.baseline_cache_hit ? "hit" : "miss", "`",
                report.baseline_cache_key === nothing ? "" :
                " (`" * report.baseline_cache_key * "`)")
        println(io)
        println(io, "**", length(report.entries), " packages:** ",
                join(["$(status)=$(counts[status])" for status in
                      (:regression, :new_skip, :fixed, :still_failing, :unchanged,
                       :version_changed, :infra) if haskey(counts, status)], ", "))
        println(io)

        regressions = filter(e -> e.status in (:regression, :new_skip), report.entries)
        println(io, "## Regressions")
        println(io)
        if isempty(regressions)
            println(io, "None.")
        else
            println(io, "| Package | Baseline | Candidate | Note | Logs |")
            println(io, "|---|---|---|---|---|")
            for entry in regressions
                println(io, "| ", entry.package, " | ", result_label(entry.baseline),
                        " | ", result_label(entry.candidate), " | ", entry.note, " | ",
                        _diff_link(report.dir, report.baseline, entry.baseline), " / ",
                        _diff_link(report.dir, report.candidate, entry.candidate), " |")
            end
            println(io)
            println(io, "### Regression details")
            for entry in regressions
                println(io)
                println(io, "#### ", entry.package, " — ", entry.status)
                println(io)
                println(io, "- baseline: `", result_label(entry.baseline), "`")
                println(io, "- candidate: `", result_label(entry.candidate), "`")
                println(io, "- ", entry.note)
                if !isempty(strip(entry.baseline.log))
                    println(io)
                    println(io, "Baseline log tail:")
                    println(io, "```text")
                    print(io, log_tail(entry.baseline.log; lines=30))
                    println(io, "```")
                end
                if !isempty(strip(entry.candidate.log))
                    println(io)
                    println(io, "Candidate log tail:")
                    println(io, "```text")
                    print(io, log_tail(entry.candidate.log; lines=30))
                    println(io, "```")
                end
            end
        end

        fixed = filter(e -> e.status == :fixed, report.entries)
        println(io)
        println(io, "## Fixed")
        println(io)
        isempty(fixed) ? println(io, "None.") :
            [println(io, "- ", e.package, " (", e.note, ")") for e in fixed]

        changed = filter(e -> !isequal(e.baseline.version, e.candidate.version), report.entries)
        println(io)
        println(io, "## Version changes")
        println(io)
        isempty(changed) ? println(io, "None.") :
            [println(io, "- ", e.package, ": ", e.note) for e in changed]

        infra = filter(e -> e.status == :infra, report.entries)
        println(io)
        println(io, "## Infrastructure errors")
        println(io)
        isempty(infra) ? println(io, "None.") :
            [println(io, "- ", e.package, ": ", e.note) for e in infra]
    end
    return report.markdown_path
end

function write_diff_json(report::DiffReport)
    counts = diff_counts(report.entries)
    data = Dict{String,Any}(
        "schema" => "pkgeval-win-diff/2",
        "baseline" => Dict{String,Any}(
            "run_dir" => report.baseline.run_dir,
            "julia" => string(report.baseline.julia.version),
            "spec" => report.baseline.julia.spec,
            "commit" => report.baseline.julia.commit,
            "fingerprint" => report.baseline.fingerprint,
            "cache_hit" => report.baseline_cache_hit,
            "cache_key" => report.baseline_cache_key),
        "candidate" => Dict{String,Any}(
            "run_dir" => report.candidate.run_dir,
            "julia" => string(report.candidate.julia.version),
            "spec" => report.candidate.julia.spec,
            "commit" => report.candidate.julia.commit,
            "fingerprint" => report.candidate.fingerprint),
        "counts" => Dict(string(k) => v for (k, v) in counts),
        "entries" => [Dict{String,Any}(
            "package" => entry.package,
            "status" => string(entry.status),
            "note" => entry.note,
            "version_changed" => entry.version_changed,
            "baseline" => result_dict(entry.baseline),
            "candidate" => result_dict(entry.candidate)) for entry in report.entries],
    )
    write_json(report.json_path, data)
    return report.json_path
end

function diff_exitcode(report::DiffReport)
    any(e -> e.status == :infra, report.entries) && return 2
    any(e -> e.status in (:regression, :new_skip), report.entries) && return 1
    return 0
end

function print_diff_summary(report::DiffReport; io::IO=stdout)
    counts = diff_counts(report.entries)
    println(io, "Baseline: ", report.baseline.julia.version, " (", report.baseline.julia.spec, ")")
    println(io, "Candidate: ", report.candidate.julia.version, " (", report.candidate.julia.spec, ")")
    println(io, "Baseline cache: ", report.baseline_cache_hit ? "hit" : "miss")
    println(io)
    for status in (:regression, :new_skip, :fixed, :still_failing, :unchanged, :version_changed, :infra)
        haskey(counts, status) || continue
        println(io, rpad(string(status), 16), counts[status])
    end
    println(io)
    regressions = filter(e -> e.status in (:regression, :new_skip), report.entries)
    if isempty(regressions)
        println(io, "No regressions.")
    else
        println(io, "Regressions:")
        for entry in regressions
            println(io, "  ", rpad(entry.package, 24), result_label(entry.baseline),
                    " -> ", result_label(entry.candidate), "  (", entry.note, ")")
        end
    end
    println(io, "Diff: ", report.markdown_path)
    println(io, "JSON: ", report.json_path)
    return nothing
end

"""
    diff(baseline, candidate, packages; jobs, retry, dir=nothing) -> DiffReport

Run `packages` under both configurations, pinning the candidate to the exact
versions resolved for the baseline.  The return value contains the two runs and
a per-package comparison; `diff_exitcode(report)` is 1 for regressions and 2
for infrastructure errors.
"""
function _diff(baseline::WinConfiguration, candidate::WinConfiguration,
              packages::Vector{Package};
              jobs::Integer=effective_jobs(baseline), retry::Integer=0,
              dir::Union{Nothing,String}=nothing,
              baseline_run::Union{Nothing,String}=nothing,
              refresh_baseline::Bool=false,
              use_baseline_cache::Bool=true, classifier=default_classifier,
              inactivity_check=default_inactivity_check)
    isempty(packages) && throw(ArgumentError("no packages requested"))
    host_identity(baseline) == host_identity(candidate) ||
        @warn "baseline and candidate host identity differ" baseline=host_identity(baseline) candidate=host_identity(candidate)

    if baseline.cache_mode != :fresh || candidate.cache_mode != :fresh
        @warn "diff uses fresh job depots so baseline/candidate caches cannot mask a regression"
    end
    baseline_config = WinConfiguration(baseline; cache_mode=:fresh)
    candidate_config = WinConfiguration(candidate; cache_mode=:fresh)
    baseline_cache_hit = false
    baseline_cache_key_value = nothing
    baseline_report = if baseline_run !== nothing
        load_run_report(baseline_run, baseline_config)
    elseif use_baseline_cache
        report, hit, key = baseline_cached_report(baseline_config, packages;
                                                  jobs, retry, refresh=refresh_baseline, classifier, inactivity_check)
        baseline_cache_hit = hit
        baseline_cache_key_value = key
        report
    else
        evaluate(baseline_config, packages; jobs, retry, classifier, inactivity_check)
    end
    # Pin the candidate to the exact versions the baseline resolved.
    candidate_report = evaluate(candidate_config, baseline_report.packages; jobs, retry,
                                resolve_versions=false, classifier, inactivity_check)
    entries = compare_reports(baseline_report, candidate_report)

    diff_dir = dir === nothing ?
        joinpath(abspath(baseline.root), "diffs", new_run_id()) : abspath(dir)
    mkpath(diff_dir)
    report = DiffReport(baseline_report, candidate_report, entries, diff_dir,
                        joinpath(diff_dir, "diff.md"), joinpath(diff_dir, "diff.json"),
                        baseline_cache_hit, baseline_cache_key_value)
    write_diff_markdown(report)
    write_diff_json(report)
    return report
end

function diff(baseline::WinConfiguration, candidate::WinConfiguration, packages::Vector{Package}; kwargs...)
    # Stable acquisition order also supports callers using different roots.
    configs = sort([baseline, candidate]; by=c -> abspath(c.root))
    with_root_lock(configs[1]) do
        with_root_lock(configs[2]) do
            _diff(baseline, candidate, packages; kwargs...)
        end
    end
end
