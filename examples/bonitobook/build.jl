# Build the page of a BonitoBook notebook that runs in the browser, without a server.
# In the environment next to this file (`julia --project=examples/bonitobook`, after
# `Pkg.instantiate()`):
#
#     include("examples/bonitobook/build.jl")
#     build_book_page("site")
#
# Then serve the directory `site` with any static file server (GitHub Pages will do: no
# file is larger than 20 MB) and open it in a browser with JavaScript Promise
# Integration (Chromium 137 or newer). The workflow `.github/workflows/pages.yml` does
# this for https://simondanisch.github.io/Whisk.jl/bonitobook/.
#
# Any other project works as well if it has Bonito, WGLMakie, BonitoBook and the
# packages of this repository that the page uses: lib/WhiskHost, lib/WhiskBonito and
# BookPage, next to this file.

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
                    part_size = 20 * 2^20) -> site

Build the page into the directory `site`, ready for a static host: `index.html`, the
loader `whisk.mjs`, and the module and the files it reads (which include `notebook`),
both compressed and in parts of at most `part_size` bytes (see `Whisk.publish`): 173 MB
and 51 MB in all.

The module is Julia with its interpreter (`kernel.jl`) and the package images of
Bonito, WGLMakie, BonitoBook and of the page's own program, `BookPage`: 834 MB before
compression. The first build precompiles some 330 packages and compiles each of them
to WebAssembly, which takes about 12 minutes. `builddir` keeps what later builds reuse.

What the page's notebooks do is compiled into the module: `workload.jl` runs them
natively first, Julia records the methods it compiles for them, and `BookPage` compiles
those into its package image.
"""
function build_book_page(site::AbstractString; builddir::AbstractString = site * "-build",
                         notebook::AbstractString = joinpath(@__DIR__, "demo.md"), jobs::Integer = 3,
                         part_size::Integer = 20 * 2^20)
    # first: running the notebooks also makes Makie write the atlases, where it has none yet
    record_workload(mkpath(builddir))
    bonitobook = package_directory("BonitoBook")
    files = [
        # BonitoBook reads its assets and templates at run time, next to its sources,
        # and its widgets (BonitoWidgets) their scripts
        joinpath(bonitobook, "src"), joinpath(bonitobook, "plugins"),
        joinpath(package_directory("BonitoBook", "BonitoWidgets"), "assets"),
        makie_atlases()...,
        notebook => "/book/demo.md",
    ]
    wasm = Whisk.build(joinpath(@__DIR__, "kernel.jl"), builddir; exports = ["whisk_eval", "malloc", "free"],
                       trim = :no, jobs, packages = ["Bonito", "WGLMakie", "BonitoBook", "BookPage"], files)
    mkpath(site)
    Whisk.publish(wasm, site; part_size)
    Whisk.publish(first(splitext(wasm)) * ".tar", site; part_size)
    cp(joinpath(@__DIR__, "index.html"), joinpath(site, "index.html"); force = true)
    cp(Whisk.loader(), joinpath(site, "whisk.mjs"); force = true)
    return site
end
