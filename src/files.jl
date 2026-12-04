# The files a module finds in its file system.
#
# A module that only runs what was compiled into it reads no files. One built from an
# untrimmed image behaves like a Julia installation: `using Dates` looks the package up
# in the environment, finds its source below the standard library directory, and loads
# it. The host gives the module an in-memory file system (`FileSystem` in js/whisk.mjs);
# this file writes the archive it is filled from.

"""
Where the module's Julia is "installed" in its file system: the runtime reports its
executable as `/julia/bin/julia` (`uv_exepath` in substrate/src/whisk_uv.c), and Julia
derives the standard library directory and its depots from that.
"""
const VIRTUAL_JULIA = "julia"

"Copy the directory `source` to `target`, leaving out what `skip(path)` selects."
function copy_tree(skip, source::AbstractString, target::AbstractString)
    mkpath(target)
    for name in readdir(source)
        path = joinpath(source, name)
        skip(path) && continue
        if isdir(path)
            copy_tree(skip, path, joinpath(target, name))
        else
            cp(path, joinpath(target, name))
        end
    end
    return target
end

"""
What stands in for a package image's shared library in the module's file system. The
code and data of the image are linked into the module; Julia's loader only needs a file
to be there.
"""
const LIBRARY_PLACEHOLDER = "This package image is linked into the WebAssembly module.\n"

"""
    virtual_path(path, build_depot) -> String

Where the host file `path` is in a module's file system, relative to its root. A file
in one of the host's depots (`build_depot`, where the build keeps its cache files, is
one of them) is in the corresponding depot of the module, because Julia's cache files
name such files relative to "the depot". Any other file (a package under development)
keeps its absolute path.
"""
function virtual_path(path::AbstractString, build_depot::AbstractString)
    # The host's depots in the order the packages were precompiled with
    # (`build_depots`), each with the module's depot of the same kind. The module's
    # are what Base.init_depot_path gives with `/` as home directory and `/julia/bin`
    # as Sys.BINDIR.
    installation = abspath(Sys.BINDIR, "..")
    for depot in build_depots(build_depot)
        startswith(path, depot * Base.Filesystem.path_separator) || continue
        virtual = startswith(depot, installation) ? joinpath(VIRTUAL_JULIA, relpath(depot, installation)) : ".julia"
        return joinpath(virtual, relpath(path, depot))
    end
    return lstrip(path, '/')
end

"""
The host path of an entry of `files` ([`bundle_files`](@ref)), and its place in the
module's file system relative to the root: the one it names (`host => "/in/module"`),
or the one the host path maps to ([`virtual_path`](@ref)).
"""
host_path(path::AbstractString) = path
host_path(entry::Pair) = first(entry)
module_path(path::AbstractString, build_depot::AbstractString) = virtual_path(path, build_depot)
module_path(entry::Pair, ::AbstractString) = lstrip(last(entry), '/')

"""
The cache file `cachefile` of a package image as the module's file system holds it.

A cache file ends with two checksums: of the package image's library, and of the cache
file itself. The module has a placeholder for the library, so the first is replaced by
the placeholder's and the second is computed again.
"""
function cache_file_for_module(cachefile::AbstractString)
    bytes = read(cachefile)
    library_checksum = Base._crc32c(codeunits(LIBRARY_PLACEHOLDER))
    bytes[end-7:end-4] = reinterpret(UInt8, [htol(library_checksum)])
    bytes[end-3:end] = reinterpret(UInt8, [htol(Base._crc32c(@view bytes[1:end-4]))])
    return bytes
end

"""
    bundle_linked_images(output, base_archive, images; depot = ".julia")

Add the caches for statically linked wasm-written package images to the archive used
to compile them. Their original object archives are replaced by library placeholders.
`depot` names the directory in the module's file system where it loads the caches.
"""
function bundle_linked_images(output::AbstractString, base_archive::AbstractString,
                              images::AbstractVector{WasmPackageImage}; depot::AbstractString = ".julia")
    mktempdir() do root
        Tar.extract(base_archive, root)
        for image in images
            entry, _ = Base.cache_file_entry(image.id)
            directory = mkpath(joinpath(root, lstrip(depot, '/'), entry))
            write(joinpath(directory, basename(image.cachefile)), cache_file_for_module(image.cachefile))
            write(joinpath(directory, basename(library(image))), LIBRARY_PLACEHOLDER)
        end
        fresh = output * ".new"
        Tar.create(root, fresh)
        isfile(output) && same_content(output, fresh) ? rm(fresh) : mv(fresh, output; force = true)
    end
    return output
