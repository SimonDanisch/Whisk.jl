"""
The build behind `Whisk.export_site(script, folder)`: the Bonito apps of a script as a
static site with Julia in its pages.

The module of such a site is Julia with an entry point that evaluates text
(`Whisk.kernel()`) and package images. The script becomes a package for that, `WhiskApp`,
which reads it at top level; a second one, `WhiskAppCompiled`, holds what the apps were
seen to compile when Bonito served them natively to a page that is not there
(`Bonito.serve_workload`), and is what a page loads. Both are written to the build
directory and are part of an environment there: the project's own, with these two and
WhiskHost added, and Bonito's preference `page_connection` set, so that every package is
compiled for sessions whose frontend is the page that hosts the module.
"""
module WhiskBonitoExt

using Whisk, Bonito
using Whisk: ModuleFiles
import TOML

"Write `text` to `path` unless that is what the file holds: a file that is written again is compiled again."
function write_changed(path::AbstractString, text::AbstractString)
    mkpath(dirname(path))
    isfile(path) && read(path, String) == text || write(path, text)
    return path
end

"The standard libraries of this Julia by name, with their UUIDs."
function standard_libraries()
    libraries = Dict{String,Any}()
    for name in readdir(Sys.STDLIB)
        project = joinpath(Sys.STDLIB, name, "Project.toml")
        isfile(project) && (libraries[name] = TOML.parsefile(project)["uuid"])
    end
    return libraries
end

"The packages that `using` and `import` at the top level of the Julia file `script` name."
function named_packages(script::AbstractString)
    names = Set{String}()
    for statement in Meta.parseall(read(script, String); filename = script).args
        Meta.isexpr(statement, (:using, :import)) || continue
        for name in statement.args
            # `using A`, `using A.B`, `using A: b`, `import A as B`
            Meta.isexpr(name, :(:)) && (name = name.args[1])
            Meta.isexpr(name, :as) && (name = name.args[1])
            Meta.isexpr(name, :.) && name.args[1] !== :. && push!(names, string(name.args[1]))
        end
    end
    return names
end

"""
    program_packages(builddir, script, project, packages) -> [name => directory, ...]

Write the two packages that make the program of the pages of `script`, a file of the
project `project`.

`WhiskApp` reads the script at its top level, into a module of its own. A script may load any package of its
project, the project itself if that is a package, and the standard libraries; the
package depends on those of them that are among `packages`, the names of what the script
loaded. (All of them would do as well, but every dependency is compiled for the module,
used or not.) `WhiskAppCompiled` gets `src/recorded.jl` from [`record_workloads`](@ref).
"""
function program_packages(builddir::AbstractString, script::AbstractString, project::AbstractString,
                          packages::Set{String})
    settings = TOML.parsefile(project)
    available = merge(standard_libraries(), get(settings, "deps", Dict{String,Any}()))
    haskey(settings, "name") && haskey(settings, "uuid") && (available[settings["name"]] = settings["uuid"])
    haskey(available, "Bonito") || error("Bonito is not a package of the project $project, which the site's program is built in")
    # Whisk builds modules and is no part of one
    dependencies = filter(((name, _),) -> name in packages && name != "Whisk", available)
    dependencies["Bonito"] = available["Bonito"]
    app = joinpath(builddir, "WhiskApp")
    write_changed(joinpath(app, "Project.toml"), sprint(io -> TOML.print(io, Dict{String,Any}(
        "name" => "WhiskApp", "uuid" => "6f0c2a1e-93b7-4e58-a5d4-1c7e2b9f4a60", "version" => "0.1.0",
        "deps" => dependencies))))
    write_changed(joinpath(app, "src", "WhiskApp.jl"), """
        # Written by `Whisk.export_site` from $script: that file as the program of a site.
        module WhiskApp

        import Bonito

        "The module the script is read into: what it defines stays apart from the names of this package."
        module Script end

        "The site of the script, its last value: an `App`, or `Routes`."
        const SITE = Base.include(Script, $(repr(script)))

        "The app at `route` of the site (a key of its `Routes`)."
        app(route::String) = app(SITE, route)
        app(site::Bonito.App, ::String) = site
        app(site::Bonito.Routes, route::String) = site.routes[route]

        "The apps of the site."
        apps() = SITE isa Bonito.App ? Bonito.App[SITE] : collect(values(SITE.routes))

        end # module WhiskApp
        """)
    compiled = joinpath(builddir, "WhiskAppCompiled")
    host = TOML.parsefile(joinpath(pkgdir(Whisk), "lib", "WhiskHost", "Project.toml"))["uuid"]
    write_changed(joinpath(compiled, "Project.toml"), sprint(io -> TOML.print(io, Dict{String,Any}(
        "name" => "WhiskAppCompiled", "uuid" => "2b8d5c7f-4a16-4f0e-b3c9-8e1d6a2f7b05", "version" => "0.1.0",
        "deps" => Dict{String,Any}("WhiskApp" => "6f0c2a1e-93b7-4e58-a5d4-1c7e2b9f4a60",
                                   "WhiskHost" => host, "Bonito" => available["Bonito"])))))
    write_changed(joinpath(compiled, "src", "WhiskAppCompiled.jl"), """
        # Written by `Whisk.export_site` from $script: what a page loads. Its image holds the
        # methods Julia compiled when Bonito served the apps natively.
        module WhiskAppCompiled

        using WhiskApp, WhiskHost
        import Bonito

        "Every loaded module under its name, for the types of the recorded methods."
        module Loaded end

        WhiskHost.compile_recorded(Loaded, joinpath(@__DIR__, "recorded.jl"))

        "Serve the app at `route` of the site to the page that hosts this module, until the page is closed."
        serve(route::String) =
            Bonito.serve_page(WhiskApp.app(route), Bonito.PageHost(WhiskHost.post, WhiskHost.messages, WhiskHost.object_url))

        end # module WhiskAppCompiled
        """)
    return ["WhiskApp" => app, "WhiskAppCompiled" => compiled]
