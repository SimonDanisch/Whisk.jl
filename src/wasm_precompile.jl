# Build package images against the same Linux wasm system image on every host.

const PORTABLE_MEMORY = 16 << 30

bootstrap_artifact_name(version::VersionNumber = VERSION) =
    "bootstrap-$(version.major).$(version.minor).$(version.patch)"

function portable_bootstrap(directory = get(ENV, "WHISK_BOOTSTRAP_DIR", nothing))
    if directory === nothing
        name = bootstrap_artifact_name()
        local_build = joinpath(pkgdir(Whisk), "substrate", "dist", string(VERSION), "bootstrap")
        directory = if isfile(joinpath(local_build, "bootstrap.toml"))
            local_build
        elseif haskey(TOML.parsefile(joinpath(pkgdir(Whisk), "Artifacts.toml")), name)
            @artifact_str(name)
        else
            error("there is no portable Whisk bootstrap for Julia $VERSION. Set WHISK_BOOTSTRAP_DIR to a bootstrap for this release")
        end
    end
    directory = abspath(directory)
    info = TOML.parsefile(joinpath(directory, "bootstrap.toml"))
    release = VersionNumber(info["julia"])
    release == VERSION || error("the bootstrap in $directory was built for Julia $release, this Julia is $VERSION")
    platform = parse(Base.BinaryPlatforms.Platform, info["platform"])
    return (; directory, platform,
            wasm = joinpath(directory, "kernel.wasm"), files = joinpath(directory, "kernel.tar"),
            objects = String[joinpath(directory, split(path, '/')...) for path in info["objects"]],
            images = BootstrapPackageImage.(info["libraries"]),
            packages = Set(Base.UUID.(info["packages"])),
            runtime = Runtime(VERSION, joinpath(directory, "runtime")))
end

struct WasmPrecompileJob
    id::Base.PkgId
    entry::String
    requires::Vector{Base.PkgId}
    extensions::Union{Nothing,Vector{Base.PkgId}}
end

"Compute the package and extension prerequisites using the active project's manifest."
function wasm_dependency_graph(project, roots, builtins)
    env = Base.Precompilation.ExplicitEnv(project)
    ids = Dict(uuid => Base.PkgId(uuid, name) for (uuid, name) in env.names)
    packages = Set{Base.UUID}()
    for root in roots
        root.uuid in builtins && !haskey(env.deps, root.uuid) && continue
        haskey(env.deps, root.uuid) || error("$root needs an entry in the manifest of $project")
        Base.Precompilation._collect_reachable!(packages, env.deps, root.uuid)
    end
    direct = Dict(ids[uuid] => [ids[dep] for dep in env.deps[uuid] if dep ∉ builtins]
                  for uuid in packages if uuid ∉ builtins)
    parents = Dict{Base.PkgId,Base.PkgId}()
    triggers = Dict{Base.PkgId,Set{Base.PkgId}}()
    for uuid in packages
        for (name, deps) in get(env.extensions, uuid, Dict{String,Vector{Base.UUID}}())
            issubset(deps, packages) || continue
            ext_uuid = Base.uuid5(uuid, name)
            ext_uuid in builtins && continue
            ext = Base.PkgId(ext_uuid, name)
            parents[ext] = ids[uuid]
            triggers[ext] = Set([ids[uuid]; [ids[dep] for dep in deps]])
            direct[ext] = filter(pkg -> pkg.uuid ∉ builtins, collect(triggers[ext]))
        end
    end
    for (ext, required) in triggers, (other, narrower) in triggers
        required ⊋ narrower && push!(direct[ext], other)
    end
    # A package can trigger an extension when it loads all of the extension's
    # prerequisites. Use the regular package graph to decide where to add each edge.
    initial = Dict(id => Base.Precompilation.collect_all_deps(direct, id) for id in keys(direct))
    for ext in keys(parents)
        trigger_deps = direct[ext]
        loadable(id) = all(in(initial[id]), trigger_deps) && id ∉ trigger_deps && !haskey(parents, id)
        for id in keys(direct)
            loadable(id) && !any(loadable, direct[id]) && push!(direct[id], ext)
        end
    end
    # Ensure an invalid graph fails before jobs start waiting on each other.
    cycles = Vector{Base.PkgId}[]
    cyclic = Dict{Base.PkgId,Bool}()
    for id in keys(direct)
        Base.Precompilation.scan_pkg!(Base.PkgId[], cyclic, cycles, id, direct) &&
            error("circular dependency while compiling $id for WebAssembly")
    end
    return (; ids, packages, direct, parents)
