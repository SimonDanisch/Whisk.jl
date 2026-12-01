"""
The build behind `Bonito.export_static(folder, routes; connection = WhiskConnection())`:
the Bonito apps of a script as a static site with Julia in its pages.

The module of such a site is Julia with an entry point that evaluates text
(`Whisk.kernel()`) and package images. The script becomes a package for that, `WhiskApp`,
which reads it at top level; a second one, `WhiskAppCompiled`, holds what the apps were
seen to compile when they were operated natively (`WhiskBonito.interact`) and is what a
page loads. Both are written to the build directory and are part of an environment
there, the project's own with these two added.
"""
module WhiskBonitoExt

using Whisk, WhiskBonito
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

Write the two packages that make the program of the pages of `script`, a file of the
project `project`.

`WhiskApp` reads the script at its top level. A script may load any package of its
project, the project itself if that is a package, and the standard libraries; the
package depends on those of them that are among `loaded`, the packages the script had
loaded when it exported its apps. (All of them would do as well, but every dependency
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
    # (Lava compiles kernels for GPUs: the ones the apps need are compiled with their package)
    kernels = any(id -> id.name == "Lava", loaded)
    dependencies = filter(((name, uuid),) -> uuid in uuids, available)
    app = joinpath(builddir, "WhiskApp")
    write_changed(joinpath(app, "Project.toml"), sprint(io -> TOML.print(io, Dict{String,Any}(
        "name" => "WhiskApp", "uuid" => "6f0c2a1e-93b7-4e58-a5d4-1c7e2b9f4a60", "version" => "0.1.0",
        "deps" => dependencies))))
    write_changed(joinpath(app, "src", "WhiskApp.jl"), """
        # Written by the export of $script (WhiskBonito): that file as the program of a site.
        module WhiskApp

        using WhiskBonito

        "The apps that the script exports, by their places in the site."
        const APPS = WhiskBonito.exported_apps(@__MODULE__, $(repr(script)))

        end # module WhiskApp
        """)
    compiled = joinpath(builddir, "WhiskAppCompiled")
    write_changed(joinpath(compiled, "Project.toml"), sprint(io -> TOML.print(io, Dict{String,Any}(
        "name" => "WhiskAppCompiled", "uuid" => "2b8d5c7f-4a16-4f0e-b3c9-8e1d6a2f7b05", "version" => "0.1.0",
        "deps" => Dict{String,Any}("WhiskApp" => "6f0c2a1e-93b7-4e58-a5d4-1c7e2b9f4a60",
                                   "WhiskBonito" => dependencies["WhiskBonito"])))))
    write_changed(joinpath(compiled, "src", "WhiskAppCompiled.jl"), """
        # Written by the export of $script (WhiskBonito): what a page loads. Its image
        # holds the methods Julia compiled when the apps were operated natively.
        module WhiskAppCompiled

        using WhiskApp, WhiskBonito

        "Every loaded module under its name, for the types of the recorded methods."
        module Loaded end

        WhiskBonito.compile_recorded(Loaded, joinpath(@__DIR__, "recorded.jl"))
        $(kernels ? "# the GPU kernels the apps needed when they were operated in a page\n        WhiskBonito.compile_kernels(joinpath(@__DIR__, \"kernels.bin\"))" : "")

        "Serve the app at `place` of the site to the page that hosts this module, until the page is closed."
        serve(place::String) = WhiskBonito.serve_page(WhiskApp.APPS[place])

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
    record_interactions(builddir, environment, compiled; browser = false, kernels = false) -> recorded

Open the apps natively, each with a page that is not there, do what a reader can do
(`WhiskBonito.interact`), and write the methods Julia compiled on the way to
`src/recorded.jl` of the package directory `compiled`, whose image they become part
of. The process loads the apps' package but not that one: what its image already holds
would not be compiled again, and so not be recorded.

With `browser` the page is there: the process starts a browser that is not shown
(`WhiskBonito.browser`, which takes ElectronCall in the environment) on the page of a
`WhiskBonito.PageHost`, and the apps are operated in it. With `kernels` the GPU kernels
that the apps looked up on the way are written to `src/kernels.bin` next to the methods
(`WhiskBonito.record_kernels`).

What was recorded stays as it is while the apps are what they were, which is the case
as long as their package still has the compiled form the last recording left
(`still_compiled`). The run takes half a minute, and no two of them record quite the
same: what Julia compiles depends on how far the apps' tasks got. A file that differs
has the package compiled again, and with it the module linked and published again.
"""
function record_interactions(builddir::AbstractString, environment::AbstractString, compiled::AbstractString;
                             browser::Bool = false, kernels::Bool = false)
    workload = write_changed(joinpath(builddir, "workload.jl"), browser ? """
        using WhiskApp, WhiskBonito, ElectronCall
        const WHISK_HOST = WhiskBonito.PageHost()
        const WHISK_BROWSER = WhiskBonito.browser(WhiskBonito.page_url(WHISK_HOST))
        """ : "using WhiskApp, WhiskBonito\n")
    # a statement at top level: inside a function the compiler would make one piece of
    # code of it and of what it calls, which no other caller could use
    statement = "for place in sort!(collect(keys(WhiskApp.APPS))); WhiskBonito.exercise(WhiskBonito.interact, WhiskApp.APPS[place]$(browser ? ", WHISK_HOST" : "")); end"
    # (evaluated at top level all the same, within what notes the kernels)
    kernels && (statement = "WhiskBonito.record_kernels(() -> Core.eval(Main, Meta.parse($(repr(statement)))), $(repr(joinpath(compiled, "src", "kernels.bin"))))")
    browser && (statement *= "; close(WHISK_BROWSER); close(WHISK_HOST)")
    recorded = joinpath(compiled, "src", "recorded.jl")
    # what the recording was made with, next to the apps themselves
    made_with = statement * "\n" * read(joinpath(pkgdir(Whisk), "src", "buildscript", "compiled.jl"), String)
    stamp = joinpath(builddir, "workload", "recorded-with")
    # (with the kernels, if they are recorded as well)
    written = isfile(recorded) && (!kernels || isfile(joinpath(compiled, "src", "kernels.bin")))
    written && isfile(stamp) && read(stamp, String) == made_with && still_compiled(environment, "WhiskApp") &&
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

function WhiskBonito.build_site(folder::AbstractString, script::AbstractString;
                                loaded::Vector{Base.PkgId}, project::AbstractString = Base.active_project(),
                                builddir::AbstractString = Whisk.builddir(project), jobs::Integer = 3,
                                part_size::Integer = 20 * 2^20, compiler::Bool = false, snapshot::Bool = true,
                                browser::Bool = false)
    builddir = mkpath(abspath(builddir))
    packages = program_packages(builddir, abspath(script), project, loaded)
    environment = program_environment(builddir, project, packages)
    # first: operating the apps also makes Makie write its atlases, where it has none yet
    record_interactions(builddir, environment, last(last(packages));
                        browser, kernels = browser && any(id -> id.name == "Lava", loaded))
    wasm = timed("the module is built") do
        Whisk.build(Whisk.kernel(), builddir; exports = ["whisk_eval", "malloc", "free"],
                    trim = :no, jobs, packages = ["WhiskAppCompiled"], files = makie_atlases(Whisk.build_depot(builddir)),
                    project = environment,
                    compiler)
    end
    site = mkpath(abspath(folder))
    cp(Whisk.loader(), joinpath(site, "whisk.mjs"); force = true)
    # Most of what a page does before it shows its app is loading the apps' packages:
    # with a snapshot that is done here, once, and the pages continue from there.
    files = if snapshot
        started = timed(() -> Whisk.snapshot(wasm, "using WhiskAppCompiled; GC.gc()"), "the module is run up to its snapshot")
        names = timed(() -> Whisk.publish(started, site; part_size), "the module is written to the site")
        WhiskBonito.ModuleFiles(names.wasm, names.files, (memory = names.memory, made = names.made))
    else
        timed("the module is written to the site") do
            WhiskBonito.ModuleFiles(basename(Whisk.publish(wasm, site; part_size)),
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

end # module WhiskBonitoExt
