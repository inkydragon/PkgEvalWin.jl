using PkgEvalWin
const PW = PkgEvalWin
root, mode = ARGS
cfg = WinConfiguration(; root)
if mode == "hold"
    PW.with_root_lock(cfg) do
        write(joinpath(root, "held"), string(getpid()))
        while !isfile(joinpath(root, "release"))
            sleep(0.05)
        end
    end
elseif mode == "enter"
    PW.with_root_lock(cfg) do
        write(joinpath(root, "entered"), "yes")
    end
elseif mode == "clean"
    try
        PW.clean_cache!(cfg)
        exit(1)
    catch err
        occursin("lock is held", sprint(showerror, err)) || rethrow()
    end
end
