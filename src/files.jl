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
    bundle_files(output; project = Base.active_project()) -> output

Write the tar archive `output` with the files an untrimmed module expects in its file
system, at the paths it looks for them:

* the sources of Julia's standard libraries (without their tests and documentation),
  so that `using` finds the ones that are part of the image and can load the others;
* the project and manifest of `project` as the module's default environment, so that
  `using` finds the packages the image was built with.

The host unpacks it into the module's file system before starting Julia:
`files.unpack(bytes)` with a `FileSystem` of `js/whisk.mjs`.
"""
function bundle_files(output::AbstractString; project::Union{Nothing,AbstractString} = Base.active_project())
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
        Tar.create(root, output)
    end
    return output
end
