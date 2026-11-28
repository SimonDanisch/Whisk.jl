# What the readers of the page do, done once in an ordinary Julia process.
#
# A module cannot compile anything once it runs: what was not compiled when it was
# built runs in Julia's interpreter. So `build.jl` runs this file natively and lets
# Julia record every method it compiles on the way (`Whisk.observe_compilation`). The
# page's program, the package BookPage, compiles the recorded methods into its package
# image (BookPage/src/recorded.jl).
#
# It has to be a process of its own, and not BookPage's precompile workload: BonitoBook
# evaluates cells in a module it creates, which Julia does not allow while a package is
# precompiled. BookPage must not be loaded here either: what its image already holds
# would not be compiled again, and so not be recorded.

using Bonito, BonitoBook, WGLMakie, WhiskBonito

"""
    exercise_book(notebook; completions)

Use the notebook the way its readers will, with a page that is not there
(`WhiskBonito.exercise`): open it, run every cell, move the sliders it names
`frequency` and `damping`, and ask for the `completions` of what a reader might type.
"""
function exercise_book(notebook::AbstractString;
                       completions = ("prin", "Base.ma", "xs.", "using LinearAl", "lines(xs; col", "sin(1"))
    book = BonitoBook.create_book(notebook)
    exercise(App(() -> book; title = "workload")) do frontend
        BonitoBook.run_all!(book)
        cells = book.runner.mod
        for name in (:frequency, :damping), index in (5, 12)
            # the cells were evaluated after this function was compiled
            isdefined(cells, name) && (frontend[Base.invokelatest(getglobal, cells, name).index] = index)
            sleep(0.3)
        end
        for text in completions
            BonitoBook.get_completions(text, lastindex(text), cells)
        end
        # the session sends what the cells produced from tasks of its own
        sleep(1.0)
    end
    return nothing
end

"Exercise the notebooks of the page: the one it shows, and one with more of what readers try."
function exercise_notebooks(notebooks = (joinpath(@__DIR__, "demo.md"), joinpath(@__DIR__, "BookPage", "src", "workload.md")))
    mktempdir() do directory
        for notebook in notebooks
            # a notebook keeps its settings next to its file
            exercise_book(cp(notebook, joinpath(directory, basename(notebook))))
        end
    end
    return nothing
end
