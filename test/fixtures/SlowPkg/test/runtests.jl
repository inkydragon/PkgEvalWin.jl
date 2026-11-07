marker = get(ENV, "PKGEVAL_PAUSE_MARKER", "")
if !isempty(marker) && !isfile(marker)
    write(marker, string(getpid()))
    sleep(120)
end
