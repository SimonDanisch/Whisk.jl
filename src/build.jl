"""
    build(userfile, outdir; exports = String[], warmup = "", trim = :unsafe, optlevel = 3,
          debuginfo = false, jobs = Threads.nthreads(), packages = String[],
          project = Base.active_project(), target = WasmTarget(), runtime = Runtime()) -> wasm

Compile the Julia program in `userfile` to `outdir/<name>.wasm`.

`userfile` marks its entry points with `Base.@ccallable`; list in `exports` the ones
the host should be able to call.

`warmup` is Julia code that exercises the program, typically calls of the entry points
with representative arguments. For a trimmed image, every method it reaches by dynamic
dispatch is compiled into the module as well (see [`observe_dispatch`](@ref)); without
it the module holds only what the compiler can prove reachable. For an untrimmed image
(`trim = :no`), everything Julia compiles while running it is compiled into the module
(see [`observe_compilation`](@ref)); whatever else runs there is interpreted.
See [`emit_image`](@ref) for `trim` and `project`, and [`link`](@ref) for `debuginfo`.

At most `jobs` modules of the image are compiled at the same time. A code shard of an
untrimmed image (`trim = :no`) takes about 1.5 GB while it is compiled.

With `trim = :no` the module can load and run code it was not built with. It then
expects a file system with Julia's standard library in it, and `build` also writes
`outdir/<name>.tar` to fill it from (see [`bundle_files`](@ref)).

`packages` names packages of the project to compile into such a module as package
images: each is compiled on its own, by Julia's precompilation, and loaded by `using`
in the module (see [`precompile_packages`](@ref)). The program in `userfile` is the
base image they are compiled against, so it cannot use them itself. Code that does
goes into a package, or is run from source in the module.
"""
function build(userfile::AbstractString, outdir::AbstractString;
               exports::AbstractVector{<:AbstractString} = String[], warmup::AbstractString = "",
               trim::Symbol = :unsafe, optlevel::Integer = 3, debuginfo::Bool = false,
               jobs::Integer = Threads.nthreads(), packages::AbstractVector{<:AbstractString} = String[],
               project::Union{Nothing,AbstractString} = Base.active_project(),
               target::WasmTarget = WasmTarget(), runtime::Runtime = Runtime())
    isempty(packages) || trim === :no ||
        throw(ArgumentError("package images need an image that is not trimmed: pass `trim = :no` with `packages`"))
    objdir = mkpath(joinpath(outdir, "obj"))
    objects = base_image(userfile, outdir, objdir, runtime, target;
                         warmup, trim, optlevel, jobs, project, native = !isempty(packages))
    images = PackageImage[]
    if !isempty(packages)
        sysimage = link_sysimage(native_objects(outdir), joinpath(outdir, "sysimage." * Libc.Libdl.dlext))
        images = precompile_packages(packages, sysimage, outdir; project, jobs = min(jobs, 4))
        for image in images
            append!(objects, retarget(image, objdir, runtime, target; optlevel, jobs))
        end
    end
    wasm = joinpath(outdir, first(splitext(basename(userfile))) * ".wasm")
    trim === :no && bundle_files(first(splitext(wasm)) * ".tar"; project, images)
    # an untrimmed image keeps the source of its methods, so what is not compiled can be interpreted
    return link(objects, wasm, runtime; exports, debuginfo, interpreter = trim === :no, images)
end

"""
Emit the image of the program `userfile` and compile it to wasm objects in `objdir`;
returns their paths.

With `native` (a base image for package images) the image is also written as native
code, and the work is skipped if nothing it depends on has changed since the last
build in `outdir`. That matters beyond the time it takes: every new base image makes
all package images compiled against the previous one stale.
"""
function base_image(userfile::AbstractString, outdir::AbstractString, objdir::AbstractString, runtime::Runtime,
                    target::WasmTarget; warmup::AbstractString, trim::Symbol, optlevel::Integer, jobs::Integer,
                    project::Union{Nothing,AbstractString}, native::Bool)
    stamp = joinpath(outdir, "base-image-built-from")
    listing = joinpath(outdir, "base-image-objects")
    scripts = joinpath(@__DIR__, "buildscript")
    source = string(read(userfile, String), '\0', warmup, '\0', trim, '\0', optlevel, '\0', VERSION, '\0',
                    mtime(symbol_index(runtime.dir)), '\0', join((mtime(joinpath(scripts, name)) for name in readdir(scripts)), ' '))
    if native && isfile(stamp) && read(stamp, String) == source && isfile(listing) && isfile(native_objects(outdir))
        objects = readlines(listing)
        all(isfile, objects) && return objects
    end
    rm(stamp; force = true)
    roots = isempty(warmup) ? "" :
            trim === :no ? observe_compilation(userfile, outdir, warmup; project) :
            observe_dispatch(userfile, outdir, warmup; trim, project)
    archive = emit_image(userfile, outdir, runtime; trim, roots, project, native)
    members = read_archive(archive)
    bindings = CcallBindings(last.(members), runtime)
    # the modules of an image are independent until they are linked
    slots = Base.Semaphore(jobs)
    tasks = map(members) do (member, bitcode)
        Threads.@spawn Base.acquire(slots) do
            object = joinpath(objdir, replace(member, r"\.bc$" => "", '#' => '_') * ".o")
            write(object, retarget(bitcode, bindings, runtime, target; optlevel))
            object
        end
    end
    objects = String[fetch(task) for task in tasks]
    close(bindings.notes)
    notes = unique!(sort!(collect(bindings.notes)))
    isempty(notes) || @warn "Some ccalls pass fewer arguments than their C function takes; zeros are passed for the rest." notes
    if native
        write(listing, join(objects, '\n'))
        write(stamp, source)
    end
    return objects
end
