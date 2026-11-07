import FileWatching

# No age-based lock stealing: a live PID keeps its lock indefinitely.
function acquire_pidlock(path::String; wait::Bool=true)
    mkpath(dirname(path))
    announced = false
    while true
        handle = FileWatching.Pidfile.trymkpidlock(path; stale_age=0)
        handle === false || return handle
        if isfile(path)
            before = stat(path)
            pid, host, age = FileWatching.Pidfile.parse_pidfile(path)
            # Allow an in-flight creator to finish writing its PID.
            if age > 1 && pid != 0 && !FileWatching.Pidfile.isvalidpid(host, pid)
                after = stat(path)
                if before.inode == after.inode && before.mtime == after.mtime
                    rm(path; force=true)
                    continue
                end
            end
        end
        wait || throw(ArgumentError("lock is held: $path"))
        if !announced
            println(stderr, "Waiting for lock: ", path)
            announced = true
        end
        sleep(0.2)
    end
end

function with_root_lock(f, config::WinConfiguration; wait::Bool=true)
    validate_config(config)
    root = abspath(config.root)
    mkpath(root)
    root = realpath(root)
    key = (:pkgevalwin_root_lock, root)
    tls = task_local_storage()
    get(tls, key, nothing) === current_task() && return f()
    handle = acquire_pidlock(joinpath(root, "locks", "root.pid"); wait)
    tls[key] = current_task()
    try
        return f()
    finally
        delete!(tls, key)
        close(handle)
    end
end
