"""
    BookPage

The Julia program of the BonitoBook page (examples/bonitobook): a notebook, served to
the page that hosts the module.

    using BookPage
    serve_book("/book/demo.md")        # until the page is closed

It is a package so that it has a package image. A module cannot compile anything once
it runs, and this image holds the methods Julia compiled when the page's notebooks
were run natively (`recorded.jl`, written by `../build.jl` from `../workload.jl`).
What they do runs compiled in the page; everything else runs in Julia's interpreter.
"""
module BookPage

using Bonito, BonitoBook, WGLMakie, WhiskHost

export serve_book

"""
    serve_book(path)

Open the notebook at `path` (Markdown or Jupyter), run its cells, and serve it to the
page that hosts this module, until the page is closed. The cells run before the page is
rendered: a reader finds the results and not a list of code to run, and the page looks
like the still copy it replaces (`../build.jl` writes that from the same notebook).
"""
function serve_book(path::AbstractString)
    book = BonitoBook.create_book(path)
    BonitoBook.run_all!(book)
    app = App(() -> book; title = first(splitext(basename(path))))
    serve_page(app, PageHost(WhiskHost.post, WhiskHost.messages, WhiskHost.object_url))
    return nothing
end

"Every loaded module under its name, for the types of the recorded methods (`WhiskHost.compile_recorded`)."
module Loaded end

# `recorded.jl` is written by `../build.jl`. Without it (the package was loaded without
# building the page) nothing is compiled ahead, which changes how fast the page is and
# nothing else.
WhiskHost.compile_recorded(Loaded, joinpath(@__DIR__, "recorded.jl"))

end # module BookPage