end

guest_path(parts...) = "/" * join(parts, '/')

function wasm_package_root(entry::AbstractString, id::Base.PkgId)
    directory = dirname(entry)
    while true
        project = joinpath(directory, "Project.toml")
        isfile(project) && get(TOML.parsefile(project), "uuid", nothing) == string(id.uuid) && return directory
        parent = dirname(directory)
        parent == directory && error("could not find the package directory of $id from $entry")
        directory = parent
    end
end

function stage_guest_artifacts(root, source, pkg, platform)
    toml = joinpath(source, "Artifacts.toml")
    isfile(toml) || return
    selected = Artifacts.select_downloadable_artifacts(toml; platform, include_lazy = true, pkg_uuid = pkg.uuid)
    for (name, meta) in selected
        (endswith(name, "-extract_log") || endswith(name, "-build_log")) && continue
        hash = Base.SHA1(meta["git-tree-sha1"])
        directory = Artifacts.artifact_path(hash)
        isdir(directory) || Pkg.Artifacts.ensure_artifact_installed(name, meta, toml; platform)
        target = joinpath(root, ".julia", "artifacts", string(hash))
        isdir(target) && continue
        endswith(pkg.name, "_jll") || copy_tree(is_native_code, directory, target)
        stage_libraries(directory, target; dlext = "so")
    end
    return
end

function stage_wasm_project(root, project, roots, bootstrap, preferences; extra_packages)
    file = Base.project_file_manifest_path(project)
    file === nothing && error("instantiate $project before exporting")
    source_manifest = TOML.parsefile(file)
    graph_roots = filter(id -> !haskey(extra_packages, id), roots)
    (; ids, packages, direct, parents) = wasm_dependency_graph(project, graph_roots, bootstrap.packages)
    entries = Dict(Base.UUID(entry["uuid"]) => copy(entry)
                   for (_, entries) in source_manifest["deps"] for entry in entries)
    settings = TOML.parsefile(project)
    if haskey(settings, "uuid")
        uuid = Base.UUID(settings["uuid"])
        if uuid in packages && !haskey(entries, uuid)
            entry = Dict{String,Any}(key => settings[key] for key in ("uuid", "version", "deps", "weakdeps", "extensions", "entryfile")
                                    if haskey(settings, key))
            entry["path"] = dirname(project)
            entries[uuid] = entry
        end
    end
    for (id, path) in extra_packages
        ids[id.uuid] = id
        push!(packages, id.uuid)
        direct[id] = Base.PkgId[]
        entries[id.uuid] = Dict("uuid" => string(id.uuid), "path" => path,
                                "version" => TOML.parsefile(joinpath(path, "Project.toml"))["version"])
    end
    manifest = Dict{String,Vector{Dict{String,Any}}}()
    paths = Dict{Base.PkgId,Tuple{String,String,String}}()
    for uuid in sort!(collect(packages); by = string)
        id = ids[uuid]
        entry = entries[uuid]
        if uuid ∉ bootstrap.packages
            source = haskey(extra_packages, id) ? joinpath(extra_packages[id], "src", id.name * ".jl") :
                     Base.explicit_manifest_entry_path(file, id, entry)
            source isa String && isfile(source) ||
                error("could not locate the source of $id in $project")
            directory = wasm_package_root(source, id)
            destination = guest_path("packages", string(uuid), id.name)
            copy_tree(path -> basename(path) in (".git", ".github", ".julia"),
                      directory, joinpath(root, lstrip(destination, '/')))
            stage_guest_artifacts(root, directory, id, bootstrap.platform)
            entrypoint = guest_path(lstrip(destination, '/'), splitpath(relpath(source, directory))...)
            paths[id] = (directory, destination, entrypoint)
            entry["path"] = destination
            delete!(entry, "git-tree-sha1")
        else
            directory = joinpath(Sys.STDLIB, id.name)
            version = "v$(VERSION.major).$(VERSION.minor)"
            destination = guest_path("julia", "share", "julia", "stdlib", version, id.name)
            paths[id] = (directory, destination, destination * "/src/" * id.name * ".jl")
        end
        delete!(entry, "repo-url")
        delete!(entry, "repo-rev")
        weak = get(entry, "weakdeps", nothing)
        if weak isa AbstractVector
            entry["weakdeps"] = Dict(name => string(only(id.uuid for id in values(ids) if id.name == name))
                                     for name in weak)
        end
        push!(get!(Vector{Dict{String,Any}}, manifest, id.name), entry)
    end
    env = mkpath(joinpath(root, "env"))
    settings = Dict("deps" => Dict(id.name => string(id.uuid) for id in roots), "preferences" => preferences)
    open(io -> TOML.print(io, settings; sorted = true), joinpath(env, "Project.toml"), "w")
    open(io -> TOML.print(io, Dict("manifest_format" => "2.0", "julia_version" => string(VERSION),
                                   "deps" => manifest); sorted = true), joinpath(env, "Manifest.toml"), "w")
    jobs = WasmPrecompileJob[]
    for id in sort!(collect(keys(direct)); by = id -> (id.name, string(id.uuid)))
        parent = get(parents, id, id)
        source, destination, path = paths[parent]
        if parent != id
            path = guest_path(lstrip(destination, '/'),
                              splitpath(relpath(Base.find_ext_path(source, id.name), source))...)
        end
        requires = sort!(collect(Base.Precompilation.collect_all_deps(direct, id)); by = id -> (id.name, string(id.uuid)))
        extensions = parent == id ? nothing : filter(id -> haskey(parents, id), direct[id])
        push!(jobs, WasmPrecompileJob(id, path, requires, extensions))
    end
    return jobs
