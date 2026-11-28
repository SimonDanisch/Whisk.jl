# Build the page of a Bonito app whose Julia side runs in the browser.
#
#     include("examples/bonito/build.jl")
#     build_bonito_page("site")
#
# Then serve the directory with any static file server and open it in a browser with
# JavaScript Promise Integration (Chromium 137 or newer). Bonito and the packages
# lib/WhiskHost and lib/WhiskBonito of this repository must be part of the active
# project.

using Whisk

"""
    build_bonito_page(outdir; jobs = 3) -> outdir

Build `app.jl` into `outdir`: `index.html`, the loader `whisk.mjs`, the module
`app.wasm` (about 400 MB, 3.5 minutes) and the files it reads, `app.tar`.
"""
function build_bonito_page(outdir::AbstractString; jobs::Integer = 3)
    mkpath(outdir)
    # the warm-up serves the app once to a page that is not there: what that compiles
    # natively is compiled into the module
    Whisk.build(joinpath(@__DIR__, "app.jl"), outdir; exports = ["bonito_serve", "malloc", "free"],
                trim = :no, jobs, warmup = "WhiskBonito.exercise(demo_app())")
    cp(joinpath(@__DIR__, "index.html"), joinpath(outdir, "index.html"); force = true)
    cp(joinpath(pkgdir(Whisk), "js", "whisk.mjs"), joinpath(outdir, "whisk.mjs"); force = true)
    return outdir
end
