# Build the page of a BonitoBook notebook that runs in the browser, without a server.
# In the environment next to this file (`julia --project=examples/bonitobook`, after
# `Pkg.instantiate()`):
#
#     include("examples/bonitobook/build.jl")
#     build_book_page("site")
#
# Then serve the directory `site` with any static file server (GitHub Pages will do: no
# file is larger than 20 MB) and open it in Chrome or Edge 137 or newer. The
# workflow `.github/workflows/pages.yml` does
# this for https://simondanisch.github.io/Whisk.jl/bonitobook/.
#
# Any other project works as well if it has Bonito, WGLMakie, BonitoBook, Whisk, the
# package of this repository that the page talks to its host with (lib/WhiskHost) and
# BookPage, next to this file, and sets Bonito's preference `page_connection` (see
# Project.toml): every package is then compiled for a session of the page that hosts the
# module.

using Whisk

"""
    package_directory(package) -> directory
    package_directory(package, dependency) -> directory

Where the sources of `package` are, a package of the active project; or those of
`dependency`, a package that `package` depends on.
"""
package_directory(package::AbstractString) = dirname(dirname(Base.find_package(package)))
function package_directory(package::AbstractString, dependency::AbstractString)
    id = Base.identify_package(Base.identify_package(package), dependency)
    return dirname(dirname(Base.locate_package(id)))
end

"""
    read_at_run_time(directory) -> entries for the `files` of `Whisk.build`

The directory `directory` of a package whose code reads files from it at run time, at
the places the module looks for it.

`Whisk` puts a path of one of the host's depots into the module's depot, which is where
Julia's loader checks the files a package was compiled from. Code that names a file by
where its source was when it was compiled (`@__DIR__`) opens the host's path instead,
so a directory in a depot goes there as well. A package under development lies outside
the depots, and the two are one place.
"""
function read_at_run_time(directory::AbstractString)
    in_depot = any(depot -> startswith(directory, joinpath(depot, "")), DEPOT_PATH)
    return in_depot ? [directory, directory => directory] : [directory]
end

"The texture atlases Makie keeps in its scratch space: glyphs it would otherwise render at startup."
function makie_atlases()
    scratch = joinpath(first(DEPOT_PATH), "scratchspaces", "ee78f7c6-11fb-53f2-987a-cfe4a2b5a57a", "makie")
    isdir(scratch) || return String[]
    return [joinpath(scratch, name) for name in readdir(scratch) if endswith(name, ".bin")]
end

"""
    record_workload(builddir) -> recorded

Run the notebooks of the page natively (`workload.jl`) and write the methods Julia
compiled for them to `BookPage/src/recorded.jl`, for BookPage to compile into its
package image. The file is only written when it changes: a new one makes Julia
precompile BookPage again.
"""
function record_workload(builddir::AbstractString)
    statements = Whisk.observe_compilation(joinpath(@__DIR__, "workload.jl"), joinpath(builddir, "workload"),
                                           "exercise_notebooks()")
    # the order in which Julia compiles is not always the same
    text = join(sort!(unique!(readlines(statements))), '\n') * '\n'
    recorded = joinpath(@__DIR__, "BookPage", "src", "recorded.jl")
    isfile(recorded) && read(recorded, String) == text || write(recorded, text)
    return recorded
end

