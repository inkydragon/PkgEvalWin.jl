function usage(io::IO=stdout)
    println(io, """
PkgEvalWin — evaluate explicitly requested Julia packages on Windows.

Usage:
  pkgeval-win doctor  [--julia SPEC] [--root DIR] [--json]
  pkgeval-win plan    --julia SPEC (--package NAME[@VER] | --packages-file FILE | --path DIR)
  pkgeval-win run     (--package NAME[@VER] | --packages-file FILE | --path DIR | --plan PLAN)
                      [--julia SPEC] [--root DIR] [--jobs N] [--time-limit 30m]
                      [--memory 8GiB] [--retry N] [--goal test|load] [--keep] [--json]
                      [--cache] [--clean-cache] [--no-resolve]
  pkgeval-win run     --resume RUN_DIR [--retry-failed] [--jobs N]
  pkgeval-win collect --run DIR [--only failed]
  pkgeval-win cache   [--clean] [--all] [--json]
  pkgeval-win diff    --baseline SPEC --candidate SPEC
                      (--package NAME[@VER] | --packages-file FILE | --path DIR)
                      [--jobs N] [--retry N] [--cache]
  pkgeval-win diff    --baseline-run RUN_DIR --candidate SPEC

Options:
  --package NAME[@VERSION]   repeatable; also accepts rev=/url= key=value
  --packages-file FILE       one package spec per line
  --path DIR                 local package checkout (Pkg.develop)
  --julia SPEC               current (default), local path, or juliaup version
  --root DIR                 state directory (default ~/.pkgevalwin)
  --jobs N                   concurrent package workers
  --time-limit 30m           per-package wall clock
  --memory 8GiB              per-package memory budget
  --log-limit 1MiB           per-package log budget
  --process-limit 256        Windows Job active process limit
  --inactivity-limit 300s    inactivity threshold
  --retry N                  additional attempts for transient failures (default 0)
  --resume RUN_DIR           continue an interrupted run; skip completed packages
  --retry-failed             with --resume, also rerun non-passing packages
  --cache                    reuse per-worker slot depots across runs
  --clean-cache              remove the slot depots before running
  --no-resolve               skip registry version resolution
  --min-free-gb N            clean slot depots below this free-space floor (default 2)
  --baseline SPEC            diff: baseline Julia (e.g. 1.12.7)
  --candidate SPEC           diff: candidate Julia (e.g. pr123)
  --baseline-run RUN_DIR     diff: reuse a completed baseline run
  --refresh-baseline         diff: ignore and replace the baseline cache
  --no-baseline-cache        diff: do not read/write the baseline cache
  --goal test|load           default test; load skips Pkg.test
  --json                     machine-readable doctor/plan output
  --keep                     keep job directories for debugging
""")
end

const VALUE_OPTIONS = Set(["julia", "package", "packages-file", "path", "rev", "url",
                           "root", "jobs", "time-limit", "memory", "retry", "goal",
                           "threads", "name", "plan", "resume", "run", "only", "out",
                           "log-limit", "process-limit", "inactivity-limit", "min-free-gb", "baseline", "candidate", "baseline-run"])
const FLAG_OPTIONS = Set(["json", "keep", "help", "skip-known-bad", "retry-failed",
                          "cache", "clean-cache", "no-resolve", "clean", "all",
                          "refresh-baseline", "no-baseline-cache"])

function parse_cli(args::Vector{String})
    opts = Dict{String,Vector{String}}()
    flags = Set{String}()
    i = 1
    while i <= length(args)
        arg = args[i]
        if arg == "-h" || arg == "--help"
            push!(flags, "help")
        elseif startswith(arg, "--")
            key = String(arg[3:end])
            if key in FLAG_OPTIONS
                key in flags && throw(ArgumentError("duplicate --$key"))
                push!(flags, key)
            elseif key in VALUE_OPTIONS
                i == length(args) && throw(ArgumentError("missing value for --$key"))
                i += 1
                key in ("package", "packages-file", "path") || !haskey(opts, key) || throw(ArgumentError("duplicate --$key"))
                isempty(strip(args[i])) && throw(ArgumentError("empty value for --$key"))
                startswith(args[i], "--") && throw(ArgumentError("missing value for --$key"))
                push!(get!(opts, key, String[]), args[i])
            else
                throw(ArgumentError("unknown option --$key"))
            end
        else
            throw(ArgumentError("unexpected argument $(repr(arg))"))
        end
        i += 1
    end
    return opts, flags
