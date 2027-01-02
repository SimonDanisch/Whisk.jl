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
    generate = D.button("Ask Makie"; type="button", class="primary", disabled=true,
        Symbol("data-generate") => "")
    toggle = D.button("Load model"; type="button",
        Symbol("data-toggle") => "", Symbol("data-running") => "false",
        Symbol("data-start-label") => "Load model")
    form = D.form(D.label("Question"; Symbol("for") => "question"), question, chips,
        D.div(generate, toggle,
            D.a("Model license"; href="./model/qwen-license.txt", class="download"); class="buttons"))
    output = D.div(; class="response", hidden=true, Symbol("data-text-output") => "")
    reference = D.a(example.reference; href=example.source, class="reference")
    weights = D.progress(; max=1, value=0, hidden=true, Symbol("aria-label") => "Model weights")
    weight_status = D.p(; class="asset-progress", hidden=true)
    panel = D.section(
        D.h2("Documentation Q&A"; id="ask-title"), form,
        D.div(
            D.span(; class="spinner", Symbol("aria-hidden") => "true"),
            D.p("Starting the model loader…"; role="status");
            class="status"),
        weights, weight_status,
        output, reference;
        class="pane assistant", id="qwen", Symbol("data-manifest") => "qwen.json",
        Symbol("data-makie-lab") => "true",
        # The model's system prompt, the cheatsheet, has the rules and examples.
        Symbol("data-prompt-instructions") =>
            "Write a concise answer in Markdown for a browser notebook that runs WGLMakie: one or two sentences, " *
            "then one complete julia code block. Define all data in the block and end it with the figure, `fig`.",
        Symbol("aria-labelledby") => "ask-title")
    return (; panel, form, question, chips, generate, toggle, output, reference, weights, weight_status)
end

function notebook_panel()
    starter = D.button("Load starter"; type="button", disabled=true)
    retry = D.button("Retry notebook"; type="button", hidden=true)
    status = D.p("Loading Julia…"; class="lab-status", id="notebook-status", role="status")
    spinner = D.span(; class="spinner", Symbol("aria-hidden") => "true")
    progress = D.progress(; max=1, value=0, hidden=true, Symbol("aria-label") => "Julia runtime")
    mount = D.div(; class="notebook-mount")
    panel = D.section(
        D.h2("BonitoBook"; id="lab-title"),
        D.div(starter, retry; class="buttons"),
        D.div(spinner, status; class="status"), progress, mount;
        class="pane lab", Symbol("aria-labelledby") => "lab-title")
    return (; panel, starter, retry, status, spinner, progress, mount)
end

function lab_app(examples, player_file, web_sources, executor_file, features, download)
    player = Bonito.ES6Module(player_file)
    return Bonito.App(; title="Makie Lab") do session
        asset(path) = Bonito.url(session, Bonito.Asset(path))
        qa = question_panel(examples)
        notebook = notebook_panel()
        page = D.main(
            D.link(; rel="stylesheet", href=asset(joinpath(@__DIR__, "lab.css"))),
            D.header(D.h1("Makie Lab"),
                D.nav(D.a("Whisk demos"; href="https://simondanisch.github.io/Whisk.jl/"), " · ",
                      D.a("Makie documentation"; href="https://docs.makie.org/stable/"));
                class="page-header"),
            D.p("First visit downloads about $(round(download / 1e9; digits=2)) GB of model weights plus Julia. Your browser saves the files for reloads when storage is available.";
                class="download-notice"),
            D.div(qa.panel, notebook.panel; class="workspace");
            Symbol("data-executor") => asset(executor_file),
            Symbol("data-asset-root") => "./model/",
            Symbol("data-tokenizer") => asset(joinpath(web_sources, "qwen-tokenizer.js")),
            Symbol("data-features") => join(features, ' '))
        serialized_examples = JSON.json(examples)
        Bonito.onload(session, page, js"""
            () => Promise.all([$(LAB_JS), $(player)]).then(([lab]) =>
                new lab.MakieLab(JSON.parse($(serialized_examples)), {
                    card: $(qa.panel),
                    form: $(qa.form), question: $(qa.question), chips: $(qa.chips),
                    generate: $(qa.generate), toggle: $(qa.toggle), output: $(qa.output),
                    reference: $(qa.reference), weights: $(qa.weights), weightStatus: $(qa.weight_status),
                    starter: $(notebook.starter), retry: $(notebook.retry), status: $(notebook.status),
                    spinner: $(notebook.spinner), progress: $(notebook.progress), mount: $(notebook.mount)
                })).catch(error => {
                    console.error("Could not start Makie Lab", error);
                    $(qa.panel).querySelector("[role=status]").textContent = "Could not load Makie Lab. Reload to try again.";
                    $(qa.panel).querySelector(".spinner").hidden = true;
                    $(notebook.status).textContent = "Notebook startup is unavailable.";
                    $(notebook.spinner).hidden = true;
                })
            """)
        return page
    end
end

