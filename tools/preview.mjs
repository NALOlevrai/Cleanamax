// Tiny static server for a browser preview: http://localhost:5173 (fake backend, no system changes).
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const ui = path.join(root, 'ui');
const TYPES = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.json': 'application/json', '.svg': 'image/svg+xml' };
const port = Number(process.env.PORT) || 5173;

http.createServer((req, res) => {
  const url = new URL(req.url, 'http://x').pathname;
  if (url === '/__catalog') {
    const dir = path.join(root, 'catalog');
    const all = fs.readdirSync(dir).filter((f) => f.endsWith('.json')).map((f) => JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8')));
    res.writeHead(200, { 'content-type': 'application/json' });
    return res.end(JSON.stringify(all));
  }
  const file = path.join(ui, url === '/' ? 'index.html' : url);
  if (!file.startsWith(ui) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) { res.writeHead(404); return res.end('not found'); }
  res.writeHead(200, { 'content-type': TYPES[path.extname(file)] ?? 'application/octet-stream' });
  fs.createReadStream(file).pipe(res);
}).listen(port, () => console.log(`Preview on http://localhost:${port}`));