end

"Copy the file `path` of the host to its place below `root` (see [`virtual_path`](@ref))."
function stage(root::AbstractString, path::AbstractString, build_depot::AbstractString)
    target = joinpath(root, virtual_path(path, build_depot))
    mkpath(dirname(target))
    if isdir(path)
        # a directory a package depends on: Julia compares the names of its entries
        mkpath(target)
        foreach(name -> ispath(joinpath(target, name)) || touch(joinpath(target, name)), readdir(path))
    elseif !isfile(target)
        cp(path, target)
    end
    return target
end

"""
    project_preferences(project) -> Dict

The preferences that the project file `project` gives its packages, as Julia reads
them: those of its `[preferences]` table, and over them those of the
`JuliaLocalPreferences.toml` or `LocalPreferences.toml` next to it.
"""
function project_preferences(project::AbstractString)
    preferences = Dict{String,Any}(get(TOML.parsefile(project), "preferences", Dict{String,Any}()))
    for name in ("JuliaLocalPreferences.toml", "LocalPreferences.toml")
        file = joinpath(dirname(project), name)
        isfile(file) || continue
        return merge_preferences(preferences, TOML.parsefile(file))
    end
    return preferences
end

"""
    merge_preferences(base, over) -> Dict

The preferences `over` laid over `base` the way Julia does it: a value of `over` wins,
tables are merged key by key, and the keys a table of `over` lists under `__clear__`
are taken out of what is below it.
"""
function merge_preferences(base::AbstractDict, over::AbstractDict)
    merged = Dict{String,Any}(base)
    foreach(key -> delete!(merged, key), get(over, "__clear__", String[]))
    for (key, value) in over
        key == "__clear__" && continue
        below = get(merged, key, nothing)
        merged[key] = value isa AbstractDict && below isa AbstractDict ? merge_preferences(below, value) : value
    end
    return merged
end

"""
    stage_environment(directory, project, images, build_depot)

Write the module's environment into `directory`: the project and the manifest of
`project`, reduced to what the module can load. That is the packages with an image in
the module, and the standard libraries, whose sources are in the archive. Whatever else
the project names is not in the module, and has no business in a file that is
published with it.

A package under development gets the path its sources have in the module (see
[`virtual_path`](@ref)): the one they have on the host, unless that is in a depot, as
it is for the packages of `~/.julia/dev`. Weak dependencies are written with their
UUIDs: a manifest may list them by name only while it has an entry for each, and the
reduced one does not.

The preferences the project gives these packages go with them
([`project_preferences`](@ref)). A package image is compiled for the preferences of
its package and is only loaded where they are the same: a module without them takes
the image for one of another setup and loads the package from its source, with
everything that depends on it.
"""
function stage_environment(directory::AbstractString, project::AbstractString, images::Vector{PackageImage},
                           build_depot::AbstractString)
    manifest_file = Base.project_file_manifest_path(project)
    manifest_file === nothing && return cp(project, joinpath(directory, "Project.toml"))
    manifest = TOML.parsefile(manifest_file)
    haskey(manifest, "deps") && get(manifest, "manifest_format", "") >= "2" ||
        error("the manifest $manifest_file has an old format; `Pkg.resolve()` writes the current one")
    present = Set(string(image.id.uuid) for image in images)
    # in a manifest, a standard library has neither a source tree nor a path
    loadable(entry) = entry["uuid"] in present || !(haskey(entry, "git-tree-sha1") || haskey(entry, "path"))
    # a name stands for a package only while one entry has it
    uuids = Dict(name => only(entries)["uuid"] for (name, entries) in manifest["deps"] if length(entries) == 1)
    function for_module(entry)
        changes = Dict{String,Any}()
        haskey(entry, "path") &&
            (changes["path"] = "/" * virtual_path(abspath(dirname(manifest_file), entry["path"]), build_depot))
        weak = get(entry, "weakdeps", nothing)
        weak isa AbstractVector && (changes["weakdeps"] = Dict{String,Any}(name => uuids[name] for name in weak))
        return merge(entry, changes)
    end
    packages = Dict{String,Any}()
    for (name, entries) in manifest["deps"]
        kept = [for_module(entry) for entry in entries if loadable(entry)]
        isempty(kept) || (packages[name] = kept)
    end
    kept_uuids = Set(entry["uuid"] for entries in values(packages) for entry in entries)
    dependencies = filter(((name, uuid),) -> uuid in kept_uuids, get(TOML.parsefile(project), "deps", Dict{String,Any}()))
    open(io -> TOML.print(io, Dict("deps" => dependencies); sorted = true), joinpath(directory, "Project.toml"), "w")
    preferences = filter(((name, _),) -> haskey(dependencies, name), project_preferences(project))
    isempty(preferences) ||
        open(io -> TOML.print(io, preferences; sorted = true), joinpath(directory, "LocalPreferences.toml"), "w")
    reduced = Dict{String,Any}("manifest_format" => manifest["manifest_format"], "deps" => packages)
    haskey(manifest, "julia_version") && (reduced["julia_version"] = manifest["julia_version"])
    open(io -> TOML.print(io, reduced; sorted = true), joinpath(directory, "Manifest.toml"), "w")
    return directory
