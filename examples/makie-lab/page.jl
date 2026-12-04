module MakieLab

using Bonito
using Bonito: JSON

const D = Bonito.DOM
const LAB_JS = Bonito.ES6Module(joinpath(@__DIR__, "lab.js"))

function question_panel(examples)
    example = first(examples)
    question = D.textarea(example.question; id="question", rows="4", maxlength="512",
        Symbol("data-text-prompt") => "")
    buttons = map(enumerate(examples)) do (index, starter)
        D.button(starter.label; type="button", Symbol("aria-pressed") => string(index == 1))
    end
    chips = D.div(buttons...; class="examples", Symbol("aria-label") => "Example questions")
    generate = D.button("Ask Makie"; type="button", class="primary", hidden=true, disabled=true,
        Symbol("data-generate") => "")
    toggle = D.button("Ask Makie"; type="button", class="primary",
        Symbol("data-toggle") => "", Symbol("data-running") => "false",
        Symbol("data-start-label") => "Ask Makie")
    form = D.form(D.label("Question"; Symbol("for") => "question"), question, chips,
        D.div(generate, toggle, D.span("3.13 GB on first use"; class="download"),
            D.a("Model license"; href="./model/qwen-license.txt", class="download"); class="buttons"))
    output = D.div(; class="response", hidden=true, Symbol("data-text-output") => "")
    reference = D.a(example.reference; href=example.source, class="reference")
    panel = D.section(
        D.h2("Documentation Q&A"; id="ask-title"), form,
        D.div(
            D.span(; class="spinner", hidden=true, Symbol("aria-hidden") => "true"),
            D.p("Runs on your device with WebGPU."; role="status");
            class="status"),
        output, reference;
        class="pane assistant", id="qwen", Symbol("data-manifest") => "qwen.json",
        Symbol("aria-labelledby") => "ask-title")
    return (; panel, form, question, chips, generate, toggle, output, reference)
end

function notebook_panel(example)
    open = D.button("Open notebook"; type="button", class="primary", disabled=true)
    starter = D.button("Load starter"; type="button", hidden=true)
    close = D.button("Close notebook"; type="button", hidden=true)
    status = D.p("Open the notebook to edit and run Julia code in your browser.";
        class="lab-status", id="notebook-status", role="status")
    code = D.code(example.code)
    preview = D.pre(code; class="starter-code")
    mount = D.div(; class="notebook-mount", hidden=true)
    panel = D.section(
        D.h2("WGLMakie notebook"; id="lab-title"),
        D.div(open, starter, close; class="buttons"), status, preview, mount;
        class="pane lab", Symbol("aria-labelledby") => "lab-title")
    return (; panel, open, starter, close, status, code, preview, mount)
end

function lab_app(examples, web_sources, executor_file, features)
    player = Bonito.ES6Module(joinpath(web_sources, "player.js"))
    return Bonito.App(; title="Makie Lab") do session
        asset(path) = Bonito.url(session, Bonito.Asset(path))
        qa = question_panel(examples)
        notebook = notebook_panel(first(examples))
        page = D.main(
            D.link(; rel="stylesheet", href=asset(joinpath(@__DIR__, "lab.css"))),
            D.header(D.h1("Makie Lab"),
                D.a("Makie documentation"; href="https://docs.makie.org/stable/");
                class="page-header"),
            D.div(qa.panel, notebook.panel; class="workspace");
            Symbol("data-executor") => asset(executor_file),
            Symbol("data-asset-root") => "./model/",
            Symbol("data-tokenizer") => asset(joinpath(web_sources, "qwen-tokenizer.js")),
            Symbol("data-features") => join(features, ' '))
        serialized_examples = JSON.json(examples)
        Bonito.onload(session, page, js"""
            () => Promise.all([$(LAB_JS), $(player)]).then(([lab]) =>
                new lab.MakieLab(JSON.parse($(serialized_examples)), {
                    form: $(qa.form), question: $(qa.question), chips: $(qa.chips),
                    generate: $(qa.generate), toggle: $(qa.toggle), output: $(qa.output),
                    reference: $(qa.reference), open: $(notebook.open),
                    starter: $(notebook.starter), close: $(notebook.close),
                    status: $(notebook.status), code: $(notebook.code),
                    preview: $(notebook.preview), mount: $(notebook.mount)
                }))
            """)
        return page
    end
end

