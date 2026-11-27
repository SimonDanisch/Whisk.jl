"""
    build(userfile, outdir; exports = String[], warmup = "", trim = :unsafe, optlevel = 3,
          debuginfo = false, jobs = Threads.nthreads(), project = Base.active_project(),
          target = WasmTarget(), runtime = Runtime()) -> wasm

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
"""
function build(userfile::AbstractString, outdir::AbstractString;
               exports::AbstractVector{<:AbstractString} = String[], warmup::AbstractString = "",
               trim::Symbol = :unsafe, optlevel::Integer = 3, debuginfo::Bool = false,
               jobs::Integer = Threads.nthreads(),
               project::Union{Nothing,AbstractString} = Base.active_project(),
               target::WasmTarget = WasmTarget(), runtime::Runtime = Runtime())
    roots = isempty(warmup) ? "" :
            trim === :no ? observe_compilation(userfile, outdir, warmup; project) :
            observe_dispatch(userfile, outdir, warmup; trim, project)
    archive = emit_image(userfile, outdir, runtime; trim, roots, project)
    members = read_archive(archive)
    bindings = CcallBindings(last.(members), runtime)
    objdir = mkpath(joinpath(outdir, "obj"))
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
    wasm = joinpath(outdir, first(splitext(basename(userfile))) * ".wasm")
    trim === :no && bundle_files(first(splitext(wasm)) * ".tar"; project)
    # an untrimmed image keeps the source of its methods, so what is not compiled can be interpreted
    return link(objects, wasm, runtime; exports, debuginfo, interpreter = trim === :no)
end