end

"A package source of a project file with its path, if it has one, made absolute (it is relative to `root`)."
function absolute_source(source::AbstractDict, root::AbstractString)
    haskey(source, "path") || return source
    return merge(source, Dict{String,Any}("path" => normpath(joinpath(root, source["path"]))))
end

"The manifest `manifest` with the paths of its packages, which are relative to `root`, made absolute."
function absolute_paths(manifest::AbstractDict, root::AbstractString)
    packages = Dict{String,Any}(name => [absolute_source(entry, root) for entry in entries]
                                for (name, entries) in get(manifest, "deps", Dict{String,Any}()))
    return merge(manifest, Dict{String,Any}("deps" => packages))
end

"""
The preferences of the environment a page is built in: those of the project, with Bonito's
`page_connection` set. Every package is then compiled for sessions whose frontend is the
page that hosts the module (`Bonito.PageConnection`): a session made in the module is one
of its page, and what a package's precompile workload compiles for a session is what the
page runs.
"""
function page_preferences(project::AbstractString)
    preferences = Whisk.project_preferences(project)
    bonito = get!(Dict{String,Any}, preferences, "Bonito")
    bonito["page_connection"] = true
    return preferences
end

"""
    program_environment(builddir, project, packages) -> project file

The environment the page is built in: that of `project`, with the same versions of
everything, the `packages` of the page's program and WhiskHost added, and the preferences
of [`page_preferences`](@ref). It is written to the build directory, where paths relative
to the project have to be absolute, and Pkg resolves it, which adds the new packages to
the manifest. Nothing is done while the project, its manifest, its preferences and the
packages' own project files are what they were.
"""
function program_environment(builddir::AbstractString, project::AbstractString, packages::Vector{Pair{String,String}})
    settings = TOML.parsefile(project)
    root = dirname(project)
    dependencies = copy(get(settings, "deps", Dict{String,Any}()))
    sources = Dict{String,Any}(name => absolute_source(source, root) for (name, source) in get(settings, "sources", Dict{String,Any}()))
    if haskey(settings, "name") && haskey(settings, "uuid")
        # the project is a package, which its scripts load
        dependencies[settings["name"]] = settings["uuid"]
        sources[settings["name"]] = Dict{String,Any}("path" => root)
    end
    # what a page talks to its host with
    packages = ["WhiskHost" => joinpath(pkgdir(Whisk), "lib", "WhiskHost"); packages]
    for (name, directory) in packages
        dependencies[name] = TOML.parsefile(joinpath(directory, "Project.toml"))["uuid"]
        sources[name] = Dict{String,Any}("path" => directory)
    end
    project_text = sprint(io -> TOML.print(io, Dict{String,Any}("deps" => dependencies, "sources" => sources)))
    preferences_text = sprint(io -> TOML.print(io, page_preferences(project)))
    manifest = Base.project_file_manifest_path(project)
    manifest === nothing && error("the project $project has no manifest: instantiate it before exporting a site")
    manifest_text = sprint(io -> TOML.print(io, absolute_paths(TOML.parsefile(manifest), dirname(manifest))))
    inputs = join([project_text, preferences_text, manifest_text,
                   (read(joinpath(directory, "Project.toml"), String) for (_, directory) in packages)...], "\n\n")
    environment = mkpath(joinpath(builddir, "environment"))
    stamp = joinpath(environment, "made-from")
    target = joinpath(environment, "Project.toml")
    isfile(stamp) && read(stamp, String) == inputs && return target
    rm(stamp; force = true)
    write(target, project_text)
    write(joinpath(environment, "LocalPreferences.toml"), preferences_text)
    write(joinpath(environment, basename(manifest)), manifest_text)
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    resolve = addenv(`$julia --startup-file=no --history-file=no --project=$environment -e 'using Pkg; Pkg.resolve()'`,
                     "JULIA_PKG_PRECOMPILE_AUTO" => "0", "JULIA_PKG_OFFLINE" => "true")
    success(run(ignorestatus(resolve))) ||
        error("the environment of the page, $environment, could not be resolved (Pkg's messages are above)")
    write(stamp, inputs)
    return target