function notebook_app(boot, settings, example)
    # BonitoBook requires cell options on executable Markdown fences.
    notebook = "$(example.instruction)\n\n```julia (editor=true, logging=false, output=true)\n" *
        example.code * "\n```\n"
    program = "import Random; Random.seed!(); mkpath(\"/book\"); " *
        "write(\"/book/makie-lab.md\", hex2bytes(\"$(bytes2hex(codeunits(notebook)))\")); " *
        "include_string(Main, String(hex2bytes(\"$(bytes2hex(read(joinpath(@__DIR__, "notebook.jl"))))\")), \"makie-lab.jl\")"
    return Bonito.App(; title="WGLMakie notebook") do session
        page = D.main(D.p("Loading Julia and WGLMakie…"); id="whisk-boot",
            Symbol("data-program") => program, settings...)
        Bonito.onload(session, page, js"() => import(new URL($(boot), document.baseURI).href)")
        return page
    end
end

function export_notebook(target, whisk_site, example)
    # Use the loader shipped with the notebook snapshot so that the host ABI matches.
    exported = read(joinpath(whisk_site, "index.html"), String)
    boot = match(r"<script\b(?=[^>]*\bid=\"whisk-boot\")([^>]*)>(.*?)</script>"s, exported)
    boot === nothing && error("Expected a Whisk BonitoBook static export at $whisk_site")
    mkpath(target)
    settings = map(("loader", "wasm", "files", "memory", "made")) do name
        attribute = match(Regex("data-" * name * "=\"([^\"]+)\""), boot[1])
        attribute === nothing && error("The Whisk BonitoBook export is missing the $name asset")
        filename = joinpath(whisk_site, attribute.captures[1])
        isfile(filename) || error("Missing Whisk asset $filename")
        Symbol("data-" * name) => join(splitpath(relpath(filename, target)), '/')
    end
    write(joinpath(target, "whisk-boot.mjs"), boot[2])
    cp(joinpath(@__DIR__, "notebook-bridge.js"), joinpath(target, "notebook-bridge.js"); force=true)
    Bonito.export_static(joinpath(target, "index.html"), notebook_app("./whisk-boot.mjs", settings, example);
        asset_server=Bonito.AssetFolder(target, target))
    return target
end

function relocate_weights!(value::AbstractDict, weights_base)
    if haskey(value, "range")
        range = value["range"]
        url = range["url"]
        startswith(url, "./qwen-weights-") || error("Unexpected model pack URL $url")
        range["url"] = rstrip(weights_base, '/') * "/" * basename(url)
    end
    foreach(child -> relocate_weights!(child, weights_base), values(value))
end
relocate_weights!(values::AbstractVector, weights_base) =
    foreach(child -> relocate_weights!(child, weights_base), values)
relocate_weights!(value, weights_base) = nothing

"""Export Makie Lab beside the Whisk BonitoBook demo, reusing its runtime files."""
function export_lab(site, web_sources, model_dir, executor_file; weights_base)
    root = abspath(site)
    manifest = JSON.parse(read(joinpath(model_dir, "qwen.json"), String); dicttype=Dict)
    text = only(step["args"] for step in manifest["steps"] if step["name"] == "text")
    get(text, "prefix_tokens", 0) > 0 || error("Makie Lab requires an export with a cached documentation prefix")
    examples = JSON.parse(read(joinpath(@__DIR__, "examples.json"), String))
    target = mkpath(joinpath(root, "makie-lab"))
    model = mkpath(joinpath(target, "model"))
    relocate_weights!(manifest, weights_base)
    write(joinpath(model, "qwen.json"), JSON.json(manifest))
    cp(joinpath(model_dir, "store"), joinpath(model, "store"); force=true)
    cp(joinpath(model_dir, "qwen-license.txt"), joinpath(model, "qwen-license.txt"); force=true)
    export_notebook(joinpath(target, "whisk"), joinpath(root, "bonitobook"), first(examples))
    Bonito.export_static(joinpath(target, "index.html"),
        lab_app(examples, abspath(web_sources), abspath(executor_file), manifest["features"]);
        asset_server=Bonito.AssetFolder(root, target))
    return target
end

if abspath(PROGRAM_FILE) == @__FILE__
    length(ARGS) == 5 || error("Usage: page.jl SITE TOOLBOX_WEB MODEL_ASSETS EXECUTOR WEIGHTS_BASE")
    MakieLab.export_lab(ARGS[1:4]...; weights_base=ARGS[5])
end

end