end

wasm_job_id(id::Base.PkgId) = string(id.uuid)
wasm_pkg_code(id::Base.PkgId) = "Base.PkgId(Base.UUID($(repr(string(id.uuid)))), $(repr(id.name)))"
wasm_job_path(id::Base.PkgId) = "/cache/tmp/" * wasm_job_id(id)

const WASM_BUILD_SETUP = """
    Base.ACTIVE_PROJECT[] = "/env/Project.toml"
    empty!(LOAD_PATH); append!(LOAD_PATH, ["@", "@stdlib"])
    "/cache" in DEPOT_PATH || pushfirst!(DEPOT_PATH, "/cache")
    """

function wasm_precompile_cells(job::WasmPrecompileJob, shards::Int)
    path = wasm_job_path(job.id)
    allowed = isnothing(job.extensions) ? "nothing" : "Base.PkgId[" * join(wasm_pkg_code.(job.extensions), ", ") * "]"
    setup = WASM_BUILD_SETUP * """
        mkpath($(repr(path * ".shards")))
        ENV["WHISK_IMAGE_SHARD_DIR"] = $(repr(path * ".shards"))
        ENV["WHISK_IMAGE_SHARDS"] = "$shards"
        const PKG = $(wasm_pkg_code(job.id))
        const OUTPUT_JI = $(repr(path * ".ji"))
        const OUTPUT_O = $(repr(path * ".o.a"))
        let options = Ptr{UInt8}(cglobal(:jl_options, Base.JLOptions))
            field(name) = options + fieldoffset(Base.JLOptions, Base.fieldindex(Base.JLOptions, name))
            unsafe_store!(Ptr{Ptr{UInt8}}(field(:outputji)), pointer(OUTPUT_JI))
            unsafe_store!(Ptr{Ptr{UInt8}}(field(:outputo)), pointer(OUTPUT_O))
            unsafe_store!(Ptr{Int8}(field(:incremental)), Int8(1))
            unsafe_store!(Ptr{Int8}(field(:use_pkgimages)), Int8(1))
        end
        Base.generating_output() || error("package output is disabled")
        nothing
        """
    package = """
        empty!(Base.EXT_DORMITORY)
        Base.loadable_extensions = $allowed
        Base.precompiling_extension = false
        Base.include_package_for_output(PKG, $(repr(job.entry)), abspath.(DEPOT_PATH),
            abspath.(Base.DL_LOAD_PATH), abspath.(Base.load_path()),
            empty(Base._concrete_dependencies), nothing)
        nothing
        """
    parts = repr(path * ".shards/text.shards")
    # Julia's cache header includes the operating system and architecture. Let the
    # wasm runtime that wrote it validate it before returning it to the host.
    finish = """
        ccall(:jl_write_compiler_output, Cvoid, ())
        let modules = first.(first(Base.parse_cache_header(OUTPUT_JI)))
            modules == [PKG] || error("cache must contain \$PKG, found \$modules")
        end
        isfile($parts) ? parse(Int, read($parts, String)) : 0
        """
    return [setup, package, finish]
