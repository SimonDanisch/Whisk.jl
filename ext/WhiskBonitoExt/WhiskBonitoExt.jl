"""
The build behind `Whisk.export_site(script, folder)`: the Bonito apps of a script as a
static site with Julia in its pages.

The module of such a site is Julia with an entry point that evaluates text
(`Whisk.kernel()`) and package images. The script becomes a package for that, `WhiskApp`,
which reads it at top level; a second one, `WhiskAppCompiled`, holds what the apps were
seen to compile when Bonito served them natively to a page that is not there
(`Bonito.serve_workload`), and is what a page loads. Both are written to the build
directory and are part of an environment there: the project's own, with these two and
WhiskHost added, and Bonito's preference `wasm` set, so that every package is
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

"""
    program_packages(builddir, source, project, packages) -> [name => directory, ...]

Write the packages that load the staged app source and its recorded precompiles.

`WhiskApp` reads the script at its top level, into a module of its own. A script may load any package of its
project, the project itself if that is a package, and the standard libraries; the
package depends on those of them that are among `packages`, the names of what the script
loaded. (All of them would do as well, but every dependency is compiled for the module,
used or not.) `WhiskAppCompiled` gets `src/recorded.jl` from [`record_workloads`](@ref).
"""
function program_packages(builddir::AbstractString, source::AbstractString, project::AbstractString,
                          packages::Set{String})
    settings = TOML.parsefile(project)
    available = merge(standard_libraries(), get(settings, "deps", Dict{String,Any}()))
    haskey(settings, "name") && haskey(settings, "uuid") && (available[settings["name"]] = settings["uuid"])
    haskey(available, "Bonito") || error("Bonito is not a package of the project $project, which the site's program is built in")
    # Whisk builds modules and is no part of one
    dependencies = filter(((name, _),) -> name in packages && name != "Whisk", available)
    dependencies["Bonito"] = available["Bonito"]
    host = TOML.parsefile(joinpath(pkgdir(Whisk), "lib", "WhiskHost", "Project.toml"))["uuid"]
    "WhiskHost" in packages && (dependencies["WhiskHost"] = host)
    app = joinpath(builddir, "WhiskApp")
    write_changed(joinpath(app, "Project.toml"), sprint(io -> TOML.print(io, Dict{String,Any}(
        "name" => "WhiskApp", "uuid" => "6f0c2a1e-93b7-4e58-a5d4-1c7e2b9f4a60", "version" => "0.1.0",
        "deps" => dependencies))))
    write_changed(joinpath(app, "src", "WhiskApp.jl"), """
        # The staged source of the exported site.
        module WhiskApp

        import Bonito

        "The module the script is read into: what it defines stays apart from the names of this package."
        module Script end

        "The site of the script, its last value: an `App`, or `Routes`."
        const RESULT = Base.include(Script, joinpath(@__DIR__, "app", $(repr(basename(source)))))
        const SITE = isdefined(Script, :__whisk_exported_app__) ? Script.__whisk_exported_app__ : RESULT

        "The app at `route` of the site (a key of its `Routes`)."
        app(route::String) = app(SITE, route)
        app(site::Bonito.App, ::String) = site
        app(site::Bonito.Routes, route::String) = site.routes[route]

        "The apps of the site."
        apps() = SITE isa Bonito.App ? Bonito.App[SITE] : collect(values(SITE.routes))

        end # module WhiskApp
        """)
    compiled = joinpath(builddir, "WhiskAppCompiled")
    write_changed(joinpath(compiled, "Project.toml"), sprint(io -> TOML.print(io, Dict{String,Any}(
        "name" => "WhiskAppCompiled", "uuid" => "2b8d5c7f-4a16-4f0e-b3c9-8e1d6a2f7b05", "version" => "0.1.0",
        "deps" => Dict{String,Any}("WhiskApp" => "6f0c2a1e-93b7-4e58-a5d4-1c7e2b9f4a60",
                                   "WhiskHost" => host, "Bonito" => available["Bonito"])))))
    write_changed(joinpath(compiled, "src", "WhiskAppCompiled.jl"), """
        # The page entry point. Its image holds the
        # methods Julia compiled when Bonito served the apps natively.
        module WhiskAppCompiled

        using WhiskApp, WhiskHost
        import Bonito

        "Every loaded module under its name, for the types of the recorded methods."
        module Loaded end

        WhiskHost.compile_recorded(Loaded, joinpath(@__DIR__, "recorded.jl"))

        # Serve the app at `route` of the site to the page that hosts this module, until the page
        # is closed, Julia running where `runner` says (`Bonito.WasmRunner`). On the page's own
        # thread its session builds the page's DOM itself, with the page's functions
        # (`WhiskHost.JSFunction`).
        serve(route::String, runner::Bonito.WasmRunner = Bonito.WebWorker()) =
            Bonito.serve(WhiskApp.app(route), Bonito.WasmHost(WhiskHost); runner)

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
`wasm` set. Every package is then compiled for sessions whose frontend is the
page that hosts the module (`Bonito.WasmConnection`): a session made in the module is one
of its page, and what a package's precompile workload compiles for a session is what the
page runs.
"""
function wasm_preferences(project::AbstractString)
    preferences = Whisk.project_preferences(project)
    bonito = get!(Dict{String,Any}, preferences, "Bonito")
    bonito["wasm"] = true
    return preferences
end

"""
    program_environment(builddir, project, packages) -> project file

