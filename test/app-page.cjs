// Check a page of an exported Bonito app (`Bonito.export_static` with a
// `Bonito.WasmConnection`) in a browser engine, as a reader would find it:
//
//     electron --ozone-platform=x11 test/app-page.cjs <directory or URL of the page>
//
// Until Julia runs, the page has to show the app as a still copy; then it has to start
// Julia and show the app Julia renders. If the app has a figure, something has to be
// drawn there; if it has sliders and dropdowns, Julia has to answer when they are
// operated; and with both, the figure has to look different afterwards. Ends with
// status 1 if any of this fails (test/browser.cjs).
const { run, check, pause, colors, difference, MESSAGES, STOPPED } = require('./browser.cjs');

// Operate the `index`-th of the elements that match `selector` (move a slider to its
// other end, choose another option of a dropdown) and wait for Julia's answer:
// whether one came.
async function operate(page, selector, index) {
  const before = await page.evaluate(MESSAGES);
  await page.evaluate(`(() => {
    const element = document.querySelectorAll(${JSON.stringify(selector)})[${index}];
    if (element.tagName === 'SELECT') {
      element.selectedIndex = element.selectedIndex === element.options.length - 1 ? 0 : element.options.length - 1;
      element.dispatchEvent(new Event('change', { bubbles: true }));
    } else {
      element.value = element.value === element.max ? element.min : element.max;
      element.dispatchEvent(new Event('input', { bubbles: true }));
    }
  })()`);
  const answered = await page.waitFor(async () => (await page.evaluate(MESSAGES)) > before, 120);
  // what the answer sets off in the page (a figure is drawn again)
  await pause(1.5);
  return answered;
}

run(async (page) => {
  // The page is the app from the start: what Bonito exports without a connection, with
  // what is said about loading below it. Julia takes seconds to arrive. An app that
  // could not be rendered when the page was built is not a copy of it: Bonito shows
  // the error with its backtrace instead.
  const shown = `(() => {
    if (!window.whisk || window.whisk.startup || !document.getElementById('whisk-loading')) return null;
    const app = document.querySelector('[data-jscall-id=root]');
    if (app === null || (app.innerText.trim().length === 0 && app.querySelector('canvas') === null)) return null;
    return { error: app.querySelector('pre.backtrace')?.innerText.split('\\n', 1)[0].slice(0, 160) ?? null };
  })()`;
  let still = null;
  const copy = await page.waitFor(async () => (still = await page.evaluate(shown)) !== null || page.evaluate(STOPPED), 60, 0.1);
  const error = still === null ? null : still.error;
  check(copy && error === null && !(await page.evaluate(`Boolean(window.whisk.startup) || ${STOPPED}`)),
        `the page shows the app as a still copy while Julia loads (after ${page.seconds()} s)` +
        (error === null ? '' : `: it shows the error "${error}"`));

  const started = await page.waitFor(`window.whisk && window.whisk.startup || ${STOPPED}`, 900);
  if (!check(started && !(await page.evaluate(STOPPED)), `Julia started and sent the page (after ${page.seconds()} s)`)) return;

  // the app's scripts load, and a figure is drawn when Julia has answered the size of its canvas
  await page.waitFor(`document.readyState === 'complete'`, 60);
  await page.evaluate(MESSAGES);
  await pause(3);
  const figure = await page.evaluate(`document.querySelector('canvas') !== null`);
  let first;
  if (figure) {
    const drawn = await page.waitFor(async () => colors(await page.picture(await page.area('canvas'))) > 16, 180, 1);
    check(drawn, `the figure is drawn (after ${page.seconds()} s)`);
    first = await page.picture(await page.area('canvas'));
  }

  const widgets = 'input[type=range], select';
  const count = await page.evaluate(`document.querySelectorAll(${JSON.stringify(widgets)}).length`);
  let answered = 0;
  for (let index = 0; index < count; index++) answered += await operate(page, widgets, index);
  count > 0 && check(answered === count, `Julia answered ${answered} of ${count} sliders and dropdowns`);

  if (figure && count > 0) {
    const changed = difference(first, await page.picture(await page.area('canvas')));
    check(changed > 0.002, `the figure changed with them (${(100 * changed).toFixed(1)}% of its pixels)`);
  }
  check(!(await page.evaluate(STOPPED)), 'Julia is still running');
});