end

function wasm_shard_cell(id, index)
    directory = repr(wasm_job_path(id) * ".shards")
    return "ccall(:whisk_compile_shard, Cvoid, (Cstring, Cstring, Int32), $directory, \"text\", $index)"
end

function portable_node()
    command = node()
    supports = "typeof WebAssembly.Memory.prototype.toResizableBuffer"
    if readchomp(`$command -p $supports`) == "function"
        return command
    end
    flagged = `$command --experimental-wasm-rab-integration`
    readchomp(`$flagged -p $supports`) == "function" ||
        error("the Node runtime for Whisk cannot expose a resizable wasm memory")
    return flagged
end

"The connection to the Node process that runs the precompile workers."
mutable struct WasmPrecompilePool
    process::Base.Process
    waiting::Dict{String,Channel{Dict{String,Any}}}
    lock::ReentrantLock
    closed::Bool
end

function WasmPrecompilePool(bootstrap::NamedTuple, files::AbstractString, outdir::AbstractString, workers::Int)
    script = joinpath(pkgdir(Whisk), "js", "precompile.mjs")
    command = `$(portable_node()) --no-wasm-memory64-trap-handling $script $(bootstrap.wasm) $files $workers`
    process = open(pipeline(ignorestatus(command); stderr = joinpath(outdir, "precompile.log")), "r+")
    pool = WasmPrecompilePool(process, Dict{String,Channel{Dict{String,Any}}}(), ReentrantLock(), false)
    @async try
        for line in eachline(process)
            message = JSON.parse(line)
            @lock pool.lock put!(pool.waiting[message["id"]], message)
        end
    finally
        @lock pool.lock begin
            pool.closed = true
            for channel in values(pool.waiting)
                put!(channel, Dict{String,Any}("done" => true, "error" => "the wasm worker process exited"))
            end
        end
    end
    return pool
end

function wasm_precompile_call(pool, id, cells, cache, seeds; priority = 1)
    channel = Channel{Dict{String,Any}}(8)
    job = (; id, cells, cache, seeds, priority)
    @lock pool.lock begin
        pool.closed && error("the wasm worker process is closed")
        pool.waiting[id] = channel
        println(pool.process, JSON.json(job))
        flush(pool.process)
    end
    result = try
        take!(channel)
    finally
        @lock pool.lock delete!(pool.waiting, id)
    end
    problem = get(result, "error", nothing)
    problem === nothing || error("wasm precompile job $id failed:\n$problem")
    return result["results"]
end

function wasm_cache_paths(id::Base.PkgId)
    directory, name = Base.cache_file_entry(id)
    path = join(splitpath(directory), '/') * "/" * name * "_whisk"
    return path * ".ji", path * ".so"
end

function write_wasm_archive(output, members)
    open(output, "w") do io
        write(io, "!<arch>\n")
        for (name, data) in members
            ncodeunits(name) < 16 || error("the archive name $name is too long")
            write(io, rpad(name * "/", 16), rpad("0", 12), rpad("0", 6), rpad("0", 6), rpad("644", 8),
                  rpad(string(length(data)), 10), "`\n", data)
            isodd(length(data)) && write(io, '\n')
        end
    end
    return output
end

