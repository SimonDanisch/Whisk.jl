async function verify(page, check) {
    const plots = ["orbit", "phase", "trace"];
    const peak = 'Number(document.getElementById("peak")?.textContent)';
    const ready = await page.waitFor(`
        document.readyState === "complete" && ${peak} > 30 &&
        ${JSON.stringify(plots)}.every(id => document.querySelector("#" + id + " canvas")?.width > 0) &&
        ((window.whisk?.startup && window.Bonito?.can_send_to_julia()) ||
         performance.getEntriesByType("resource").some(entry => entry.name.endsWith("/graph.wasm")))
    `, 180);
    if (!check(ready, "All three plots and the Julia runtime load")) return;
    check(await page.evaluate("document.documentElement.scrollWidth <= window.innerWidth"),
          "Page fits the viewport without horizontal scrolling");

    async function picture(id) {
        return page.picture(await page.area(`#${id} canvas`));
    }

    async function setSlider(id, key, expected) {
        const box = await page.area(`#${id}`);
        const fraction = await page.evaluate(`(() => {
            const slider = document.getElementById("${id}");
            return (slider.valueAsNumber - Number(slider.min)) / (Number(slider.max) - Number(slider.min));
        })()`);
        await page.click(box.x + 8 + fraction * (box.width - 16), box.y + box.height / 2);
        if (!await page.waitFor(`document.activeElement?.id === "${id}"`, 5)) return false;
        await page.press(key);
        return page.waitFor(`${reading(id)} === ${expected}`, 10);
    }

    const reading = id => `Number(document.getElementById("${id}").closest(".control").querySelector(".value").textContent)`;
    const initialPeak = await page.evaluate(peak);
    const initialOrbit = await picture("orbit");
    check(await setSlider("azimuth", "End", 70), "The view angle works before either solver parameter changes");
    check(await page.waitFor(async () => !(await picture("orbit")).equals(initialOrbit), 15),
          "The initial trajectory rotates");
    check(await page.evaluate(peak) === initialPeak, "The initial peak is preserved during rotation");
    const before = [];
    for (const id of plots) before.push(await picture(id));
    check(await setSlider("rho", "End", 40), "Keyboard changes the driving force");
    check(await page.waitFor(`${peak} > ${initialPeak + 6}`, 20), "The solver produces a higher trajectory");
    for (const [index, id] of plots.entries()) {
        check(!(await picture(id)).equals(before[index]), `${id} redraws from the shared trajectory`);
    }

    const phase = await picture("phase");
    const trace = await picture("trace");
    check(await setSlider("sigma", "End", 18), "Keyboard changes the coupling");
    check(await page.waitFor(async () => !(await picture("phase")).equals(phase) &&
                                        !(await picture("trace")).equals(trace), 15),
          "The coupling updates both secondary plots");
    const solverPeak = await page.evaluate(peak);
    const orbit = await picture("orbit");
    const fixedPhase = await picture("phase");
    const fixedTrace = await picture("trace");
    check(await setSlider("azimuth", "Home", -70), "Keyboard rotates the view");
    for (let i = 0; i < 24; i++) await page.press("Right");
    check(await page.waitFor(`${reading("azimuth")} === -46`, 15),
          "View handles 24 consecutive input events");
    check(await page.waitFor(async () => !(await picture("orbit")).equals(orbit), 15),
          "The orbit redraws after the rotation");
    check(await page.evaluate(peak) === solverPeak, "Rotation preserves the solver output");
    check((await picture("phase")).equals(fixedPhase) && (await picture("trace")).equals(fixedTrace),
          "Rotation leaves the phase portrait and time series untouched");
    check(!page.log.some(message => /Uncaught|LinkError|CompileError|RuntimeError|process gone/.test(message)),
          "Browser reports no WebAssembly errors");
}

if (require.main === module) {
    const { run, check } = require("../../../test/browser.cjs");
    const width = Number(process.env.BONITO_DEMO_WIDTH ?? 1400);
    run(page => verify(page, check), { width });
}

module.exports = verify;
