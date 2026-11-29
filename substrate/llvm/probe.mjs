// Run the probe of LLVM in a module (build-llvm.sh probe):
//   node probe.mjs <probe.wasm>
// Hands the module a function as LLVM IR, lets it compile and link it, and calls the
// module that comes out of it.
import { readFileSync } from 'node:fs';
import { instantiate, FileSystem } from '../../js/whisk.mjs';

const files = new FileSystem();
const started = performance.now();
const probe = await instantiate(await WebAssembly.compile(readFileSync(process.argv[2])), { files, init: false });
const loaded = performance.now();
const ir = `
define i64 @sum_to(i64 %n) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 1, %entry ], [ %next, %loop ]
  %total = phi i64 [ 0, %entry ], [ %sum, %loop ]
  %sum = add i64 %total, %i
  %next = add i64 %i, 1
  %done = icmp sgt i64 %next, %n
  br i1 %done, label %exit, label %loop
exit:
  ret i64 %sum
}
`;
const encoder = new TextEncoder();
function cString(text) {
  const bytes = encoder.encode(text + '\0');
  const address = probe.exports.malloc(BigInt(bytes.length));
  new Uint8Array(probe.memory.buffer, Number(address), bytes.length).set(bytes);
  return address;
}
const text = encoder.encode(ir);
// the level of the code generator's optimizations: 0 (none) to 3
const level = Number(process.argv[3] ?? 2);
const status = probe.exports.whisk_llvm_probe(cString(ir), BigInt(text.length), cString('sum_to'), level);
const compiled = performance.now();
if (status !== 0) {
  console.log(`the probe failed at step ${status}`);
  process.exit(1);
}
const bytes = files.readFile('/tmp/probe-out.wasm');
const result = new WebAssembly.Instance(new WebAssembly.Module(bytes), {}).exports.sum_to(100n);
console.log(`module loaded in ${(loaded - started).toFixed(0)} ms; IR compiled and linked inside it in ${(compiled - loaded).toFixed(0)} ms: ` +
            `${bytes.length} bytes of wasm; sum_to(100) = ${result}`);
process.exit(result === 5050n ? 0 : 1);
