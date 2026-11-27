# The Julia side of the BonitoBook page. It is not compiled into the module: the module
# holds it as a file (`/app/book.jl`), and the page starts it by evaluating
#
#     include("/app/book.jl"); serve_book("/book/demo.md")
#
# BonitoBook, Bonito and WGLMakie themselves are package images of the module, so
# `using` loads their compiled code.

using Bonito, BonitoBook, WGLMakie

# uses WhiskHost, the message channel to the page, which is part of the base image
# (kernel.jl)
include("connection.jl")

"""
    serve_book(path)

Open the notebook at `path` (Markdown or Jupyter) and serve it to the page that hosts
this module, until the page is closed.
"""
function serve_book(path::AbstractString)
    title = first(splitext(basename(path)))
    serve_page(App(() -> BonitoBook.create_book(path); title))
    return nothing
end
