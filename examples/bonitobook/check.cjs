// Check the notebook's page in a browser engine, as a reader would find it:
//
//     electron --ozone-platform=x11 examples/bonitobook/check.cjs <directory or URL of the page>
//
// Until Julia runs, the page has to show the notebook as a still copy, with the outputs
// of its cells. Then it has to start Julia and show the notebook Julia renders, again
// with the outputs of its cells, none of them an error and at least one a figure that
// is drawn. Julia has to answer a slider, and has to run code that the page was not
// built with. Ends with status 1 if any of this fails (test/browser.cjs).
const { run, check, pause, colors, MESSAGES, STOPPED } = require('../../test/browser.cjs');

// the code editors that are shown, top to bottom
const EDITORS = `Array.from(document.querySelectorAll('.monaco-editor')).filter((editor) => editor.getBoundingClientRect().width > 0)`;
// what the cells show below their editors
const OUTPUTS = `(() => {
  const outputs = Array.from(document.querySelectorAll('.cell-output'));
  return {
    shown: outputs.filter((output) => output.innerText.trim().length > 0 || output.querySelector('canvas')).length,
    errors: outputs.map((output) => output.innerText).filter((text) => /Error|ERROR/.test(text)).map((text) => text.slice(0, 300)),
  };
})()`;

// Replace the source of the cell of the `index`-th editor by `code` and run it; the
// text of the cell is then `cellText(index)`.
async function runCell(page, index, code) {
  // into the editor's last line: a cell shows buttons at its top right while the
  // pointer is over it, and one of them hides the editor
  const [x, y] = await page.evaluate(`(() => {
    const editor = ${EDITORS}[${index}];
    editor.scrollIntoView({ block: 'center' });
    const box = editor.getBoundingClientRect();
    return [box.x + 220, box.y + box.height - 9];
  })()`);
  await pause(0.4);
  page.click(x, y);
  await pause(0.3);
  page.press('A', [process.platform === 'darwin' ? 'meta' : 'control']);
  await pause(0.2);
  await page.insert(code);
  await pause(1.5);
  page.press('Enter', ['shift']);
}
const cellText = (index) => `(() => {
  const editor = ${EDITORS}[${index}];
  const cell = editor.closest('.cell-editor')?.parentElement ?? editor.parentElement.parentElement;
  return cell.innerText;
})()`;

run(async (page) => {
  // The page is the notebook from the start: what Bonito exports without a connection,
  // with the cells run when the page was built. Julia takes seconds to arrive.
  const copy = await page.waitFor(`(() => {
    if (!window.whisk || window.whisk.startup || !document.getElementById('whisk-loading')) return false;
    return ${OUTPUTS}.shown >= 10;
  })() || ${STOPPED}`, 90, 0.1);
  check(copy && !(await page.evaluate(`Boolean(window.whisk.startup) || ${STOPPED}`)),
        `the page shows the notebook as a still copy while Julia loads (after ${page.seconds()} s)`);

  const started = await page.waitFor(`window.whisk && window.whisk.startup || ${STOPPED}`, 900);
  if (!check(started && !(await page.evaluate(STOPPED)), `Julia started and sent the notebook (after ${page.seconds()} s)`)) return;
  await page.waitFor(`document.querySelectorAll('.monaco-editor').length >= 2`, 120);
  await page.evaluate(MESSAGES);

  // the cells ran before Julia rendered the page: their outputs come with it
  let outputs = await page.evaluate(OUTPUTS);
  for (let quiet = 0; quiet < 5 && Number(page.seconds()) < 600; quiet++) {
    await pause(1);
    const now = await page.evaluate(OUTPUTS);
    if (now.shown !== outputs.shown) quiet = 0;
    outputs = now;
  }
  check(outputs.shown >= 10, `${outputs.shown} cells show their output (after ${page.seconds()} s)`);
  check(outputs.errors.length === 0, `no cell shows an error${outputs.errors.map((text) => `\n          ${text}`).join('')}`);

  const figure = await page.evaluate(`document.querySelector('.cell-output canvas') !== null`);
  const drawn = figure && await page.waitFor(async () => colors(await page.picture(await page.area('.cell-output canvas'))) > 16, 120, 1);
  check(drawn, 'a figure is drawn');

  if (await page.evaluate(`document.querySelector('.cell-output input[type=range]') !== null`)) {
    const before = await page.evaluate(MESSAGES);
    await page.evaluate(`(() => {
      const slider = document.querySelector('.cell-output input[type=range]');
      slider.value = slider.value === slider.max ? slider.min : slider.max;
      slider.dispatchEvent(new Event('input', { bubbles: true }));
    })()`);
    check(await page.waitFor(async () => (await page.evaluate(MESSAGES)) > before, 120), 'Julia answered a slider');
  }

  // code the page was not built with: the text is put together when it runs
  await runCell(page, 0, 'string("new", "-code-", sum(1:8) + 6)');
  const ran = await page.waitFor(async () => (await page.evaluate(cellText(0))).includes('new-code-42'), 180);
  check(ran, `Julia ran new code (after ${page.seconds()} s)`);
  check(!(await page.evaluate(STOPPED)), 'Julia is still running');
});
