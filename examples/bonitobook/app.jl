using Bonito, BonitoBook, WGLMakie

include("workload.jl")
Base.include_dependency(joinpath(@__DIR__, "demo.md"))
Base.include_dependency(joinpath(@__DIR__, "workload.md"))
Base.include_dependency(joinpath(@__DIR__, ".bbook", "style.jl"))

function demo_app(notebook; use_bundled = false)
    return App(; title = first(splitext(basename(notebook)))) do session
        source = use_bundled && isfile("/book/demo.md") ? "/book/demo.md" : notebook
        # The notebook is opened as a copy, with the folder that holds its style.
        folder = mktempdir()
        path = cp(source, joinpath(folder, basename(source)))
        cp(joinpath(dirname(source), ".bbook"), joinpath(folder, ".bbook"))
        book = BonitoBook.create_book(path)
        # The style fixes the dark look, so Makie draws for it from the first run on, and
        # not only once a browser has reported which look it prefers.
        book.theme_preference[] = "dark"
        BonitoBook.run_all!(book)
        Bonito.set_metadata!(session, :book, book)
        Bonito.record_states(session, DOM.div(book))
    end
end

demo_app(joinpath(@__DIR__, "demo.md"); use_bundled = true)
