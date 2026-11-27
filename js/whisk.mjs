// whisk.mjs — load and run a Whisk-compiled Julia module in a browser, worker or node.
//
//   import { instantiate } from './whisk.mjs';
//   const julia = await instantiate(wasmBytes);     // boots the Julia runtime
//   julia.exports.my_ccallable(3n, 4n);              // Base.@ccallable functions
//
// or, to keep a page responsive during long computations, in a Web Worker:
//
//   import { JuliaWorker } from './whisk.mjs';
//   const julia = new JuliaWorker(wasmBytes);
//   await julia.call('my_ccallable', [3n, 4n]);
//
// The module is a WASI "reactor" compiled for wasm64 (memory64): pointers and Julia
// `Int`s cross the boundary as BigInt. The host services it needs are the few WASI calls
// implemented below (output, time, randomness, a clean exit) and a way to wait.

const WASI_ERRNO_SUCCESS = 0;
const WASI_ERRNO_BADF = 8;
const WASI_ERRNO_NOSYS = 52;

/** Thrown out of the module when Julia calls exit(). */
export class JuliaExit extends Error {
  constructor(code) {
    super(`Julia exited with code ${code}`);
    this.code = code;
  }
}

/**
 * The WASI imports a Whisk module uses. `output(fd, text)` receives what Julia writes
 * to stdout (1) and stderr (2); by default lines go to console.log / console.error.
 */
function wasiImports(getMemory, output) {
  const view = () => new DataView(getMemory().buffer);
  const bytes = (ptr, len) => new Uint8Array(getMemory().buffer, Number(ptr), Number(len));
  const decoder = new TextDecoder();
  return {
    // no arguments and no environment variables
    args_sizes_get_wasm64(argc, argvBufSize) {
      view().setBigUint64(Number(argc), 0n, true);
      view().setBigUint64(Number(argvBufSize), 0n, true);
      return WASI_ERRNO_SUCCESS;
    },
    args_get_wasm64: () => WASI_ERRNO_SUCCESS,
    environ_sizes_get_wasm64(count, bufSize) {
      view().setBigUint64(Number(count), 0n, true);
      view().setBigUint64(Number(bufSize), 0n, true);
      return WASI_ERRNO_SUCCESS;
    },
    environ_get_wasm64: () => WASI_ERRNO_SUCCESS,
    // clocks: realtime (0) is wall time, everything else is monotonic
    clock_time_get_wasm64(clockId, _precision, resultPtr) {
      const ns = clockId === 0
        ? BigInt(Date.now()) * 1000000n
        : BigInt(Math.round(performance.now() * 1e6));
      view().setBigUint64(Number(resultPtr), ns, true);
      return WASI_ERRNO_SUCCESS;
    },
    clock_res_get_wasm64(_clockId, resultPtr) {
      view().setBigUint64(Number(resultPtr), 1000n, true);
      return WASI_ERRNO_SUCCESS;
    },
    random_get_wasm64(buf, len) {
      const target = bytes(buf, len);
      // getRandomValues fills at most 65536 bytes per call and rejects shared memory views
      for (let offset = 0; offset < target.length; offset += 65536) {
        const chunk = new Uint8Array(Math.min(65536, target.length - offset));
        crypto.getRandomValues(chunk);
        target.set(chunk, offset);
      }
      return WASI_ERRNO_SUCCESS;
    },
    fd_write_wasm64(fd, iovs, iovsLen, nwrittenPtr) {
      if (fd !== 1 && fd !== 2) return WASI_ERRNO_BADF;
      let written = 0;
      let text = '';
      const v = view();
      for (let i = 0; i < Number(iovsLen); i++) {
        const entry = Number(iovs) + i * 16;
        const ptr = v.getBigUint64(entry, true);
        const len = v.getBigUint64(entry + 8, true);
        text += decoder.decode(bytes(ptr, len).slice(), { stream: true });
        written += Number(len);
      }
      output(fd, text);
      v.setBigUint64(Number(nwrittenPtr), BigInt(written), true);
      return WASI_ERRNO_SUCCESS;
    },
    // no file system: there are no preopened directories to enumerate
    fd_prestat_get_wasm64: () => WASI_ERRNO_BADF,
    proc_exit_wasm64(code) {
      throw new JuliaExit(code);
    },
  };
}

/** Whether the engine can suspend a wasm call (JavaScript Promise Integration). */
const CAN_SUSPEND = typeof WebAssembly.Suspending === 'function';

/** Thrown through the wasm stack of a Julia task that has finished, to unwind it. */
const TASK_FINISHED = Symbol('Julia task finished');

