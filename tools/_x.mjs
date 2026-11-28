import fs from 'node:fs';
const f = 'tools/run-item.mjs'; let s = fs.readFileSync(f, 'utf8');
const rep = (a, b) => { if (!s.includes(a)) throw new Error(a); s = s.replace(a, () => b); };
rep(`const read = (f)`, `const run = (script, extra = '') => spawnSync('powershell', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', '-'],
  { input: script.replace('{HEX}', extra), encoding: 'utf8', env: { ...process.env, CM_SRC: read('cm.cs') }, maxBuffer: 1 << 26 });
const read = (f)`);
s = s.replace(/const t0 = [\s\S]*$/, `// "bin" items only apply to the paths of their last detect (Rust does the same): run detect first, as the app does.
let hex = '';
if (item.bin && action === 'apply') {
  const d = run(src(item.detect));
  const paths = (JSON.parse(d.stdout).paths ?? []);
  hex = "$AnalysedHex='" + Buffer.from(JSON.stringify(paths)).toString('hex') + "'\n";
  console.error(\`apply on \${paths.length} analysed folder(s)\`);
}
const t0 = Date.now();
const r = run(src(item[action]), hex);
console.log(r.stdout.trim());
if (r.stderr.trim()) console.error(r.stderr.trim());
console.error(\`\${id} \${action}: exit \${r.status}, \${((Date.now() - t0) / 1000).toFixed(1)} s\`);
`);
fs.writeFileSync(f, s);