end

"""
    stage_artifacts(root, package, jll, build_depot)

Put the artifacts of the package in the directory `package` below `root`: those its
`Artifacts.toml` names and the host has installed.

A package finds its artifact when it is used and fails if the directory is missing.
For a data artifact (fonts, images) the files are copied. The artifact of a JLL
package (`jll`) holds native libraries for the host, which are of no use to a module
(the library is linked in, or absent), so only its libraries are there, as
placeholders ([`stage_libraries`](@ref)). Other artifacts can hold such libraries
too, next to their data (a package that ships a compiled library without a JLL):
their files are copied except for the host's machine code ([`is_native_code`](@ref)),
and their libraries are placeholders as well.
"""
function stage_artifacts(root::AbstractString, package::AbstractString, jll::Bool, build_depot::AbstractString)
    toml = joinpath(package, "Artifacts.toml")
    isfile(toml) || return nothing
    for (_, entries) in Base.parsed_toml(toml)
        # one entry, or one per platform
        for entry in (entries isa AbstractVector ? entries : [entries])
            hash = get(entry, "git-tree-sha1", nothing)
            hash isa String || continue
            for depot in DEPOT_PATH
                directory = joinpath(depot, "artifacts", hash)
                isdir(directory) || continue
                target = joinpath(root, virtual_path(directory, build_depot))
                jll || copy_tree(is_native_code, directory, target)
                stage_libraries(directory, target)
                break
            end
        end
    end
    return nothing
end

"""
Whether the file at `path` is machine code of a host: a library or a program in the
format of Linux (ELF), macOS (Mach-O) or Windows (PE), which a module can neither load
nor run.
"""
function is_native_code(path::AbstractString)
    isfile(path) || return false
    magic = open(io -> read(io, 4), path)
    length(magic) == 4 || return false
    return magic == b"\x7fELF" || magic[1:2] == b"MZ" ||
           reinterpret(UInt32, magic)[1] in (0xfeedface, 0xfeedfacf, 0xcefaedfe, 0xcffaedfe, 0xcafebabe, 0xbebafeca)
end

"What stands for a native library in the module's file system."
const NATIVE_LIBRARY_PLACEHOLDER = "What the WebAssembly module has of this library is linked into it.\n"

"Whether `name` is the file name of a shared library of the host, with or without a version."
is_library_name(name::AbstractString, dlext = Libc.Libdl.dlext) = occursin(Regex("\\.$dlext(\\..*)?\$"), name)

"""
    stage_libraries(source, target)

Make the directory `target` with a placeholder for every shared library of the
directory `source`, at the same place. Opening any library in a module gives the
module itself (the runtime's `dlopen`), but a package may first ask whether the file
is there, or for its real path, as LLVM.jl does for its library.
"""
function stage_libraries(source::AbstractString, target::AbstractString; dlext = Libc.Libdl.dlext)
    mkpath(target)
    for (directory, _, names) in walkdir(source), name in names
        is_library_name(name, dlext) || continue
        placeholder = joinpath(target, relpath(directory, source), name)
        mkpath(dirname(placeholder))
        write(placeholder, NATIVE_LIBRARY_PLACEHOLDER)
    end
    return target
end

"""
The path at which a module with a compiler says its LLVM is (`Base.libllvm_path()`,
Julia's patch for `jl_get_libllvm`): a placeholder like those of [`stage_libraries`](@ref).
"""
const LLVM_LIBRARY = joinpath(VIRTUAL_JULIA, "lib", "julia", "libLLVM.so")

