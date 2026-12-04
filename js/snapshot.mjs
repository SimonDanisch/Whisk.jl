// snapshot.mjs — start a Whisk module, run a program in it, and write what another
// module needs to continue where that one stopped (`Whisk.snapshot` runs this in node,
// Electron's by default):
//
//   node snapshot.mjs <module.wasm> <files.tar> <function> <program> <prefix> [data]
//
// `data` is the module's data when the module comes without it (`Whisk.separate_data`):
// an engine takes a module of up to a gigabyte, which a module with many packages
// exceeds with its data and not without.
// `function` is the module's export that evaluates text (`whisk_eval` of
// `Whisk.kernel()`), `program` the text: typically the `using` of the packages of a
// page, which is most of what a page does before it shows anything. Written are
//
//   <prefix>.wasm         the module without its data, which the memory image holds
//   <prefix>.memory       the memory of the module after the program
//   <prefix>.tar          its file system at that moment
//   <prefix>.made.json    the functions the host had made for it (see whisk.mjs)
//
// What the program printed goes to this process's output.
import { closeSync, fstatSync, openSync, readFileSync, readSync, writeFileSync, writeSync } from 'node:fs';
import { instantiate, FileSystem } from './whisk.mjs';

const [wasmPath, tarPath, entry, program, prefix, dataPath] = process.argv.slice(2);

// An unsigned LEB128 number at `at` of `bytes`: [value, the offset behind it].
function unsigned(bytes, at) {
  let value = 0, shift = 1, byte;
  do {
    byte = bytes[at++];
    value += (byte & 0x7f) * shift;
    shift *= 128;
  } while (byte & 0x80);
  return [value, at];
}
function encoded(value) {
  const bytes = [];
  do {
    const byte = value % 128;
    value = Math.floor(value / 128);
    bytes.push(value > 0 ? byte | 0x80 : byte);
  } while (value > 0);
  return bytes;
}

// The module `bytes` with a memory of `pages` pages from the start and without data
// segments: what a module needs to be when its memory comes from a snapshot. (The
// segments are active ones, which only the instantiation of the module refers to.)
function withoutData(bytes, pages) {
  const MEMORY = 5, DATA = 11, DATA_COUNT = 12;
  const pieces = [bytes.subarray(0, 8)];
  for (let at = 8; at < bytes.length;) {
    const id = bytes[at];
    const [length, start] = unsigned(bytes, at + 1);
    const body = bytes.subarray(start, start + length);
    let replaced;
    if (id === MEMORY) {
      // one memory: its flags (64-bit, with or without a maximum) and its limits
      const flags = body[1];
      const [, behindInitial] = unsigned(body, 2);
      replaced = [0x01, flags, ...encoded(pages), ...body.subarray(behindInitial)];
    } else if (id === DATA || id === DATA_COUNT) {
      replaced = [0x00];
    }
    pieces.push(replaced ? Uint8Array.from([id, ...encoded(replaced.length), ...replaced]) : bytes.subarray(at, start + length));
    at = start + length;
  }
  return Buffer.concat(pieces);
}

const wasm = readFileSync(wasmPath);
const files = new FileSystem();
files.unpack(new Uint8Array(readFileSync(tarPath)));
// (read straight into the module's memory, a gigabyte at a time: the file can be larger
// than what node reads in one piece)
const data = dataPath && ((memory) => {
  const file = openSync(dataPath, 'r');
  const size = fstatSync(file).size;
  for (let at = 0; at < size;) at += readSync(file, memory, at, Math.min(2 ** 30, size - at), at);
  closeSync(file);
});
const julia = await instantiate(await WebAssembly.compile(wasm), { files, data });
if (!julia.async) {
  console.error('This node cannot run the module: it lacks JavaScript Promise Integration for WebAssembly (node 26 and Electron 38 have it).');
  process.exit(1);
}

const text = new TextEncoder().encode(program);
const address = julia.exports.malloc(BigInt(text.length));
new Uint8Array(julia.memory.buffer, Number(address), text.length).set(text);
const result = Number(await julia.async[entry](address, BigInt(text.length)));
julia.exports.free(address);
const memory = new Uint8Array(julia.memory.buffer);
const answer = new TextDecoder().decode(memory.subarray(result, memory.indexOf(0, result)));
if (answer.startsWith('ERROR')) {
  console.error(`The program of the snapshot failed:\n${answer}`);
  process.exit(1);
}

// Write `bytes` to the file `path` in pieces: node writes at most 2 GiB at a time, and
// the memory of a module that has loaded many packages is larger.
function writeInPieces(path, bytes, piece = 2 ** 30) {
  const file = openSync(path, 'w');
  for (let written = 0; written < bytes.length;) {
    written += writeSync(file, bytes, written, Math.min(piece, bytes.length - written));
  }
  closeSync(file);
}

const snapshot = julia.snapshot();
writeFileSync(`${prefix}.wasm`, withoutData(wasm, snapshot.size / 65536));
writeInPieces(`${prefix}.memory`, snapshot.memory);
writeFileSync(`${prefix}.tar`, snapshot.files);
// (compiled code is bytes: written as base64)
const made = snapshot.made.map((step) => step.map((part) => (part instanceof Uint8Array ? { base64: Buffer.from(part).toString('base64') } : part)));
writeFileSync(`${prefix}.made.json`, JSON.stringify({ size: snapshot.size, made }));
console.log(`snapshot: ${(snapshot.size / 2 ** 20).toFixed(0)} MB of memory, ${snapshot.made.length} functions of the host`);
