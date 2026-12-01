# What the readers of the page do, done once in an ordinary Julia process, in a page
# that is there.
#
# A figure of RayMakie is drawn on a WebGPU device of its page: nothing of it can be
# done without one. So this file serves the notebook natively to a page in a browser
# it starts and never shows (`WhiskBonito.PageHost`, `WhiskBonito.browser`), with the
# session and connection the notebook has in a module. `build.jl` runs it and lets Julia
# record every method it compiles on the way (`Whisk.observe_compilation`) and Lava every
# GPU kernel (`WhiskBonito.record_kernels`); the page's program, the package RayBook,
# compiles both into its package image.
#
# It needs a GPU that a headless Electron reaches (Vulkan), and ElectronCall in the
# project.

using Bonito, BonitoBook, RayMakie, Hikari, GeometryBasics, WhiskBonito, ElectronCall
import Makie, Mantle, Serialization

"Wait until `book` has stopped watching its file for changes: only then can the file be removed."
function watching_ended(book)
    watcher = book.file_watcher
    watcher === nothing || wait(watcher.watcher_task[])
    return nothing
end

"""
    exercise_book(notebook, host; completions)

Use the notebook the way its readers will, in the page of `host`: open it, run every
cell, wait until its figures are drawn, take the mouse to them, and ask for the
`completions` of what a reader might type.
"""
function exercise_book(notebook::AbstractString, host::WhiskBonito.PageHost;
                       completions = ("prin", "Makie.me", "Hikari.Gl", "figure.", "lines!(axis, xs; col"))
    book = BonitoBook.create_book(notebook)
    # as the page does it: the cells have run when it is rendered
    BonitoBook.run_all!(book)
    exercise(App(() -> book; title = "workload"), host) do frontend
        figures = WhiskBonito.figures(frontend.session)
        @info "workload: $(basename(notebook)) shows $(length(figures)) figures"
        # (returns when the page has drawn the figure: its kernels are compiled by then)
        foreach(figure -> WhiskBonito.display_figure(frontend, figure), figures)
        foreach(figure -> WhiskBonito.operate(frontend, figure), figures)
        cells = book.runner.mod
        for text in completions
            BonitoBook.get_completions(text, lastindex(text), cells)
        end
        # the figures go on drawing, and the session sends what that produces
        sleep(3.0)
    end
    watching_ended(book)
    return nothing
end

"""
    exercise_notebooks(notebooks; shaders = nothing)

Exercise the notebook of the page in a browser that is started for it. With `shaders`,
a file, the shaders its device handed the page are written there (`Mantle.recordshaders`):
the page is given them, where it would generate each one itself at every start.
"""
function exercise_notebooks(notebooks = (joinpath(@__DIR__, "demo.md"),); shaders::Union{Nothing,AbstractString} = nothing)
    host = WhiskBonito.PageHost()
    browser = WhiskBonito.browser(WhiskBonito.page_url(host); width = 1100, height = 1400)
    try
        made = Mantle.recordshaders() do
            mktempdir() do directory
                for notebook in notebooks
                    # a notebook keeps its settings next to its file
                    exercise_book(cp(notebook, joinpath(directory, basename(notebook))), host)
                end
            end
        end
        @info "$(length(made)) shaders were recorded"
        shaders === nothing || Serialization.serialize(shaders, made)
    finally
        close(browser)
        close(host)
    end
    return nothing
end

"""
    write_book_page(site, notebook, program, wasm, files[, memory, made])

Write `index.html` of the page in the directory `site`: the notebook as it is until
Julia has started (`WhiskBonito.write_page`), with what starts Julia in the page and
runs `program` there. A figure of RayMakie has no still copy yet: its place says that it
is starting.
"""
function write_book_page(site::AbstractString, notebook::AbstractString, program::AbstractString,
                         wasm::AbstractString, files::AbstractString, snapshot::AbstractString...)
    from = isempty(snapshot) ? nothing : (memory = String(snapshot[1]), made = String(snapshot[2]))
    mktempdir() do directory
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
