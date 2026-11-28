// Time "Tout analyser": runs every detect the way the app does (same prelude, same $Drives, same pool; items flagged "slow" go last) and prints the total and the slowest items.
// Usage: node tools/time-all.mjs [--conc=5] [--cim]   (--cim = old behaviour: every process asks Windows for $Drives itself; use --conc=1 for the old sequential run)
import fs from 'node:fs';
import path from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const conc = Number(process.argv.find((a) => a.startsWith('--conc='))?.slice(7) ?? 5);
const cim = process.argv.includes('--cim');
const read = (f) => fs.readFileSync(path.join(root, 'src-tauri', f), 'utf8');
const items = fs.readdirSync(path.join(root, 'catalog')).map((f) => JSON.parse(fs.readFileSync(path.join(root, 'catalog', f), 'utf8')))
  .sort((a, b) => a.order - b.order).flatMap((m) => m.items).filter((i) => i.detect && !i.internal);
items.sort((a, b) => !!a.slow - !!b.slow); // stable: fast first, slow last
// Keep in sync with powershell() in main.rs ($Drives is computed once, like Rust does).
const cimLine = `Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { $_.DeviceID + '\' }`;
const drives = cim ? cimLine : spawnSync('powershell', ['-NoProfile', '-Command', cimLine], { encoding: 'utf8' }).stdout.trim().split(/\r?\n/).map((d) => `'${d}'`).join(',');
const src = (script) => `[Console]::OutputEncoding=[Text.Encoding]::UTF8\n$Drives=@(${drives})\n${read('prelude.ps1')}\n${script}\nexit $LASTEXITCODE\n`;

const times = [];
const runOne = (i) => new Promise((resolve) => {
  const t0 = Date.now();
  const p = spawn('powershell', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', '-'], { env: { ...process.env, CM_SRC: read('cm.cs'), CM_DRYRUN: '' } });
  p.stdout.resume(); p.stderr.resume();
  const kill = setTimeout(() => spawnSync('taskkill', ['/PID', String(p.pid), '/T', '/F']), 600000);
  p.on('close', (code) => { clearTimeout(kill); times.push({ id: i.id, s: (Date.now() - t0) / 1000, code }); resolve(); });
  p.stdin.end(src(i.detect));
});
const t0 = Date.now();
let next = 0;
await Promise.all(Array.from({ length: conc }, async () => { while (next < items.length) await runOne(items[next++]); }));
console.log(`${items.length} detects, concurrency ${conc}${cim ? ', $Drives per process' : ''}: total ${((Date.now() - t0) / 1000).toFixed(1)} s`);
console.log('slowest:');
for (const t of times.sort((a, b) => b.s - a.s).slice(0, 5)) console.log(`  ${t.s.toFixed(1)} s  ${t.id}${t.code ? ` (exit ${t.code})` : ''}`);
const bad = times.filter((t) => t.code);
if (bad.length) console.log(`non-zero exits: ${bad.map((t) => t.id).join(', ')}`);