"""
    bundle_files(output; project = Base.active_project(), images = PackageImage[], files = String[],
                 build_depot = "") -> output

Write the tar archive `output` with the files an untrimmed module expects in its file
system, at the paths it looks for them:

* the sources of Julia's standard libraries (without their tests and documentation),
  so that `using` finds the ones that are part of the image and can load the others;
* a placeholder for LLVM's library ([`LLVM_LIBRARY`](@ref));
* the project and manifest of `project` as the module's default environment, reduced
  to the packages that are in the module ([`stage_environment`](@ref)), so that
  `using` finds the packages the module was built with;
* for each of the package `images` linked into the module, what Julia's loader checks
  before it uses one: the cache file, a placeholder for its library, and the source
  files the package was compiled from; and the package's artifacts
  ([`stage_artifacts`](@ref));
* `files`: further files and directories of the host. A path goes where the module
  would look for that host path ([`virtual_path`](@ref)): caches and data a package
  keeps in the depot. A pair `host => "/path/in/module"` goes where it says: the
  program's own data and sources.

`build_depot` is the depot the package images were precompiled into
([`precompile_packages`](@ref)).

The host unpacks it into the module's file system before starting Julia:
`files.unpack(bytes)` with a `FileSystem` of `js/whisk.mjs`.
"""
function bundle_files(output::AbstractString; project::Union{Nothing,AbstractString} = Base.active_project(),
                      images::Vector{PackageImage} = PackageImage[], files::AbstractVector = String[],
                      build_depot::AbstractString = "")
    version = "v$(VERSION.major).$(VERSION.minor)"
    mktempdir() do root
        stdlib = joinpath(root, VIRTUAL_JULIA, "share", "julia", "stdlib", version)
        copy_tree(Sys.STDLIB, stdlib) do path
            # tests and documentation of the individual libraries
            isdir(path) && basename(path) in ("test", "docs") && dirname(dirname(path)) == Sys.STDLIB
        end
        mkpath(dirname(joinpath(root, LLVM_LIBRARY)))
        write(joinpath(root, LLVM_LIBRARY), NATIVE_LIBRARY_PLACEHOLDER)
        if project !== nothing && isfile(project)
            # the home directory of the module is `/`, its first depot `/.julia`
            stage_environment(mkpath(joinpath(root, ".julia", "environments", version)), project, images, build_depot)
        end
        for entry in files
            source = host_path(entry)
            target = joinpath(root, module_path(entry, build_depot))
            isdir(source) ? copy_tree(Returns(false), source, target) : (mkpath(dirname(target)); cp(source, target; force = true))
        end
        for image in images
            cache = joinpath(root, virtual_path(image.cachefile, build_depot))
            mkpath(dirname(cache))
            write(cache, cache_file_for_module(image.cachefile))
            write(first(splitext(cache)) * "." * Libc.Libdl.dlext, LIBRARY_PLACEHOLDER)
            _, (includes, _, _), _ = Base.parse_cache_header(image.cachefile)
            for include in includes
                ispath(include.filename) && stage(root, include.filename, build_depot)
            end
            isempty(includes) && continue
            # the package's own project file, next to its `src`, and its artifacts
            package = dirname(dirname(first(includes).filename))
            isfile(joinpath(package, "Project.toml")) && stage(root, joinpath(package, "Project.toml"), build_depot)
            stage_artifacts(root, package, endswith(image.id.name, "_jll"), build_depot)
        end
        # An archive that holds what it held stays the file it was (Tar writes the same
        # bytes for the same files): what is made from it, a snapshot, then stays as well.
        fresh = output * ".new"
        Tar.create(root, fresh)
        isfile(output) && same_content(output, fresh) ? rm(fresh) : mv(fresh, output; force = true)
    end
    return output
end

"Whether the files `a` and `b` hold the same bytes."
function same_content(a::AbstractString, b::AbstractString)
    filesize(a) == filesize(b) || return false
    ours, theirs = Vector{UInt8}(undef, 2^20), Vector{UInt8}(undef, 2^20)
    return open(a) do first
        open(b) do second
            while !eof(first)
                count = readbytes!(first, ours)
                readbytes!(second, theirs, count)
                view(ours, 1:count) == view(theirs, 1:count) || return false
            end
            return true
        end
    end
end
