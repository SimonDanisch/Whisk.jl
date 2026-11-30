// Evaluate Julia source text in a module built from test/apps/cell.jl:
//   node cell.mjs [--encoded] <cell.wasm> '<code>' ...
// Prints each result as a REPL would, with the time the evaluation took. With
// `--encoded` it prints one line per cell instead, the result percent-encoded
// (encodeURIComponent), which is what the tests read.
//
// The module's file system is filled from the archive next to the module
// (`cell.tar`, written by `Whisk.build`), if there is one. The module of a snapshot
// (`cell.snapshot.wasm`, written by `Whisk.snapshot`) continues from that snapshot.
import { existsSync, readFileSync } from 'node:fs';
import { instantiate, FileSystem } from '../js/whisk.mjs';

const options = process.argv.slice(2);
const encoded = options[0] === '--encoded';
const [wasmPath, ...cells] = encoded ? options.slice(1) : options;
const log = encoded ? () => {} : console.log;
let start = performance.now();
const module = await WebAssembly.compile(readFileSync(wasmPath));
log(`compiled in ${(performance.now() - start).toFixed(0)} ms`);
start = performance.now();
// with --encoded, what Julia prints goes to stderr so that stdout holds the results only
const output = encoded ? (fd, text) => process.stderr.write(text) : undefined;
const files = new FileSystem();
const archive = wasmPath.replace(/\.wasm$/, '.tar');
if (existsSync(archive)) files.unpack(new Uint8Array(readFileSync(archive)));
// JULIA_DEBUG is passed on to the module (JULIA_DEBUG=loading shows why a package is
// or is not loaded from its package image), and so are the settings of a runtime built
// to debug the garbage collector (JULIA_GC_ALLOC_POOL and its like, gc-debug.c)
const environment = Object.fromEntries(
  Object.entries(process.env).filter(([name]) => name.startsWith('JULIA_DEBUG') || name.startsWith('JULIA_GC_')));
const made = wasmPath.replace(/\.wasm$/, '.made.json');
const snapshot = existsSync(made) ?
  { memory: new Uint8Array(readFileSync(wasmPath.replace(/\.wasm$/, '.memory'))), ...JSON.parse(readFileSync(made, 'utf8')) } : undefined;
const julia = await instantiate(module, { output, files, environment, snapshot });
log(`started in ${(performance.now() - start).toFixed(0)} ms, memory ${(julia.memory.buffer.byteLength / 2 ** 20).toFixed(0)} MB`);

const encoder = new TextEncoder();
const decoder = new TextDecoder();
async function evaluate(code) {
  const bytes = encoder.encode(code);
  const address = julia.exports.malloc(BigInt(bytes.length));
  new Uint8Array(julia.memory.buffer, Number(address), bytes.length).set(bytes);
  const result = Number(await julia.async.whisk_eval(address, BigInt(bytes.length)));
  julia.exports.free(address);
  const memory = new Uint8Array(julia.memory.buffer);
  return decoder.decode(memory.subarray(result, memory.indexOf(0, result)));
}
for (const code of cells) {
  start = performance.now();
  const result = await evaluate(code);
  if (encoded) console.log(encodeURIComponent(result));
  else console.log(`julia> ${code}\n${result}\n        [${(performance.now() - start).toFixed(1)} ms]`);
}
