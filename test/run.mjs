// Run exported functions of a Whisk module under node and print one line per call:
// `name<TAB>value<TAB>time`.
//
//   node run.mjs [--lazy|--async] <module.wasm> <export>[:arg,arg,...][->N] ...
//
// With `--lazy` the Julia runtime is not started up front but by the first call. With
// `--async` the calls are made through `julia.async`, so they can run Julia tasks and
// wait for events.
// Integer arguments are passed as BigInt (Julia Int64), arguments with a '.' as
// Float64. With `->N` the return value is the address of N Float64 values, which are
// printed separated by commas. Julia's own output goes to stderr.
import { readFileSync } from 'node:fs';
import { instantiate } from '../js/whisk.mjs';

const options = process.argv.slice(2);
const lazy = options[0] === '--lazy';
const asynchronous = options[0] === '--async';
const [wasmPath, ...calls] = lazy || asynchronous ? options.slice(1) : options;
const pending = { 1: '', 2: '' };
const output = (fd, text) => {
  const lines = (pending[fd] + text).split('\n');
  pending[fd] = lines.pop();
  for (const line of lines) console.error(line);
};
const start = performance.now();
const julia = await instantiate(readFileSync(wasmPath), { output, init: !lazy });
console.error(`boot\t${(performance.now() - start).toFixed(1)} ms`);
for (const call of calls) {
  const [target, length] = call.split('->');
  const [name, argText] = target.split(':');
  const args = argText ? argText.split(',').map((a) => (a.includes('.') ? Number(a) : BigInt(a))) : [];
  const began = performance.now();
  let value = asynchronous ? await julia.async[name](...args) : julia.exports[name](...args);
  const elapsed = performance.now() - began;
  if (length) value = Array.from(new Float64Array(julia.memory.buffer, Number(value), Number(length))).join(',');
  console.log(`${name}\t${value}\t${elapsed.toFixed(3)} ms`);
}
