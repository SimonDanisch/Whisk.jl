const { chromium } = require("playwright");
const verify = require("./check.cjs");

async function checkDemo(url) {
    const browser = await chromium.launch({
        executablePath: process.env.CHROMIUM_EXECUTABLE,
        args: ["--use-angle=swiftshader", "--enable-unsafe-swiftshader"],
    });
    const failures = [];
    try {
        for (const [width, height] of [[1440, 1000], [390, 844]]) {
            const page = await browser.newPage({ viewport: { width, height } });
            const log = [];
            page.on("pageerror", error => log.push(`Uncaught ${error.stack}`));
            const response = await page.goto(url);
            if (!response?.ok()) throw new Error(`The demo failed to load from ${url}`);

            await verify({
                log,
                evaluate: expression => page.evaluate(expression),
                async waitFor(condition, seconds = 15) {
                    const deadline = Date.now() + seconds * 1000;
                    do {
                        const ready = typeof condition === "function" ? await condition() : await page.evaluate(condition);
                        if (ready) return true;
                        await new Promise(resolve => setTimeout(resolve, 100));
                    } while (Date.now() < deadline);
                    return false;
                },
                async area(selector) {
                    const locator = page.locator(selector);
                    await locator.evaluate(element => {
                        element.scrollIntoView({ block: "center", inline: "nearest" });
                        return new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                    });
                    return locator.boundingBox();
                },
                picture: clip => page.screenshot({ clip }),
                click: (x, y) => page.mouse.click(x, y),
                press: key => page.keyboard.press(key === "Right" ? "ArrowRight" : key),
            }, (passed, label) => {
                console.log(`${passed ? "PASS" : "FAIL"} ${width}px ${label}`);
                if (!passed) failures.push(`${width}px ${label}`);
                return passed;
            });
            if (log.length) console.error(log.join("\n"));
            await page.close();
        }
    } finally {
        await browser.close();
    }
    if (failures.length) throw new Error(failures.join("\n"));
}

checkDemo(process.argv[2]).catch(error => {
    console.error(error);
    process.exitCode = 1;
});
