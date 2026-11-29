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

using Bonito, BonitoBook, WGLMakie, WhiskBonito

export serve_book

"""
    serve_book(path)

Open the notebook at `path` (Markdown or Jupyter) and serve it to the page that hosts
this module, until the page is closed. Its cells are run once the page shows it, so a
reader finds the results and not a list of code to run.
"""
function serve_book(path::AbstractString)
    book = BonitoBook.create_book(path)
    serve_page(App(() -> book; title = first(splitext(basename(path))))) do session
        BonitoBook.run_all!(book)
    end
    return nothing
end

"""
The types in a recorded signature are named from their top-level module down
(`GeometryBasics.Point{2, Float32}`), which is a loaded package, whether or not this
package imports it. They are looked up here, where every loaded module has its name.
"""
module Loaded end

"""
    compile_recorded(file) -> (compiled, unreadable)

Compile the methods of the `precompile(Tuple{...})` statements in `file` into the
image of this package: how many it compiled, and the statements whose signature could
not be turned back into a type (it names something of a notebook's own module, or a
value that does not print as valid Julia).
"""
function compile_recorded(file::AbstractString)
    for mod in Base.loaded_modules_array()
        isdefined(Loaded, nameof(mod)) || Core.eval(Loaded, :(const $(nameof(mod)) = $mod))
    end
    compiled = 0
    unreadable = String[]
    for line in eachline(file)
        statement = Meta.parse(line; raise = false)
        Meta.isexpr(statement, :call, 2) && statement.args[1] === :precompile || continue
        signature = try
            Core.eval(Loaded, statement.args[2])
        catch err
            err isa Exception || rethrow()
            push!(unreadable, line)
            continue
        end
        signature isa DataType && signature <: Tuple && !Base.has_free_typevars(signature) || continue
        compiled += precompile(signature)
    end
    return compiled, unreadable
end

# Without the file (the package was loaded without building the page) nothing is
# compiled ahead, which changes how fast the page is and nothing else.
let recorded = joinpath(@__DIR__, "recorded.jl")
    if isfile(recorded)
        include_dependency(recorded)
        compiled, unreadable = compile_recorded(recorded)
        @info "BookPage: compiled $compiled recorded methods; $(length(unreadable)) recorded signatures could not be read back"
    end
end

end # module BookPage
