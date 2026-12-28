// browser.cjs — a built page in a browser engine, for the checks that run before a
// site is published (test/app-page.cjs, examples/bonitobook/check.cjs). They are main
// scripts of Electron:
//
//     electron --ozone-platform=x11 <check>.cjs <directory or URL of the page>
//
// The window is never shown and renders offscreen, WebGL in software: nothing appears
// on the desktop of whoever works at the machine, and no GPU is needed. A machine
// without a display runs it under `xvfb-run`.
const { app, BrowserWindow } = require('electron');
const http = require('node:http');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

// In a Wayland session Electron would otherwise open its windows there, where a
// picture of an offscreen window is answered once and then never again. The platform
// is chosen before this script runs, so it has to be on the command line.
if (process.platform === 'linux' && app.commandLine.getSwitchValue('ozone-platform') !== 'x11') {
  console.error('run this with `electron --ozone-platform=x11 <script> <page>`');
  app.exit(2);
}
// A profile of its own, removed at the end. A page keeps the parts of its module in the
// browser's storage, some hundred MB for every page and every address it is served
// from, which would otherwise pile up in the profile of whoever runs the check.
const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'whisk-check-'));
app.setPath('userData', profile);
process.on('exit', () => {
  try {
    fs.rmSync(profile, { recursive: true, force: true, maxRetries: 3 });
  } catch (error) {
    if (error.code !== 'EPERM' && error.code !== 'EBUSY') throw error;
  }
});
// (the browser's other processes write a few files into it while they end: what an
// earlier check left that way goes now)
for (const name of fs.readdirSync(os.tmpdir())) {
  const left = path.join(os.tmpdir(), name);
  if (name.startsWith('whisk-check-') && Date.now() - fs.statSync(left).mtimeMs > 3600e3) {
    try {
      fs.rmSync(left, { recursive: true, force: true, maxRetries: 3 });
    } catch (error) {
      if (error.code !== 'EPERM' && error.code !== 'EBUSY') throw error;
    }
  }
}
app.commandLine.appendSwitch('use-angle', 'swiftshader');
app.commandLine.appendSwitch('enable-unsafe-swiftshader');
app.commandLine.appendSwitch('ignore-gpu-blocklist');

const TYPES = {
  '.html': 'text/html; charset=utf-8', '.mjs': 'text/javascript', '.js': 'text/javascript',
  '.wasm': 'application/wasm', '.css': 'text/css', '.json': 'application/json',
};

// Serve the files of `directory` on a free port of this machine; resolves to the
// server, whose `url` is the address of the directory.
function serve(directory) {
  const root = path.resolve(directory);
  const server = http.createServer((request, response) => {
    const name = decodeURIComponent(new URL(request.url, 'http://localhost').pathname);
    const file = path.join(root, name.endsWith('/') ? `${name}index.html` : name);
    if (!file.startsWith(root) || !fs.existsSync(file) || !fs.statSync(file).isFile()) {
      response.writeHead(404).end('not found');
      return;
    }
    response.writeHead(200, { 'Content-Type': TYPES[path.extname(file)] ?? 'application/octet-stream' });
    fs.createReadStream(file).pipe(response);
  });
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => {
    server.url = `http://127.0.0.1:${server.address().port}/`;
    resolve(server);
  }));
}

const pause = (seconds) => new Promise((resolve) => setTimeout(resolve, 1000 * seconds));

// A page in a window that is not shown. `log` is what the page and its workers wrote
// to the console, and the end of a process of theirs.
class Page {
  constructor(window, server) {
    this.window = window;
    this.server = server;
    this.log = [];
    this.started = Date.now();
  }

  // The value of the JavaScript expression `js` in the page. A page that does not
  // answer within `seconds` (it is busy, or its process has ended) is an error.
  async evaluate(js, seconds = 20) {
    const contents = this.window.webContents;
    if (contents.isCrashed()) throw new Error('the process of the page has ended');
    let timer;
    const late = new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`the page did not answer within ${seconds} s`)), 1000 * seconds);
    });
    try {
      return await Promise.race([contents.executeJavaScript(js, true), late]);
    } finally {
      clearTimeout(timer);
    }
  }

  // Wait until `condition` (a JavaScript expression of the page, or a function here)
  // is true: whether it became true within `seconds`.
  async waitFor(condition, seconds = 120, interval = 0.3) {
    const holds = typeof condition === 'function' ? condition : () => this.evaluate(`Boolean(${condition})`);
    const deadline = Date.now() + 1000 * seconds;
    while (Date.now() < deadline) {
      if (await holds()) return true;
      await pause(interval);
    }
    return false;
  }

  // What the window shows, or the rectangle `area` of it ({x, y, width, height}): the
  // colors of its pixels, four bytes each.
  async picture(area) {
    const image = await this.window.webContents.capturePage(area);
    return image.toBitmap();
  }

  // The rectangle of the first element that matches `selector`, scrolled into view.
  async area(selector) {
    const box = await this.evaluate(`(() => {
      const element = document.querySelector(${JSON.stringify(selector)});
      element.scrollIntoView({ block: 'center' });
      const box = element.getBoundingClientRect();
      return [box.x, box.y, box.width, box.height];
    })()`);
    await pause(0.3);
    const [x, y, width, height] = box.map(Math.round);
    return { x, y, width, height };
  }

  // Mouse and keyboard, as a reader's: Electron's input events.
  click(x, y) {
    const at = { x: Math.round(x), y: Math.round(y), button: 'left', clickCount: 1 };
    for (const type of ['mouseMove', 'mouseDown', 'mouseUp']) this.window.webContents.sendInputEvent({ type, ...at });
  }

  press(keyCode, modifiers = []) {
    for (const type of ['keyDown', 'keyUp']) this.window.webContents.sendInputEvent({ type, keyCode, modifiers });
  }

  // Insert `text` where the keyboard focus is, as a paste does.
  insert(text) {
    return this.window.webContents.insertText(text);
  }

  seconds() {
    return ((Date.now() - this.started) / 1000).toFixed(1);
  }
}