The environment the page is built in: that of `project`, with the same versions of
everything, the `packages` of the page's program and WhiskHost added, and the preferences
of [`wasm_preferences`](@ref). It is written to the build directory, where paths relative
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
    preferences_text = sprint(io -> TOML.print(io, wasm_preferences(project)))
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
    record_workloads(builddir, environment, compiled, runner; precompile_workload = nothing) -> recorded

Serve the apps natively, each to a page that is not there, with Bonito's precompile
workload (`Bonito.serve_workload`: the packages play their part of the page, and every
widget is operated as a reader operates it), as a page whose Julia runs as `runner` says
(`Bonito.WasmRunner`) serves them, and write the methods Julia compiled on the
way to `src/recorded.jl` of the package directory `compiled`, whose image they become part
of. The process runs in the page's environment, where Bonito's sessions are those of a
page (`wasm_preferences`), and loads the apps' package but not that one: what its image
already holds would not be compiled again, and so not be recorded.

What was recorded stays as it is while the apps are what they were, which is the case as
long as their package still has the compiled form the last recording left
(`still_compiled`). The run takes half a minute, and no two of them record quite the same:
what Julia compiles depends on how far the apps' tasks got. A file that differs has the
package compiled again, and with it the module linked and published again.
"""
function record_workloads(builddir::AbstractString, environment::AbstractString, compiled::AbstractString,
                          runner::Bonito.WasmRunner; precompile_workload = nothing)
    workload = write_changed(joinpath(builddir, "workload.jl"), "using WhiskApp, Bonito, WhiskHost\n")
    statement = workload_statement(runner, precompile_workload)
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

function workload_statement(runner, precompile_workload)
    hook = isnothing(precompile_workload) ? "nothing" : "getproperty(WhiskApp.Script, $(repr(precompile_workload)))"
    return "for app in WhiskApp.apps(); Bonito.serve_workload(app, " *
           runner_code(runner, "Bonito") * ", WhiskHost.JSFunction; precompile_workload = $hook); end"
end

"How the program of a page writes `runner`, a `Bonito.WasmRunner`, with `bonito` the name of Bonito there."
runner_code(runner::Bonito.WasmRunner, bonito::AbstractString) = "$bonito.$(nameof(typeof(runner)))()"

"What the page's `boot.js` is told about where Julia runs (`settings.thread`), and the functions it gives it."
page_thread(::Bonito.WebWorker, assets::Bonito.AssetFolder) = (; dataThread = "worker")
# on the page's own thread the page gives Julia Bonito's DOM functions
page_thread(::Bonito.MainThread, assets::Bonito.AssetFolder) =
    (; dataThread = "page", dataFunctions = Bonito.url(assets, Bonito.WasmDOMLib))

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
                      jobs::Integer, part_size::Integer, compiler::Bool, snapshot::Bool, files)
    wasm = timed("the module is built") do
        Whisk.build(Whisk.kernel(), builddir; exports = ["whisk_eval", "malloc", "free"],
                    trim = :no, jobs, packages = ["WhiskAppCompiled"],
                    files = [files; makie_atlases(Whisk.build_depot(builddir))],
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

"""
The script that starts Julia in a page (`boot.js`), with what it needs to know: where the
loader and the `files` of the module are, seen from the page, and the `program` it runs in
the module, where it runs as `runner` says.
"""
function boot_script(files::ModuleFiles, assets::Bonito.AssetFolder, program::AbstractString, runner::Bonito.WasmRunner)
    # from the page's folder to that of the site, where the module is
    up = join(splitpath(relpath(abspath(assets.folder), abspath(assets.current_dir))), '/') * "/"
    snapshot = files.snapshot
    from = snapshot === nothing ? (;) : (; dataMemory = up * snapshot.memory, dataMade = up * snapshot.made)
    return DOM.script(read(joinpath(@__DIR__, "boot.js"), String); type = "module", id = "whisk-boot",
                      dataLoader = up * "whisk.mjs", dataWasm = up * files.wasm, dataFiles = up * files.files,
                      dataProgram = String(program), from..., page_thread(runner, assets)...)
end

function Whisk.write_page(io::IO, app::App, assets::Bonito.AssetFolder, files::ModuleFiles, program::AbstractString;
                          runner::Bonito.WasmRunner = Bonito.WebWorker(), options...)
    # (a session of its own, with the connection that says there is none: WGLMakie draws
    # a figure into a page without Julia for `Bonito.NoConnection`)
    still = Session(Bonito.NoConnection(); asset_server = assets)
    still.title = app.title
    Bonito.set_metadata!(still, :wasm_export_preview, true)
    try
        dom = Bonito.session_dom(still, app; html_document = true, options...)
        head, _, _ = Bonito.find_head_body(dom)
        # The first script of the page, so that the module is on its way while Bonito's
        # own scripts and those of the app are loaded; behind what says how the page is to
        # be read (its character set has to come early in the file).
        parts = Bonito.Hyperscript.children(head)
        said = findlast(part -> part isa Bonito.Hyperscript.Node && Bonito.Hyperscript.tag(part) in ("meta", "title"), parts)
        insert!(parts, something(said, 0) + 1, boot_script(files, assets, program, runner))
        Bonito.print_as_page(io, dom)
    finally
        close(still)
    end
    return nothing
end

# --- the build ----------------------------------------------------------------------------

"The `Routes` of a site that is `site`, the last value of its script."
site_routes(site::App) = Routes("/" => site)
site_routes(site::Routes) = site
site_routes(site) = error("the last value of a site's script is an `App` or `Routes`, not a $(typeof(site))")

function Whisk.export_bonito_site(script::AbstractString, folder::AbstractString;
                                  compiler::Bool = false, jobs::Integer = 3, options...)
    scope = Module(:WhiskSite)
    Core.eval(scope, :(include(file) = Base.include(@__MODULE__, file)))
    routes = site_routes(timed(() -> Base.include(scope, script), "the script is read"))
    # (the script loaded the app's packages. This function runs in the world from before
    # that, where their methods do not exist, and a page is rendered with them)
    return Base.invokelatest(export_wasm_app, folder, routes, script; compiler, jobs, options...)
end

include("wasm_export.jl")
include("recorded_graph.jl")

end # module WhiskBonitoExt
