// Time the HEMS solve of a built module under node and print the figures to compare
// with a native run:  node bench.mjs <hems.wasm>
import { readFileSync } from 'node:fs';
import { instantiate } from '../../js/whisk.mjs';

const NV = 16 * 168;
const wasm = readFileSync(process.argv[2]);
let start = performance.now();
const julia = await instantiate(wasm);
console.log(`boot ${(performance.now() - start).toFixed(1)} ms`);

const solve = (capacity) => {
  const address = Number(julia.exports.hems_wasm(BigInt(capacity), 4n, 4n, 3n, 7n, 20n));
  return new Float64Array(julia.exports.memory.buffer, address, NV + 3);
};
start = performance.now();
const first = solve(10).slice();
console.log(`first solve ${(performance.now() - start).toFixed(1)} ms`);
console.log(`x[0..4] ${Array.from(first.slice(0, 5)).join(' ')}`);
console.log(`bill ${first[NV]}  baseline ${first[NV + 1]}  residual ${first[NV + 2]}`);

const times = [];
for (let k = 0; k < 30; k++) {
  start = performance.now();
  solve(8 + (k % 6));
  times.push(performance.now() - start);
}
times.sort((a, b) => a - b);
console.log(`solve min ${times[0].toFixed(1)} ms  median ${times[15].toFixed(1)} ms  max ${times[29].toFixed(1)} ms`);
console.log(`memory ${(julia.exports.memory.buffer.byteLength / 2 ** 20).toFixed(0)} MB`);
