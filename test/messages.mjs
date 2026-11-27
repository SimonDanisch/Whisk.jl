// Talk to a module built from test/apps/messages.jl:
//   node messages.mjs <messages.wasm> <message> ...
// Starts the program, which then runs until it is told to stop, sends it the messages
// (the first one before the program listens, the others while it waits), and prints
// what the program returned and what it posted, separated by tabs. A posted object URL
// is printed as the text published under it.
import { readFileSync } from 'node:fs';
import { instantiate } from '../js/whisk.mjs';

const [wasmPath, ...messages] = process.argv.slice(2);
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const posted = [];
const julia = await instantiate(readFileSync(wasmPath), {
  output: (fd, text) => process.stderr.write(text),
  onmessage: (bytes) => posted.push(decoder.decode(bytes)),
});
const pause = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));
const [first, ...later] = messages;
julia.post(encoder.encode(first));
const served = julia.async.messages_serve();
for (const message of later) {
  await pause(10);
  julia.post(encoder.encode(message));
}
julia.post(encoder.encode('stop'));
const count = Number(await served);
const texts = await Promise.all(posted.map(async (text) => (text.startsWith('blob:') ? (await fetch(text)).text() : text)));
console.log([count, ...texts].join('\t'));
