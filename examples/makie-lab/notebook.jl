using Bonito

if isdefined(Bonito, :PageHost)
    using WhiskHost
end

const LabBooks = BookPage.BonitoBook
const LabMarkdown = Bonito.CommonMark

function notebook_markdown(source)
    document = Bonito.bonito_parser(source)
    lines = split(source, '\n')
    for (node, entering) in document
        entering && node.t isa LabMarkdown.CodeBlock || continue
        block = node.t
        language = match(r"^[A-Za-z0-9_+-]+", block.info)
        name = language === nothing ? "" : lowercase(language.match)
        first_line, last_line = first.(node.sourcepos)
        line = last_line in eachindex(lines) ? rstrip(lines[last_line]) : ""
        fence = match(r"^ {0,3}(\x60{3,}|~{3,})$", line)
        closed = block.is_fenced && first_line < last_line && fence !== nothing &&
                 first(fence[1]) == block.fence_char && length(fence[1]) >= block.fence_length
        block.info = node.parent === document && name in ("julia", "jl") && closed ?
            "julia (editor=true, logging=false, output=true)" : name
    end
    return LabMarkdown.markdown(document)
end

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

# Every cell module has `using Bonito`, whose Slider and Button widgets shadow Makie's
# blocks (WGLMakie leaves those two unexported). Makie Lab cells are Makie code, as in
# the documentation, so the names mean Makie's blocks here.
function lab_book(path)
    book = LabBooks.create_book(path)
    Core.eval(book.runner.mod, :(using WGLMakie; using WGLMakie.Makie: Slider, Button))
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

function serve_makie_lab(path)
    book = lab_book(path)
    LabBooks.run_all!(book)
    app = App(; title="Makie Lab") do session
        request = Observable("")
        document = Observable(book)
        on(session, request) do message
            data = Bonito.JSON.parse(message)
            id = data["id"]
            problem = try
                document[] = lab_answer(data["markdown"], dirname(path))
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