end

function opt(opts, key::AbstractString, default=nothing)
    values = get(opts, key, nothing)
    values === nothing && return default
    return last(values)
end

function parse_bytes(text::AbstractString)
    m = match(r"^([0-9]+(?:\.[0-9]+)?)\s*(B|KiB|MiB|GiB|TiB)?$"i, strip(text))
    m === nothing && throw(ArgumentError("invalid byte size $(repr(text)); use e.g. 8GiB"))
    value = parse(Float64, m.captures[1])
    unit = lowercase(something(m.captures[2], "B"))
    factor = unit == "b" ? 1.0 :
             unit == "kib" ? 2.0^10 :
             unit == "mib" ? 2.0^20 :
             unit == "gib" ? 2.0^30 :
             unit == "tib" ? 2.0^40 : 1.0
    isfinite(value * factor) && value * factor < typemax(Int64) || throw(ArgumentError("byte size overflows"))
    return Int64(round(value * factor))
end

function parse_seconds(text::AbstractString)
    m = match(r"^([0-9]+(?:\.[0-9]+)?)\s*(s|m|h)?$"i, strip(text))
    m === nothing && throw(ArgumentError("invalid duration $(repr(text)); use e.g. 30m"))
    value = parse(Float64, m.captures[1])
    unit = lowercase(something(m.captures[2], "s"))
    factor = unit == "s" ? 1.0 : unit == "m" ? 60.0 : unit == "h" ? 3600.0 : 1.0
    isfinite(value * factor) || throw(ArgumentError("duration overflows"))
    return value * factor
end

function config_from_opts(opts, flags; julia_override=nothing, name_override=nothing)
    return WinConfiguration(;
        name=something(name_override, opt(opts, "name", nothing), "run"),
        julia=something(julia_override, opt(opts, "julia", nothing), "current"),
        root=something(opt(opts, "root", nothing), joinpath(homedir(), ".pkgevalwin")),
        jobs=parse_integer(opts, "jobs", 0),
        threads=parse_integer(opts, "threads", 1),
        time_limit=parse_seconds(something(opt(opts, "time-limit", nothing), "30m")),
        memory_limit=opt(opts, "memory", nothing) === nothing ? 0 :
                     parse_bytes(opt(opts, "memory")),
        min_free_gb=parse(Float64, opt(opts, "min-free-gb", "2")),
        log_limit=parse_bytes(opt(opts, "log-limit", "1MiB")),
        process_limit=parse_integer(opts, "process-limit", 256),
        inactivity_limit=parse_seconds(opt(opts, "inactivity-limit", "300s")),
        goal=Symbol(something(opt(opts, "goal", nothing), "test")),
        keep_workdir=("keep" in flags),
        cache_mode=("cache" in flags ? :slot : :fresh),
    )
end

function build_packages(opts)
    packages = Package[]
    if haskey(opts, "packages-file")
        for file in opts["packages-file"]
            append!(packages, packages_from_file(file))
        end
    end
    global_rev = opt(opts, "rev", nothing)
    global_url = opt(opts, "url", nothing)
    for text in get(opts, "package", String[])
        pkg = parse_package_spec(text)
        if global_rev !== nothing && pkg.rev === nothing
            pkg = Package(; name=pkg.name, uuid=pkg.uuid, version=pkg.version,
                          url=pkg.url, rev=global_rev, path=pkg.path)
        end
        if global_url !== nothing && pkg.url === nothing
            pkg = Package(; name=pkg.name, uuid=pkg.uuid, version=pkg.version,
                          url=global_url, rev=pkg.rev, path=pkg.path)
        end
        push!(packages, pkg)
    end
    for text in get(opts, "path", String[])
        push!(packages, package_from_path(text))
    end
    if haskey(opts, "plan")
        append!(packages, packages_from_plan(last(opts["plan"])))
    end
    if haskey(opts, "resume")
        resume_dir = last(opts["resume"])
        append!(packages, packages_from_plan(joinpath(resume_dir, "plan.json")))
    end
    isempty(packages) && throw(ArgumentError("no packages requested; use --package/--packages-file/--path/--plan"))
    seen = Set{String}()
    for pkg in packages
        pkg.name in seen && throw(ArgumentError("duplicate package $(pkg.name) in request"))
        push!(seen, pkg.name)
    end
    return packages
