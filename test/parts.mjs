// Download a file that `Whisk.publish` wrote in parts, the way a page does:
//   node parts.mjs <directory> <list> [into] [flaky | broken]
// With `into` the file is put into memory that is there already, as the memory of a
// snapshot is (`beginDownload`); otherwise it is read as a stream.
// Serves the directory over HTTP, downloads the file its list describes with the
// loader, and prints its length, its SHA-256 and the number of bytes the download
// reported as received, separated by tabs.
// With `flaky`, the server treats every file badly the first time it is asked for: in
// turn it answers 503, sends half of the file and ends the connection, or sends half
// of it and then nothing. With `broken` it answers 503 for the second part every time.
import { createHash } from 'node:crypto';
import { createReadStream, existsSync, readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { beginDownload, download, parts } from '../js/whisk.mjs';

const [directory, list, ...how] = process.argv.slice(2);
const asked = new Map();
const server = createServer((request, response) => {
  const name = decodeURIComponent(new URL(request.url, 'http://localhost').pathname);
  const path = join(directory, name);
  if (!existsSync(path)) return response.writeHead(404).end();
  const times = asked.get(name) ?? 0;
  asked.set(name, times + 1);
  if (how.includes('broken') && name.endsWith('.001')) return response.writeHead(503).end();
  if (how.includes('flaky') && times === 0) {
    const treatment = asked.size % 3;
    if (treatment === 0) return response.writeHead(503).end();
    const bytes = readFileSync(path);
    response.writeHead(200, { 'Content-Length': bytes.length });
    response.write(bytes.subarray(0, bytes.length >> 1));
    if (treatment === 1) setTimeout(() => response.destroy(), 30);
    return;
  }
  createReadStream(path).pipe(response);
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const progress = { received: 0, total: 0 };
const source = parts(`http://127.0.0.1:${server.address().port}/${list}`);
// (a download that has gone silent is given up soon: the test does not wait long)
const options = { quiet: 400 };
let bytes;
try {
  if (how.includes('into')) {
    bytes = new Uint8Array(JSON.parse(readFileSync(join(directory, list), 'utf8')).size);
    await beginDownload(source, progress, options)(bytes);
  } else {
    bytes = new Uint8Array(await (await download(source, 'application/octet-stream', progress, options)).arrayBuffer());
  }
  console.log([bytes.length, createHash('sha256').update(bytes).digest('hex'), progress.received, progress.total,
               Math.max(...asked.values())].join('\t'));
} finally {
  server.closeAllConnections();
  server.close();
}
