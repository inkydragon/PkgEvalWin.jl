"""
    Package(; name, uuid=nothing, version=nothing, url=nothing, rev=nothing, path=nothing)

A package requested by the user.  `path` packages are installed with
`Pkg.develop`; all other packages go through `Pkg.add`.
"""
Base.@kwdef struct Package
    name::String
    uuid::Union{Nothing,UUID} = nothing
    version::Union{Nothing,VersionNumber} = nothing
    url::Union{Nothing,String} = nothing
    rev::Union{Nothing,String} = nothing
    path::Union{Nothing,String} = nothing
end

function Base.show(io::IO, pkg::Package)
    print(io, "Package(", repr(pkg.name))
    pkg.version === nothing || print(io, ", version=", pkg.version)
    pkg.rev === nothing || print(io, ", rev=", repr(pkg.rev))
    pkg.url === nothing || print(io, ", url=", repr(pkg.url))
    pkg.path === nothing || print(io, ", path=", repr(pkg.path))
    pkg.uuid === nothing || print(io, ", uuid=", pkg.uuid)
    print(io, ")")
end

"""
    split_spec_fields(line) -> Vector{String}

Split a package-list line on whitespace, honoring single/double quotes.
Backslashes are literal (important for Windows paths); inline `#` is not
treated as a comment, so URLs with fragments still work.
"""
function split_spec_fields(line::AbstractString)
    fields = String[]
    buf = IOBuffer()
    quote_char = '\0'
    for c in line
        if quote_char == '\0'
            if c == '"' || c == '\''
                quote_char = c
            elseif isspace(c)
                pos = position(buf)
                pos > 0 && push!(fields, String(take!(buf)))
            else
                print(buf, c)
            end
        else
            if c == quote_char
                quote_char = '\0'
            else
                print(buf, c)
            end
        end
    end
    quote_char == '\0' || throw(ArgumentError("unterminated quote in package spec: $line"))
    position(buf) > 0 && push!(fields, String(take!(buf)))
    return fields
end

"""
    parse_package_spec(line) -> Package

Parse one line of a package list:

    Example
    Example@0.5.5
    Example rev=main url=https://github.com/JuliaLang/Example.jl
    MyPkg path="C:\\work\\My Pkg"
"""
function parse_package_spec(line::AbstractString)
    text = strip(line)
    (isempty(text) || startswith(text, "#")) && throw(ArgumentError("empty package spec"))
    fields = split_spec_fields(text)
    isempty(fields) && throw(ArgumentError("empty package spec"))

    head = fields[1]
    name, version = if (at = findfirst('@', head)) === nothing
        head, nothing
    else
        String(head[1:prevind(head, at)]), String(head[nextind(head, at):end])
    end
    isempty(name) && throw(ArgumentError("missing package name in $(repr(line))"))
    ver = version === nothing ? nothing : tryparse(VersionNumber, version)
    version !== nothing && ver === nothing &&
        throw(ArgumentError("invalid version $(repr(version)) in $(repr(line))"))

    uuid = nothing
    url = nothing
    rev = nothing
    path = nothing
    for field in fields[2:end]
        eq = findfirst('=', field)
        eq === nothing && throw(ArgumentError("expected key=value, got $(repr(field))"))
        key = lowercase(String(field[1:prevind(field, eq)]))
        value = String(field[nextind(field, eq):end])
        if key == "uuid"
            uuid = UUID(value)
        elseif key == "url"
            url = value
        elseif key == "rev"
            rev = value
        elseif key == "path"
            path = expanduser(value)
        else
            throw(ArgumentError("unknown package spec key $(repr(key))"))
        end
    end

    return Package(; name, uuid, version=ver, url, rev, path)
end

function packages_from_file(filename::AbstractString)
    isfile(filename) || throw(ArgumentError("package list not found: $filename"))
    packages = Package[]
    for (i, line) in enumerate(eachline(filename))
        text = strip(line)
        (isempty(text) || startswith(text, "#")) && continue
        try
            push!(packages, parse_package_spec(text))
        catch err
            throw(ArgumentError("invalid package list line $i ($filename): $(sprint(showerror, err))"))
        end
    end
    isempty(packages) && throw(ArgumentError("package list is empty: $filename"))
    return packages
end

"""
    package_from_path(path) -> Package

Read `Project.toml` from a local package checkout.  The name is required;
UUID/version are recorded when present.
"""
function package_from_path(path::AbstractString)
    dir = abspath(expanduser(path))
    isdir(dir) || throw(ArgumentError("package path not found: $dir"))
    project = joinpath(dir, "Project.toml")
    isfile(project) || throw(ArgumentError("missing Project.toml in $dir"))
    data = TOML.parsefile(project)
    name = get(data, "name", nothing)
    name === nothing && throw(ArgumentError("Project.toml in $dir has no name"))
    uuid = get(data, "uuid", nothing)
    version = get(data, "version", nothing)
    return Package(;
        name=String(name),
        uuid=uuid === nothing ? nothing : UUID(String(uuid)),
        version=version === nothing ? nothing : VersionNumber(String(version)),
        path=dir,
    )
end

"""
    package_spec(pkg) -> Pkg.Types.PackageSpec

Convert a Package to the spec used by `Pkg.add`.  Path packages are handled
separately by the runner with `Pkg.develop`.
"""
function package_spec(pkg::Package)
    pkg.path === nothing || throw(ArgumentError("path packages must use Pkg.develop"))
    spec = (; name=pkg.name)
    pkg.uuid === nothing || (spec = merge(spec, (; uuid=pkg.uuid)))
    pkg.version === nothing || (spec = merge(spec, (; version=pkg.version)))
    pkg.url === nothing || (spec = merge(spec, (; url=pkg.url)))
    pkg.rev === nothing || (spec = merge(spec, (; rev=pkg.rev)))
    return Pkg.Types.PackageSpec(; spec...)
end
