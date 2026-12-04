// Starts Julia in a page of a site that `Whisk.export_site` wrote.
//
// The page is the app as Bonito exports it without a connection: it looks like the app
// and does not answer. This script loads the site's module, shows how far that is, runs
// the page's program in it, and lets the page that the program renders replace this
// one. From then on it carries Bonito's messages between that page and the program.
//
// What it needs to know is on its own element: where the loader and the parts of the
// module are, and the program.
const settings = document.getElementById('whisk-boot').dataset;
const address = (path) => new URL(path, window.location.href).href;
const PAGE = 'P'.charCodeAt(0);
// A large message of Bonito comes in pieces: first `S` with their number, then each
// piece as a message of its own. `pieces` has how many are still to come, and those
// that came.
const PIECES = 'S'.charCodeAt(0);
const pieces = { left: 0, parts: [] };
const joined = (parts) => {
  const whole = new Uint8Array(parts.reduce((length, part) => length + part.length, 0));
  parts.reduce((at, part) => (whole.set(part, at), at + part.length), 0);
  return whole;
};

// what the connection's JavaScript of the app's page talks to; `early` holds Bonito
// messages that arrive before that JavaScript has run
let julia;
window.whisk = {
  post(bytes) { julia.post(bytes); return true; },
  early: [],
  receive(bytes) { this.early.push(bytes); },
};

// The copy is paled, because it does not answer, and what is said about loading lies
// on top of it at the bottom. Bonito's widgets follow the system's color scheme, so
// this does too.
const look = document.createElement('style');
look.textContent = `
  body > :not(#whisk-loading) { opacity: 0.5; }
  #whisk-loading { position: fixed; left: 0; right: 0; bottom: 0; z-index: 100000; padding: 0.6rem 1.2rem 0.8rem;
                   font: 16px/1.55 system-ui, sans-serif; color: #222; background: #fff;
                   border-top: 1px solid #ccc; box-shadow: 0 -2px 12px #0002; }
  #whisk-loading progress { width: 100%; height: 0.6rem; }
  #whisk-loading p { margin: 0.3rem 0; }
  #whisk-status { font-variant-numeric: tabular-nums; }
  #whisk-loading small { color: #777; }
  #whisk-warning { color: #9a5b00; font-weight: 600; }
  @media (prefers-color-scheme: dark) {
    #whisk-loading { color: #ddd; background: #1e1e1e; border-top-color: #444; }
    #whisk-warning { color: #f0b040; }
  }`;
document.head.append(look);
const panel = document.createElement('div');
panel.id = 'whisk-loading';
const reportToParent = settings.reportProgress === 'true' && window.parent !== window;
panel.hidden = reportToParent;
panel.innerHTML = `
  <progress id="whisk-progress" max="1" value="0"></progress>
  <p id="whisk-status">Loading Julia…</p>
  <p><small>Until Julia runs, this is a still copy of the page that does not answer.
  Needs Chrome or Edge 137 or newer.</small></p>`;
// Firefox has what the page needs from version 153 on and starts it, but it is not
// supported yet: a reader found it grinding to a halt there.
if (/\bFirefox\//.test(navigator.userAgent)) {
  const warning = document.createElement('p');
  warning.id = 'whisk-warning';
  warning.textContent = 'Firefox is not supported yet: the page may become very slow or stop answering. It is made for Chrome and Edge.';
  panel.prepend(warning);
}
document.body.append(panel);
const status = document.getElementById('whisk-status');
const progress = document.getElementById('whisk-progress');

function startupStatus(text, { busy = true, received = null, total = null } = {}) {
  status.textContent = text;
  if (reportToParent) {
    window.parent.postMessage({ type: 'whisk-startup', text, busy, received, total }, location.origin);
  }
}

const started = performance.now();
const seconds = () => `${((performance.now() - started) / 1000).toFixed(1)} s`;
const megabytes = (bytes) => Math.round(bytes / 2 ** 20);

// What ends the page: `what` happened, for `reason`. The app may have replaced this
// document by then, so the message goes on top of whatever is shown.
const failed = (what, reason) => {
  console.error(`${what}\n${reason}`);
  startupStatus(what, { busy: false });
  const notice = document.createElement('pre');
  notice.textContent = `${what}\n\n${reason}`;
  notice.style.cssText = 'position: fixed; left: 0; right: 0; bottom: 0; max-height: 40vh; overflow: auto; margin: 0; ' +
    'padding: 0.8rem 1.2rem; font: 13px/1.4 ui-monospace, monospace; white-space: pre-wrap; z-index: 100001; ' +
    'color: #fff; background: #a02020;';
  document.body.append(notice);
};

