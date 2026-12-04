using Bonito

function serve_makie_lab(path)
    book = BookPage.BonitoBook.create_book(path)
    BookPage.BonitoBook.run_all!(book)
    cell = only(cell for cell in book.cells if cell.language == "julia")
    app = App(; title="Makie Lab") do session
        source = Observable("")
        on(session, source) do code
            BookPage.BonitoBook.set_source!(cell.editor, code)
        end
        page = DOM.div(book)
        Bonito.onload(session, page, js"""
            () => import(new URL("./notebook-bridge.js", document.baseURI).href)
                .then(bridge => bridge.connectNotebook($(source)))
            """)
        return page
    end
    BookPage.serve_page(app)
end

serve_makie_lab("/book/makie-lab.md")
