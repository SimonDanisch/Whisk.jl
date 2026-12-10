using Bonito, BonitoBook, WGLMakie

include("workload.jl")
Base.include_dependency(joinpath(@__DIR__, "demo.md"))
Base.include_dependency(joinpath(@__DIR__, "workload.md"))

function demo_app(notebook; use_bundled = false)
    return App(; title = first(splitext(basename(notebook)))) do session
        source = use_bundled && isfile("/book/demo.md") ? "/book/demo.md" : notebook
        path = cp(source, joinpath(mktempdir(), basename(source)))
        book = BonitoBook.create_book(path)
        BonitoBook.run_all!(book)
        Bonito.set_metadata!(session, :book, book)
        Bonito.record_states(session, DOM.div(book))
    end
end

demo_app(joinpath(@__DIR__, "demo.md"); use_bundled = true)