/**
 * The imports of the module `whisk`: what the runtime asks of its host beyond WASI
 * (substrate/src/whisk_host.h), namely waiting for events and switching between Julia
 * tasks.
 *
 * Both need the module's call to stop in the middle and continue later. That is only
 * possible for a call made through `julia.async` (a "promising" export): the engine
 * suspends its wasm stack while a promise returned here is pending. `host` is the state
 * shared with `instantiate`:
 *   call       the pending `julia.async` call ({ reject }), or null
 *   suspended  name of a suspended execution → the function that continues it
 *   wake       ends the current wait early, or null
 *   start      begins a new execution (set once the module is instantiated)
 */
function hostImports(host) {
  // a private word of shared memory to sleep on; nobody ever notifies it
  const sleeper = new Int32Array(new SharedArrayBuffer(4));

  // Julia's event loop has nothing to do for `timeout` milliseconds (negative: until
  // the host has an event for it).
  function wait(timeout) {
    if (host.call) {
      return new Promise((resolve) => {
        const timer = timeout >= 0 ? setTimeout(() => host.wake(), timeout) : undefined;
        host.wake = () => {
          clearTimeout(timer);
          host.wake = null;
          resolve();
        };
      });
    }
    // A plain call cannot give control back to the host, so it sleeps right here,
    // which a wait without limit would do forever.
    if (timeout < 0)
      throw new Error('Julia is waiting for an event, which can only arrive in a call made through julia.async');
    try {
      Atomics.wait(sleeper, 0, 0, timeout);
    } catch {
      // a browser's main thread may not block in Atomics.wait
      for (const end = performance.now() + timeout; performance.now() < end;);
    }
  }

  // Julia switches tasks: the calling execution stops under the name `self` (0n: it
  // is finished) and another one continues, either the suspended one named `target` or
  // a new one calling the function `entry` on the stack at `stackPointer`.
  function switchTo(self, target, entry, stackPointer) {
    if (!host.call)
      throw new Error('Julia switched to another task, which is only possible in a call made through julia.async');
    const continued = self === 0n ? undefined : new Promise((resolve) => host.suspended.set(self, resolve));
    // The other execution continues in a microtask of its own, after this one has
    // stopped. Starting it from here would nest it inside this call.
    if (entry !== 0n) {
      queueMicrotask(() => host.start(entry, stackPointer));
    } else {
      const resume = host.suspended.get(target);
      host.suspended.delete(target);
      resume();
    }
    if (self === 0n) throw TASK_FINISHED;
    return continued;
  }

  if (!CAN_SUSPEND) {
    return {
      wait,
      switch() {
        throw new Error('Julia switched to another task, which needs JavaScript Promise Integration (WebAssembly.Suspending); this engine does not have it');
      },
    };
  }
  return { wait: new WebAssembly.Suspending(wait), switch: new WebAssembly.Suspending(switchTo) };
}

/**
 * The exports of the module as functions that return promises: `julia.async`. A call
 * made this way may wait for events and run other Julia tasks before it returns. One
 * such call can be pending at a time.
 */
function asyncExports(exports, host) {
  const wrap = (name) => {
    const promising = WebAssembly.promising(exports[name]);
    return (...args) => {
      if (host.call) throw new Error(`Julia is still running an earlier call; await it before calling ${name}`);
      return new Promise((resolve, reject) => {
        const settle = (finish) => (value) => {
          host.call = null;
          finish(value);
        };
        // an error in any Julia task fails the call (see `start` in instantiate)
        host.call = { reject: settle(reject) };
        promising(...args).then(settle(resolve), settle(reject));
      });
    };
  };
  return new Proxy({}, {
    get(wrapped, name) {
      if (!(name in wrapped) && typeof exports[name] === 'function') wrapped[name] = wrap(name);
      return wrapped[name];
    },
  });
}

/** Buffer output per stream and hand complete lines to console.log / console.error. */
function consoleOutput() {
  const pending = { 1: '', 2: '' };
  return (fd, text) => {
    const lines = (pending[fd] + text).split('\n');
    pending[fd] = lines.pop();
    for (const line of lines) (fd === 1 ? console.log : console.error)(line);
  };
}

/**
 * Compile and instantiate a Whisk module and start the Julia runtime.
 *
 * @param {BufferSource|WebAssembly.Module} wasm  the module
 * @param {object} [options]
 * @param {(fd: number, text: string) => void} [options.output]  receives stdout/stderr
 * @param {object} [options.env]  functions for the module's `env` imports (JS callbacks
 *        the Julia program declared)
 * @param {boolean} [options.init=true]  start the Julia runtime now; with `false` it
 *        starts on the first call of an exported Julia function
 * @returns {Promise<{instance: WebAssembly.Instance, exports: object, async: object,
 *        memory: WebAssembly.Memory, wake: Function}>}
 *   `exports` are the module's functions as plain calls: fastest, but such a call
 *   cannot wait for events or run other Julia tasks (`@async`, `Channel`, a `Timer`
 *   callback). `async` has the same functions returning promises, which can.
 *   `wake(handle)` delivers an event to Julia from outside: it signals the
 *   `Base.AsyncCondition` whose handle address is `handle`, ending a wait of the event
 *   loop.
 */