function finish_wasm_cache(cache, id, parts)
    tag = wasm_job_id(id)
    temp = joinpath(cache, "tmp")
    ji, archive = joinpath(temp, tag * ".ji"), joinpath(temp, tag * ".o.a")
    cachefile, library = joinpath.(Ref(cache), wasm_cache_paths(id))
    mkpath(dirname(cachefile))
    members = read_archive(archive)
    directory = joinpath(temp, tag * ".shards")
    for index in 0:parts-1
        name = "text#$index.o"
        push!(members, name => read(joinpath(directory, name)))
    end
    write_wasm_archive(library, members)
    checksum = open(Base._crc32c, library)
    open(ji, "r+") do file
        seekend(file)
        write(file, checksum)
        seekstart(file)
        write(file, Base._crc32c(file))
    end
    mv(ji, cachefile; force = true)
    rm(archive)
    rm(directory; recursive = true, force = true)
    return WasmPackageImage(id, cachefile, library)
end

function precompile_wasm_packages(bootstrap, files, jobs, outdir; workers::Int)
    cache = mkpath(joinpath(outdir, "cache"))
    stamp = joinpath(outdir, "cache-built-from")
    # A guest cache is valid against exactly the bootstrap and inputs that wrote it.
    scripts = [@__FILE__, joinpath(pkgdir(Whisk), "js", "precompile.mjs")]
    inputs = join([bytes2hex(open(sha256, path)) for path in [files; bootstrap.wasm; scripts]], '\n')
    if isfile(stamp) && read(stamp, String) == inputs
        images = [WasmPackageImage(job.id, joinpath.(Ref(cache), wasm_cache_paths(job.id))...) for job in jobs]
        all(image -> isfile(image.cachefile) && isfile(image.archive), images) && return images
    end
    rm(stamp; force = true)
    rm(joinpath(cache, "compiled"); recursive = true, force = true)
    rm(joinpath(cache, "tmp"); recursive = true, force = true)
    pool = WasmPrecompilePool(bootstrap, files, outdir, workers)
    ready = Dict(job.id => Base.Event() for job in jobs)
    images = Dict{Base.PkgId,WasmPackageImage}()
    try
        @sync for job in jobs
            @async try
                foreach(id -> wait(ready[id]), job.requires)
                all(haskey(images, id) for id in job.requires) || return
                seeds = reduce(vcat, (collect(wasm_cache_paths(id)) for id in job.requires); init = String[])
                tag = wasm_job_id(job.id)
                println(stderr, "Whisk: compiling ", job.id.name, " in wasm")
                results = wasm_precompile_call(pool, tag, wasm_precompile_cells(job, workers), cache, seeds)
                parts = parse(Int, last(results))
                @sync for index in 0:parts-1
                    @async begin
                        prefix = "tmp/$tag.shards/text"
                        wasm_precompile_call(pool, "$tag#$index", [wasm_shard_cell(job.id, index)],
                                             cache, [prefix * ".bc", prefix * ".$index.partition"]; priority = 0)
                    end
                end
                images[job.id] = finish_wasm_cache(cache, job.id, parts)
            finally
                notify(ready[job.id])
            end
        end
    finally
        close(pool.process)
    end
    write(stamp, inputs)
    return WasmPackageImage[images[job.id] for job in jobs]
end

function portable_files(root, files)
    for (source, destination) in files
        parts = split(destination, '/'; keepempty = false)
        startswith(destination, "/") && !isempty(parts) && all(part -> part ∉ (".", "..") && !occursin('\\', part), parts) ||
            throw(ArgumentError("invalid wasm file path $destination"))
        target = joinpath(root, parts...)
        if isdir(source)
            copy_tree(Returns(false), source, target)
        else
            mkpath(dirname(target))
            cp(source, target; force = true)
        end
    end
end

