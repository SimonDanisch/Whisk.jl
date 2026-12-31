"""
    build(userfile, outdir; exports = String[], warmup = "", trim = :unsafe, fallback = false, optlevel = 3,
          debuginfo = false, jobs = Threads.nthreads(), packages = String[], files = String[],
          compiler = false, lookup = nothing, max_memory = nothing, project = Base.active_project(),
          target = WasmTarget(), runtime = Runtime()) -> wasm

Compile the Julia program in `userfile` to `outdir/<name>.wasm`. The JavaScript that
loads the module is written next to it (`outdir/whisk.mjs`, see [`loader`](@ref)).

`userfile` marks its entry points with `Base.@ccallable`; list in `exports` the ones
the host should be able to call.

`warmup` is Julia code that exercises the program, typically calls of the entry points
with representative arguments. For a trimmed image, every method it reaches by dynamic
dispatch is compiled into the module as well (see [`observe_dispatch`](@ref)); without
it the module holds only what the compiler can prove reachable. For an untrimmed image
(`trim = :no`), everything Julia compiles while running it is compiled into the module
(see [`observe_compilation`](@ref)); whatever else runs there is interpreted.
See [`emit_image`](@ref) for `trim` and `project`, and [`link`](@ref) for `debuginfo`, `lookup` and `max_memory`.

A trimmed module has code only for the argument types the compiler and the warm-up found:
a call with others fails. With `fallback`, every method the module uses is also compiled
for arguments of any type, and such a call runs that slower version instead. The module
gets about three times as large.

At most `jobs` modules of the image are compiled at the same time. A code shard of an
untrimmed image (`trim = :no`) takes about 1.5 GB while it is compiled.

With `trim = :no` the module can load and run code it was not built with. It then
expects a file system with Julia's standard library in it, and `build` also writes
`outdir/<name>.tar` to fill it from (see [`bundle_files`](@ref)).

With `compiler` as well, the module contains Julia's code generator and LLVM, and
compiles what it was not built with when it is first called, as Julia does natively,
where otherwise it interprets it. That adds to the size of the module, see [`link`](@ref).

`packages` names packages of the project to compile into such a module as package
images: each is compiled on its own, by Julia's precompilation, and loaded by `using`
in the module (see [`precompile_packages`](@ref)). The program in `userfile` is the
base image they are compiled against, so it cannot use them itself. Code that does
goes into a package, or is run from source in the module.

`files` are further files and directories of the host for the module's file system
(`trim = :no`): caches and data that packages keep in the depot, or
`host => "/path/in/module"` pairs for the program's own files, see [`bundle_files`](@ref).
"""
function build(userfile::AbstractString, outdir::AbstractString;
               exports::AbstractVector{<:AbstractString} = String[], warmup::AbstractString = "",
               trim::Symbol = :unsafe, fallback::Bool = false, optlevel::Integer = 3, debuginfo::Bool = false,
               jobs::Integer = Threads.nthreads(), packages::AbstractVector{<:AbstractString} = String[],
               files::AbstractVector = String[], compiler::Bool = false, lookup::Union{Nothing,Regex} = nothing,
               max_memory::Union{Nothing,Integer} = nothing,
               project::Union{Nothing,AbstractString} = Base.active_project(),
               target::WasmTarget = WasmTarget(), runtime::Runtime = Runtime())
    isempty(packages) || trim === :no ||
        throw(ArgumentError("package images need an image that is not trimmed: pass `trim = :no` with `packages`"))
    compiler && trim !== :no &&
        throw(ArgumentError("a compiler needs an image that is not trimmed: pass `trim = :no` with `compiler`"))
    # other processes work in this directory too, each with its own idea of a relative path
    outdir = abspath(outdir)
    objdir = mkpath(joinpath(outdir, "obj"))
    objects = base_image(userfile, outdir, objdir, runtime, target;
                         warmup, trim, fallback, optlevel, jobs, project, native = !isempty(packages))
    images = PackageImage[]
    if !isempty(packages)
        sysimage = joinpath(outdir, "sysimage." * Libc.Libdl.dlext)
        # the system image the cache files were made with stays as it is while the
        # base image has not changed
        mtime(sysimage) >= mtime(native_objects(outdir)) || link_sysimage(native_objects(outdir), sysimage)
        images = precompile_packages(packages, sysimage, outdir; project, jobs = min(jobs, 4))
        for image in images
            append!(objects, retarget(image, objdir, runtime, target; optlevel, jobs))
        end
    end
    wasm = joinpath(outdir, first(splitext(basename(userfile))) * ".wasm")
    trim === :no && bundle_files(first(splitext(wasm)) * ".tar"; project, images, files,
                                 build_depot = build_depot(outdir))
    # what loads the module, next to it
    write(joinpath(outdir, "whisk.mjs"), read(loader()))
    # an untrimmed image keeps the source of its methods, so what is not compiled can be interpreted
    return link(objects, wasm, runtime; exports, debuginfo, interpreter = trim === :no, compiler, lookup, images, max_memory)
end

"""
    kernel() -> path

The program of a module that evaluates Julia source text: `whisk_eval`, which takes
text and returns what a REPL would print, as text. A module built from it with
`trim = :no` is Julia in full, and its own program comes as `packages`:

    Whisk.build(Whisk.kernel(), builddir; exports = ["whisk_eval", "malloc", "free"], trim = :no,
                packages = ["MyProgram"])

The host then starts the program with a line of Julia (`using MyProgram; MyProgram.run()`).
"""
kernel() = joinpath(@__DIR__, "programs", "kernel.jl")