end

"Do `step()` and say how long `what` took: an export takes minutes, and whoever waits for it should see where they go."
function timed(step, what::AbstractString)
    started = time()
    result = step()
    @info "Whisk: $what ($(round(time() - started; digits = 1)) s)"
    return result
end

"""
    still_compiled(environment, package) -> Bool

Whether `package` of the project `environment` still has its compiled form, the one an
ordinary Julia process loads: nothing it is made of has changed since Julia last
compiled it, neither its files nor what it includes nor any package it depends on.
(Julia knows, and is asked in a process of that environment.)
"""
function still_compiled(environment::AbstractString, package::AbstractString)
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    sysimage = unsafe_string(Base.JLOptions().image_file)
    code = "print(Base.isprecompiled(Base.identify_package($(repr(package)))))"
    return readchomp(`$julia --startup-file=no --history-file=no --sysimage=$sysimage --project=$environment -e $code`) == "true"
end

"""
    record_workloads(builddir, environment, compiled) -> recorded

Serve the apps natively, each to a page that is not there, with Bonito's precompile
workload (`Bonito.serve_workload`: the packages play their part of the page, and every
widget is operated as a reader operates it), and write the methods Julia compiled on the
way to `src/recorded.jl` of the package directory `compiled`, whose image they become part
of. The process runs in the page's environment, where Bonito's sessions are those of a
page (`page_preferences`), and loads the apps' package but not that one: what its image
already holds would not be compiled again, and so not be recorded.

What was recorded stays as it is while the apps are what they were, which is the case as
long as their package still has the compiled form the last recording left
(`still_compiled`). The run takes half a minute, and no two of them record quite the same:
what Julia compiles depends on how far the apps' tasks got. A file that differs has the
package compiled again, and with it the module linked and published again.
"""
function record_workloads(builddir::AbstractString, environment::AbstractString, compiled::AbstractString)
    workload = write_changed(joinpath(builddir, "workload.jl"), "using WhiskApp, Bonito\n")
    # a statement at top level: inside a function the compiler would make one piece of
    # code of it and of what it calls, which no other caller could use
    statement = "for app in WhiskApp.apps(); Bonito.serve_workload(app); end"
    recorded = joinpath(compiled, "src", "recorded.jl")
    # what the recording was made with, next to the apps themselves
    made_with = statement * "\n" * read(joinpath(pkgdir(Whisk), "src", "buildscript", "compiled.jl"), String)
    stamp = joinpath(builddir, "workload", "recorded-with")
    isfile(recorded) && isfile(stamp) && read(stamp, String) == made_with && still_compiled(environment, "WhiskApp") &&
        return recorded
    rm(stamp; force = true)
    statements = timed("what the apps compile is recorded") do
        Whisk.observe_compilation(workload, joinpath(builddir, "workload"), statement; project = environment)
    end
    # the order in which Julia compiles is not always the same
    write_changed(recorded, join(sort!(unique!(readlines(statements))), '\n') * '\n')
    write(stamp, made_with)
    return recorded
end

