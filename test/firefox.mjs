// Open a page of Whisk's hosts in Firefox and say whether Julia starts there:
//
//     node test/firefox.mjs <directory or URL of the page> [picture.png]
//
// Firefox runs without a window (`--headless`) and with a profile of its own, which is
// removed at the end: nothing of whoever works at the machine is touched. It is driven
// over WebDriver BiDi, which Firefox speaks itself, so nothing has to be installed.
//
// Prints what the page says while it loads, how long Julia took to start, what the page
// shows then, whether Julia answers a slider or a dropdown if there is one, and the
// errors of the page's console. In a notebook it also types a function into a cell and
// runs it: code the page was not built with, which says how long a call took (compiled
// in the page, that is a thousandth of a second; interpreted, a hundred times as long).
// Ends with status 1 if Julia did not start or does not answer.
import { spawn } from 'node:child_process';
import { createReadStream, existsSync, mkdtempSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { createServer as createWebServer } from 'node:http';
import { tmpdir } from 'node:os';
import { extname, join, resolve as absolute } from 'node:path';
import { createServer } from 'node:net';

const [target, picture] = process.argv.slice(2);
if (!target) {
  console.error('usage: node test/firefox.mjs <directory or URL of the page> [picture.png]');
  process.exit(2);
}
const pause = (seconds) => new Promise((resolve) => setTimeout(resolve, 1000 * seconds));

// A directory is served from this machine, as any static host would.
const TYPES = { '.html': 'text/html; charset=utf-8', '.mjs': 'text/javascript', '.js': 'text/javascript',
                '.wasm': 'application/wasm', '.css': 'text/css', '.json': 'application/json' };
let url = target;
let site;
if (!/^https?:/.test(target)) {
  const root = absolute(target);
  site = createWebServer((request, response) => {
    const name = decodeURIComponent(new URL(request.url, 'http://localhost').pathname);
    const file = join(root, name.endsWith('/') ? `${name}index.html` : name);
    if (!file.startsWith(root) || !existsSync(file) || !statSync(file).isFile()) return response.writeHead(404).end('not found');
    response.writeHead(200, { 'Content-Type': TYPES[extname(file)] ?? 'application/octet-stream' });
    createReadStream(file).pipe(response);
  });
  await new Promise((resolve) => site.listen(0, '127.0.0.1', resolve));
  url = `http://127.0.0.1:${site.address().port}/`;
}

// a port nobody listens on
const port = await new Promise((resolve) => {
  const probe = createServer().listen(0, '127.0.0.1', () => {
    const { port } = probe.address();
    probe.close(() => resolve(port));
  });
});
const profile = mkdtempSync(join(tmpdir(), 'whisk-firefox-'));
const firefox = spawn('firefox', ['--headless', '--no-remote', '--profile', profile, '--remote-debugging-port', String(port), 'about:blank'],
                      { stdio: ['ignore', 'ignore', 'pipe'] });
const finish = (status) => {
  site?.closeAllConnections();
  site?.close();
  firefox.kill();
  firefox.once('exit', () => {
    rmSync(profile, { recursive: true, force: true });
    process.exit(status);
  });
};

// Firefox says on its standard error when it listens
await new Promise((resolve, reject) => {
  let said = '';
  firefox.stderr.on('data', (text) => {
    said += text;
    if (said.includes('WebDriver BiDi listening')) resolve();
  });
  firefox.once('exit', (code) => reject(new Error(`Firefox ended with status ${code} before it listened:\n${said}`)));
  setTimeout(() => reject(new Error(`Firefox did not listen within 60 s:\n${said}`)), 60000);
});

const socket = new WebSocket(`ws://127.0.0.1:${port}/session`);
await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = () => reject(new Error('no connection to Firefox')); });
const waiting = new Map();
const errors = [];
let sent = 0;
socket.onmessage = ({ data }) => {
  const message = JSON.parse(data);
  if (message.type === 'event') {
    if (message.method === 'log.entryAdded' && message.params.level === 'error') errors.push(message.params.text);
    return;
  }
  const { resolve, reject } = waiting.get(message.id);
  waiting.delete(message.id);
  message.type === 'success' ? resolve(message.result) : reject(new Error(`${message.error}: ${message.message}`));
};
const command = (method, params = {}) => new Promise((resolve, reject) => {
  waiting.set(++sent, { resolve, reject });
  socket.send(JSON.stringify({ id: sent, method, params }));
});

