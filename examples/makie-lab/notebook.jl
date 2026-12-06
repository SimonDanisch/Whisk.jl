using Bonito
using WGLMakie

if isdefined(Bonito, :PageHost)
    using WhiskHost
end

const LabBooks = BookPage.BonitoBook
const LabMarkdown = Bonito.CommonMark

const CELL_INFO = "julia (editor=true, logging=false, output=true)"

# The Makie documentation sets up GLMakie or CairoMakie in its examples, and answers copy
# that setup. This notebook runs WGLMakie: backend imports load WGLMakie, and activation
# and `# hide` lines, which only serve the documentation build, are left out.
const MAKIE_PACKAGES = ("Makie", "GLMakie", "CairoMakie", "WGLMakie", "RPRMakie", "RayMakie")

function backend_import(keyword, list)
    selection = match(r"^(\w+)\s*:\s*(.*)$", list)
    if selection !== nothing
        package, names = selection
        package == "Makie" && return "$keyword WGLMakie.Makie: $names"
        package in MAKIE_PACKAGES && return "$keyword WGLMakie: $names"
        return "$keyword $list"
    end
    packages = unique(map(name -> name in MAKIE_PACKAGES ? "WGLMakie" : name, strip.(split(list, ','))))
    return "$keyword $(join(packages, ", "))"
end

function notebook_code(code)
    lines = String[]
    loads_backend(line) = occursin(r"^\s*using WGLMakie\s*$", line)
    for line in split(code, '\n')
        occursin(r"#\s*hide\s*$", line) && continue
        occursin(r"^\s*\w*Makie\.activate!\(.*\)\s*(#.*)?$", line) && continue
        statement = match(r"^(\s*)(using|import)\s+(.+?)\s*$", line)
        if statement !== nothing
            indent, keyword, list = statement
            line = indent * backend_import(keyword, list)
            loads_backend(line) && any(loads_backend, lines) && continue
        end
        push!(lines, line)
    end
    return join(lines, '\n')
end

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
        cell = node.parent === document && name in ("julia", "jl") && closed
        block.info = cell ? CELL_INFO : name
        cell && (node.literal = notebook_code(node.literal))
    end
    return LabMarkdown.markdown(document)
end

"""The Julia cells a notebook made from `source` runs, in order."""
function notebook_cells(source)
    document = Bonito.bonito_parser(notebook_markdown(source))
    return [node.literal for (node, entering) in document
            if entering && node.t isa LabMarkdown.CodeBlock && node.t.info == CELL_INFO]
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
const CELL_NAMES = :(using WGLMakie; using WGLMakie.Makie: Slider, Button)

function lab_book(path)
    book = LabBooks.create_book(path)
    Core.eval(book.runner.mod, CELL_NAMES)
    return book
end

# Before an answer reaches the notebook, its cells run in a scratch module like the
# notebook's. A failure goes back to the model with what Julia knows about the names
# involved, so it can correct the code.

function levenshtein(a, b)
    a, b = collect(a), collect(b)
    row = collect(0:length(b))
    for i in eachindex(a)
        previous, row[1] = row[1], i
        for j in eachindex(b)
            previous, row[j+1] = row[j+1], min(row[j+1] + 1, row[j] + 1, previous + (a[i] != b[j]))
        end
    end
    return row[end]
end

clip(text, limit) = length(text) > limit ? first(text, limit) * "…" : text

quoted(names) = join(("`$name`" for name in names), ", ")

# Functions: the call forms and first paragraph of the docstring. A mutating plot
# function's docstring only points to the plain one, which documents both.
function describe(name, object; limit=420)
    documented = endswith(name, "!") && isdefined(Makie, Symbol(chop(name))) ? chop(name) : name
    paragraphs = split(string(Base.Docs.doc(Base.Docs.Binding(Makie, Symbol(documented)))), r"\n\s*\n")
    lines = split(join(first(paragraphs, 2), "\n\n"), '\n')
    return clip(join(filter(line -> !occursin(r"SpecApi|^\s*#", line), lines), '\n'), limit)
