"""
The build behind `Bonito.export_static(file, app; connection = WhiskConnection())`:
a Bonito app, defined by a script, as a static page with Julia in it.

The module of such a page is Julia with an entry point that evaluates text
(`Whisk.kernel()`) and package images. The script becomes a package for that, `WhiskApp`,
which reads it at top level; a second one, `WhiskAppCompiled`, holds what the app was
seen to compile when it was operated natively (`WhiskBonito.interact`) and is what the
page loads. Both are written to the build directory and are part of an environment
there, the project's own with these two added.
"""
module WhiskBonitoExt

using Whisk, WhiskBonito
using Bonito: Bonito, App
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
    program_packages(builddir, script, project, loaded) -> [name => directory, ...]

Write the two packages that make the program of a page of `script`, a file of the
project `project`.

`WhiskApp` reads the script at its top level. A script may load any package of its
project, the project itself if that is a package, and the standard libraries; the
package depends on those of them that are among `loaded`, the packages the script had
loaded when it exported its app. (All of them would do as well, but every dependency
is compiled for the module, used or not.) `WhiskAppCompiled` gets `src/recorded.jl`
from [`record_interactions`](@ref).
"""
function program_packages(builddir::AbstractString, script::AbstractString, project::AbstractString,
                          loaded::Vector{Base.PkgId})
    settings = TOML.parsefile(project)
    available = merge(standard_libraries(), get(settings, "deps", Dict{String,Any}()))
    haskey(settings, "name") && haskey(settings, "uuid") && (available[settings["name"]] = settings["uuid"])
    haskey(available, "WhiskBonito") || error("WhiskBonito is not a package of the project $project, which the page's program is built in")
    # Whisk builds modules and is no part of one
    uuids = Set(string(id.uuid) for id in loaded if id.uuid !== nothing && id.name != "Whisk")
    dependencies = filter(((name, uuid),) -> uuid in uuids, available)
    app = joinpath(builddir, "WhiskApp")
    write_changed(joinpath(app, "Project.toml"), sprint(io -> TOML.print(io, Dict{String,Any}(
        "name" => "WhiskApp", "uuid" => "6f0c2a1e-93b7-4e58-a5d4-1c7e2b9f4a60", "version" => "0.1.0",
        "deps" => dependencies))))
    write_changed(joinpath(app, "src", "WhiskApp.jl"), """
        # Written by the export of $script (WhiskBonito): that file as the program of a page.
        module WhiskApp

        using WhiskBonito

        "The app that the script exports."
        const APP = WhiskBonito.exported_app(@__MODULE__, $(repr(script)))

        end # module WhiskApp
        """)
    compiled = joinpath(builddir, "WhiskAppCompiled")
    write_changed(joinpath(compiled, "Project.toml"), sprint(io -> TOML.print(io, Dict{String,Any}(
        "name" => "WhiskAppCompiled", "uuid" => "2b8d5c7f-4a16-4f0e-b3c9-8e1d6a2f7b05", "version" => "0.1.0",
        "deps" => Dict{String,Any}("WhiskApp" => "6f0c2a1e-93b7-4e58-a5d4-1c7e2b9f4a60",
                                   "WhiskBonito" => dependencies["WhiskBonito"])))))
    write_changed(joinpath(compiled, "src", "WhiskAppCompiled.jl"), """
        # Written by the export of $script (WhiskBonito): what the page loads. Its image
        # holds the methods Julia compiled when the app was operated natively.
        module WhiskAppCompiled

        using WhiskApp, WhiskBonito

        "Every loaded module under its name, for the types of the recorded methods."
        module Loaded end

        WhiskBonito.compile_recorded(Loaded, joinpath(@__DIR__, "recorded.jl"))

        "Serve the app to the page that hosts this module, until the page is closed."
        serve() = WhiskBonito.serve_page(WhiskApp.APP)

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
    program_environment(builddir, project, packages) -> project file

The environment the page is built in: that of `project`, with the same versions of
everything, and the `packages` of the page's program added. It is written to the build
directory, where paths relative to the project have to be absolute, and Pkg resolves
it, which adds the new packages to the manifest. Nothing is done while the project,
its manifest and the packages' own project files are what they were.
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
    for (name, directory) in packages
        dependencies[name] = TOML.parsefile(joinpath(directory, "Project.toml"))["uuid"]
        sources[name] = Dict{String,Any}("path" => directory)
    end
    project_text = sprint(io -> TOML.print(io, Dict{String,Any}("deps" => dependencies, "sources" => sources)))
    manifest = Base.project_file_manifest_path(project)
    manifest === nothing && error("the project $project has no manifest: instantiate it before exporting an app")
    manifest_text = sprint(io -> TOML.print(io, absolute_paths(TOML.parsefile(manifest), dirname(manifest))))
    inputs = join([project_text, manifest_text, (read(joinpath(directory, "Project.toml"), String) for (_, directory) in packages)...], "\n\n")
    environment = mkpath(joinpath(builddir, "environment"))
    stamp = joinpath(environment, "made-from")
    target = joinpath(environment, "Project.toml")
    isfile(stamp) && read(stamp, String) == inputs && return target
    rm(stamp; force = true)
    write(target, project_text)
    write(joinpath(environment, basename(manifest)), manifest_text)
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    resolve = addenv(`$julia --startup-file=no --history-file=no --project=$environment -e 'using Pkg; Pkg.resolve()'`,
                     "JULIA_PKG_PRECOMPILE_AUTO" => "0", "JULIA_PKG_OFFLINE" => "true")
    success(run(ignorestatus(resolve))) ||
        error("the environment of the page, $environment, could not be resolved (Pkg's messages are above)")
    write(stamp, inputs)
    return target
