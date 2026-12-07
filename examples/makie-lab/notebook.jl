using Bonito
using WGLMakie

if isdefined(Bonito, :PageHost)
    using WhiskHost
end

# The page runs check.jl before this file.
const LabBooks = BookPage.BonitoBook

# Answers are data. Preserve Markdown structure and code while neutralizing raw HTML
# and unsafe link destinations before the ordinary BonitoBook Markdown runner uses it.
function answer_prose(source)
    document = Bonito.bonito_parser(source)
    for (node, entering) in document
        entering || continue
        if node.t isa LabMarkdown.HtmlBlock
            node.literal *= "\n\n"
        end
        if node.t isa Union{LabMarkdown.HtmlBlock,LabMarkdown.HtmlInline}
            node.t = LabMarkdown.Text()
        end
        if node.t isa LabMarkdown.Text
            node.literal = replace(node.literal, r"[\x60<>&\\\[\]()*_!#~$|]" =>
                c -> "&#$(Int(only(c)));")
        elseif node.t isa Union{LabMarkdown.Link,LabMarkdown.Image}
            if !occursin(r"^(?:https?://[^\s<>\\()\"']+|#[\w-]*)$"i, node.t.destination)
                node.t.destination = "#"
            end
        end
    end
    return LabMarkdown.markdown(document)
end

function lab_book(path)
    book = LabBooks.create_book(path)
    Core.eval(book.runner.mod, CELL_NAMES)
    return book
end

function lab_answer(source, directory)
    path = joinpath(mktempdir(directory), "answer.md")
    write(path, notebook_markdown(source))
    book = lab_book(path)
    for cell in book.cells
        cell.language == "markdown" || continue
        cell.editor.source[] = answer_prose(cell.editor.source[])
        LabBooks.run_sync!(cell.editor)
    end
    LabBooks.export_md(book.file, book)
    return book
end

function respond(session, ::Val{:source}, id, markdown, document, directory)
    problem = try
        document[] = lab_answer(markdown, directory)
        nothing
    catch error
        @error "Could not open the Makie Lab answer" exception=(error, catch_backtrace())
        "The notebook could not open this answer."
    end
    Bonito.evaljs(session, js"""
        window.parent.postMessage({
            type: "makie-lab-document", id: $(id), error: $(problem)
        }, location.origin)
        """)
end

function respond(session, ::Val{:check}, id, markdown, document, directory)
    # The answer's own errors are part of the result. An error here is a fault of the
    # check, so the answer goes out unchecked (ok = null).
    result = try
        check_answer(markdown)
    catch error
        @error "Could not check the Makie Lab answer" exception=(error, catch_backtrace())
        (; ok=nothing, summary="", feedback="")
    end
    Bonito.evaljs(session, js"""
        window.parent.postMessage({
            type: "makie-lab-checked", id: $(id), ok: $(result.ok),
            summary: $(result.summary), feedback: $(result.feedback)
        }, location.origin)
        """)
end

function serve_makie_lab(path)
    book = lab_book(path)
    LabBooks.run_all!(book)
    app = App(; title="Makie Lab") do session
        request = Observable("")
        document = Observable(book)
        on(session, request) do message
            data = Bonito.JSON.parse(message)
            kind = data["kind"] == "check" ? Val(:check) : Val(:source)
            respond(session, kind, data["id"], data["markdown"], document, dirname(path))
        end
        page = DOM.div(document)
        Bonito.onload(session, page, js"""
            () => import(new URL("./notebook-bridge.js", document.baseURI).href)
                .then(bridge => bridge.connectNotebook($(request)))
            """)
        return page
    end
    if isdefined(Bonito, :PageHost)
        Bonito.serve_page(app, Bonito.PageHost(WhiskHost.post, WhiskHost.messages, WhiskHost.object_url))
    else
        BookPage.serve_page(app)
    end
end

serve_makie_lab("/book/makie-lab.md")