await command('session.new', { capabilities: {} });
await command('session.subscribe', { events: ['log.entryAdded'] });
const context = (await command('browsingContext.getTree')).contexts[0].context;
await command('browsingContext.setViewport', { context, viewport: { width: 1300, height: 950 } });
// The value of the JavaScript expression `js` in the page (anything JSON can hold).
const evaluate = async (js) => {
  const answer = await command('script.evaluate', {
    expression: `JSON.stringify(${js})`, target: { context }, awaitPromise: true,
  });
  if (answer.type !== 'success') throw new Error(answer.exceptionDetails.text);
  return answer.result.value === undefined ? undefined : JSON.parse(answer.result.value);
};
const waitFor = async (js, seconds, said = () => {}) => {
  const deadline = Date.now() + 1000 * seconds;
  while (Date.now() < deadline) {
    if (await evaluate(`Boolean(${js})`)) return true;
    await said();
    await pause(0.5);
  }
  return false;
};

const STOPPED = `document.body !== null && /Julia (stopped|could not be loaded)|cannot run the page/.test(document.body.innerText)`;
const STATUS = `(document.getElementById('whisk-status') ?? document.getElementById('status'))?.textContent ?? null`;
// Julia has sent the page, which replaced the still copy
const STARTED = `window.whisk !== undefined && window.whisk.startup !== undefined`;
// counts Bonito's messages from Julia (see test/browser.cjs)
const MESSAGES = `(() => {
  const julia = window.whisk;
  if (!julia) return 0;
  julia.counted ??= 0;
  if (!julia.receive.counting) {
    const receive = julia.receive;
    julia.receive = function (bytes) { julia.counted++; return receive.call(this, bytes); };
    julia.receive.counting = true;
  }
  return julia.counted;
})()`;

// Mouse and keyboard, as a reader's.
const click = (x, y) => command('input.performActions', { context, actions: [{
  type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' },
  actions: [{ type: 'pointerMove', x: Math.round(x), y: Math.round(y) }, { type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }],
}] });
const CONTROL = '\uE009', SHIFT = '\uE008', ENTER = '\uE007';
const press = (key) => [{ type: 'keyDown', value: key }, { type: 'keyUp', value: key }];
const held = (modifier, key) => [{ type: 'keyDown', value: modifier }, ...press(key), { type: 'keyUp', value: modifier }];
const keys = (actions) => command('input.performActions', { context, actions: [{ type: 'key', id: 'keyboard', actions }] });

// Wait until Julia has sent nothing for a while: what the page does when it opens (a
// notebook runs its cells) is over then.
const settled = async (most = 240) => {
  const deadline = Date.now() + 1000 * most;
  for (let count = await evaluate(MESSAGES), quiet = 0; quiet < 3 && Date.now() < deadline;) {
    await pause(1.5);
    const now = await evaluate(MESSAGES);
    quiet = now === count ? quiet + 1 : 0;
    count = now;
  }
};