"""
    builddir(project = Base.active_project()) -> directory

Where the builds of the pages of `project` keep what they reuse, unless they are told
another place: a directory of the first depot, one per project and Julia release (an
image is made for one release). Builds with the same base image (`Whisk.kernel()`)
share the package images there, which are most of the work of a build.
"""
builddir(project::AbstractString = Base.active_project()) =
    joinpath(first(DEPOT_PATH), "whisk", "pages", "v$(VERSION.major).$(VERSION.minor)", string(hash(project); base = 62))

"""
    loader() -> path

The JavaScript module that loads and hosts a Whisk module in a browser, a worker or
node (`instantiate`, `JuliaWorker`, `FileSystem`, `parts`). It is one file without
dependencies, and `build` puts a copy next to the module it writes.
"""
loader() = joinpath(pkgdir(Whisk), "js", "whisk.mjs")

"""
Everything the image of `userfile` is made from, as one string: the program with the
files it includes (as the last build in `outdir` listed them), the warm-up, the Julia
version, the scripts that run in the compiling process, and whether the libraries
their initializer handling asks about are part of the runtime (buildscript/platform.jl),
and the options of the image.
"""
function image_inputs(userfile::AbstractString, outdir::AbstractString, runtime::Runtime;
                      warmup::AbstractString, trim::Symbol, fallback::Bool)
    scripts = (read(joinpath(@__DIR__, "buildscript", name), String)
               for name in ("buildscript.jl", "roots.jl", "platform.jl", "bitcode.jl", "compiled.jl", "observe.jl", "output.jl", "limits.jl", "skipped.jl", "foreign.jl", "unseen.jl", "generic.jl"))
    libraries = join((haskey(runtime.symbols, symbol) for symbol in ("__gmpz_init", "mpfr_init2")), ' ')
    listing = image_sources(outdir)
    sources = isfile(listing) ? readlines(listing) : String[]
    # a source file that is gone is a change as well
    contents = (isfile(path) ? read(path, String) : nothing for path in sources)
    return string(hash((read(userfile, String), sources, contents..., warmup, trim, fallback, VERSION, libraries, scripts...)))
end

"""
Emit the image of the program `userfile` and compile it to wasm objects in `objdir`;
returns their paths.

With `native` (a base image for package images) the image is also written as native
code, and both steps are skipped while what they depend on has not changed since the
last build in `outdir`. That matters beyond the time it takes: every new base image
makes all package images compiled against the previous one stale. The image depends on
the program and the build scripts; the objects also on the runtime's symbols, which
decide how `ccall`s are bound.
"""
function base_image(userfile::AbstractString, outdir::AbstractString, objdir::AbstractString, runtime::Runtime,
                    target::WasmTarget; warmup::AbstractString, trim::Symbol, fallback::Bool, optlevel::Integer,
                    jobs::Integer, project::Union{Nothing,AbstractString}, native::Bool)
    archive = joinpath(outdir, "image.bc.a")
    image_stamp = joinpath(outdir, "image-built-from")
    if !(native && isfile(image_stamp) && isfile(archive) && isfile(native_objects(outdir)) &&
         read(image_stamp, String) == image_inputs(userfile, outdir, runtime; warmup, trim, fallback))
        rm(image_stamp; force = true)
        fill_package_caches(project)
        roots = isempty(warmup) ? "" :
                trim === :no ? observe_compilation(userfile, outdir, warmup; project) :
                observe_dispatch(userfile, outdir, warmup; trim, project)
        emit_image(userfile, outdir, runtime; trim, roots, fallback, project, native)
        # the build has just listed the files the program includes
        native && write(image_stamp, image_inputs(userfile, outdir, runtime; warmup, trim, fallback))
    end

    objects_source = string(mtime(archive), '\0', optlevel, '\0', compilation_inputs(runtime))
    objects_stamp = joinpath(outdir, "objects-built-from")
    listing = joinpath(outdir, "base-image-objects")
    if native && isfile(objects_stamp) && read(objects_stamp, String) == objects_source && isfile(listing)
        objects = readlines(listing)
        all(isfile, objects) && return objects
    end
    rm(objects_stamp; force = true)
    members = read_archive(archive)
    bindings = CcallBindings(last.(members), runtime)
    # the modules of an image are independent until they are linked
    objects = String[side_by_side(members; jobs) do (member, bitcode)
        object = joinpath(objdir, replace(member, r"\.bc$" => "", '#' => '_') * ".o")
        write(object, retarget(bitcode, bindings, runtime, target; optlevel))
        object
    end...]
    close(bindings.notes)
    report_ccall_notes(bindings)
    if native
        write(listing, join(objects, '\n'))
        write(objects_stamp, objects_source)
    end
    return objects
end

"Tell about the `ccall`s of an image whose declaration is wrong in a way that was papered over."
function report_ccall_notes(bindings::CcallBindings)
    notes = unique!(sort!(collect(bindings.notes)))
    isempty(notes) || @warn "Some ccalls do not match their C function: missing arguments and results are zero." notes
    return nothing
end
