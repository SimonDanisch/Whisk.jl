// Evaluate Julia source text in a module built from test/apps/cell.jl:
//   node cell.mjs <cell.wasm> '<code>' ...
// Prints each result as a REPL would, with the time the evaluation took.
import { readFileSync } from 'node:fs';
import { instantiate } from '../js/whisk.mjs';

const [wasmPath, ...cells] = process.argv.slice(2);
let start = performance.now();
const module = await WebAssembly.compile(readFileSync(wasmPath));
console.log(`compiled in ${(performance.now() - start).toFixed(0)} ms`);
start = performance.now();
const julia = await instantiate(module);
console.log(`started in ${(performance.now() - start).toFixed(0)} ms, memory ${(julia.memory.buffer.byteLength / 2 ** 20).toFixed(0)} MB`);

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
  console.log(`julia> ${code}\n${result}\n        [${(performance.now() - start).toFixed(1)} ms]`);
}