end

# Types, such as blocks: their constructors. Blocks also take the arguments of their
# `initialize_block!` methods after the layout position.
function describe(name, object::Type; count=5)
    clean(text) = replace(text, r"\s*@ .*$" => "", r"\b(Makie|GeometryBasics|ComputePipeline)\." => "")
    forms = String[]
    for method in methods(object)
        text = clean(sprint(show, method; context=:compact => true))
        occursin(r"layoutobservables|RebuildPosition|^\(::Type", text) || push!(forms, text)
    end
    if object <: Makie.Block
        for method in methods(Makie.initialize_block!)
            parameters = Base.unwrap_unionall(method.sig).parameters
            length(parameters) >= 2 && parameters[2] === object || continue
            arguments = [isempty(type) ? argument : "$argument::$type"
                         for (argument, type) in Base.arg_decl_parts(method)[2][3:end]]
            push!(forms, clean(join(["$name(fig[row, col]"; arguments], ", ") * "; attributes...)"))
        end
    end
    return "Call forms:\n" * join(first(unique(forms), count), '\n')
end

describe(name) = "`$name`: " * describe(name, getglobal(Makie, Symbol(name)))

makie_name(name) = Base.isexported(Makie, Symbol(name))

function documented(line; count=2)
    names = unique(m[1] for m in eachmatch(r"(?<![\w.])([A-Za-z_]\w*!?)\s*\(", line))
    return join((describe(name) for name in first(filter(makie_name, names), count)), "\n")
end

function similar_names(mod, name)
    stem(n) = lowercase(rstrip(string(n), '!'))
    target = stem(name)
    local_names = [n for n in names(mod; all=true) if !startswith(string(n), '#') && isdefined(mod, n)]
    # Plot types such as `Hist` are exported too, but answers call the functions.
    plot_type(n) = (object = getglobal(Makie, n); object isa Type && object <: Makie.AbstractPlot)
    functions = filter(n -> makie_name(n) && !plot_type(n), names(Makie))
    candidates = unique(vcat(string.(local_names), string.(functions)))
    near(n) = (length(target) >= 3 && levenshtein(target, stem(n)) <= max(1, length(target) ÷ 4)) ||
        (length(target) >= 3 && length(stem(n)) >= 3 && (occursin(target, stem(n)) || occursin(stem(n), target))) ||
        (length(target) >= 4 && startswith(stem(n), first(target, 4))) ||
        (length(target) <= 2 && startswith(stem(n), target) && Symbol(n) in local_names)
    mutating = endswith(string(name), "!")
    matches = sort!(filter(near, candidates);
                    by=n -> (levenshtein(target, stem(n)), endswith(n, "!") != mutating, length(n)))
    return first(matches, 4)
end

# Makie's attribute error lists the attributes of a block or plot type. Its functions
# for these names differ between Makie versions; the message does not.
function attribute_list(type::Type)
    error = Makie.InvalidAttributeError(type, type <: Makie.Block ? "block" : "plot", Set([:_]))
    listing = split(plain_error(error), r"attributes for .* are:"; limit=2)
    length(listing) == 2 || return String[]
    return string.(split(first(split(listing[2], "Generic attributes"; limit=2))))
end

function nearest_attributes(type, name; count=4)
    attributes = attribute_list(type)
    near(a) = levenshtein(name, a) <= max(2, length(name) ÷ 3) || (length(name) >= 4 && occursin(name, a))
    return first(sort!(filter(near, attributes); by=a -> levenshtein(name, a)), count)
end

lookup(error, mod, line) = documented(line)

