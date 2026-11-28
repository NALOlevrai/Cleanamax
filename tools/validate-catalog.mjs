// Checks catalog/*.json and i18n/*.json. Prints every problem, exits 1 if any.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const KINDS = ['toggle', 'clean', 'check', 'action', 'info', 'list'];
const RISKS = ['safe', 'check', 'project'];
const BOOLS = ['recommended', 'reboot', 'default'];
const OPTIONAL_BOOLS = ['bin', 'toBin', 'freed', 'advanced', 'internal', 'slow', 'drill', 'stop']; // advanced: shown (and applied) in advanced mode only, never recommended or pre-ticked; toBin: apply sends to the Recycle Bin but keys are not plain paths; drill: a read-only list drawn as a clickable map (detect takes [level,row] to open a folder); bin: apply sends to the Recycle Bin (no "permanent" warning); freed: apply prints {bytes} for the Home counter; internal: never shown (called by the app itself); stop: the bar offers Stop, the apply script checks Test-StopAsked
const OPTIONAL_NUMS = ['timeout']; // seconds Rust lets a script run before killing it (default 120; 600 for slow, clean and list items)
const SCRIPTS = ['detect', 'apply', 'undo'];
const errors = [];
const err = (where, msg) => errors.push(`${where}: ${msg}`);

const bilingual = (where, o) => {
  for (const l of ['fr', 'en']) if (typeof o?.[l] !== 'string' || !o[l].trim()) err(where, `missing "${l}" text`);
};

const dir = path.join(root, 'catalog');
const ids = new Map();
let items = 0;
const files = fs.readdirSync(dir).filter((f) => f.endsWith('.json'));
for (const f of files) {
  let m;
  try { m = JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8')); } catch (e) { err(f, `invalid JSON (${e.message})`); continue; }
  if (m.id !== f.replace(/\.json$/, '')) err(f, `module id "${m.id}" must match the file name`);
  if (typeof m.icon !== 'string' || !m.icon) err(f, 'missing "icon" (svg inner markup)');
  if (typeof m.order !== 'number') err(f, '"order" must be a number');
  bilingual(`${f} title`, m.title);
  for (const [g, label] of Object.entries(m.groups ?? {})) bilingual(`${f} group "${g}"`, label);
  if (!Array.isArray(m.items)) { err(f, '"items" must be a list'); continue; }
  for (const i of m.items) {
    items++;
    const w = `${f} > ${i.id ?? '(no id)'}`;
    if (!/^[a-z0-9][a-z0-9-]*$/.test(i.id ?? '')) err(w, 'id must be kebab-case (a-z, 0-9, -)');
    else if (ids.has(i.id)) err(w, `duplicate id (also in ${ids.get(i.id)})`);
    else ids.set(i.id, f);
    bilingual(`${w} title`, i.title);
    bilingual(`${w} desc`, i.desc);
    if (!KINDS.includes(i.kind)) err(w, `kind "${i.kind}" must be one of ${KINDS.join('/')}`);
    if (!RISKS.includes(i.risk)) err(w, `risk "${i.risk}" must be one of ${RISKS.join('/')}`);
    if (!(i.group in (m.groups ?? {}))) err(w, `group "${i.group}" is not declared in this module's "groups"`);
    for (const b of BOOLS) if (typeof i[b] !== 'boolean') err(w, `"${b}" must be true or false`);
    for (const b of OPTIONAL_BOOLS) if (b in i && typeof i[b] !== 'boolean') err(w, `"${b}" must be true or false`);
    if (i.advanced && (i.default || i.recommended)) err(w, 'an advanced item is never recommended or pre-ticked');
    if ((i.bin || i.toBin) && i.freed) err(w, 'a move to the Recycle Bin frees nothing: no "freed"');
    for (const n of OPTIONAL_NUMS) if (n in i && !(Number.isInteger(i[n]) && i[n] > 0)) err(w, `"${n}" must be a positive whole number`);
    for (const s of SCRIPTS) if (s in i && (typeof i[s] !== 'string' || !i[s].trim())) err(w, `"${s}" must be a non-empty PowerShell string (or removed)`);
    for (const s of SCRIPTS) if ([...(i[s] ?? '')].some((c) => c.charCodeAt(0) > 127)) err(w, `"${s}" must be ASCII (scripts arrive on stdin: use $Dot or \\uXXXX in T strings)`);
    if (i.kind === 'list' && !i.detect) err(w, 'a list needs "detect" returning {"rows":[{"path","bytes"}]}');
    if (i.kind === 'list' && i.apply && !i.pick) err(w, 'a list without "pick" is read-only: remove "apply"');
    if (i.drill && (i.kind !== 'list' || i.pick || i.apply)) err(w, '"drill" is for a read-only list (no "pick", no "apply")');
    if ('pick' in i && (i.kind !== 'list' || !['switch', 'check'].includes(i.pick) || !i.apply)) err(w, '"pick" (switch | check) is for lists with an "apply"');
    if (i.pick === 'switch' && !i.undo) err(w, 'a "switch" list needs "undo" (turning a row back on)');
    if (i.then && !ids.has(i.then) && !m.items.some((x) => x.id === i.then)) err(w, `"then" must name an item of this module (${i.then})`);
    if (i.irreversible) bilingual(`${w} irreversible`, i.irreversible);
    if (i.kind === 'toggle' && !!i.apply !== !!i.undo) err(w, 'a toggle needs both "apply" and "undo" (or neither, to stay "soon")');
  }
}

const fr = Object.keys(JSON.parse(fs.readFileSync(path.join(root, 'ui/i18n/fr.json'), 'utf8')));
const en = Object.keys(JSON.parse(fs.readFileSync(path.join(root, 'ui/i18n/en.json'), 'utf8')));
for (const k of fr) if (!en.includes(k)) err('ui/i18n/en.json', `missing key "${k}"`);
for (const k of en) if (!fr.includes(k)) err('ui/i18n/fr.json', `missing key "${k}"`);

if (errors.length) {
  console.error(`${errors.length} problem(s):\n` + errors.map((e) => `  - ${e}`).join('\n'));
  process.exit(1);
}
console.log(`Catalog OK: ${files.length} modules, ${items} items.`);