"""
    build_book_page(site; builddir = site * "-build", notebook = "demo.md", jobs = 3,
                    part_size = 20 * 2^20, compiler = false, snapshot = true,
                    bootstrap = nothing) -> site

Build the page into the directory `site`, ready for a static host: `index.html`, the
loader `whisk.mjs`, and the module and the files it reads (which include `notebook`),
both compressed and in parts of at most `part_size` bytes (see `Whisk.publish`): 173 MB
and 51 MB in all.

The module is Julia with its interpreter (`Whisk.kernel()`) and the package images of
Bonito, WGLMakie, BonitoBook and of the page's own program, `BookPage`: 834 MB before
compression. The first build precompiles some 330 packages and compiles each of them
to WebAssembly, which takes about 12 minutes. `builddir` keeps what later builds reuse.

What the page's notebooks do is compiled into the module: `workload.jl` runs them
natively first, Julia records the methods it compiles for them, and `BookPage` compiles
those into its package image. What a reader types beyond that is interpreted, or, with
`compiler`, compiled in the page by Julia's own compiler (`Whisk.build`), which adds
36 MB to the module.

With `snapshot` the page starts from the state of a module that has loaded all of this
already (`Whisk.snapshot`, which runs the module in node once), and not by loading
some 330 package images in every visit.

On macOS and Windows the build uses a portable Whisk bootstrap. Set `bootstrap`
to its directory to select the same path on Linux.
"""
function build_book_page(site::AbstractString; builddir::AbstractString = site * "-build",
                         notebook::AbstractString = joinpath(@__DIR__, "demo.md"), jobs::Integer = 3,
                         part_size::Integer = 20 * 2^20, compiler::Bool = false, snapshot::Bool = true,
                         bootstrap::Union{Nothing,AbstractString} = nothing)
    # first: running the notebooks also makes Makie write the atlases, where it has none yet
    record_workload(mkpath(builddir))
    if bootstrap !== nothing || !Sys.islinux() || Sys.ARCH !== :x86_64
        image = bootstrap === nothing ? Whisk.portable_bootstrap() : Whisk.portable_bootstrap(bootstrap)
        project = Base.active_project()
        names = ["Bonito", "WGLMakie", "BonitoBook", "BookPage", "WhiskHost"]
        roots = Base.PkgId[Base.identify_package(name) for name in names]
        preferences = Whisk.project_preferences(project)
        get!(Dict{String,Any}, preferences, "Bonito")["page_connection"] = true
        files = [notebook => "/book/demo.md"]
        for atlas in makie_atlases()
            push!(files, atlas => Whisk.guest_path("cache", splitpath(relpath(atlas, first(DEPOT_PATH)))...))
        end
        host = only(filter(id -> id.name == "WhiskHost", roots))
        extra_packages = Dict(host => joinpath(pkgdir(Whisk), "lib", "WhiskHost"))
        wasm = Whisk.build_portable_module(builddir, project, roots; bootstrap = image,
                                          preferences, files, extra_packages, compiler, workers = Int(jobs))
        return publish_book_page(wasm, site; notebook, part_size, snapshot, setup = Whisk.WASM_BUILD_SETUP)
    end
    bonitobook = package_directory("BonitoBook")
    files = [
        # BonitoBook reads its assets and templates at run time, next to its sources
        read_at_run_time(joinpath(bonitobook, "src"))..., read_at_run_time(joinpath(bonitobook, "plugins"))...,
        # the scripts of its widgets (BonitoWidgets) are part of their package image;
        # Julia's loader checks that the files are there
        joinpath(package_directory("BonitoBook", "BonitoWidgets"), "assets"),
        makie_atlases()...,
        notebook => "/book/demo.md",
    ]
    wasm = Whisk.build(Whisk.kernel(), builddir; exports = ["whisk_eval", "malloc", "free"],
                       trim = :no, jobs, packages = ["Bonito", "WGLMakie", "BonitoBook", "BookPage"], files, compiler)
    return publish_book_page(wasm, site; notebook, part_size, snapshot)
end

"""Publish a prepared BookPage module and write the notebook's initial HTML."""
function publish_book_page(wasm::AbstractString, site::AbstractString;
                           notebook::AbstractString = joinpath(@__DIR__, "demo.md"),
                           part_size::Integer = 20 * 2^20, snapshot::Bool = true,
                           setup::AbstractString = "")
    mkpath(site)
    cp(Whisk.loader(), joinpath(site, "whisk.mjs"); force = true)
    load_book = isempty(setup) ? "using BookPage" : setup * "\nusing BookPage"
    if snapshot
        names = Whisk.publish(Whisk.snapshot(wasm, load_book * "\nGC.gc()"), site; part_size)
        lists = [names.wasm, names.files, names.memory]
        # (every page continues from the same state: its random numbers have to be its own)
        program = "import Random; Random.seed!(); BookPage.serve_book(\"/book/demo.md\")"
        published = [names.wasm, names.files, names.memory, names.made]
    else
        lists = [basename(Whisk.publish(wasm, site; part_size)),
                 basename(Whisk.publish(first(splitext(wasm)) * ".tar", site; part_size))]
        program = load_book * "\nserve_book(\"/book/demo.md\")"
        published = lists
    end
    # what an earlier build left of the module in another form (with a snapshot, or without)
    kept = Set{String}(published)
    foreach(list -> union!(kept, first.(Whisk.listed_parts(joinpath(site, list)))), lists)
    foreach(file -> startswith(file, "kernel.") && !(file in kept) && rm(joinpath(site, file)), readdir(site))
    # The page until Julia has started: the notebook with its cells run, which is done
    # natively, in a process that has the notebook's packages (workload.jl).
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    write_page = "using Whisk; include($(repr(joinpath(@__DIR__, "workload.jl")))); write_book_page(ARGS...)"
    run(`$julia --startup-file=no --history-file=no --project=$(Base.active_project()) -e $write_page
         $(abspath(site)) $(abspath(notebook)) $program $published`)
    return site
end
