// Download a file that `Whisk.publish` wrote in parts, the way a page does:
//   node parts.mjs <directory> <list> [into]
// With `into` the file is put into memory that is there already, as the memory of a
// snapshot is (`beginDownload`); otherwise it is read as a stream.
// Serves the directory over HTTP, downloads the file its list describes with the
// loader, and prints its length, its SHA-256 and the number of bytes the download
// reported as received, separated by tabs.
import { createHash } from 'node:crypto';
import { createReadStream, existsSync, readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { beginDownload, download, parts } from '../js/whisk.mjs';

const [directory, list, how] = process.argv.slice(2);
const server = createServer((request, response) => {
  const path = join(directory, decodeURIComponent(new URL(request.url, 'http://localhost').pathname));
  if (!existsSync(path)) return response.writeHead(404).end();
  createReadStream(path).pipe(response);
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const progress = { received: 0, total: 0 };
const source = parts(`http://127.0.0.1:${server.address().port}/${list}`);
let bytes;
if (how === 'into') {
  bytes = new Uint8Array(JSON.parse(readFileSync(join(directory, list), 'utf8')).size);
  await beginDownload(source, progress)(bytes);
} else {
  bytes = new Uint8Array(await (await download(source, 'application/octet-stream', progress)).arrayBuffer());
}
console.log([bytes.length, createHash('sha256').update(bytes).digest('hex'), progress.received, progress.total].join('\t'));
server.close();
