// What the blue button would apply (ui/queue.js) on the real catalog with made-up analysis results. Usage: node tools/test-queue.mjs
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { pending } from '../ui/queue.js';

const dir = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'catalog');
const mods = fs.readdirSync(dir).map((f) => JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8')));
const items = mods.flatMap((m) => m.items);
// Everything analysed, everything ticked / switched on / row ticked: the worst case.
const state = (cur, adv) => {
  const st = { mods, cur, adv, res: {}, sel: {}, rows: {}, scanned: Object.fromEntries(mods.map((m) => [m.id, true])) };
  for (const i of items) {
    st.sel[i.id] = true;
    st.res[i.id] = i.kind === 'toggle' ? { state: false } : { bytes: 10, rows: [{ state: true, checked: true }] };
    if (i.pick) st.rows[i.id] = [i.pick === 'check']; // a ticked box, or a row switch turned off
  }
  return st;
};
const ids = (st) => pending(st, () => false).map((e) => e.i.id);

for (const adv of [false, true]) {
  const home = pending(state('home', adv), () => false);
  assert.ok(home.length && home.every((e) => e.i.kind === 'clean' && e.i.risk === 'safe' && !e.i.advanced), 'Home: safe cleans only');
  assert.ok(!home.some((e) => e.i.id === 'recycle-bin'), 'Home never empties the Recycle Bin');
}
for (const m of mods) {
  for (const e of pending(state(m.id, false), () => false)) assert.ok(!e.i.advanced && !e.i.internal, `hidden item queued: ${e.i.id}`);
}
assert.ok(ids(state('cleaning', true)).includes('browser-cookies') && !ids(state('cleaning', false)).includes('browser-cookies'), 'advanced: queued only while the mode is on');
assert.equal(ids(state('cleaning', false))[0], 'recycle-bin', 'the Recycle Bin is emptied first');

// A failed detect (no size, no state) is never applied.
const failed = state('cleaning', true);
for (const i of items) { failed.res[i.id] = {}; failed.rows[i.id] = []; }
for (const m of mods) assert.deepEqual(ids({ ...failed, cur: m.id }), [], `failed detect queued on ${m.id}`);

for (const i of items) if (i.advanced) assert.ok(!i.default && !i.recommended, `advanced item pre-ticked or recommended: ${i.id}`);
assert.equal(items.filter((i) => i.advanced).length, 43);
console.log('queue check OK');