end

function packages_from_plan(path::AbstractString)
    isfile(path) || throw(ArgumentError("plan not found: $path"))
    data = JSON3.read(read(path, String))
    json_value(data, "schema", "") == "pkgeval-win-plan/2" || throw(ArgumentError("unsupported plan protocol; old data preserved"))
    packages = Package[]
    for entry in data["packages"]
        name = String(entry["name"])
        uuid = haskey(entry, "uuid") ? UUID(String(entry["uuid"])) : nothing
        version = haskey(entry, "version") ? VersionNumber(String(entry["version"])) : nothing
        url = haskey(entry, "url") ? String(entry["url"]) : nothing
        rev = haskey(entry, "rev") ? String(entry["rev"]) : nothing
        pkgpath = haskey(entry, "path") ? String(entry["path"]) : nothing
        push!(packages, Package(; name, uuid, version, url, rev, path=pkgpath))
    end
    return packages
end

function latest_run(root::AbstractString)
    runs = joinpath(abspath(root), "runs")
    isdir(runs) || throw(ArgumentError("no runs under $runs"))
    entries = filter(isdir, readdir(runs; join=true))
    isempty(entries) && throw(ArgumentError("no runs under $runs"))
    sort!(entries; by=mtime)
    return last(entries)
end

function cmd_doctor(opts, flags)
    config = validate_config(config_from_opts(opts, flags))
    checks = doctor(config; json=("json" in flags))
    any(check -> !check.ok && check.level == "error", checks) && return 2
    return 0
end

function cmd_plan(opts, flags)
    config = validate_config(config_from_opts(opts, flags))
    packages = build_packages(opts)
    plan_path = joinpath(abspath(config.root), "plans", "plan-" * new_run_id() * ".json")
    mkpath(dirname(plan_path))
    plan = plan_packages(config, packages; plan_path,
                         resolve=!("no-resolve" in flags))
    if "json" in flags
        println(JSON3.write(plan_dict(plan)))
    else
        print_plan(stdout, plan)
    end
    return 0
end

function cmd_run(opts, flags)
    config = validate_config(resume_config_from_opts(opts, flags))
    packages = build_packages(opts)
    if "clean-cache" in flags
        clean_slots!(config)
    end
    retry = parse_integer(opts, "retry", 0)
    resume_dir = opt(opts, "resume", nothing)
    report = evaluate(config, packages; retry,
                      resume_dir, retry_failed=("retry-failed" in flags),
                      resolve_versions=!("no-resolve" in flags))
    if "json" in flags
        print(read(joinpath(report.run_dir, "run.json"), String))
    else
        print_console_summary(report)
    end
    return report_exitcode(report)
end

function cmd_collect(opts, flags)
    config = validate_config(config_from_opts(opts, flags))
    run_dir = opt(opts, "run", nothing)
    run_dir === nothing && (run_dir = latest_run(config.root))
    run_json = joinpath(run_dir, "run.json")
    if isfile(run_json)
        data = JSON3.read(read(run_json, String))
        json_value(data, "schema", "") == "pkgeval-win-run/2" || throw(ArgumentError("unsupported run protocol; old data preserved"))
    else
        report = load_run_report(run_dir, config)
        data = Dict("results" => result_dict.(report.results))
    end
    only_failed = opt(opts, "only", nothing) == "failed"
    for result in data["results"]
        status = String(result["status"])
        only_failed && status in ("test", "load") && continue
        println(result["package"], "  ", uppercase(status),
                haskey(result, "reason") && result["reason"] !== nothing ? "  " * String(result["reason"]) : "")
        log = haskey(result, "log_path") && result["log_path"] !== nothing ?
              joinpath(run_dir, "logs", String(result["log_path"])) : nothing
        if log !== nothing && isfile(log)
            println(log_tail(bounded_log(log); lines=20))
        end
        println()
    end
    return 0