end

"""
    record_interactions(builddir, environment, compiled) -> recorded

Open the app natively with a page that is not there, do what a reader can do
(`WhiskBonito.interact`), and write the methods Julia compiled on the way to
`src/recorded.jl` of the package directory `compiled`, whose image they become part
of. The process loads the app's package but not that one: what its image already holds
would not be compiled again, and so not be recorded. The file is only written when it
changes: a new one makes Julia precompile the package again.
"""
function record_interactions(builddir::AbstractString, environment::AbstractString, compiled::AbstractString)
    workload = write_changed(joinpath(builddir, "workload.jl"), "using WhiskApp, WhiskBonito\n")
    # a statement at top level: inside a function the compiler would make one piece of
    # code of it and of what it calls, which no other caller could use
    statements = Whisk.observe_compilation(workload, joinpath(builddir, "workload"),
                                           "WhiskBonito.exercise(WhiskBonito.interact, WhiskApp.APP)"; project = environment)
    # the order in which Julia compiles is not always the same
    return write_changed(joinpath(compiled, "src", "recorded.jl"), join(sort!(unique!(readlines(statements))), '\n') * '\n')
end

"The texture atlases Makie keeps in its scratch space: glyphs it would otherwise render when the page starts."
function makie_atlases()
    scratch = joinpath(first(DEPOT_PATH), "scratchspaces", "ee78f7c6-11fb-53f2-987a-cfe4a2b5a57a", "makie")
    isdir(scratch) || return String[]
    return [joinpath(scratch, name) for name in readdir(scratch) if endswith(name, ".bin")]
end

function WhiskBonito.build_page(html_file::AbstractString, script::AbstractString, app::App;
                                loaded::Vector{Base.PkgId}, project::AbstractString = Base.active_project(),
                                builddir::AbstractString = Whisk.builddir(project), jobs::Integer = 3,
                                part_size::Integer = 20 * 2^20, compiler::Bool = false, preview::Bool = true,
                                snapshot::Bool = true)
    builddir = mkpath(abspath(builddir))
    packages = program_packages(builddir, abspath(script), project, loaded)
    environment = program_environment(builddir, project, packages)
    # first: operating the app also makes Makie write its atlases, where it has none yet
    record_interactions(builddir, environment, last(last(packages)))
    wasm = Whisk.build(Whisk.kernel(), builddir; exports = ["whisk_eval", "malloc", "free"],
                       trim = :no, jobs, packages = ["WhiskAppCompiled"], files = makie_atlases(), project = environment,
                       compiler)
    site = mkpath(dirname(abspath(html_file)))
    # (what an earlier export left of the module, which may have been in another form)
    name = first(splitext(basename(wasm)))
    foreach(file -> startswith(file, name * ".") && rm(joinpath(site, file)), readdir(site))
    # Most of what a page does before it shows the app is loading the app's packages:
    # with a snapshot that is done here, once, and the page continues from there.
    if snapshot
        started = Whisk.snapshot(wasm, "using WhiskAppCompiled; GC.gc()")
        names = Whisk.publish(started, site; part_size)
        from = "{ memory: parts('$(names.memory)'), made: '$(names.made)' }"
        # (every page continues from the same state: its random numbers have to be its own)
        program = "import Random; Random.seed!(); WhiskAppCompiled.serve()"
    else
        names = (wasm = basename(Whisk.publish(wasm, site; part_size)),
                 files = basename(Whisk.publish(first(splitext(wasm)) * ".tar", site; part_size)))
        from = "undefined"
        program = "using WhiskAppCompiled; WhiskAppCompiled.serve()"
    end
    # The page as it is without Julia, to look at until Julia has started: Bonito's own
    # export of it, one file with everything in it.
    preview && Bonito.export_static(joinpath(site, "preview.html"), app)
    frame = """<iframe id="preview" src="preview.html" title="A still copy of the page, shown while Julia loads"></iframe>"""
    title = replace(app.title, '&' => "&amp;", '<' => "&lt;", '>' => "&gt;")
    page = replace(read(joinpath(@__DIR__, "page.html"), String),
                   "__TITLE__" => title, "__PROGRAM__" => program,
                   "__WASM__" => names.wasm, "__FILES__" => names.files, "__SNAPSHOT__" => from,
                   "__LAYOUT__" => (preview ? "preview" : "plain"), "__PREVIEW__" => (preview ? frame : ""))
    write(html_file, page)
    cp(Whisk.loader(), joinpath(site, "whisk.mjs"); force = true)
    return html_file
end

end # module WhiskBonitoExt
