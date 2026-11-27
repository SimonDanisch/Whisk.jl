# A notebook page whose cells are evaluated in the browser: the whole Julia system image
# as one WebAssembly module, running in a worker.
#
#     include("examples/notebook/build.jl")
#     build_notebook("site"; packages = ["Dates", "Statistics"])
#
# Then serve the directory with any static file server (`python3 -m http.server`) and
# open it in a browser with JavaScript Promise Integration (Chromium 137 or newer).

using Whisk

"""
    build_notebook(outdir; packages = String[], warmup = "", jobs = 3) -> outdir

Build the page into `outdir`: `index.html`, the loader `whisk.mjs`, the module
`cell.wasm` and the files it reads, `cell.tar`.

`packages` are loaded into the image, so that `using` them in a cell takes no time;
they must be part of the active project. Any other package the project has installed is
not available in the page; the standard libraries are, loaded from source on first use.

`warmup` is code a user of the notebook is likely to run, written as top-level
statements. What Julia compiles for it is compiled into the module; everything else
runs in the interpreter. See `Whisk.build` for `jobs`.
"""
function build_notebook(outdir::AbstractString; packages::AbstractVector{<:AbstractString} = String[],
                        warmup::AbstractString = "", jobs::Integer = 3)
    mkpath(outdir)
    cell = joinpath(pkgdir(Whisk), "test", "apps", "cell.jl")
    mktempdir() do build
        # the program: the packages, then the function that evaluates a cell
        program = joinpath(build, "cell.jl")
        write(program, join(("using $package\n" for package in packages)), "include($(repr(cell)))\n")
        Whisk.build(program, build; exports = ["whisk_eval", "malloc", "free"], trim = :no, warmup, jobs)
        for name in ("cell.wasm", "cell.tar")
            cp(joinpath(build, name), joinpath(outdir, name); force = true)
        end
    end
    cp(joinpath(@__DIR__, "index.html"), joinpath(outdir, "index.html"); force = true)
    cp(joinpath(pkgdir(Whisk), "js", "whisk.mjs"), joinpath(outdir, "whisk.mjs"); force = true)
    return outdir
end
