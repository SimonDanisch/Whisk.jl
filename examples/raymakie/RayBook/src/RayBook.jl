"""
    RayBook

The Julia program of the RayMakie page (examples/raymakie): a BonitoBook notebook whose
figures RayMakie draws on the GPU of the page that hosts the module.

    using RayBook
    serve_book("/book/demo.md")        # until the page is closed

It is a package so that it has a package image, which holds what the page's notebook
was seen to need when it was run natively in a page with a GPU (`../workload.jl`): the
methods Julia compiled (`recorded.jl`), the GPU kernels (`kernels.bin`) and the shaders
its device handed the page (`shaders.bin`). The files are written by `../build.jl`. What
they cover runs compiled in the page, and a kernel or shader among them is found where
the page would make it itself.
"""
module RayBook

using Bonito, BonitoBook, RayMakie, Hikari, GeometryBasics, WhiskBonito
import Makie, Mantle, Serialization

export serve_book

"""
    serve_book(path; quiet = 60)

Open the notebook at `path`, run its cells, and serve it to the page that hosts this
module, until the page is closed. The cells run before the page is rendered: a reader
finds the figures and not a list of code to run.
"""
function serve_book(path::AbstractString; quiet::Real = 60)
    # Julia's collector rests while the page starts, for `quiet` seconds: a collection
    # goes through everything the module has loaded, and starting the figures brought on
    # enough of them to take a third of the time (measured: 45 s with, 29 s without).
    GC.enable(false)
    Timer(_ -> GC.enable(true), quiet)
    book = BonitoBook.create_book(path)
    BonitoBook.run_all!(book)
    WhiskBonito.serve_page(App(() -> book; title = first(splitext(basename(path)))))
    return nothing
end

"Every loaded module under its name, for the types of the recorded methods (`WhiskBonito.compile_recorded`)."
module Loaded end

# Without the two files (the package was loaded without building the page) nothing is
# compiled ahead, which changes how fast the page is and nothing else.
WhiskBonito.compile_recorded(Loaded, joinpath(@__DIR__, "recorded.jl"))
WhiskBonito.compile_kernels(joinpath(@__DIR__, "kernels.bin"))

"The shaders in the file `file` (`Mantle.recordshaders`), or none if the page was never built."
function recorded_shaders(file::AbstractString)
    isfile(file) || return Dict{String,Any}()
    include_dependency(file)
    return Serialization.deserialize(file)::Dict{String,Any}
end

"The shaders the notebook's figures were given when the page was built: the page generates none of them."
const SHADERS = recorded_shaders(joinpath(@__DIR__, "shaders.bin"))

__init__() = Mantle.keepshaders!(SHADERS)

end # module RayBook