"""
The texture atlases Makie keeps in its scratch space, as files of the module: glyphs
it would otherwise render when the page starts. They go where a module looks for
them: in the scratch space of its own depot, and in that of the depot the packages
were precompiled in (`build_depot`), because a Makie whose precompile workload asked
for its cache directory has that path in its image and looks there.
"""
function makie_atlases(build_depot::AbstractString)
    space = joinpath("scratchspaces", "ee78f7c6-11fb-53f2-987a-cfe4a2b5a57a", "makie")
    scratch = joinpath(first(DEPOT_PATH), space)
    isdir(scratch) || return Any[]
    atlases = [joinpath(scratch, name) for name in readdir(scratch) if endswith(name, ".bin")]
    return Any[atlases; [atlas => joinpath(build_depot, space, basename(atlas)) for atlas in atlases]]
end

"""
    build_module(site, builddir, environment; jobs, part_size, compiler, snapshot) -> ModuleFiles

Build the module of the site's program in `environment` and write it to the folder `site`,
with the loader: from a snapshot of the module that has loaded the program, or not.
"""
function build_module(site::AbstractString, builddir::AbstractString, environment::AbstractString;
                      jobs::Integer, part_size::Integer, compiler::Bool, snapshot::Bool)
    wasm = timed("the module is built") do
        Whisk.build(Whisk.kernel(), builddir; exports = ["whisk_eval", "malloc", "free"],
                    trim = :no, jobs, packages = ["WhiskAppCompiled"], files = makie_atlases(Whisk.build_depot(builddir)),
                    project = environment, compiler)
    end
    return publish_site_module(wasm, site; part_size, snapshot, initial = "using WhiskAppCompiled")
end

function publish_site_module(wasm, site; part_size, snapshot, initial)
    cp(Whisk.loader(), joinpath(site, "whisk.mjs"); force = true)
    # Most of what a page does before it shows its app is loading the apps' packages:
    # with a snapshot that is done here, once, and the pages continue from there.
    files = if snapshot
        started = timed(() -> Whisk.snapshot(wasm, initial * "\nGC.gc()"), "the module is run up to its snapshot")
        names = timed(() -> Whisk.publish(started, site; part_size), "the module is written to the site")
        ModuleFiles(names.wasm, names.files, (memory = names.memory, made = names.made))
    else
        timed("the module is written to the site") do
            ModuleFiles(basename(Whisk.publish(wasm, site; part_size)),
                        basename(Whisk.publish(first(splitext(wasm)) * ".tar", site; part_size)), nothing)
        end
    end
    # what an earlier export left of the module in another form (with a snapshot, or without)
    lists = String[files.wasm, files.files]
    files.snapshot === nothing || push!(lists, files.snapshot.memory)
    kept = Set{String}(lists)
    files.snapshot === nothing || push!(kept, files.snapshot.made)
    foreach(list -> union!(kept, first.(Whisk.listed_parts(joinpath(site, list)))), lists)
    name = first(splitext(basename(wasm)))
    foreach(file -> startswith(file, name * ".") && !(file in kept) && rm(joinpath(site, file)), readdir(site))
    return files
end

# --- the pages ----------------------------------------------------------------------------

"The place of the page in the folder `directory` of a site in `folder`: the path between them, `\".\"` for the front page."
page_place(directory::AbstractString, folder::AbstractString) =
    join(splitpath(relpath(abspath(directory), abspath(folder))), '/')

"The place of the page that Bonito's export writes for `route` of a site in `folder`."
route_place(route::AbstractString, folder::AbstractString) =
    page_place(joinpath(folder, startswith(route, "/") ? route[2:end] : route), folder)

"""
    SiteConnection(files, routes, program)

What `Bonito.export_static` writes the pages of a site with (`Bonito.page_html` of its
sessions): the module in the site's folder (`files`), and the route each place of the site
serves (`routes`, place => route).
"""
struct SiteConnection{F} <: Bonito.FrontendConnection
    files::ModuleFiles
    routes::Dict{String,String}
    program::F
end

# Nobody is at the other end while a site is written: its pages get their Julia, and with
# it a `Bonito.PageConnection`, when they are opened.
Base.isopen(::SiteConnection) = false
Base.close(::SiteConnection) = nothing
Base.write(::SiteConnection, ::AbstractVector{UInt8}) =
    error("the page of a site has no Julia to talk to until it has started its own")