function lookup(error::UndefVarError, mod, line)
    # `title!(ax, …)`, `xlabel!` and the like: these are attributes of the axis.
    attribute = rstrip(string(error.var), '!')
    attribute in attribute_list(Makie.Axis) &&
        return "`$attribute` is an attribute of `Axis`: write `Axis(fig[1, 1]; $attribute = …)` or `ax.$attribute = …`."
    matches = similar_names(mod, error.var)
    isempty(matches) && return documented(line)
    text = "Similar defined names: $(quoted(matches))."
    best = findfirst(makie_name, matches)
    return best === nothing ? text : text * "\n" * describe(matches[best])
end

# Setting `ax.name = value` with an unknown name reports struct fields, not attributes.
function lookup(error::FieldError, mod, line)
    error.type <: Makie.Block || return documented(line)
    nearest = nearest_attributes(error.type, string(error.field))
    text = "`$(nameof(error.type))` has no attribute `$(error.field)`."
    return isempty(nearest) ? text : text * " Similar attributes: $(quoted(nearest))."
end

function lookup(error::Makie.InvalidAttributeError, mod, line)
    hints = String[]
    for attribute in string.(error.attributes)
        error.type <: Makie.AbstractPlot && attribute in attribute_list(Makie.Axis) &&
            push!(hints, "`$attribute` is an attribute of `Axis`, not of the plot: write `Axis(fig[1, 1]; $attribute = …)`.")
        nearest = nearest_attributes(error.type, attribute)
        isempty(nearest) || push!(hints, "Similar attributes of `$(nameof(error.type))`: $(quoted(nearest)).")
        functions = filter(makie_name, similar_names(mod, attribute))
        isempty(functions) || push!(hints, "Similar functions: $(quoted(functions)).")
    end
    return isempty(hints) ? documented(line) : join(hints, "\n")
end

function lookup(error::ArgumentError, mod, line)
    occursin("Package", error.msg) || return documented(line)
    return "Only WGLMakie and Julia's standard libraries are installed in this notebook."
end

# Makie colors its attribute suggestions even in plain output, and its attribute error
# lists every attribute after the first paragraph.
plain_error(error) = replace(sprint(showerror, error), r"\e\[[0-9;]*m" => "")
short_error(error; limit=420) = clip(join(first(split(plain_error(error), '\n'), 6), '\n'), limit)
short_error(error::Makie.InvalidAttributeError; limit=420) =
    clip(first(split(plain_error(error), "The available"; limit=2)), limit)

check_failure(error::LoadError, code, mod) = check_failure(error.error, code, mod, error.line)

function check_failure(error, code, mod, line=0)
    lines = split(code, '\n')
    failing = 1 <= line <= length(lines) ? strip(lines[line]) : ""
    message = strip(short_error(error))
    hint = lookup(error, mod, failing)
    feedback = "I ran your code in the WGLMakie notebook. It failed" *
        (isempty(failing) ? "" : " at `$failing`") * ":\n```\n$message\n```\n" *
        (isempty(hint) ? "" : hint * "\n") *
        "Write the corrected answer: one sentence, then one complete julia code block that ends with `fig`."
    return (; ok=false, summary=first(split(message, '\n')), feedback)
end

"""Run the Julia cells of an answer in a scratch module and describe the first failure."""
function check_answer(source)
    cells = notebook_cells(source)
    isempty(cells) && return (; ok=false, summary="The answer has no complete Julia code block.",
        feedback="Your answer has no complete julia code block. Write one sentence, then one complete julia code block that ends with `fig`.")
    mod = Module(:MakieLabCheck)
    Core.eval(mod, CELL_NAMES)
    value = nothing
    for code in cells
        value = try
            include_string(mod, code, "answer.jl")
        catch error
            # Globals the answer defined are only visible in the latest world.
            return Base.invokelatest(check_failure, error, code, mod)
        end
    end
    value isa Makie.FigureLike && return (; ok=true, summary="", feedback="")
    return (; ok=false, summary="The code ran, but its last value is not a figure.",
        feedback="The code ran, but the last value of the code block is a `$(typeof(value))`. Write the corrected answer: one sentence, then one complete julia code block whose last line is the figure, `fig`.")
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
