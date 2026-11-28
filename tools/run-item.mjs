// Run one catalog script the way main.rs does and print its output and time.
// Usage: node tools/run-item.mjs <item-id> [detect|apply|undo] [--dry] [--only=<text>] [--keys=<key>|<key>...]
// Items with "pick" (rows): --only picks the rows whose key contains <text> (apply needs it unless --dry; undo without it works from the saved prev, like the toast).
// --keys: pick exactly these keys (separated by |), skipping detect (disk map: the folder to open): for tests on dummy files or folders that detect would not list. Real run: apply really changes your PC. --dry: apply/undo only print what they would change ("[dry] ..." on stderr), nothing is written.
// What an apply replaced ({"prev":...}) is kept in the temp folder so a later undo restores it, like the app's journal does. Items with "bin": true apply only to what a detect found just before (like the app).
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const dry = process.argv.includes('--dry');
const only = process.argv.find((a) => a.startsWith('--only='))?.slice(7);
const keysArg = process.argv.find((a) => a.startsWith('--keys='))?.slice(7);
const [id, action = 'detect'] = process.argv.slice(2).filter((a) => a !== '--dry' && !a.startsWith('--only=') && !a.startsWith('--keys='));
const cat = fs.readdirSync(path.join(root, 'catalog')).map((f) => JSON.parse(fs.readFileSync(path.join(root, 'catalog', f), 'utf8')));
const item = cat.flatMap((m) => m.items).find((i) => i.id === id);
if (!item?.[action]) { console.error(`no ${action} script for "${id}"`); process.exit(1); }
const read = (f) => fs.readFileSync(path.join(root, 'src-tauri', f), 'utf8');
// Keep in sync with powershell() in main.rs.
const prevFile = path.join(os.tmpdir(), `cleanamax-prev-${id}${dry ? '-dry' : ''}.json`);
const run = (script, hex = '') => spawnSync('powershell', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', '-'], {
  input: `[Console]::OutputEncoding=[Text.Encoding]::UTF8\n$Drives=@(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { $_.DeviceID + '\\' })\n${hex}${read('prelude.ps1')}\n$ItemId='${id}'\n${script}\nexit $LASTEXITCODE\n`,
  encoding: 'utf8', env: { ...process.env, CM_SRC: read('cm.cs'), CM_DRYRUN: dry ? '1' : '' }, maxBuffer: 1 << 26,
});

let hex = '';
if (action === 'undo' && fs.existsSync(prevFile)) hex = `$PrevHex='${Buffer.from(fs.readFileSync(prevFile, 'utf8')).toString('hex')}'
`;
if (item.drill && action === 'detect' && keysArg !== undefined) {
  hex += `$AnalysedHex='${Buffer.from(keysArg).toString('hex')}'\n`; // disk map: open this folder, like a click on one of its rectangles
} else if (item.pick && action !== 'detect' && keysArg !== undefined) {
  hex += `$AnalysedHex='${Buffer.from(keysArg.split('|').join('\n')).toString('hex')}'\n`;
  console.error(`${action} on ${keysArg.split('|').length} given key(s)`);
} else if (item.pick && action !== 'detect' && (only !== undefined || action === 'apply')) {
  if (action === 'apply' && only === undefined && !dry) { console.error('real apply on a pick list needs --only=<text>'); process.exit(1); }
  const keys = (JSON.parse(run(item.detect).stdout).rows ?? []).map((r) => r.key).filter((k) => k.includes(only ?? ''));
  hex += `$AnalysedHex='${Buffer.from(keys.join('\n')).toString('hex')}'\n`;
  console.error(`${action} on ${keys.length} picked row(s)`);
} else if (item.bin && action === 'apply') {
  const paths = JSON.parse(run(item.detect).stdout).paths ?? [];
  hex = `$AnalysedHex='${Buffer.from(paths.join("\n")).toString('hex')}'\n`;
  console.error(`apply on ${paths.length} analysed folder(s)`);
}
const t0 = Date.now();
const r = run(item[action], hex);
console.log(r.stdout.trim());
if (action === 'apply' && r.status === 0) try { if (JSON.parse(r.stdout).prev !== undefined) fs.writeFileSync(prevFile, r.stdout.trim()); } catch { /* no prev to keep */ }
if (r.stderr.trim()) console.error(r.stderr.trim());
console.error(`${id} ${action}: exit ${r.status}, ${((Date.now() - t0) / 1000).toFixed(1)} s`);