const began = Date.now();
const seconds = () => ((Date.now() - began) / 1000).toFixed(1);
let failed = false;
const check = (passed, what) => {
  console.log(`${passed ? 'ok    ' : 'FAILED'}  ${what}`);
  failed ||= !passed;
  return passed;
};
try {
  console.log(`Firefox ${(await evaluate('navigator.userAgent')).match(/Firefox\/\S+/)?.[0]}, JSPI: ${await evaluate(`typeof WebAssembly.Suspending`)}`);
  await command('browsingContext.navigate', { context, url, wait: 'none' });
  let last = '';
  const started = await waitFor(`${STARTED} || ${STOPPED}`, 600, async () => {
    const status = await evaluate(STATUS);
    if (status && status !== last && !/\d+ of \d+ MB/.test(status)) console.log(`        the page says: ${status}`);
    last = status ?? last;
  });
  const stopped = await evaluate(STOPPED);
  if (check(started && !stopped, `Julia started and sent the page (after ${seconds()} s)`)) {
    await evaluate(MESSAGES);
    await pause(3);
    await settled();
    const shown = await evaluate(`({ title: document.title, canvases: document.querySelectorAll('canvas').length,
                                     widgets: document.querySelectorAll('input[type=range], select').length,
                                     editors: document.querySelectorAll('.monaco-editor').length,
                                     text: document.body.innerText.replace(/\\s+/g, ' ').slice(0, 160) })`);
    console.log(`        it shows (after ${seconds()} s): ${JSON.stringify(shown)}`);
    if (shown.widgets > 0) {
      const before = await evaluate(MESSAGES);
      const text = await evaluate(`document.body.innerText`);
      await evaluate(`(() => {
        const element = document.querySelector('input[type=range], select');
        element.scrollIntoView({ block: 'center' });
        if (element.tagName === 'SELECT') {
          element.selectedIndex = element.selectedIndex === element.options.length - 1 ? 0 : element.options.length - 1;
          element.dispatchEvent(new Event('change', { bubbles: true }));
        } else {
          element.value = element.value === element.max ? element.min : element.max;
          element.dispatchEvent(new Event('input', { bubbles: true }));
        }
        return true;
      })()`);
      check(await waitFor(`${MESSAGES} > ${before}`, 120), 'Julia answered a slider or a dropdown');
      const changed = await waitFor(`document.body.innerText !== ${JSON.stringify(text)}`, 20);
      console.log(`        what the page says ${changed ? 'changed with it' : 'did not change with it'}`);
      await settled(60);
    }
    if (shown.editors >= 2) {
      // the first cell's editor, in its last line (the cell shows buttons at its top right)
      const EDITOR = `Array.from(document.querySelectorAll('.monaco-editor')).filter((editor) => editor.getBoundingClientRect().width > 0)[0]`;
      const [x, y] = await evaluate(`(() => {
        const editor = ${EDITOR};
        editor.scrollIntoView({ block: 'center' });
        const box = editor.getBoundingClientRect();
        return [box.x + 220, box.y + box.height - 9];
      })()`);
      await pause(0.5);
      await click(x, y);
      await pause(0.3);
      await keys(held(CONTROL, 'a'));
      const code = 'f(n) = n < 2 ? n : f(n - 1) + f(n - 2); f(20); (f(25), :took, round(Int, 1e6 * @elapsed(f(25))), :microseconds)';
      // in one piece, as a paste: typed key by key, the editor would offer completions,
      // and the keys that run the cell would go to that list
      await evaluate(`document.execCommand('insertText', false, ${JSON.stringify(code)})`);
      await pause(1.5);
      const CELL = `(() => {
        const editor = ${EDITOR};
        return (editor.closest('.cell-editor')?.parentElement ?? editor.parentElement.parentElement).innerText;
      })()`;
      // shift + enter runs the cell; once more if nothing has come of it (the editor was busy)
      let ran = false;
      for (let attempt = 0; attempt < 3 && !ran; attempt++) {
        if (attempt > 0) {
          await click(x, y);
          await pause(0.5);
        }
        await keys(held(SHIFT, ENTER));
        ran = await waitFor(`/75025, :took, \\d+/.test(${CELL})`, attempt === 2 ? 180 : 40);
      }
      const took = ran ? Number((await evaluate(CELL)).match(/75025, :took, (\d+)/)[1]) : null;
      check(ran, `Julia ran code that was typed into a cell${ran ? `: f(25) took ${took} microseconds` : ''}`);
      ran || console.log(`        the cell says: ${(await evaluate(CELL)).replace(/\s+/g, ' ').slice(0, 300)}`);
    }
    check(!(await evaluate(STOPPED)), 'Julia is still running');
  } else {
    console.log(`        the page says: ${(await evaluate(`document.body.innerText.slice(-600)`))}`);
  }
  if (picture) {
    const { data } = await command('browsingContext.captureScreenshot', { context });
    writeFileSync(picture, Buffer.from(data, 'base64'));
  }
  if (errors.length > 0) console.log(`The errors of the page's console:\n${errors.slice(0, 20).map((text) => `  ${text.slice(0, 300)}`).join('\n')}`);
} catch (error) {
  check(false, String(error));
}
finish(failed ? 1 : 0);
