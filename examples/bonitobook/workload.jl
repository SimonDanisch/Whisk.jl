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
using BonitoBook: Components
using WhiskBonito: Frontend, act

# BonitoBook's own widgets, which the notebooks use, are operated as a reader does it:
# what their page side sets is what Bonito's widgets of the same kind set. The page of
# a slider also works out the value that belongs to its place, and reports it.
function WhiskBonito.operate(frontend::Frontend, slider::Components.Slider; places::Int = 5)
    count = length(slider.values[])
    for index in unique(round.(Int, range(1, count; length = min(count, places))))
        act(frontend, slider.index, index) || break
        act(frontend, slider.value, slider.values[][index]) || break
    end
    return nothing
end
function WhiskBonito.operate(frontend::Frontend, dropdown::Components.Dropdown)
    for index in eachindex(dropdown.options[])
        act(frontend, dropdown.option_index, index) || break
    end
    return nothing
end
function WhiskBonito.operate(frontend::Frontend, checkbox::Components.Checkbox)
    for value in (!checkbox.value[], checkbox.value[])
        act(frontend, checkbox.value, value) || break
    end
    return nothing
end
WhiskBonito.operate(frontend::Frontend, button::Components.Button) = (act(frontend, button.value, true); nothing)

"""
Wait until `book` has stopped watching its file for changes, which it does once the
session that showed it has closed: only then can the file be removed.
"""
function watching_ended(book)
    watcher = book.file_watcher
    watcher === nothing || wait(watcher.watcher_task[])
    return nothing
end

"""
    exercise_book(notebook; completions)

Use the notebook the way its readers will, with a page that is not there
(`WhiskBonito.exercise`): open it, run every cell, show its figures, operate them and
the widgets it keeps in global variables (`WhiskBonito.operate`), let its animations
run for a while, and ask for the `completions` of what a reader might type.

The widgets of a notebook are made by its cells, long after its page was rendered, so
they are not found in the page's DOM as those of an app are (`WhiskBonito.interact`).
A cell's global variables are: widgets that are local to an `App() do` block are out
of reach, which is why `workload.md` repeats such apps with their widgets in globals.
"""
function exercise_book(notebook::AbstractString;
                       completions = ("prin", "Base.ma", "xs.", "using LinearAl", "lines(xs; col", "sin(1"))
    book = BonitoBook.create_book(notebook)
    # as the page does it: the cells have run when it is rendered
    BonitoBook.run_all!(book)
    exercise(App(() -> book; title = "workload")) do frontend
        # and as a reader does it, who runs them again in the page
        BonitoBook.run_all!(book)
        figures = WhiskBonito.figures(frontend.session)
        @info "workload: $(basename(notebook)) shows $(length(figures)) figures"
        foreach(figure -> WhiskBonito.display_figure(frontend, figure), figures)
        foreach(figure -> WhiskBonito.operate(frontend, figure), figures)
        cells = book.runner.mod
        for name in names(cells; all = true)
            # the cells were evaluated after this function was compiled
            isdefined(cells, name) && WhiskBonito.operate(frontend, Base.invokelatest(getglobal, cells, name))
        end
        for text in completions
            BonitoBook.get_completions(text, lastindex(text), cells)
        end
        # the cells' tasks draw their frames, and the session sends what they produced
        sleep(3.0)
    end
    watching_ended(book)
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


"""
    write_book_page(site, notebook, program, wasm, files[, memory, made])

Write `index.html` of the page in the directory `site`: the notebook as it is once its
cells have run, which they do here, with what starts Julia in the page and runs
`program` there (`WhiskBonito.write_page`). Until Julia has started, that is what a
reader sees: the notebook with its results, which does not answer yet. `wasm`, `files`,
`memory` and `made` are the names of the module's files in `site` (`Whisk.publish`).
"""
function write_book_page(site::AbstractString, notebook::AbstractString, program::AbstractString,
                         wasm::AbstractString, files::AbstractString, snapshot::AbstractString...)
    from = isempty(snapshot) ? nothing : (memory = String(snapshot[1]), made = String(snapshot[2]))
    mktempdir() do directory
        # a notebook keeps its settings next to its file
        book = BonitoBook.create_book(cp(notebook, joinpath(directory, basename(notebook))))
        BonitoBook.run_all!(book)
        app = App(() -> book; title = first(splitext(basename(notebook))))
        open(joinpath(site, "index.html"), "w") do io
            WhiskBonito.write_page(io, app, AssetFolder(site, site), WhiskBonito.ModuleFiles(wasm, files, from), program)
        end
        watching_ended(book)
    end
    return nothing
end
