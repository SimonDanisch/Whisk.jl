// The build's package compiler. The parent compiles the bootstrap once and gives
// each worker a fresh instance, with an independent cache overlay.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { createInterface } from 'node:readline';
import { isMainThread, parentPort, Worker, workerData } from 'node:worker_threads';
import { FileSystem, instantiate } from './whisk.mjs';

if (isMainThread) {
  const [wasm, files, count] = process.argv.slice(2);
  const limit = Number(count);
  if (!Number.isSafeInteger(limit) || limit < 1)
    throw new Error('the worker count must be a positive integer');
  const module = await WebAssembly.compile(readFileSync(wasm));
  const bytes = readFileSync(files);
  const archive = new Uint8Array(new SharedArrayBuffer(bytes.length));
  archive.set(bytes);
  const queue = [];
  let running = 0;
  const respond = (message) => process.stdout.write(JSON.stringify(message) + '\n');

  function dispatch() {
    while (running < limit && queue.length > 0) {
      const job = queue.shift();
      const worker = new Worker(new URL(import.meta.url), { workerData: { module, archive, job } });
      running++;
      let result;
      let error;
      worker.on('message', (message) => { result = message; });
      worker.on('error', (failure) => { error = failure.stack ?? String(failure); });
      worker.on('exit', (code) => {
        running--;
        respond({ id: job.id, done: true, ...(code === 0 && result
          ? result : { error: error ?? 'worker exited with code ' + code }) });
        dispatch();
      });
    }
  }

  createInterface({ input: process.stdin }).on('line', (line) => {
    const job = JSON.parse(line);
    const next = queue.findIndex((waiting) => waiting.priority > job.priority);
    if (next < 0) queue.push(job);
    else queue.splice(next, 0, job);
    dispatch();
  });
} else {
  const { module, archive, job } = workerData;
  const log = [];
  try {
    const files = new FileSystem();
    files.unpack(archive, '/', { shareContents: true });
    const seeded = new Set(job.seeds);
    for (const name of seeded) files.writeFile('/cache/' + name, readFileSync(join(job.cache, name)));
    const julia = await instantiate(module, { files, remember: false, output: (_, text) => log.push(text) });
    julia.memory.toResizableBuffer();
    const encoder = new TextEncoder();
    const decoder = new TextDecoder();
    const results = [];
    for (const code of job.cells) {
      const source = encoder.encode(code);
      const address = julia.exports.malloc(BigInt(source.length));
      new Uint8Array(julia.memory.buffer, Number(address), source.length).set(source);
      const result = Number(await julia.async.whisk_eval(address, BigInt(source.length)));
      julia.exports.free(address);
      const bytes = new Uint8Array(julia.memory.buffer);
      const value = decoder.decode(bytes.subarray(result, bytes.indexOf(0, result)));
      if (value.startsWith('ERROR')) throw new Error(value);
      results.push(value);
    }
    function copyOut(node, path) {
      if (node.entries) {
        for (const [name, child] of node.entries) copyOut(child, path === '' ? name : path + '/' + name);
      } else if (!seeded.has(path)) {
        const target = join(job.cache, path);
        mkdirSync(dirname(target), { recursive: true });
        writeFileSync(target, node.data.subarray(0, node.size));
      }
    }
    const cache = files.lookup('/cache');
    if (cache) copyOut(cache, '');
    parentPort.postMessage({ results });
  } catch (error) {
    parentPort.postMessage({ error: [error.stack ?? String(error), ...log].join('\n') });
  }
  parentPort.close();
}