function notebook_app(boot, settings, example)
    # BonitoBook requires cell options on executable Markdown fences.
    notebook = "$(example.instruction)\n\n```julia (editor=true, logging=false, output=true)\n" *
        example.code * "\n```\n"
    sources = map(("check.jl", "notebook.jl")) do file
        "include_string(Main, String(hex2bytes(\"$(bytes2hex(read(joinpath(@__DIR__, file))))\")), \"$file\"); "
    end
    program = "import Random; Random.seed!(); mkpath(\"/book\"); " *
        "write(\"/book/makie-lab.md\", hex2bytes(\"$(bytes2hex(codeunits(notebook)))\")); " * join(sources)
    return Bonito.App(; title="WGLMakie notebook") do session
        page = D.main(D.p("Loading Julia and WGLMakie…"); id="whisk-boot",
            Symbol("data-program") => program, Symbol("data-report-progress") => "true", settings...)
        Bonito.onload(session, page, js"() => import(new URL($(boot), document.baseURI).href)")
        return page
    end
end

function export_notebook(target, whisk_site, example)
    # Keep the loader shipped with the snapshot so that the host ABI matches.
    exported = read(joinpath(whisk_site, "index.html"), String)
    boot = match(r"<script\b(?=[^>]*\bid=\"whisk-boot\")([^>]*)>(.*?)</script>"s, exported)
    boot === nothing && error("Expected a Whisk BonitoBook static export at $whisk_site")
    occursin(r"\bdata-program=\"[^\"]*WhiskAppCompiled\.serve\(", boot[1]) ||
        error("Rebuild the BonitoBook snapshot at $whisk_site with the current Wasm exporter before exporting Makie Lab")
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

function read_model_capture(model_dir, filename)
    basename(filename) == filename || error("Invalid model manifest path $filename")
    capture = JSON.parse(read(joinpath(model_dir, filename), String); dicttype=Dict)
    text = only(step["args"] for step in capture["steps"] if step["name"] == "text")
    get(text, "prefix_tokens", 0) > 0 || error("$filename needs the cached cheatsheet prompt")
    return capture, text
end

# The bytes of the files a capture loads: weight pack ranges and the store's files.
function model_files!(files, value::AbstractDict, model_dir)
    if haskey(value, "file") && haskey(value, "encoding")
        range = get(value, "range", nothing)
        if range === nothing
            files[value["file"]] = filesize(joinpath(model_dir, value["file"]))
        else
            files[(range["url"], range["start"])] = range["size"]
        end
    end
    foreach(child -> model_files!(files, child, model_dir), values(value))
    return files
end
model_files!(files, values::AbstractVector, model_dir) =
    (foreach(child -> model_files!(files, child, model_dir), values); files)
model_files!(files, value, model_dir) = files

download_bytes(capture, model_dir) = sum(values(model_files!(Dict{Any,Int}(), capture, model_dir)))

"""Export Makie Lab beside the Whisk BonitoBook demo, reusing its runtime files."""
function export_lab(site, web_sources, model_dir, executor_file; weights_base)
    root = abspath(site)
    manifest, text = read_model_capture(model_dir, "qwen.json")
    download = download_bytes(manifest, model_dir)
    examples = JSON.parse(read(joinpath(@__DIR__, "examples.json"), String))
    target = mkpath(joinpath(root, "makie-lab"))
    model = mkpath(joinpath(target, "model"))
    variants = get!(manifest, "adapter_variants") do
        file = joinpath(model_dir, "adapter-variants.json")
        isfile(file) ? JSON.parse(read(file, String); dicttype=Dict) : []
    end
    for spec in variants
        filename = spec["file"]
        variant, variant_text = read_model_capture(model_dir, filename)
        variant["requirements"]["subgroup"] == spec["subgroup"] ||
            error("$filename must target $(spec["subgroup"])-lane subgroups")
        all(variant_text[key] == text[key] for key in ("context", "prefix_tokens", "tokenizer", "eos")) ||
            error("$filename must use the same tokenizer and documentation context as qwen.json")
        relocate_weights!(variant, weights_base)
        write(joinpath(model, filename), JSON.json(variant))
    end
    relocate_weights!(manifest, weights_base)
    write(joinpath(model, "qwen.json"), JSON.json(manifest))
    cp(joinpath(model_dir, "store"), joinpath(model, "store"); force=true)
    cp(joinpath(model_dir, "qwen-license.txt"), joinpath(model, "qwen-license.txt"); force=true)
    export_notebook(joinpath(target, "whisk"), joinpath(root, "bonitobook"), first(examples))
    mktempdir() do directory
        player = joinpath(directory, "player.js")
        executor = joinpath(directory, "executor.js")
        cp(joinpath(web_sources, "player.js"), player)
        cp(executor_file, executor)
        patches = joinpath.(@__DIR__, ("player.patch", "executor.patch"))
        run(Cmd(`git apply --no-index --whitespace=nowarn $patches`; dir=directory))
        Bonito.export_static(joinpath(target, "index.html"),
            lab_app(examples, player, abspath(web_sources), executor, manifest["features"], download);
            asset_server=Bonito.AssetFolder(root, target))
    end
    return target
end

if abspath(PROGRAM_FILE) == @__FILE__
    length(ARGS) == 5 || error("Usage: page.jl SITE TOOLBOX_WEB MODEL_ASSETS EXECUTOR WEIGHTS_BASE")
    MakieLab.export_lab(ARGS[1:4]...; weights_base=ARGS[5])
end

end