function build_portable_module(outdir, project, roots; bootstrap, preferences, files, extra_packages,
                               compiler = true, workers::Int = min(Sys.CPU_THREADS, 8))
    VERSION.minor == 12 || error("portable package precompilation currently needs Julia 1.12")
    workers > 0 || throw(ArgumentError("the worker count must be positive"))
    workers = min(workers, max(1, Int(Sys.total_memory() ÷ (3 << 30))))
    project = abspath(project)
    outdir = mkpath(abspath(outdir))
    build_files = joinpath(outdir, "precompile.tar")
    jobs = mktempdir() do root
        Tar.extract(bootstrap.files, root)
        jobs = stage_wasm_project(root, project, roots, bootstrap, preferences; extra_packages)
        portable_files(root, files)
        fresh = build_files * ".new"
        Tar.create(root, fresh)
        isfile(build_files) && same_content(build_files, fresh) ? rm(fresh) : mv(fresh, build_files; force = true)
        return jobs
    end
    images = precompile_wasm_packages(bootstrap, build_files, jobs, outdir; workers)
    wasm = link(bootstrap.objects, joinpath(outdir, "kernel.wasm"), bootstrap.runtime;
                exports = ["whisk_eval", "malloc", "free"], interpreter = true,
                images = AbstractPackageImage[bootstrap.images; images], compiler)
    bundle_linked_images(joinpath(outdir, "kernel.tar"), build_files, images; depot = "cache")
    return wasm
end

"""
    prepare_bootstrap(builddir, destination; runtime = Runtime())

Assemble a portable bootstrap from a Linux x86-64 build of `Whisk.kernel()` with
standard-library package images. Both the compiler and final links use this same
system image. The destination can be installed as the build's bootstrap artifact.
"""
function prepare_bootstrap(builddir, destination; runtime::Runtime = Runtime())
    Sys.islinux() && Sys.ARCH === :x86_64 || error("prepare the portable bootstrap on Linux x86-64")
    runtime.version == VERSION || error("the runtime and bootstrap Julia versions differ")
    destination = mkpath(abspath(destination))
    objects = readlines(joinpath(builddir, "base-image-objects"))
    images = PackageImage[]
    for line in eachline(joinpath(builddir, "package-images.tsv"))
        name, uuid, cachefile = String.(split(line, '\t'))
        image = PackageImage(Base.PkgId(Base.UUID(uuid), name), cachefile, "")
        _, (includes, _, _), _ = Base.parse_cache_header(cachefile)
        all(include -> isabspath(include.filename) && startswith(include.filename, Sys.STDLIB), includes) ||
            error("the portable bootstrap can only contain standard libraries: $name")
        push!(images, image)
        name = replace(first(splitext(library(image))), '/' => '.')
        append!(objects, filter(endswith(".o"), readdir(joinpath(builddir, "obj", name); join = true)))
    end
    files = String[]
    mkpath(joinpath(destination, "objects"))
    for (index, object) in enumerate(objects)
        relative = "objects/$index.o"
        cp(object, joinpath(destination, relative); force = true)
        push!(files, relative)
    end
    archive = joinpath(destination, "kernel.tar")
    bundle_files(archive; project = nothing, images, build_depot = build_depot(builddir))
    output = joinpath(destination, "kernel.wasm")
    link(objects, output, runtime; exports = ["whisk_eval", "malloc", "free"],
         interpreter = true, images, compiler = true, max_memory = PORTABLE_MEMORY)
    libraries = mkpath(joinpath(destination, "runtime"))
    for file in readdir(runtime.dir; join = true)
        isfile(file) && cp(file, joinpath(libraries, basename(file)); force = true)
    end
    compiler = compiler_object(runtime)
    cp(compiler, joinpath(mkpath(joinpath(libraries, "compiler")), "compiler.o"); force = true)
    cp(index_compiler(compiler), joinpath(libraries, "compiler", "symbols.txt"); force = true)
    builtins = Set(image.id.uuid for image in images)
    for id in keys(Base.loaded_modules)
        id.uuid === nothing || !Base.in_sysimage(id) || push!(builtins, id.uuid)
    end
    info = Dict("julia" => string(VERSION), "platform" => Base.BinaryPlatforms.triplet(Base.BinaryPlatforms.HostPlatform()),
                "objects" => files, "libraries" => library.(images), "packages" => sort!(string.(collect(builtins))))
    open(io -> TOML.print(io, info; sorted = true), joinpath(destination, "bootstrap.toml"), "w")
    return destination
end