// Open the page at `target`, the directory of a built page or a URL, in a new window.
async function openPage(target, { width = 1400, height = 1000, route = "/" } = {}) {
  await app.whenReady();
  const server = /^https?:/.test(target) ? null : await serve(target);
  const window = new BrowserWindow({
    width, height, show: false,
    // a hidden window paints no frames; rendered offscreen, the page runs as in a
    // window that is looked at
    webPreferences: { offscreen: true, backgroundThrottling: false },
  });
  if (window.isVisible()) throw new Error('the window of the check is visible');
  const page = new Page(window, server);
  // (its workers write to the console of the page)
  window.webContents.on('console-message', (event) => {
    // Electron's advice to the authors of apps is no message of the page
    event.message.includes('Electron Security Warning') || page.log.push(event.message);
  });
  app.on('render-process-gone', (_event, _contents, details) =>
    page.log.push(`render process gone: ${details.reason} (exit code ${details.exitCode})`));
  app.on('child-process-gone', (_event, details) =>
    page.log.push(`${details.type} process gone: ${details.reason} (exit code ${details.exitCode})`));
  // a page that is not there says so with its status, not with an error
  window.webContents.on('did-navigate', (_event, url, status) => { page.status ??= status; });
  // not awaited: a page that hangs while it loads is the caller's to notice
  window.loadURL(server ? new URL(route, server.url).href : target).catch((error) => { page.status ??= String(error); });
  return page;
}

// How many different colors `pixels` (of `Page.picture`) has: one for an area that
// shows nothing.
function colors(pixels) {
  const seen = new Set();
  for (let at = 0; at + 3 < pixels.length; at += 4) seen.add(pixels.readUInt32LE(at));
  return seen.size;
}

// The share of the pixels in which the pictures `a` and `b` of one area differ.
function difference(a, b) {
  if (a.length !== b.length) return 1;
  let different = 0;
  for (let at = 0; at + 3 < a.length; at += 4) different += a.readUInt32LE(at) !== b.readUInt32LE(at);
  return different / (a.length / 4);
}

// The checks of a main script: `check(passed, what)` notes one, `finish(page)` prints
// the console of a page that failed one and ends the process with the result.
const failed = [];
function check(passed, what) {
  console.log(`${passed ? 'ok    ' : 'FAILED'}  ${what}`);
  passed || failed.push(what);
  return passed;
}
function finish(page) {
  if (failed.length > 0) {
    console.log(`\nThe console of the page (its last lines):\n${page.log.slice(-40).map((line) => `  ${line.slice(0, 400)}`).join('\n')}`);
  }
  // (Electron closes the window as it exits. Destroyed here first, the process ended
  // with a fatal error of V8 instead of this status, in a third of the runs on a busy
  // machine: "Invoke in DisallowJavascriptExecutionScope", while the profile is removed)
  app.exit(failed.length > 0 ? 1 : 0);
}

// The page to check, from the command line of a main script (which Electron's own
// switches are part of).
function target() {
  const given = process.argv.slice(1).filter((argument) => !argument.startsWith('--'));
  if (given.length !== 2) {
    console.error('usage: electron --ozone-platform=x11 <script> <directory or URL of the page>');
    app.exit(2);
  }
  return given[1];
}

// A main script's whole run: a failure of its own (a page that stops answering) is a
// failed check like any other.
async function run(checks, options) {
  const page = await openPage(target(), options);
  try {
    await page.waitFor(() => page.status !== undefined, 60);
    if (page.status !== 200) throw new Error(`the page could not be opened: ${page.status ?? 'no answer'}`);
    await checks(page);
  } catch (error) {
    check(false, String(error));
  }
  finish(page);
}

// The Julia side of a page of Whisk's hosts talks to it through `window.whisk`. This
// expression counts the messages from Julia from its first evaluation on, and is their
// number. (The connection's own JavaScript replaces `receive` when it starts, so the
// count is put in again whenever it is found missing.)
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

// Whether Julia has stopped, or never started: the hosts say so in the page, on top of
// what it shows.
const STOPPED = `document.body !== null && /Julia (stopped|could not be loaded)/.test(document.body.innerText)`;

module.exports = { run, openPage, check, pause, colors, difference, MESSAGES, STOPPED };