end

function cmd_diff(opts, flags)
    baseline_spec = opt(opts, "baseline", nothing)
    candidate_spec = opt(opts, "candidate", nothing)
    baseline_run = opt(opts, "baseline-run", nothing)
    candidate_spec === nothing && throw(ArgumentError("diff requires --candidate"))
    baseline_spec === nothing && baseline_run === nothing &&
        throw(ArgumentError("diff requires --baseline or --baseline-run"))
    baseline = config_from_opts(opts, flags;
        julia_override=something(baseline_spec, "current"), name_override="baseline")
    candidate = config_from_opts(opts, flags; julia_override=candidate_spec, name_override="candidate")
    packages = baseline_run === nothing ? build_packages(opts) :
               packages_from_plan(joinpath(baseline_run, "plan.json"))
    retry = parse_integer(opts, "retry", 0)
    report = diff(baseline, candidate, packages;
                  jobs=effective_jobs(baseline), retry, baseline_run,
                  refresh_baseline=("refresh-baseline" in flags),
                  use_baseline_cache=!("no-baseline-cache" in flags))
    if "json" in flags
        print(read(report.json_path, String))
    else
        print_diff_summary(report)
    end
    return diff_exitcode(report)
end

function cmd_cache(opts, flags)
    config = validate_config(config_from_opts(opts, flags))
    if "clean" in flags
        clean_cache!(config; all=("all" in flags))
    end
    info = cache_info(config)
    if "json" in flags
        println(JSON3.write(Dict(
            "root" => abspath(config.root),
            "slot_count" => info.slot_count,
            "slot_bytes" => info.slot_bytes,
            "cache_bytes" => info.depots_bytes,
            "free_bytes" => info.free_bytes,
            "min_free_gb" => config.min_free_gb)))
    else
        print_cache_info(stdout, config)
    end
    return 0
end

function main(args::Vector{String}=ARGS)
    isempty(args) && (usage(stderr); return 3)
    command = args[1]
    try
        opts, flags = parse_cli(args[2:end])
        validate_cli(command, opts, flags)
        ("help" in flags) && (usage(); return 0)
        command == "doctor" && return cmd_doctor(opts, flags)
        command == "plan" && return cmd_plan(opts, flags)
        command == "run" && return cmd_run(opts, flags)
        command == "collect" && return cmd_collect(opts, flags)
        command == "cache" && return cmd_cache(opts, flags)
        command == "diff" && return cmd_diff(opts, flags)
        throw(ArgumentError("unknown command $(repr(command))"))
    catch err
        println(stderr, "pkgeval-win: ", sprint(showerror, err))
        return 3
    end
end

function parse_integer(opts, key, default)
    text = opt(opts, key, string(default))
    n = tryparse(Int, text)
    n === nothing && throw(ArgumentError("invalid integer for --$key: $text"))
    n >= 0 || throw(ArgumentError("--$key must be non-negative"))
    key == "retry" && n == typemax(Int) && throw(ArgumentError("--retry is too large"))
    return n
end