"""
The script that starts Julia in a page (`boot.js`), with what it needs to know: where the
loader and the `files` of the module are, seen from the page, and the `program` it runs in
the module.
"""
function boot_script(files::ModuleFiles, assets::Bonito.AssetFolder, program::AbstractString)
    # from the page's folder to that of the site, where the module is
    up = join(splitpath(relpath(abspath(assets.folder), abspath(assets.current_dir))), '/') * "/"
    snapshot = files.snapshot
    from = snapshot === nothing ? (;) : (; dataMemory = up * snapshot.memory, dataMade = up * snapshot.made)
    return DOM.script(read(joinpath(@__DIR__, "boot.js"), String); type = "module", id = "whisk-boot",
                      dataLoader = up * "whisk.mjs", dataWasm = up * files.wasm, dataFiles = up * files.files,
                      dataProgram = String(program), from...)
end

function Whisk.write_page(io::IO, app::App, assets::Bonito.AssetFolder, files::ModuleFiles, program::AbstractString; options...)
    # (a session of its own, with the connection that says there is none: WGLMakie draws
    # a figure into a page without Julia for `Bonito.NoConnection`)
    still = Session(Bonito.NoConnection(); asset_server = assets)
    still.title = app.title
    try
        dom = Bonito.session_dom(still, app; html_document = true, options...)
        head, _, _ = Bonito.find_head_body(dom)
        # The first script of the page, so that the module is on its way while Bonito's
        # own scripts and those of the app are loaded; behind what says how the page is to
        # be read (its character set has to come early in the file).
        parts = Bonito.Hyperscript.children(head)
        said = findlast(part -> part isa Bonito.Hyperscript.Node && Bonito.Hyperscript.tag(part) in ("meta", "title"), parts)
        insert!(parts, something(said, 0) + 1, boot_script(files, assets, program))
        Bonito.print_as_page(io, dom)
    finally
        close(still)
    end
    return nothing
end

"""
The page of `app` in the export of a site, which is where `Bonito.export_static` arrives
for each of its pages: [`Whisk.write_page`](@ref), with the module in the site's folder
and the program that serves the app of the page's route.
"""
function Bonito.page_html(io::IO, session::Session{<:SiteConnection}, app::App; options...)
    assets = session.asset_server
    connection = session.connection
    route = connection.routes[page_place(assets.current_dir, assets.folder)]
    return Whisk.write_page(io, app, assets, connection.files, connection.program(route); options...)
end

# --- the build ----------------------------------------------------------------------------

"The `Routes` of a site that is `site`, the last value of its script."
site_routes(site::App) = Routes("/" => site)
site_routes(site::Routes) = site
site_routes(site) = error("the last value of a site's script is an `App` or `Routes`, not a $(typeof(site))")

function Whisk.export_bonito_site(script::AbstractString, folder::AbstractString;
                                  project::AbstractString = Base.active_project(),
                                  builddir::AbstractString = Whisk.builddir(project), jobs::Integer = 3,
                                  part_size::Integer = 20 * 2^20, compiler::Bool = false, snapshot::Bool = true,
                                  bootstrap::Union{Nothing,AbstractString} = nothing)
    builddir = mkpath(abspath(builddir))
    site = mkpath(folder)
    # the script, natively: its apps make the still copies of the pages, and what it loads
    # is what its program depends on
    before = Set(keys(Base.loaded_modules))
    scope = Module(:WhiskSite)
    Core.eval(scope, :(include(file) = Base.include(@__MODULE__, file)))
    routes = site_routes(timed(() -> Base.include(scope, script), "the script is read"))
    if bootstrap !== nothing || !Sys.islinux() || Sys.ARCH !== :x86_64
        return export_wasm_app(site, routes, script; project, builddir, jobs, part_size, compiler, snapshot, bootstrap)
    end
    loaded = union!(named_packages(script), String[id.name for id in setdiff(keys(Base.loaded_modules), before)])
    packages = program_packages(builddir, script, project, loaded)
    environment = program_environment(builddir, project, packages)
    # first: serving the apps also makes Makie write its atlases, where it has none yet
    record_workloads(builddir, environment, last(last(packages)))
    files = build_module(site, builddir, environment; jobs, part_size, compiler, snapshot)
    pages = Dict(route_place(route, site) => route for route in keys(routes.routes))
    # Each reader continuing from the same snapshot needs their own random numbers.
    load = files.snapshot === nothing ? "using WhiskAppCompiled" : "import Random; Random.seed!()"
    program(route) = "$load; WhiskAppCompiled.serve($(repr(route)))"
    # (the script's packages were loaded after this function was called)
    timed(() -> Base.invokelatest(Bonito.export_static, site, routes; connection = SiteConnection(files, pages, program)),
          "the pages are written")
    return files
end

include("wasm_export.jl")

end # module WhiskBonitoExt