// Where the reader has got to in the copy: the window, and whatever scrolls inside the
// page, named by its classes, which are those of the same thing in the page to come.
function scrollPlaces() {
  const within = Array.from(document.querySelectorAll('body *'))
    .filter((element) => element.scrollTop > 0 && typeof element.className === 'string' && element.className.trim() !== '')
    .map((element) => ({
      selector: `${element.localName}.${element.className.trim().split(/\s+/).map((name) => CSS.escape(name)).join('.')}`,
      top: element.scrollTop,
    }));
  return { top: window.scrollY, within };
}
// Take the page that replaces the copy to the same place, frame by frame for a while:
// it is laid out bit by bit (editors and figures get their sizes after it has loaded),
// and what is above the reader's place would otherwise push it away. Not once the
// reader has moved the page.
function keepScrolled(scrolled, milliseconds = 3000) {
  let moved = false;
  for (const kind of ['wheel', 'touchmove', 'keydown', 'pointerdown']) {
    window.addEventListener(kind, () => { moved = true; }, { once: true, passive: true, capture: true });
  }
  const until = performance.now() + milliseconds;
  const place = () => {
    if (moved || performance.now() > until) return;
    window.scrollTo(0, scrolled.top);
    for (const { selector, top } of scrolled.within) {
      const element = document.querySelector(selector);
      if (element && element.scrollTop !== top) element.scrollTop = top;
    }
    requestAnimationFrame(place);
  };
  place();
}

// (a function, and not this script's top level, which would have every script after it
// wait for the program: it runs for as long as the page is open)
async function start() {
  if (typeof WebAssembly.Suspending !== 'function') {
    // Julia's tasks need a WebAssembly stack each, which the engine has to switch
    startupStatus('This browser cannot run the page: it lacks JavaScript Promise Integration ' +
      'for WebAssembly. Chrome and Edge have it from version 137.', { busy: false });
    progress.remove();
    return;
  }
  const { JuliaWorker, parts } = await import(address(settings.loader));
  // The module and its files are served compressed and in parts (Whisk.publish). With a
  // snapshot they are those of a module that has loaded the app's packages already,
  // and this one continues from there.
  julia = new JuliaWorker(parts(address(settings.wasm)), {
    files: parts(address(settings.files)),
    snapshot: settings.memory && { memory: parts(address(settings.memory)), made: address(settings.made) },
    progress(received, total) {
      progress.value = received / total;
      startupStatus(received < total
        ? `Loading Julia: ${megabytes(received)} of ${megabytes(total)} MB`
        : 'Starting Julia…', received < total ? { received, total } : {});
    },
    onmessage(message) {
      if (pieces.left > 0) {
        pieces.parts.push(message);
        if (--pieces.left === 0) window.whisk.receive(joined(pieces.parts.splice(0)));
      } else if (message[0] === PIECES) {
        pieces.left = new DataView(message.buffer, message.byteOffset + 1, 4).getUint32(0, true);
      } else if (message[0] === PAGE) {
        window.whisk.startup = seconds();
        const scrolled = scrollPlaces();
        // the page the app rendered replaces this document; `window.whisk` stays
        document.open();
        document.write(new TextDecoder().decode(message.subarray(1)));
        document.close();
        keepScrolled(scrolled);
      } else {
        window.whisk.receive(message.subarray(1));
      }
    },
  });
  // (a download that fails on the way is tried again by the loader: this is what is left)
  const loaded = await julia.ready.then(() => true, (error) => {
    failed('Julia could not be loaded. Reload the page to try again.', error);
    return false;
  });
  if (!loaded) return;
  progress.removeAttribute('value');      // from here on: busy, without a known end
  startupStatus(`Julia started after ${seconds()}. Preparing the page…`);
  // The program runs for as long as the page is open, so its end is a failure: a Julia
  // error (the text it returns) or a trap of the module.
  const stopped = (reason) => failed('Julia stopped, and the page no longer answers. Reload the page to start again.', reason);
  await julia.call('whisk_eval', [settings.program], 'string').then(stopped, stopped);
}
start().catch(error => failed('Julia could not be loaded. Reload the page to try again.', error));
