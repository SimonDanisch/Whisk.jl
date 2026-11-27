// Download a file that `Whisk.publish` wrote in parts, the way a page does:
//   node parts.mjs <directory> <list>
// Serves the directory over HTTP, downloads the file its list describes with the
// loader, and prints its length, its SHA-256 and the number of bytes the download
// reported as received, separated by tabs.
import { createHash } from 'node:crypto';
import { createReadStream, existsSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { download, parts } from '../js/whisk.mjs';

const [directory, list] = process.argv.slice(2);
const server = createServer((request, response) => {
  const path = join(directory, decodeURIComponent(new URL(request.url, 'http://localhost').pathname));
  if (!existsSync(path)) return response.writeHead(404).end();
  createReadStream(path).pipe(response);
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const progress = { received: 0, total: 0 };
const response = await download(parts(`http://127.0.0.1:${server.address().port}/${list}`), 'application/octet-stream', progress);
const bytes = new Uint8Array(await response.arrayBuffer());
console.log([bytes.length, createHash('sha256').update(bytes).digest('hex'), progress.received, progress.total].join('\t'));
server.close();