export async function instantiate(wasm, options = {}) {
  const { output = consoleOutput(), env = {}, init = true } = options;
  const module = wasm instanceof WebAssembly.Module ? wasm : await WebAssembly.compile(wasm);
  let memory;
  const wasi = wasiImports(() => memory, output);
  // Any other WASI call the module imports (file system, sockets) is not available.
  for (const imp of WebAssembly.Module.imports(module)) {
    if (imp.module === 'wasi_snapshot_preview1' && !(imp.name in wasi))
      wasi[imp.name] = () => WASI_ERRNO_NOSYS;
  }
  const host = { call: null, suspended: new Map(), wake: null, start: null };
  const instance = await WebAssembly.instantiate(module, {
    wasi_snapshot_preview1: wasi, whisk: hostImports(host), env,
  });
  const { exports } = instance;
  memory = exports.memory;
  if (CAN_SUSPEND) {
    const start = WebAssembly.promising(exports.whisk_fiber_start);
    // A task's execution ends by being unwound (TASK_FINISHED). Anything else it
    // throws is an error of the whole call: a trap, or Julia's exit().
    host.start = (entry, stackPointer) => start(entry, stackPointer).catch((error) => {
      if (error !== TASK_FINISHED) host.call?.reject(error);
    });
  }
  exports._initialize();
  if (init) exports.ijl_init_with_image_handle(0n);
  const wake = (handle) => {
    exports.uv_async_send(handle);
    host.wake?.();
  };
  return { instance, exports, async: CAN_SUSPEND ? asyncExports(exports, host) : undefined, memory, wake };
}

/**
 * A Whisk module running in a Web Worker, so that the calling thread stays responsive.
 *
 *   const julia = new JuliaWorker(wasmBytes);
 *   const sum = await julia.call('add', [3n, 4n]);
 *   const x = await julia.call('solve', [10n], { array: Float64Array, length: 100 });
 *
 * Calls run one after the other in the order they were made. For a function driven by
 * continuous input (a slider), `latest` keeps only the newest pending call.
 */
export class JuliaWorker {
  /**
   * @param {BufferSource} wasm  the module's bytes
   * @param {object} [options]  `init` as for `instantiate`
   */
  constructor(wasm, options = {}) {
    // The worker loads this very file, from wherever it was loaded (a URL or a blob).
    const source = `import { serve } from ${JSON.stringify(import.meta.url)}; serve();`;
    const url = URL.createObjectURL(new Blob([source], { type: 'text/javascript' }));
    this.worker = new Worker(url, { type: 'module' });
    this.pending = new Map();
    this.nextId = 0;
    this.worker.onmessage = ({ data }) => {
      const { resolve, reject } = this.pending.get(data.id);
      this.pending.delete(data.id);
      if ('error' in data) reject(new Error(data.error));
      else resolve(data.value);
    };
    /** Resolves when the Julia runtime has started; rejects if it could not. */
    this.ready = this.request({ wasm, init: options.init ?? true });
  }

  request(message) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.worker.postMessage({ id, ...message });
    });
  }

  /**
   * Call the exported Julia function `name`. Julia `Int`s and pointers are BigInt.
   *
   * Without `result` the promise resolves to the function's return value. With
   * `result = { array, length }` the return value is taken as the address of `length`
   * elements of the typed-array class `array`, and the promise resolves to a copy.
   */
  call(name, args = [], result = undefined) {
    const read = result && { array: result.array.name, length: result.length };
    return this.request({ name, args, read });
  }

  /**
   * A function `(args, onResult, onError)` that calls `name` like `call`, but while a
   * call is running it only remembers the most recent request and drops older ones.
   */
  latest(name, result = undefined) {
    let waiting = null;
    let busy = false;
    const next = () => {
      if (busy || waiting === null) return;
      const { args, onResult, onError } = waiting;
      waiting = null;
      busy = true;
      this.call(name, args, result)
        .then(onResult, onError)
        .finally(() => { busy = false; next(); });
    };
    return (args, onResult, onError = console.error) => {
      waiting = { args, onResult, onError };
      next();
    };
  }

  terminate() {
    this.worker.terminate();
  }
}

/** The worker side of `JuliaWorker`: instantiate the module, then answer calls. */
export function serve() {
  let julia;
  self.onmessage = async ({ data }) => {
    const { id } = data;
    try {
      if ('wasm' in data) {
        julia = await instantiate(data.wasm, { init: data.init });
        self.postMessage({ id, value: true });
        return;
      }
      const value = julia.exports[data.name](...data.args);
      if (!data.read) {
        self.postMessage({ id, value });
        return;
      }
      const copy = new globalThis[data.read.array](julia.memory.buffer, Number(value), data.read.length).slice();
      self.postMessage({ id, value: copy }, [copy.buffer]);
    } catch (error) {
      self.postMessage({ id, error: String(error?.stack ?? error) });
    }
  };
}
