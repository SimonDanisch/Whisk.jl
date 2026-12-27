const { run, check, colors, difference } = require("../../test/browser.cjs");

run(async page => {
    const status = "document.getElementById('hems-status')?.textContent ?? ''";
    const bill = `(${status}).match(/week's bill € (-?[0-9.]+)/)?.[1]`;
    const charts = "document.querySelectorAll('canvas').length";
    if (!check(await page.waitFor(`${bill} !== undefined && ${charts} === 6`, 120),
               "Tulip solves the starting week and all six plots mount")) return;

    // The price chart is fixed. The second canvas plots the optimized bill.
    await page.evaluate("document.querySelectorAll('canvas')[1].dataset.hemsCost = ''");
    const plot = async () => page.picture(await page.area("[data-hems-cost]"));
    const before = await plot();
    check(colors(before) > 16, "The cost chart draws");
    const initialBill = await page.evaluate(bill);
    const slider = await page.area("input[aria-label='Solar PV']");
    page.click(slider.x + slider.width / 2, slider.y + slider.height / 2);
    page.press("End");
    check(await page.waitFor(`${bill} !== undefined && ${bill} !== ${JSON.stringify(initialBill)}`, 30),
          "A keyboard change recalculates the bill");
    check(await page.waitFor(async () => difference(before, await plot()) > 0.002, 20),
          "The calculation redraws the cost chart");
});
