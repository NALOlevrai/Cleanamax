// Usage: node tools/new-item.mjs <module> <id>   (appends a template item to catalog/<module>.json)
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const [mod, id] = process.argv.slice(2);
if (!mod || !id) { console.error('Usage: node tools/new-item.mjs <module> <id>'); process.exit(1); }
const file = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'catalog', `${mod}.json`);
if (!fs.existsSync(file)) { console.error(`No such module: ${mod}`); process.exit(1); }

const m = JSON.parse(fs.readFileSync(file, 'utf8'));
if (m.items.some((i) => i.id === id)) { console.error(`Id "${id}" already exists in ${mod}`); process.exit(1); }
m.items.push({
  id,
  title: { fr: 'TODO titre', en: 'TODO title' },
  desc: { fr: 'TODO ligne grise', en: 'TODO grey line' },
  kind: 'toggle',
  group: Object.keys(m.groups)[0],
  risk: 'safe',
  recommended: false,
  reboot: false,
  default: false,
});
fs.writeFileSync(file, JSON.stringify(m, null, 2) + '\n');
console.log(`Added "${id}" to catalog/${mod}.json. Fill it in, then run: npm run check`);
