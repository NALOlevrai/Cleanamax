// Run one catalog script the way main.rs does and print its output and time.
// Usage: node tools/run-item.mjs <item-id> [detect|apply|undo]
// Real run: apply really changes your PC. Try it on dummy data first.
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const [id, action = 'detect'] = process.argv.slice(2);
const cat = fs.readdirSync(path.join(root, 'catalog')).map((f) => JSON.parse(fs.readFileSync(path.join(root, 'catalog', f), 'utf8')));
const item = cat.flatMap((m) => m.items).find((i) => i.id === id);
if (!item?.[action]) { console.error(`no ${action} script for "${id}"`); process.exit(1); }
const read = (f) => fs.readFileSync(path.join(root, 'src-tauri', f), 'utf8');
// Keep in sync with powershell() in main.rs.
const src = `[Console]::OutputEncoding=[Text.Encoding]::UTF8\n$Drives=@(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { $_.DeviceID + '\\' })\n${read('prelude.ps1')}\n${item[action]}\nexit $LASTEXITCODE\n`;
const t0 = Date.now();
const r = spawnSync('powershell', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', '-'],
  { input: src, encoding: 'utf8', env: { ...process.env, CM_SRC: read('cm.cs') }, maxBuffer: 1 << 26 });
console.log(r.stdout.trim());
if (r.stderr.trim()) console.error(r.stderr.trim());
console.error(`${id} ${action}: exit ${r.status}, ${((Date.now() - t0) / 1000).toFixed(1)} s`);