function validate_cli(command, opts, flags)
    common = Set(["root", "json", "help"])
    execution = Set(["julia", "name", "jobs", "threads", "time-limit", "memory", "goal", "keep", "cache", "min-free-gb", "log-limit", "process-limit", "inactivity-limit"])
    inputs = Set(["package", "packages-file", "path", "rev", "url", "plan", "no-resolve"])
    allowed = command == "run" ? union(common, execution, inputs, Set(["retry", "resume", "retry-failed", "clean-cache"])) :
        command == "plan" ? union(common, inputs, Set(["julia", "name"])) :
        command == "diff" ? union(common, setdiff(execution, Set(["julia"])), inputs, Set(["retry", "baseline", "candidate", "baseline-run", "refresh-baseline", "no-baseline-cache"])) :
        command == "doctor" ? union(common, setdiff(execution, Set(["keep", "name", "cache"]))) :
        command == "cache" ? union(common, Set(["clean", "all", "min-free-gb"])) :
        command == "collect" ? Set(["root", "help", "run", "only"]) : throw(ArgumentError("unknown command $command"))
    for key in union(Set(keys(opts)), flags)
        key in allowed || throw(ArgumentError("--$key is not applicable to $command"))
    end
    "retry-failed" in flags && !haskey(opts, "resume") && throw(ArgumentError("--retry-failed requires --resume"))
    haskey(opts, "resume") && "no-resolve" in flags && throw(ArgumentError("--no-resolve is not applicable to resume"))
    haskey(opts, "resume") && any(haskey(opts, k) for k in inputs) && throw(ArgumentError("--resume conflicts with package inputs"))
    haskey(opts, "plan") && any(haskey(opts, k) for k in ("package", "packages-file", "path")) && throw(ArgumentError("--plan conflicts with package inputs"))
    haskey(opts, "baseline-run") && any(haskey(opts, key) for key in inputs) && throw(ArgumentError("--baseline-run conflicts with package inputs"))
    any(haskey(opts, key) for key in ("rev", "url")) && !haskey(opts, "package") && throw(ArgumentError("--rev/--url require --package"))
    haskey(opts, "baseline") && haskey(opts, "baseline-run") && throw(ArgumentError("choose --baseline or --baseline-run"))
    "refresh-baseline" in flags && "no-baseline-cache" in flags && throw(ArgumentError("conflicting baseline cache options"))
    "all" in flags && !("clean" in flags) && throw(ArgumentError("--all requires --clean"))
    opt(opts, "only", "failed") == "failed" || throw(ArgumentError("--only supports failed"))
    parse_integer(opts, "retry", 0)
    return nothing
end

function resume_config_from_opts(opts, flags)
    haskey(opts, "resume") || return config_from_opts(opts, flags)
    path = joinpath(opt(opts, "resume"), "execution.json")
    isfile(path) || throw(ArgumentError("unsupported run format: execution.json missing; old data preserved"))
    data = JSON3.read(read(path, String), Dict{String,Any})
    get(data, "schema", "") == "pkgeval-win-execution/2" || throw(ArgumentError("unsupported execution protocol"))
    values = Dict{Symbol,Any}()
    for field in fieldnames(WinConfiguration)
        field in (:name, :jobs, :keep_workdir) && continue
        T = fieldtype(WinConfiguration, field)
        value = data["config"][string(field)]
        values[field] = T == Symbol ? Symbol(value) : T == Vector{String} ? String.(value) : convert(T, value)
    end
    # Non-execution fields are deliberately absent from the identity.
    values[:name] = "run"
    values[:keep_workdir] = false
    values[:jobs] = 0
    saved = WinConfiguration(; values...)
    requested = config_from_opts(opts, flags)
    mapping = Dict("root" => :root, "julia" => :julia, "name" => :name,
        "jobs" => :jobs, "threads" => :threads, "goal" => :goal,
        "time-limit" => :time_limit, "memory" => :memory_limit,
        "min-free-gb" => :min_free_gb, "log-limit" => :log_limit,
        "process-limit" => :process_limit, "inactivity-limit" => :inactivity_limit)
    overrides = Dict{Symbol,Any}()
    for (option, field) in mapping
        haskey(opts, option) && (overrides[field] = getfield(requested, field))
    end
    "cache" in flags && (overrides[:cache_mode] = :slot)
    "keep" in flags && (overrides[:keep_workdir] = true)
    return WinConfiguration(saved; overrides...)
end
