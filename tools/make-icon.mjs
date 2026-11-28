// Rebuild src-tauri/icons/icon.ico from ui/logo.svg; the 16 px image is the simplified tools/logo-16.svg. Usage: node tools/make-icon.mjs
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'cleanamax-icon-'));
const tauri = (...a) => execFileSync(process.execPath, [path.join(root, 'node_modules/@tauri-apps/cli/tauri.js'), 'icon', ...a], { cwd: root, stdio: 'ignore' });
tauri('ui/logo.svg', '-o', path.join(tmp, 'full'));
tauri('tools/logo-16.svg', '-o', path.join(tmp, 'small'), '-p', '16');

// ICO: 6-byte header, one 16-byte entry per image (width at 0, data size at 8, offset at 12), then the image data.
// Tauri embeds this file as the exe resource: Windows picks the size it needs (Explorer, title bar, taskbar).
const ico = fs.readFileSync(path.join(tmp, 'full/icon.ico'));
const small = fs.readFileSync(path.join(tmp, 'small/16x16.png'));
const entries = Array.from({ length: ico.readUInt16LE(4) }, (_, n) => Buffer.from(ico.subarray(6 + n * 16, 22 + n * 16)));
assert(entries.filter((e) => e[0] === 16).length === 1, 'expected one 16 px image');
let offset = 6 + entries.length * 16;
const data = entries.map((e) => {
  const d = e[0] === 16 ? small : ico.subarray(e.readUInt32LE(12), e.readUInt32LE(12) + e.readUInt32LE(8));
  e.writeUInt32LE(d.length, 8); e.writeUInt32LE(offset, 12); offset += d.length;
  return d;
});
fs.writeFileSync(path.join(root, 'src-tauri/icons/icon.ico'), Buffer.concat([ico.subarray(0, 6), ...entries, ...data]));
console.log('icon.ico:', entries.map((e) => e[0] || 256).join(', '), 'px');
