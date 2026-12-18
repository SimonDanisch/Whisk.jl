# Sites of Bonito apps with Julia in their pages. The build is Whisk's Bonito extension
# (ext/WhiskBonitoExt): what is here is what can be named without Bonito loaded.

"Bonito, which the build of a site loads from the project of the apps' script."
const BONITO = Base.PkgId(Base.UUID("824d6782-a2ef-11e9-3a09-e5662e0c26f8"), "Bonito")

"""
    Compiler(; trimmed = false)

Select Whisk as the backend for `WASMSession`. Set `trimmed = true` to compile
the app's declared widget graph into a trimmed Julia image.
"""
struct Compiler{Trimmed} end

Compiler(; trimmed::Bool = false) = Compiler{trimmed}()

"""
    WasmTargetCompiler(; optimize = false)

Select WasmTarget for the recorded widget graph. Load WasmTarget to enable
this adapter. `optimize` is passed to `WasmTarget.compile_multi`.
"""
Base.@kwdef struct WasmTargetCompiler
    optimize::Union{Bool,Symbol} = false
end

"""
    WASMSession([source]; backend = Whisk.Compiler(), options...)

Build a static Bonito site that runs its Julia callbacks in the browser:
`Bonito.export_static(folder, app; connection = Whisk.WASMSession())`.
The app must be reproducible from Julia source. Use `source` for a file that returns
the app or routes, or omit it when the file defining the app calls `export_static`.
Use `files` to bundle pairs of host paths and absolute paths in the browser's
filesystem. Use `packages` to name packages the source loads dynamically. The
other options are `bootstrap`, `builddir`, `project`, `jobs`, `part_size`,
`snapshot`, and `compiler`. Defaults include a snapshot and the Julia compiler.

Choose `Whisk.Compiler(trimmed = true)`, `WasmCodegen.Config()`, or
`Whisk.WasmTargetCompiler()` to compile the widget graph of a single app.
Use `Bonito.record_states(session, dom; outputs)` to declare the compiled
outputs. The graph supports acyclic `map` dependencies, `Int32` widget inputs,
and `Int32` or `Vector{Float32}` outputs. The WasmCodegen backend requires
WasmCodegen in the app project. The trimmed backend uses named callbacks in a
standalone model module so the compiled graph can leave the UI packages out.
The default `Whisk.Compiler()` runs the full app.

Pass `precompile_workload = warmup!` to `Bonito.export_static` to run a named
function from the app source after the default widget workload. The function
receives the live recording session. Whisk records the Julia methods it uses
and includes their precompiles in the module.
"""
struct WASMSession{Options<:NamedTuple}
    source::Union{Nothing,String}
    options::Options
end

WASMSession(source::AbstractString; options...) = WASMSession(abspath(source), (; options...))
WASMSession(; source::Union{Nothing,AbstractString} = nothing, options...) =
    WASMSession(isnothing(source) ? nothing : abspath(source), (; options...))

function compile_recorded(backend, program, source, output; options...)
    throw(ArgumentError("unsupported compiler $(typeof(backend)); load the package for the selected compiler"))
end

"""
    export_site(script, folder; compiler = false, snapshot = true, jobs = 3,
                part_size = 20 * 2^20, builddir = nothing, project = Base.active_project(),
                runner = Bonito.WebWorker())

Write the Bonito apps of `script` to `folder` as a site with Julia in its pages: no server,
and still Julia behind every page. The Julia side of the apps, their observables and what
reacts to them, runs in the page, in a WebAssembly module, which is written to the folder
with the files it reads, compressed and in parts that any static host serves. The pages of
a site share the module.

`script` is a plain Bonito app file: its last value is an `App`, the site's only page, or
`Routes`, a page for each route. Nothing in it is about Whisk:

    # app.jl
    using Bonito
    App() do
        slider = Bonito.Slider(1:10)
        DOM.div(slider, map(value -> "value: \$value", slider.value))
    end

    julia --project -e 'using Whisk; Whisk.export_site("app.jl", "site")'

The project (`project`) is the script's: the packages it loads are taken from there, and it
needs Bonito. Whisk only has to be loadable.

The script becomes the program of the site: it is read once more while the module is built,
into a package of its own, so what it computes at top level is computed then and is part of
the module.

A module cannot compile anything once it runs. So the build serves every app natively to a
page that is not there, with Bonito's own precompile workload (`Bonito.serve_workload`):
what a package puts into a page plays the page's part for it (a figure of WGLMakie is shown
and gets the mouse), every widget of the app is operated as a reader operates it, and what
Julia compiled for that is compiled into the module.

Until Julia has started, a page is what Bonito exports without a connection: it looks like
the app and does not answer. It is shown paled, with the progress of the download below it,
and the app replaces it when Julia has rendered it.

The pages start from a snapshot: the build runs the module once (in Electron's Node, which
`Electron_jll` brings) up to where the apps' packages are loaded, and a page continues from
that state, which saves it the seconds that loading them takes. `snapshot = false` builds
pages that load them themselves.

`compiler = true` puts Julia's compiler into the module: code that the build did not see is
then compiled in the page, where it is interpreted otherwise.

`runner` is where a page runs its Julia (a `Bonito.WasmRunner`): in a Web Worker
(`Bonito.WebWorker()`), which keeps the page answering while Julia computes, or on the
page's own thread (`Bonito.MainThread()`), where Julia builds the page's DOM itself with
nothing between them, and the page waits while Julia computes.

`builddir` holds a cache for each app source (by default in the first depot, under the
project's cache directory). The first build compiles every package the apps load to WebAssembly,
which takes minutes; later ones only what changed. `jobs` is how many packages are compiled
at a time, `part_size` the size of the parts in bytes.
"""
function export_site(script::AbstractString, folder::AbstractString; options...)
    # the build's half that knows Bonito is an extension, and Bonito comes from the project
    Base.require(BONITO)
    return Base.invokelatest(export_bonito_site, abspath(script), abspath(folder); options...)
end

"The build behind [`export_site`](@ref), defined by Whisk's Bonito extension."
function export_bonito_site end

"""
    ModuleFiles(wasm, files, snapshot)

The files of a site's module, as the build wrote them to the folder of the site
([`publish`](@ref)): the lists of the parts of the module and of its files, and of the
memory it starts from if it starts from a snapshot, with what the host had made for it
(`(; memory, made)`, or `nothing`).
"""
struct ModuleFiles
    wasm::String
    files::String
    snapshot::Union{Nothing,@NamedTuple{memory::String, made::String}}
end

"""
    write_page(io, app, assets, files::ModuleFiles, program; runner = Bonito.WebWorker(), options...)

Write the page of the Bonito app `app` for a site whose module is in the folder of
`assets`, a `Bonito.AssetFolder` whose current directory is the page's, as `files` say.

The page is what Bonito exports without a connection, since that is what it is until
Julia runs: a still copy of the app, figures included. Added to it is the script that
starts Julia from the module, runs `program` in it, and lets the page that the program
renders replace the copy. `program` is Julia code that serves the app to the page hosting
the module (`Bonito.serve(app, Bonito.WasmHost(WhiskHost); runner)`) for as long as the page is open, in
a Web Worker or on the page's own thread (`runner`, see [`export_site`](@ref)).

[`export_site`](@ref) writes its pages with this. A module that is built in another way
gets its page here as well (examples/bonitobook). With Bonito loaded.
"""
function write_page end
