const { run, check } = require("./browser.cjs");
const { app, session } = require("electron");
const fs = require("fs");
const path = require("path");

// This check needs the notebook and response bridge, not the inference weights.
app.whenReady().then(() => session.defaultSession.webRequest.onBeforeRequest(
    { urls: ["https://huggingface.co/*qwen-weights-*.bin*"] },
    (_details, respond) => respond({ cancel: true }),
));

run(async (page) => {
    const captures = await page.evaluate(`(async () => {
        const load = name => fetch(new URL("./model/" + name, location.href)).then(response => response.json());
        const base = await load("qwen.json");
        const variants = await Promise.all(base.adapter_variants.map(variant => load(variant.file)));
        return [base, ...variants].map(capture => ({
            subgroup: capture.requirements.subgroup,
            text: capture.steps.find(step => step.name === "text").args,
        }));
    })()`);
    const [base, ...variants] = captures;
    check(base.text.prefix_tokens > 0, "the model manifest has the cached cheatsheet prompt");
    check(base.subgroup === 64 && [32, 128].every(width => variants.some(variant => variant.subgroup === width)) &&
        variants.every(variant => variant.text.prefix_tokens === base.text.prefix_tokens &&
            variant.text.tokenizer.file === base.text.tokenizer.file),
        "the 32-, 64-, and 128-lane graphs use the same cheatsheet prompt and tokenizer");
    check(captures.every(capture => capture.text.prefill.some(plan => plan.padded && plan.tokens === 128)),
        "every subgroup variant can process a partial prompt tile in one pass");

    check(await page.evaluate(`/downloads about \\d+\\.\\d+ GB of model weights/.test(document.querySelector(".download-notice")?.textContent ?? "")`),
        "the first-download notice is visible");
    const drawn = await page.waitFor(`(() => {
        const doc = document.querySelector("iframe")?.contentDocument;
        const canvas = doc?.querySelector(".cell-output-julia canvas");
        const starter = Array.from(document.querySelectorAll("button"))
            .find(button => button.textContent === "Load starter");
        return canvas?.width > 0 && !doc.querySelector(".cell-output-julia .wglmakie-spinner") && !starter.disabled;
    })()`, 120);
    if (!check(drawn, "the BonitoBook notebook starts automatically and draws its starter plot")) return;

    await page.evaluate(`(() => {
        const buttons = Array.from(document.querySelectorAll("button"));
        buttons.find(button => button.textContent === "Add a second series").click();
        buttons.find(button => button.textContent === "Load starter").click();
    })()`);
    check(await page.waitFor(`document.querySelector("iframe").contentDocument
        .querySelector(".monaco-editor-div.language-julia .view-lines")?.textContent.includes("axislegend")`, 30),
        "the Bonito observable can replace the starter notebook");

    // Bonito's Slider is in scope of every cell; Makie Lab cells must get Makie's.
    await page.evaluate(`(() => {
        const buttons = Array.from(document.querySelectorAll("button"));
        buttons.find(button => button.textContent === "Read a slider value").click();
        buttons.find(button => button.textContent === "Load starter").click();
    })()`);
    if (check(await page.waitFor(`document.querySelector("iframe").contentDocument
        .querySelector(".monaco-editor-div.language-julia .view-lines")?.textContent.includes("Slider")`, 30),
        "the slider starter opens")) {
        await page.evaluate(`document.querySelector("iframe").contentDocument
            .querySelector(".monaco-editor-div.language-julia").closest(".bb-cell").querySelector(".run-cell").click()`);
        check(await page.waitFor(`(() => {
            const output = document.querySelector("iframe").contentDocument.querySelector(".cell-output-julia");
            return !!output?.querySelector("canvas") && !/Error/.test(output.textContent);
        })()`, 120), "the slider starter draws with Makie's Slider");
    }

    const markdown = [
        "## Model response", "", "Here is an **editable** example.", "",
        "```julia", "sum(1:9)", "```", "", "And a second cell:", "",
        "```julia", "sum(1:5)", "```",
    ].join("\n");
    await page.evaluate(`document.getElementById("qwen").dispatchEvent(new CustomEvent("makie-lab-answer", {
        detail: { markdown: ${JSON.stringify(markdown)}, reason: "stop" }
    }))`);
    if (!check(await page.waitFor(`(() => {
        const doc = document.querySelector("iframe").contentDocument;
        const cells = doc.querySelectorAll(".monaco-editor-div.language-julia .view-lines");
        return doc.querySelector(".markdown-body h2")?.textContent === "Model response" &&
            doc.querySelector(".markdown-body strong")?.textContent === "editable" &&
            cells.length === 2 && cells[0].textContent.includes("sum(1:9)") &&
            cells[1].textContent.includes("sum(1:5)");
    })()`, 45), "the answer renders its Markdown and both editable Julia cells in BonitoBook")) return;

    check(await page.evaluate(`(() => {
        const doc = document.querySelector("iframe").contentDocument;
        const editors = doc.querySelectorAll(".monaco-editor-div.language-julia");
        return [...editors].every((editor, index) => {
            const output = editor.closest(".bb-cell").querySelector(".cell-output-julia");
            return output?.textContent.trim() !== ["45", "15"][index];
        });
    })()`), "the generated cells have not run automatically");
    await page.evaluate(`document.querySelector("iframe").contentDocument
        .querySelector(".monaco-editor-div.language-julia").closest(".bb-cell").querySelector(".run-cell").click()`);
    check(await page.waitFor(`document.querySelector("iframe").contentDocument
        .querySelector(".monaco-editor-div.language-julia").closest(".bb-cell")
        .querySelector(".cell-output-julia")?.textContent.trim() === "45"`, 30),
        "the reader can run a generated Julia cell");

    // Answers are checked in the notebook's Julia before they open; failures come back
    // with what Julia knows about the names involved.
    const askCheck = markdown => page.evaluate(`new Promise(resolve =>
        document.getElementById("qwen").dispatchEvent(new CustomEvent("makie-lab-check", {
            detail: { markdown: ${JSON.stringify(markdown)}, respond: resolve } })))`);
    const failing = await askCheck(["```julia", "using CairoMakie", "CairoMakie.activate!()", "fig = Figure()",
        "ax = Axis(fig[1, 1])", "histogram!(ax, randn(100))", "fig", "```"].join("\n"));
    check(failing.ok === false && failing.feedback.includes("`hist!`"),
        "a failing answer comes back with the error and a similar Makie function");
    // `width` is also a layout attribute of every block: no advice to move it to the axis.
    const attribute = await askCheck(["```julia", "using WGLMakie", "fig = Figure()", "ax = Axis(fig[1, 1])",
        "band!(ax, 1:3, [1, 2, 3], [2, 3, 4]; width = 2)", "fig", "```"].join("\n"));
    check(attribute.ok === false && attribute.feedback.includes("`band!`") &&
        attribute.feedback.includes("strokewidth") && !attribute.feedback.includes("Axis(fig"),
        "an invalid plot attribute comes back with the plot's similar attributes");
    const passing = await askCheck(["```julia", "using GLMakie", "fig = Figure()",
        "hist!(Axis(fig[1, 1]), randn(100))", "fig", "```"].join("\n"));
    check(passing.ok === true, "an answer whose code draws a figure passes the check");

    // The model answers by adapting the cheatsheet's examples: each must run here.
    const cheatsheet = fs.readFileSync(path.join(__dirname, "..", "examples", "makie-lab", "cheatsheet.md"), "utf8");
    const examples = [...cheatsheet.matchAll(/^```julia\n[\s\S]*?^```$/gm)].map(match => match[0]);
    const failures = [];
    for (const example of examples) {
        const result = await askCheck(example);
        if (result.ok !== true) failures.push(`${example.split("\n").find(line => /!\(|Figure|Axis/.test(line))}: ${result.summary}`);
    }
    check(examples.length >= 10 && failures.length === 0,
        `all ${examples.length} cheatsheet examples run in the notebook` + (failures.length ? `; failing: ${failures.join("; ")}` : ""));

    const documentation = ["Docs style:", "", "```julia", "using CairoMakie", "CairoMakie.activate!() # hide",
        "fig = Figure()", "fig", "```"].join("\n");
    await page.evaluate(`document.getElementById("qwen").dispatchEvent(new CustomEvent("makie-lab-answer", {
        detail: { markdown: ${JSON.stringify(documentation)}, reason: "stop" }
    }))`);
    check(await page.waitFor(`(() => {
        const text = document.querySelector("iframe").contentDocument
            .querySelector(".monaco-editor-div.language-julia .view-lines")?.textContent ?? "";
        return text.includes("WGLMakie") && !text.includes("CairoMakie") && !text.includes("activate!");
    })()`, 45), "backend setup from the documentation becomes using WGLMakie");

    const partial = ["## Partial response", "", "```julia", "lines!("].join("\n");
    await page.evaluate(`document.getElementById("qwen").dispatchEvent(new CustomEvent("makie-lab-answer", {
        detail: { markdown: ${JSON.stringify(partial)}, reason: "limit" }
    }))`);
    check(await page.waitFor(`(() => {
        const doc = document.querySelector("iframe").contentDocument;
        return doc.querySelector(".markdown-body h2")?.textContent === "Partial response" &&
            !doc.querySelector(".cell-output-julia") &&
            document.getElementById("notebook-status").textContent.includes("token limit");
    })()`, 30), "the token limit is visible and an unfinished Julia block stays read-only");
}, { route: "/makie-lab/" });
