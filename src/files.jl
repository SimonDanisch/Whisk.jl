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
    bundle_files(output; project = Base.active_project(), images = PackageImage[]) -> output

Write the tar archive `output` with the files an untrimmed module expects in its file
system, at the paths it looks for them:

* the sources of Julia's standard libraries (without their tests and documentation),
  so that `using` finds the ones that are part of the image and can load the others;
* the project and manifest of `project` as the module's default environment, so that
  `using` finds the packages the module was built with;
* for each of the package `images` linked into the module, what Julia's loader checks
  before it uses one: the cache file, a placeholder for its library, and the source
  files the package was compiled from.

The host unpacks it into the module's file system before starting Julia:
`files.unpack(bytes)` with a `FileSystem` of `js/whisk.mjs`.
"""
function bundle_files(output::AbstractString; project::Union{Nothing,AbstractString} = Base.active_project(),
                      images::Vector{PackageImage} = PackageImage[])
    version = "v$(VERSION.major).$(VERSION.minor)"
    mktempdir() do root
        stdlib = joinpath(root, VIRTUAL_JULIA, "share", "julia", "stdlib", version)
        copy_tree(Sys.STDLIB, stdlib) do path
            # tests and documentation of the individual libraries
            isdir(path) && basename(path) in ("test", "docs") && dirname(dirname(path)) == Sys.STDLIB
        end
        if project !== nothing && isfile(project)
            # the home directory of the module is `/`, its first depot `/.julia`
            environment = mkpath(joinpath(root, ".julia", "environments", version))
            cp(project, joinpath(environment, "Project.toml"))
            manifest = Base.project_file_manifest_path(project)
            manifest === nothing || cp(manifest, joinpath(environment, "Manifest.toml"))
        end
        for image in images
            build_depot = dirname(dirname(dirname(dirname(image.cachefile))))    # <depot>/compiled/<version>/<Package>
            cache = joinpath(root, virtual_path(image.cachefile, build_depot))
            mkpath(dirname(cache))
            write(cache, cache_file_for_module(image.cachefile))
            write(first(splitext(cache)) * "." * Libc.Libdl.dlext, LIBRARY_PLACEHOLDER)
            _, (includes, _, _), _ = Base.parse_cache_header(image.cachefile)
            for include in includes
                ispath(include.filename) && stage(root, include.filename, build_depot)
            end
            # the package's own project file, next to its `src`
            if !isempty(includes)
                package_project = joinpath(dirname(dirname(first(includes).filename)), "Project.toml")
                isfile(package_project) && stage(root, package_project, build_depot)
            end
        end
        Tar.create(root, output)
    end
    return output
end
