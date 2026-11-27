# Build the page of a BonitoBook notebook that runs in the browser, without a server.
#
#     include("examples/bonitobook/build.jl")
#     build_book_page("site")
#
# Then serve the directory `site` with any static file server (GitHub Pages will do: no
# file is larger than 20 MB) and open it in a browser with JavaScript Promise
# Integration (Chromium 137 or newer). Bonito, WGLMakie and BonitoBook must be part of
# the active project.

using Whisk

"The texture atlases Makie keeps in its scratch space: glyphs it would otherwise render at startup."
function makie_atlases()
    scratch = joinpath(first(DEPOT_PATH), "scratchspaces", "ee78f7c6-11fb-53f2-987a-cfe4a2b5a57a", "makie")
    isdir(scratch) || return String[]
    return [joinpath(scratch, name) for name in readdir(scratch) if endswith(name, ".bin")]
end

"""
    build_book_page(site; builddir = site * "-build", notebook = "demo.md", jobs = 3,
                    part_size = 20 * 2^20) -> site

Build the page into the directory `site`, ready for a static host: `index.html`, the
loader `whisk.mjs`, and the module and the files it reads (which include `notebook`),
both compressed and in parts of at most `part_size` bytes (see `Whisk.publish`): 173 MB
and 51 MB in all.

The module is Julia with its interpreter (`kernel.jl`) and the package images of
Bonito, WGLMakie and BonitoBook, 834 MB before compression. The first build
precompiles some 330 packages and compiles each of them to WebAssembly, which takes
about 12 minutes. `builddir` keeps what later builds reuse.
"""
function build_book_page(site::AbstractString; builddir::AbstractString = site * "-build",
                         notebook::AbstractString = joinpath(@__DIR__, "demo.md"), jobs::Integer = 3,
                         part_size::Integer = 20 * 2^20)
    bonitobook = dirname(dirname(Base.find_package("BonitoBook")))
    files = [
        # BonitoBook reads its assets and templates at run time, next to its sources
        joinpath(bonitobook, "src"), joinpath(bonitobook, "plugins"),
        makie_atlases()...,
        joinpath(@__DIR__, "book.jl") => "/app/book.jl",
        joinpath(@__DIR__, "..", "bonito", "connection.jl") => "/app/connection.jl",
        notebook => "/book/demo.md",
    ]
    wasm = Whisk.build(joinpath(@__DIR__, "kernel.jl"), mkpath(builddir); exports = ["whisk_eval", "malloc", "free"],
                       trim = :no, jobs, packages = ["Bonito", "WGLMakie", "BonitoBook"], files)
    mkpath(site)
    Whisk.publish(wasm, site; part_size)
    Whisk.publish(first(splitext(wasm)) * ".tar", site; part_size)
    cp(joinpath(@__DIR__, "index.html"), joinpath(site, "index.html"); force = true)
    cp(joinpath(pkgdir(Whisk), "js", "whisk.mjs"), joinpath(site, "whisk.mjs"); force = true)
    return site
end
