const { run, check } = require("./browser.cjs");

run(async (page) => {
    const config = await page.evaluate(`fetch("./model/qwen.json").then(response => response.json())
        .then(manifest => manifest.steps.find(step => step.name === "text").args)`);
    check(config.prefix_tokens > 0, "the model manifest has the Makie documentation prefix");

    const open = `Array.from(document.querySelectorAll("button"))
        .find(button => button.textContent === "Open notebook")`;
    if (!check(await page.waitFor(`(${open})?.disabled === false`, 30), "the notebook button is ready")) return;
    await page.evaluate(`(${open}).click()`);
    const drawn = await page.waitFor(`(() => {
        const doc = document.querySelector("iframe")?.contentDocument;
        const canvas = doc?.querySelector(".cell-output-julia canvas");
        const starter = Array.from(document.querySelectorAll("button"))
            .find(button => button.textContent === "Load starter");
        return canvas?.width > 0 && !doc.querySelector(".cell-output-julia .wglmakie-spinner") && !starter.hidden;
    })()`, 120);
    if (!check(drawn, "Whisk renders the linked-axes plot with the shared BonitoBook runtime")) return;

    await page.evaluate(`(() => {
        const buttons = Array.from(document.querySelectorAll("button"));
        buttons.find(button => button.textContent === "Add a second series").click();
        buttons.find(button => button.textContent === "Load starter").click();
    })()`);
    check(await page.waitFor(`document.querySelector("iframe").contentDocument
        .querySelector(".monaco-editor-div.language-julia .view-lines")?.textContent.includes("axislegend")`, 30),
        "the Bonito observable updates the notebook cell");
}, { route: "/makie-lab/" });
