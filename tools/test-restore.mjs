// Self-check of the journal safety rule: Restore-Regs must ignore $Prev entries for keys the item does not own
// (the journal is user-writable, the app runs as admin). Dry run, changes nothing. Usage: node tools/test-restore.mjs
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = (f) => fs.readFileSync(path.join(root, 'src-tauri', f), 'utf8');
const prev = { prev: [
  { path: String.raw`HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers`, name: 'HwSchMode', v: 1, t: 'DWord' },
  { path: String.raw`HKLM:\SOFTWARE\Evil`, name: 'Run', v: 'calc.exe', t: 'String' },
] };
const hex = Buffer.from(JSON.stringify(prev)).toString('hex');
const hags = JSON.parse(fs.readFileSync(path.join(root, 'catalog/performance.json'), 'utf8')).items.find((i) => i.id === 'hags');
const r = spawnSync('powershell', ['-NoProfile', '-NonInteractive', '-Command', '-'], {
  input: `$PrevHex='${hex}'\n${read('prelude.ps1')}\n${hags.undo}\n`, encoding: 'utf8', env: { ...process.env, CM_SRC: read('cm.cs'), CM_DRYRUN: '1' },
});
const ok = r.stderr.includes('HwSchMode = 1') && !r.stderr.includes('Evil');
console.log(ok ? 'restore ownership check OK' : `FAILED:\n${r.stdout}\n${r.stderr}`);
process.exit(ok ? 0 : 1);
