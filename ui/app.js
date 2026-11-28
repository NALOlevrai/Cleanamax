// UI generated from catalog/*.json. To add or change a feature, edit the catalog, not this file.
import { backend } from './backend.js';
import { pending as queue, shown as isShown } from './queue.js';

const lang = navigator.language.toLowerCase().startsWith('fr') ? 'fr' : 'en';
document.documentElement.lang = lang;
const $ = (id) => document.getElementById(id);
const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
const L = (o) => o?.[lang] ?? o?.en ?? '';
let S = {};
const t = (k, v = {}) => (S[k] ?? k).replace(/\{(\w+)\}/g, (_, n) => v[n]);
const UNITS = lang === 'fr' ? ['o', 'Ko', 'Mo', 'Go', 'To'] : ['B', 'KB', 'MB', 'GB', 'TB'];
const fmt = (b) => {
  let i = 0;
  while (b >= 1024 && i < 4) { b /= 1024; i++; } // 1024 like Windows and the scripts' own texts
  const d = i > 1 ? 1 : 0;
  return `${b.toLocaleString(lang, { minimumFractionDigits: d, maximumFractionDigits: d, useGrouping: false })} ${UNITS[i]}`;
};

const st = {
  mods: [], byId: {}, items: {}, cur: 'home',
  res: {},      // item id -> last detect result
  sel: {},      // item id -> checked / switched on
  rows: {},     // pick-list item id -> per-row checked / switched on
  scanned: {},  // module id -> true after "Analyser"
  busy: false, reboot: false,
  progress: null, // {title, start, done, total, key, ids, detail, pct, stoppable, stopping} of what is being analysed / applied
  error: null,  // the last failure, shown until closed (the Journal keeps them all)
  slow: new Set(), // ids of "slow" items still being analysed (their row says "analyse…")
  journal: [],  // entries of the Journal screen
  adv: (() => { try { return localStorage.getItem('cm-advanced') === '1'; } catch { return false; } })(), // "advanced mode" switch
  shutdownAt: null, // end of the 60 s countdown after a compression
  map: {},      // "drill" item id -> {hist: [drives, map of a drive, map of a folder...], busy, target}
};

// An item is "soon" (disabled) until it has the scripts its kind needs.
const soon = (i) => ({
  info: false,
  check: !i.detect,
  toggle: !(i.apply && i.undo),
  action: !(i.apply || i.url),
  clean: !i.apply,
  list: !i.detect || (!!i.pick && !i.apply),
})[i.kind];

const opposite = (f) => (f === 'apply' ? 'undo' : 'apply');
const shown = (i) => isShown(i, st.adv);
const shownMods = () => st.mods.filter((m) => m.id === 'home' || m.items.some(shown));
const toBin = (i) => !!(i.bin || i.toBin); // goes to the Recycle Bin: nothing is freed until it is emptied

function setAdvanced(on) {
  if (busyNow()) return; // a run keeps the items it was confirmed with in view
  st.adv = on;
  try { localStorage.setItem('cm-advanced', on ? '1' : '0'); } catch { /* not remembered */ }
  $('toast').hidden = true; // its "Annuler" may be about an item that is hidden now
  if (st.byId[st.cur] && !shownMods().includes(st.byId[st.cur])) st.cur = 'home';
  render();
}

async function detect(i) {
  try {
    const r = await backend.run(i, 'detect');
    st.res[i.id] = r.code === 0 && r.stdout ? JSON.parse(r.stdout) : {};
  } catch { st.res[i.id] = {}; }
  if (i.kind === 'toggle' && st.res[i.id].state !== undefined) st.sel[i.id] = st.res[i.id].state;
  if (i.drill) st.map[i.id] = { hist: [st.res[i.id]], busy: false, target: '' }; // a new analysis starts again from the drives
  // Pick lists: one switch (state) or checkbox (checked) per row.
  if (i.pick) st.rows[i.id] = (st.res[i.id].rows ?? []).map((r) => (i.pick === 'switch' ? !!r.state : !!r.checked));
}

// Once a second: elapsed time, and what a long apply (video compression...) says it is doing. The scripts run in Rust, the UI stays free.
async function tickBar() {
  const p = st.progress;
  if (p?.stoppable) { // only these write progress details
    try { const raw = await backend.progress(); if (raw) p.detail = JSON.parse(raw); } catch { /* keep the last one */ }
  }
  renderBar();
}

// What a failed script said, in plain words. The raw text stays in the Journal ("technical detail").
const WHY = [
  [/already running/, 'errBusy'], [/temp file in use/, 'errTmpBusy'], [/^timeout/, 'errTimeout'], [/scan first/, 'errScanFirst'],
  [/needs administrator/, 'errAdmin'], [/ffmpeg is missing/, 'errNoFfmpeg'], [/no usable encoder/, 'errNoEncoder'],
  [/not smaller/, 'errSmall'], [/does not last|no stream to play/, 'errCheck'], [/ffmpeg failed|cannot read the duration/, 'errFfmpeg'],
  [/Recycle Bin|corbeille/i, 'errBin'], [/being used|used by another|in use|utilisé par un autre/i, 'errInUse'], [/denied|refusé/i, 'errDenied'], [/already exists/, 'errExists'],
];
const why = (raw) => t(WHY.find(([re]) => re.test(raw))?.[1] ?? 'errOther');

// A failure stays on screen until closed, and goes to the Journal when it is about an item.
async function fail(i, raw, field, plain = why(raw)) {
  st.error = [st.error, i ? `${t('failed', { name: L(i.title) })}. ${plain}` : plain].filter(Boolean).join('\n');
  if (i) {
    await backend.journal(i.id, null, null, null, field === 'undo' ? 'undo' : 'apply', raw || '?').catch(() => {});
    if (st.cur === 'journal') st.journal = await backend.journalRead().catch(() => st.journal);
  }
  render();
}

// One job at a time: a second one would reset the bar of the first and let a third start.
const busyNow = () => { if (st.busy) toast(t('busyWait', { name: st.progress?.title ?? '' })); return st.busy; };

// Detect changed items again, and their "then" item, a list that depends on them (e.g. the uninstaller's leftovers).
async function readBack(items) {
  const again = items.flatMap((i) => [i, st.items[i.then]]).filter((x) => x?.detect);
  for (const [n, i] of again.entries()) { st.progress = running(i, 'scanning', n, again.length); render(); await detect(i); }
}

// The progress of one running item: the bar, the sidebar marker and the Home line all read it.
const running = (i, key, done, total) => ({ title: L(i.title), start: Date.now(), done, total, key, ids: new Set([i.id]), stoppable: key === 'applying' && !!i.stop });

// Detects are independent, so POOL of them run at once; items flagged "slow" in the catalog go last and show "analyse…" until they land.
const POOL = 5;
async function scan(mods = st.cur === 'home' ? st.mods : [st.byId[st.cur]]) {
  if (busyNow()) return;
  st.busy = true; render();
  const tick = setInterval(tickBar, 1000);
  try {
    const todo = mods.flatMap((m) => m.items.filter((i) => i.detect && !soon(i) && (!i.advanced || st.adv))).sort((a, b) => !!a.slow - !!b.slow); // stable: fast first
    todo.forEach((i) => { if (i.slow) st.slow.add(i.id); });
    st.progress = { title: '', start: Date.now(), done: 0, total: todo.length, key: 'scanning', ids: new Set() };
    let next = 0;
    const worker = async () => {
      while (next < todo.length) {
        const i = todo[next++];
        st.progress.title = L(i.title); st.progress.ids.add(i.id); renderBar();
        await detect(i);
        st.slow.delete(i.id); st.progress.ids.delete(i.id); st.progress.done++;
        render();
      }
    };
    await Promise.all(Array.from({ length: POOL }, worker));
    mods.forEach((m) => { st.scanned[m.id] = true; });
  } catch (e) { fail(null, String(e?.message ?? e)); }
  finally { clearInterval(tick); st.progress = null; st.slow.clear(); st.busy = false; render(); }
}

const pending = () => queue(st, soon);

async function execute(list, restorePoint = false) {
  if (busyNow()) return;
  st.busy = true; st.error = null; render();
  // ran: to read back. done: what changed. sums: {moved, failed:[{path,reason}]} reported by clean scripts.
  const ran = [], done = [], notes = {}, sums = [];
  const tick = setInterval(tickBar, 1000);
  let rpNote = '', crash = null, stopped = false, now = null, aborted = false, shutdown = false;
  try { // whatever happens, the bar resets and the user gets a message
  if (restorePoint) { // Windows allows one per 24 h: the script says when it skipped
    const rp = st.items['restore-point'];
    st.progress = running(rp, 'applying', 0, list.length); render();
    const r = await backend.run(rp, 'apply').catch((e) => ({ code: -1, stderr: String(e) }));
    if (r.code === 0) { try { rpNote = JSON.parse(r.stdout).note ?? ''; } catch { rpNote = ''; } }
    else {
      await backend.journal(rp.id, null, null, null, 'apply', String(r.stderr ?? '').trim() || '?').catch(() => {});
      rpNote = t('restorePointFailed');
      aborted = await modal(`<h2>${t('restorePointFailed')}</h2><p class="note">${t('rpAsk')}</p><div class="btns"><button class="btn" value="cancel" autofocus>${t('cancel')}</button><button class="btn primary" value="ok">${t('rpContinue')}</button></div>`) !== 'ok';
    }
  }
  for (const [n, { i, field, rows }] of (aborted ? [] : list).entries()) {
    now = { i, field };
    st.progress = running(i, 'applying', n, list.length); render();
    const r = await backend.run(i, field, rows).catch((e) => ({ code: -1, stderr: String(e) }));
    stopped = !!st.progress.stopping;
    ran.push(i);
    if (r.code !== 0) { // one failure never stops the items that follow
      await fail(i, String(r.stderr ?? '').trim(), field, /scan first/.test(r.stderr ?? '') ? t('scanItemFirst', { name: L(i.title) }) : undefined);
      if (stopped) break;
      continue;
    }
    let o = {};
    try { o = JSON.parse(r.stdout); } catch { /* toggles print nothing */ }
    if (o.note) { notes[i.id] = o.note; st.res[i.id] = { ...st.res[i.id], note: o.note }; } // actions (speed test, sfc...) show their result under the row
    stopped ||= !!o.stopped;
    shutdown ||= !!o.shutdown;
    if (!o.unchanged) { // "unchanged": the script found nothing to do, so no journal entry
      if (o.moved !== undefined) sums.push({ i, ...o, failed: o.failed ?? [] });
      const undoField = i[opposite(field)] && !o.noUndo ? opposite(field) : null;
      // Journal entry: how to revert this change later, and what the Journal screen shows. A run that did nothing gets none.
      const logged = !(o.moved === 0 && (o.stopped || o.failed?.length));
      if (logged) await backend.journal(i.id, undoField, o.moved ?? rows?.length ?? null, o.bytes > 0 ? Math.round(o.bytes) : null, field);
      if (o.failed?.length) await fail(i, o.failed.map((f) => `${f.path}: ${f.reason ?? ''}`).join('\n'), field, `${t('errSome', { n: o.failed.length })} ${why(o.failed[0].reason ?? '')}`);
      done.push({ i, field, undo: logged && !!undoField }); // without an entry, an undo would restore an older run
      if (i.reboot) st.reboot = true;
    }
    if (stopped) break;
  }
  if (shutdown && !stopped) await startShutdown(); // only now: the whole run is over
  // Read the new state back (the video list takes a while: show it).
  await readBack(ran);
  for (const [id, note] of Object.entries(notes)) st.res[id] = { ...st.res[id], note }; // e.g. why the DNS was left as it was
  } catch (e) { crash = e; } finally { clearInterval(tick); st.progress = null; st.busy = false; render(); }
  if (crash) return fail(now?.i, String(crash?.message ?? crash), now?.field);
  if (aborted) return toast(t('rpAborted'));
  const rpHtml = rpNote ? `<div>${esc(rpNote)}</div>` : '';
  if (!done.length) { if (Object.keys(notes).length) toast(Object.values(notes).join(' ')); return; }
  // A pick row switched back on is undone by switching it off again, not by the toast (the row numbers move after a new analysis).
  const undoable = done.filter(({ i, field, undo: can }) => can && !(i.pick && field === 'undo'));
  const undoFn = undoable.length ? () => undo(undoable, undoable.length < done.length) : null;
  const failed = sums.flatMap((s) => s.failed);
  const rows = failed.map((f) => `<div>${esc(f.path)} <em>${esc(why(f.reason ?? ''))}</em></div>`).join('');
  toast([stopped ? t('stoppedMsg') : '', sums.length ? summary(sums) : t('done')].filter(Boolean).join(' '), undoFn,
    (failed.length ? `<details class="paths"><summary>${t('showFailed')}</summary>${rows}</details>` : '') + rpHtml);
}

// The message after a run, honest about space: deleted for good = freed; moved to the Recycle Bin = nothing gained until it is emptied.
function summary(sums) {
  const total = (l, k) => l.reduce((n, s) => n + (s[k] ?? 0), 0);
  const comp = sums.filter((s) => s.i.stop), bin = sums.filter((s) => toBin(s.i) && !s.i.stop), gone = sums.filter((s) => !toBin(s.i));
  const parts = [];
  if (gone.length) parts.push(t('cleaned', { n: total(gone, 'moved') }) + (total(gone, 'bytes') > 0 ? ` · ${t('freedNow', { size: fmt(total(gone, 'bytes')) })}` : ''));
  if (bin.length) parts.push(t('movedBin', { n: total(bin, 'moved'), size: total(bin, 'bytes') > 0 ? ` (${fmt(total(bin, 'bytes'))})` : '' }));
  if (comp.length) parts.push(t('compressed', { n: total(comp, 'moved'), size: fmt(total(comp, 'bytes')) }));
  const skipped = sums.reduce((n, s) => n + (s.ignored ?? s.failed.length), 0);
  if (skipped) parts.push(t('skipped', { f: skipped }));
  return parts.join(' · ');
}

// ---------- shutdown after a compression: the bar counts down and can always cancel ----------
let countdown;
async function startShutdown() {
  const i = st.items['shutdown-now'];
  const r = await backend.run(i, 'apply').catch((e) => ({ code: -1, stderr: String(e) }));
  if (r.code !== 0) return fail(i, String(r.stderr ?? '').trim(), 'apply');
  st.shutdownAt = Date.now() + 60000;
  countdown = setInterval(renderBar, 1000);
  renderBar();
}
async function cancelShutdown() { // allowed while something else runs
  const i = st.items['shutdown-cancel'];
  const r = await backend.run(i, 'apply').catch((e) => ({ code: -1, stderr: String(e) }));
  if (r.code !== 0) return fail(i, String(r.stderr ?? '').trim(), 'apply');
  clearInterval(countdown); st.shutdownAt = null;
  try { toast(JSON.parse(r.stdout).note); } catch { toast(t('done')); }
  render();
}

async function undo(done, partial = false) {
  if (busyNow()) return;
  st.busy = true; render();
  const tick = setInterval(tickBar, 1000);
  let n = 0, bad = false;
  try {
    for (const { i, field } of [...done].reverse()) {
      st.progress = running(i, 'applying', n++, done.length); render();
      const r = await backend.run(i, opposite(field)).catch((e) => ({ code: -1, stderr: String(e) }));
      if (r.code === 0) await backend.journal(i.id, null, null, null, 'undo'); // the Journal screen then stops offering this undo
      else { bad = true; await fail(i, String(r.stderr ?? '').trim(), 'undo'); }
      await readBack([i]);
    }
  } catch (e) { bad = true; fail(null, String(e?.message ?? e)); } finally { clearInterval(tick); st.progress = null; st.busy = false; render(); }
  if (!bad) toast(t(partial ? 'undonePartial' : 'undone'));
}

const rowLabels = (i, rows) => rows.map((n) => st.res[i.id].rows[n].label).join(', ');

// Resolves with the value of the button that closed it ('' with Esc).
function modal(html) {
  const d = $('confirm');
  d.innerHTML = `<form method="dialog">${html}</form>`;
  d.returnValue = ''; // Esc keeps the previous value, which would read as "ok"
  return new Promise((res) => { d.onclose = () => res(d.returnValue); d.showModal(); });
}

async function confirmDialog(list) {
  const lost = list.filter(({ i, field }) => !i[opposite(field)] && !toBin(i));
  const bin = list.filter(({ i }) => toBin(i));
  const size = (l) => l.reduce((s, { i }) => s + (i.kind === 'clean' ? st.res[i.id]?.bytes ?? 0 : 0), 0);
  const names = (l) => l.map(({ i, rows }) => (rows ? rowLabels(i, rows) : L(i.title))).join(', ');
  // A switch (or a row switch, where "apply" switches the row off) says which way it goes.
  const way = ({ i, field }) => (i.kind === 'toggle' ? t(field === 'apply' ? 'turnOn' : 'turnOff') : i.pick === 'switch' ? t(field === 'apply' ? 'turnOff' : 'turnOn') : '');
  const line = (e) => [L(e.i.title), way(e), size([e]) ? fmt(size([e])) : '', e.i.advanced && !st.adv ? t('advancedTag') : ''].filter(Boolean).map(esc).join(' · ');
  const own = lost.filter(({ i }) => i.irreversible); // items that say it in their own words (e.g. "reinstallable from the Store")
  const rowsOf = ({ i, rows }) => (rows ? `<ul>${rows.map((n) => `<li>${esc(st.res[i.id].rows[n].label)}</li>`).join('')}</ul>` : '');
  const answer = await modal(`<h2>${t('confirmTitle')}</h2>
    <ul>${list.map((e) => `<li>${line(e)}${rowsOf(e)}</li>`).join('')}</ul>
    ${size(list) ? `<p class="note">${t('confirmTotal', { size: fmt(size(list)) })}</p>` : ''}
    ${list.some(({ i }) => i.reboot) ? `<p class="note">${t('confirmRebootNote')}</p>` : ''}
    ${bin.length ? `<p class="note">${esc(t('confirmBin', { names: bin.map(({ i }) => L(i.title)).filter((x, n, a) => a.indexOf(x) === n).join(', ') }))}</p>` : ''}
    ${lost.length > own.length ? `<p class="note">${esc(t('confirmIrreversible', { names: names(lost.filter(({ i }) => !i.irreversible)) }))}</p>` : ''}
    ${own.map((e) => `<p class="note">${esc(L(e.i.irreversible).replace('{names}', names([e])))}</p>`).join('')}
    <label class="check"><input type="checkbox" id="rp"> ${t('restorePoint')}</label><p class="note">${t('restorePointNote')}</p>
    <div class="btns"><button class="btn" value="cancel">${t('cancel')}</button><button class="btn primary" value="ok" autofocus>${t('confirmOk')}</button></div>`);
  // false = cancelled, 'ok' = apply, 'rp' = apply after a restore point
  return answer === 'ok' ? ($('confirm').querySelector('#rp').checked ? 'rp' : 'ok') : false;
}

let toastTimer;
function toast(msg, undoFn, details = '') {
  const el = $('toast');
  el.innerHTML = `<span>${esc(msg)}</span>${undoFn ? `<button data-act="undo">${t('undo')}</button>` : ''}${details}`;
  el.hidden = false;
  el.querySelector('button')?.addEventListener('click', () => { el.hidden = true; undoFn(); });
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { el.hidden = true; }, details ? 30000 : 8000);
}

// ---------- rendering ----------
const svg = (inner) => `<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${inner}</svg>`;

// Fixed drives, from any detect result that returns {drives:[{letter,label,free,total,type}]}.
const drives = () => Object.values(st.res).find((r) => r.drives)?.drives ?? [];
const driveLine = (d) => `${d.letter} ${d.label || ''} · ${fmt(d.free)} / ${fmt(d.total)}${d.type ? ` · ${d.type}` : ''}`;
const diskWidget = () => (drives().length ? `<div class="disks">${drives().map((d) => `<div class="disk"><div><span>${esc(d.letter)} ${esc(d.label || '')}${d.type ? ` · ${d.type}` : ''}</span><span>${fmt(d.free)}</span></div><div class="meter"><i style="width:${d.total ? Math.round(100 - (d.free / d.total) * 100) : 0}%"></i></div></div>`).join('')}</div>` : '');

function value(i) {
  if (st.slow.has(i.id)) return `<span class="val">${t('analysingRow')}</span>`;
  const r = st.res[i.id];
  if (!r) return '';
  if (r.drives) return `<div class="drives">${r.drives.map((d) => `<div>${esc(driveLine(d))}</div>`).join('')}</div>`;
  const txt = r.text ?? (r.bytes != null ? fmt(r.bytes) : '');
  const cls = r.ok === true ? ' ok' : r.ok === false ? ' warn' : '';
  return txt ? `<span class="val${cls}">${esc(txt)}</span>` : '';
}

// Under a row: apps skipped because they were running, and the folders a clean would touch.
function extra(i) {
  const r = st.res[i.id];
  if (!r) return '';
  return (r.note ? `<div class="desc">${esc(r.note)}</div>` : '')
    + (i.kind === 'toggle' && !soon(i) && r.state === undefined && !st.slow.has(i.id) ? `<div class="desc warn">${t('stateUnread')}</div>` : '')
    + (r.accept && st.items[r.accept] ? `<button class="btn" data-run="${esc(r.accept)}"${st.busy ? ' disabled' : ''}>${t('wingetAccept')}</button>` : '')
    + (r.skipped?.length ? `<div class="desc warn">${esc(t('skippedRunning', { names: r.skipped.join(', ') }))}</div>` : '')
    + (r.paths?.length ? `<details class="paths"><summary>${t('pathsFound', { n: r.paths.length })}</summary>${r.paths.map((p) => `<div>${esc(p)}</div>`).join('')}</details>` : '');
}

// ---------- Disk map: squarified treemap of two levels, plain absolutely-positioned divs (no library) ----------
const MW = 1000, MH = 560; // virtual size of the map; rectangles are drawn as percentages of it

// Bruls squarified layout: items [{v}] biggest first, into the rectangle x,y,w,h. Returns [{it, x, y, w, h}].
function squarify(items, x, y, w, h) {
  const out = [];
  const total = items.reduce((s, it) => s + it.v, 0);
  if (!(total > 0) || w <= 0 || h <= 0) return out;
  let rest = items.filter((it) => it.v > 0).map((it) => ({ it, a: (it.v / total) * w * h }));
  while (rest.length) {
    const side = Math.min(w, h);
    const worst = (row, s) => Math.max((side * side * Math.max(...row.map((r) => r.a))) / (s * s), (s * s) / (side * side * Math.min(...row.map((r) => r.a))));
    let row = [rest[0]], s = rest[0].a, n = 1;
    while (n < rest.length && worst([...row, rest[n]], s + rest[n].a) <= worst(row, s)) { row.push(rest[n]); s += rest[n].a; n++; }
    const thick = s / side;
    let off = 0;
    for (const r of row) {
      const len = r.a / thick;
      out.push(w >= h ? { it: r.it, x, y: y + off, w: thick, h: len } : { it: r.it, x: x + off, y, w: len, h: thick });
      off += len;
    }
    if (w >= h) { x += thick; w -= thick; } else { y += thick; h -= thick; }
    rest = rest.slice(n);
  }
  return out;
}

// Rectangles of one map result: a group per folder under the root (with its children inside), or a lone rectangle when it has no children.
function mapRects(rows) {
  const groups = [];
  rows.forEach((r, n) => {
    if (r.lvl === 1) groups.push({ n, v: r.bytes, kids: [] });
    else if (r.lvl === 2) groups.find((g) => g.n === r.p)?.kids.push({ n, v: r.bytes });
  });
  const out = [];
  squarify(groups, 0, 0, MW, MH).forEach(({ it, x, y, w, h }, ci) => {
    if (!it.kids.length) return out.push({ n: it.n, x, y, w, h, ci, k: 'kid' });
    const head = w >= 100 && h >= 60 ? 18 : 0, pad = 2; // a title strip when the group is big enough to read it
    out.push({ n: it.n, x, y, w, h, ci, k: 'grp' });
    for (const c of squarify(it.kids, x + pad, y + head + pad, w - 2 * pad, h - head - 2 * pad)) out.push({ n: c.it.n, x: c.x, y: c.y, w: c.w, h: c.h, ci, k: 'kid' });
  });
  return out;
}

function mapView(i) {
  const m = st.map[i.id], drives = st.res[i.id]?.rows ?? [];
  if (!m || !drives.length) return '';
  const cur = m.hist.at(-1), lvl = m.hist.length - 1;
  const chips = drives.map((d, n) => `<button class="btn${cur.root?.toLowerCase().startsWith(d.path.toLowerCase()) ? ' primary' : ''}" data-drill="${i.id}" data-l="0" data-n="${n}"${m.busy ? ' disabled' : ''}>${esc(d.label)} · ${fmt(d.bytes)}</button>`).join('');
  const head = `<div class="row lrow"><div class="btns wrap">${chips}</div></div>`;
  if (m.busy) return `${head}<div class="row lrow"><div class="txt desc">${esc(t('mapScanning', { path: m.target }))}</div></div>`;
  if (!cur.root) return `${head}<div class="row lrow"><div class="txt desc">${t('mapPick')}</div></div>`;
  const nav = `<div class="row lrow"><button class="btn" data-mapback="${i.id}">${t('mapBack')}</button><div class="txt p" title="${esc(cur.root)}">${esc(cur.root)} · ${fmt(cur.bytes)}</div><button class="btn" data-mapopen="${i.id}">${t('open')}</button></div>`;
  const pct = (v, of) => `${((v / of) * 100).toFixed(2)}%`;
  const rects = mapRects(cur.rows).map((r) => {
    const row = cur.rows[r.n], name = esc(row.label);
    const label = r.w >= 110 && r.h >= 38 ? `<b>${name}</b><i>${fmt(row.bytes)}</i>` : '';
    const pos = `left:${pct(r.x, MW)};top:${pct(r.y, MH)};width:${pct(r.w, MW)};height:${pct(r.h, MH)}`;
    const cls = `tm ${r.k} k${r.ci % 6}${row.drill ? '' : ' flat'}`, tip = `title="${name} · ${fmt(row.bytes)}"`;
    return row.drill
      ? `<button class="${cls}" style="${pos}" ${tip} data-drill="${i.id}" data-l="${lvl}" data-n="${r.n}">${label}</button>`
      : `<div class="${cls}" style="${pos}" ${tip}>${label}</div>`;
  }).join('');
  return `${head}${nav}<div class="mapwrap"><div class="treemap">${rects}</div></div>`;
}

async function drill(id, l, n) {
  const i = st.items[id], m = st.map[id];
  if (!m || m.busy || st.busy) return;
  m.busy = true; m.target = m.hist[l]?.rows?.[n]?.path ?? ''; render();
  const t0 = Date.now();
  try {
    renderBar();
    const r = await backend.run(i, 'detect', [l, n]);
    if (st.map[id] !== m) return; // a new analysis replaced the map meanwhile
    if (r.code !== 0) throw new Error(String(r.stderr ?? '').trim().split(/\r?\n/).pop() || 'failed');
    const res = JSON.parse(r.stdout);
    m.hist = [...m.hist.slice(0, l + 1), res];
    toast(t('mapDone', { path: res.root, s: Math.round((Date.now() - t0) / 1000) }));
  } catch (e) { fail(null, String(e?.message ?? e)); } finally { if (st.map[id] === m) { m.busy = false; render(); } }
}

// Read-only list items: one row per {path, bytes}, with an "Ouvrir" button.
function listRows(i) {
  if (i.drill) return mapView(i);
  if (i.pick) { // a switch (on = as detected) or a checkbox per row, no "Ouvrir"
    const sel = st.rows[i.id] ?? [];
    return (st.res[i.id]?.rows ?? []).map((r, n) => {
      const name = esc(r.label);
      const ctl = i.pick === 'switch'
        ? `<button class="switch" role="switch" aria-checked="${!!sel[n]}" aria-label="${name}" data-row="${i.id}" data-n="${n}"></button>`
        : `<input type="checkbox" data-row="${i.id}" data-n="${n}" aria-label="${name}"${sel[n] ? ' checked' : ''}>`;
      return `<div class="row lrow">${i.pick === 'check' ? ctl : ''}<div class="txt"><div class="title">${name}</div><div class="desc" title="${esc(r.sub ?? '')}">${esc(r.sub ?? '')}</div></div>${i.pick === 'switch' ? ctl : ''}</div>`;
    }).join('');
  }
  return (st.res[i.id]?.rows ?? []).map((r, n) => r.label !== undefined // read-only text rows {label, value, ok}
    ? `<div class="row lrow"><div class="txt p" title="${esc(r.label)}">${esc(r.label)}</div><span class="val${r.ok === true ? ' ok' : r.ok === false ? ' warn' : ''}">${esc(r.value ?? '')}</span></div>`
    : `<div class="row lrow"><div class="txt p" title="${esc(r.path)}">${esc(r.path)}</div><span class="val">${fmt(r.bytes)}</span><button class="btn" data-reveal="${i.id}" data-n="${n}">${t('open')}</button></div>`).join('');
}

function row(i) {
  const off = soon(i) ? ' disabled' : '';
  const name = esc(L(i.title));
  const lead = i.kind === 'clean' ? `<input type="checkbox" data-toggle="${i.id}" aria-label="${name}"${st.sel[i.id] ? ' checked' : ''}${off}>` : '';
  const unread = st.res[i.id]?.state === undefined; // a switch never shows a position that was not read from Windows
  const end = {
    toggle: `<button class="switch" role="switch" aria-checked="${!unread && !!st.sel[i.id]}" aria-label="${name}" data-toggle="${i.id}"${off || (unread ? ` disabled title="${t('stateUnknown')}"` : '')}></button>`,
    action: `<button class="btn" data-run="${i.id}"${off || (st.busy && !i.url && i.id !== 'shutdown-cancel' ? ' disabled' : '')}>${t('run')}</button>`,
  }[i.kind] ?? value(i);
  const badges = (i.recommended ? `<span class="badge">${t('recommended')}</span>` : '')
    + (i.reboot ? `<span class="badge reboot">${t('reboot')}</span>` : '')
    + (soon(i) ? `<span class="badge soon">${t('soon')}</span>` : '');
  return `<div class="row${soon(i) ? ' soon' : ''}">${lead}<div class="txt"><div class="title">${name}${badges}</div><div class="desc">${esc(L(i.desc))}</div>${extra(i)}</div>${i.kind === 'clean' ? value(i) : end}</div>${i.kind === 'list' ? listRows(i) : ''}`;
}

function groups(m) {
  const order = Object.keys(m.groups ?? {});
  for (const i of m.items) if (!order.includes(i.group)) order.push(i.group);
  return order.map((g) => {
    const items = m.items.filter((i) => i.group === g && shown(i) && !st.res[i.id]?.hidden); // a detect can say {hidden:true}: not relevant on this PC
    return items.length ? `<section><div class="group-head">${esc(L(m.groups?.[g]) || g)}</div><div class="panel">${items.map(row).join('')}</div></section>` : '';
  }).join('');
}

function homeModules() {
  const rows = shownMods().filter((m) => m.id !== 'home').map((m) => {
    const items = m.items.filter((i) => shown(i) && st.res[i.id] && !st.res[i.id].hidden);
    const free = items.filter((i) => i.kind === 'clean').reduce((s, i) => s + (st.res[i.id].bytes || 0), 0);
    const warn = items.filter((i) => st.res[i.id].ok === false).length; // checks shown orange
    const todo = items.filter((i) => i.kind === 'toggle' && i.recommended && st.res[i.id].state === false).length; // recommended settings still off
    const parts = [free ? t('toFree', { size: fmt(free) }) : '', warn ? t('points', { n: warn }) : '', todo ? t('toEnable', { n: todo }) : ''].filter(Boolean);
    const status = st.scanned[m.id] ? (parts.join(' · ') || t('allGood')) : t('notScanned');
    return `<button class="row nav" style="width:100%;height:auto;min-height:46px;padding:6px 14px;border-radius:0" data-nav="${m.id}">${svg(m.icon)}<span class="txt"><span>${esc(L(m.title))}</span></span><span class="val">${esc(status)}</span></button>`;
  });
  return `<section><div class="panel">${rows.join('')}</div></section>`;
}

// Sidebar footer: the Journal screen and the settings profile.
const footer = () => `<div class="foot"><div class="nav small adv"><span>${t('advanced')}</span><button class="switch" role="switch" aria-checked="${st.adv}" aria-label="${t('advanced')}" data-act="advanced"></button></div><button class="nav small${st.cur === 'journal' ? ' on' : ''}" data-nav="journal">${t('journal')}</button><button class="nav small" data-act="export">${t('exportProfile')}</button><button class="nav small" data-act="import">${t('importProfile')}</button></div>`;

// Journal: newest first. "Annuler" only on the newest entry of an item that can be reverted (an older one would restore stale values).
function journalRows() {
  const newest = {};
  st.journal.forEach((e, n) => { if (!e.error) newest[e.itemId] = n; });
  const rows = st.journal.map((e, n) => {
    const i = st.items[e.itemId];
    if (e.error) return `<div class="row"><div class="txt"><div class="title">${esc(i ? L(i.title) : e.itemId)}<span class="badge reboot">${t('journalError')}</span></div><div class="desc">${esc(new Date(e.time * 1000).toLocaleString(lang))} · ${esc(why(e.error))}</div><details class="paths raw"><summary>${t('errDetail')}</summary><div>${esc(e.error)}</div></details></div></div>`;
    // Reverting is always possible; re-applying a hidden item is not.
    const can = e.undo && e.action !== 'undo' && newest[e.itemId] === n && i?.[e.undo] && (e.undo === 'undo' || !i.advanced || st.adv);
    const when = new Date(e.time * 1000).toLocaleString(lang);
    const space = i?.stop ? 'savedAfterBin' : i && toBin(i) ? 'inBin' : 'freedNow';
    const parts = [when, e.rows != null ? t('journalRows', { n: e.rows }) : '', e.bytes ? t(space, { size: fmt(e.bytes) }) : ''].filter(Boolean).join(' · ');
    const badge = e.action === 'undo' ? `<span class="badge">${t('journalUndone')}</span>` : '';
    return `<div class="row"><div class="txt"><div class="title">${esc(i ? L(i.title) : e.itemId)}${badge}</div><div class="desc">${esc(parts)}</div></div>${can ? `<button class="btn" data-undo="${n}"${st.busy ? ' disabled' : ''}>${t('undo')}</button>` : `<span class="val">${t('journalNoUndo')}</span>`}</div>`;
  });
  const list = `<section><div class="panel"><div class="row"><div class="txt"><div class="title">${t('delLog')}</div><div class="desc">${t('delLogNote')}</div></div><button class="btn" data-act="dellog">${t('open')}</button></div></div></section>`;
  return list + (rows.length ? `<section><div class="panel">${rows.reverse().join('')}</div></section>` : `<p class="desc">${t('journalEmpty')}</p>`);
}

// The deletion list is a file next to the journal: the script says where it is, "reveal" shows it in Explorer.
async function showDeletions() {
  try {
    const r = await backend.run(st.items['deletion-log'], 'apply');
    if (r.code !== 0) throw new Error(r.stderr);
    const { path } = JSON.parse(r.stdout);
    if (path) await backend.reveal(path); else toast(t('delLogEmpty'));
  } catch (e) { fail(null, String(e?.message ?? e), null, t('failed', { name: t('delLog') })); }
}

async function undoEntry(n) {
  const e = st.journal[n], i = st.items[e?.itemId];
  if (!i?.[e.undo] || busyNow()) return;
  st.busy = true; st.progress = running(i, 'applying', 0, 1); render();
  const tick = setInterval(tickBar, 1000);
  let r = { code: -1 };
  try {
    r = await backend.run(i, e.undo).catch((x) => ({ code: -1, stderr: String(x) }));
    if (r.code === 0) await backend.journal(i.id, null, null, null, 'undo'); else await fail(i, String(r.stderr ?? '').trim(), 'undo');
    st.journal = await backend.journalRead().catch(() => st.journal);
    if (r.code === 0 && st.res[i.id]) await readBack([i]); // keep the shown state true
  } catch (x) { r = { code: -1 }; fail(i, String(x?.message ?? x), 'undo'); } finally { clearInterval(tick); st.progress = null; st.busy = false; render(); }
  if (r.code === 0) toast(t('undone'));
}

// Settings profile: the on/off state of every switch, as JSON. Import only knows the ids of this catalog and goes through the normal confirm dialog.
const profileToggles = () => st.mods.flatMap((m) => m.items).filter((i) => i.kind === 'toggle' && !soon(i) && !i.internal);

async function readToggles() { // detect only the switches not read yet (not a whole scan)
  const todo = profileToggles().filter((i) => !st.res[i.id]);
  if (!todo.length) return true;
  if (busyNow()) return false;
  st.busy = true; render();
  const tick = setInterval(tickBar, 1000);
  let n = 0;
  try { for (const i of todo) { st.progress = running(i, 'scanning', n++, todo.length); renderBar(); await detect(i); } }
  finally { clearInterval(tick); st.progress = null; st.busy = false; render(); }
  return true;
}

async function exportProfile() {
  if (!await readToggles()) return;
  const toggles = Object.fromEntries(profileToggles().filter((i) => st.res[i.id]?.state !== undefined).map((i) => [i.id, !!st.res[i.id].state]));
  const a = document.createElement('a');
  a.href = URL.createObjectURL(new Blob([JSON.stringify({ app: 'cleanamax', version: 1, toggles }, null, 2)], { type: 'application/json' }));
  a.download = 'cleanamax-profile.json';
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 10000);
  toast(t('profileExported', { n: Object.keys(toggles).length }));
}

function importProfile() {
  const inp = document.createElement('input');
  inp.type = 'file'; inp.accept = '.json,application/json';
  inp.onchange = async () => {
    let prof;
    try { prof = JSON.parse(await inp.files[0].text()); } catch { /* not JSON */ }
    if (prof?.app !== 'cleanamax' || typeof prof.toggles !== 'object' || !prof.toggles) return toast(t('profileBad'));
    if (!await readToggles()) return;
    const ok = (id, v) => typeof v === 'boolean' && st.items[id]?.kind === 'toggle' && !soon(st.items[id]) && !st.items[id].internal && st.res[id]?.state !== undefined;
    const known = Object.entries(prof.toggles).filter(([id, v]) => ok(id, v));
    const list = known.filter(([id, v]) => st.res[id].state !== v).map(([id, v]) => ({ i: st.items[id], field: v ? 'apply' : 'undo' })); // hidden (advanced) ones are listed in the dialog too
    if (!list.length) return toast(t('profileSame', { n: Object.keys(prof.toggles).length - known.length }));
    const ans = await confirmDialog(list);
    if (ans) execute(list, ans === 'rp');
  };
  inp.click();
}

function render() {
  const m = st.byId[st.cur];
  const list = $('list').scrollTop;
  $('side').innerHTML = '<h2 class="brand"><img src="logo.svg" alt="" width="24" height="24">Cleanamax</h2>' + shownMods().map((x) => `<button class="nav${x.id === st.cur ? ' on' : ''}" data-nav="${x.id}">${svg(x.icon)}${esc(L(x.title))}</button>`).join('') + diskWidget() + footer();
  $('head').innerHTML = `<h1>${esc(m ? L(m.title) : t('journal'))}</h1>${st.cur === 'home' ? `<p>${t('homeSub')}</p><p id="running" role="status" hidden></p>` : ''}${backend.preview ? `<p>${t('preview')}</p>` : ''}`;
  $('list').innerHTML = m ? groups(m) + (st.cur === 'home' ? homeModules() : '') : journalRows();
  $('list').scrollTop = list;
  $('error').hidden = !st.error;
  $('error').innerHTML = st.error ? `<span>${esc(st.error)}</span><div class="btns"><button class="btn" data-nav="journal">${t('journal')}</button><button class="btn" data-act="closeerror">${t('close')}</button></div>` : '';
  $('banner').hidden = !st.reboot;
  $('banner').innerHTML = `<span>${t('rebootBanner')}</span><div class="btns"><button class="btn" data-act="later">${t('rebootLater')}</button><button class="btn primary" data-act="reboot">${t('rebootNow')}</button></div>`;
  renderBar();
}

// One big blue button for the next step: analyse, then clean / optimise / apply what is ticked (this page; home covers every analysed one).
function barButtons(list, n, scanned) {
  const btn = (act, label, cls = 'primary big') => `<button class="btn ${cls}" data-act="${act}"${st.busy ? ' disabled' : ''}>${label}</button>`;
  if (st.busy) {
    const p = st.progress;
    const stop = p?.stoppable ? `<button class="btn big" data-act="stop"${p.stopping ? ' disabled' : ''}>${t(p.stopping ? 'stopping' : 'stop')}</button>` : '';
    return stop + btn('scan', t(p?.key === 'applying' ? 'working' : 'analyzing'));
  }
  const again = t(scanned ? 'analyzeAgain' : st.cur === 'home' ? 'analyzeAll' : 'analyze');
  if (!n) return btn('scan', again);
  const clean = list.every((e) => e.i.kind === 'clean');
  const bytes = clean ? list.reduce((s, e) => s + (st.res[e.i.id]?.bytes ?? 0), 0) : 0;
  const files = compressing(list);
  const verb = files ? 'compress' : list.every((e) => e.i.pick && toBin(e.i)) ? 'toBinBtn' : list.every((e) => e.field === 'apply' && st.byId.performance?.items.includes(e.i)) ? 'optimize' : 'apply';
  const label = clean ? t('clean') + (bytes > 0 ? ` ${fmt(bytes)}` : '') : `${t(verb)} (${files || n})`;
  return btn('scan', again, 'link') + btn('apply', label);
}

// Files picked for compression (0 when the run is something else; the shutdown switch may ride along).
const compressing = (list) => (list.every((e) => e.i.stop || e.i.id === 'shutdown-when-done') ? list.reduce((s, e) => s + (e.i.stop ? e.rows.length : 0), 0) : 0);

const mmss = (s) => (s < 60 ? `${s} s` : `${Math.floor(s / 60)} min ${String(s % 60).padStart(2, '0')} s`);

function renderBar() {
  const list = pending();
  const n = list.reduce((s, e) => s + (e.rows?.length ?? 1), 0);
  const scanned = st.cur === 'home' ? st.mods.some((x) => st.scanned[x.id]) : st.scanned[st.cur];
  const p = st.busy && st.progress, d = p?.detail; // d = {file, n, of, filePct, pct} from a long script
  const time = p ? mmss(Math.floor((Date.now() - p.start) / 1000)) : '';
  const left = st.shutdownAt ? Math.max(0, Math.ceil((st.shutdownAt - Date.now()) / 1000)) : null;
  const idle = scanned ? (n ? t('selected', { n }) + (compressing(list) ? ` · ${t('compressSlow')}` : '') : t('nothingSelected')) : t('scanFirst');
  const info = left !== null ? t('shutdownIn', { s: left }) : p ? (d ? t('progressDetail', { ...d, name: p.title, time }) : t(p.key, { name: p.title, time })) : idle;
  if (p) p.pct = Math.max(p.pct ?? 0, Math.round(((p.done + (d ? d.pct / 100 : 0)) / p.total) * 100)); // never goes back
  $('bar').hidden = st.cur === 'journal' && !st.busy && left === null; // nothing to analyse or apply there
  $('bar').innerHTML = `${p ? `<div class="prog" role="progressbar" aria-valuemin="0" aria-valuemax="100" aria-valuenow="${p.pct}"><i style="width:${p.pct}%"></i></div>` : ''}<span class="info">${esc(info)}</span>
    <div class="btns">${left !== null ? `<button class="btn primary big" data-act="noshutdown">${t('cancelShutdown')}</button>` : barButtons(list, n, scanned)}</div>`;
  // Seen from every page: a dot on the sidebar entry of each working module, and one line on Home. A disk map being drawn counts too.
  const drilling = Object.keys(st.map).filter((id) => st.map[id].busy);
  const ids = [...(p?.ids ?? []), ...drilling];
  const mods = st.mods.filter((m) => m.items.some((i) => ids.includes(i.id)));
  for (const el of $('side').querySelectorAll('[data-nav]')) el.classList.toggle('working', mods.some((m) => m.id === el.dataset.nav));
  const line = $('running');
  if (line) {
    line.hidden = !mods.length;
    line.textContent = mods.length ? t('runningNow', { mods: mods.map((m) => L(m.title)).join(', '), what: p ? info : t('mapScanning', { path: st.map[drilling[0]].target }) }) : '';
  }
}

document.addEventListener('click', async (e) => {
  const el = e.target.closest('[data-nav],[data-toggle],[data-run],[data-act],[data-reveal],[data-row],[data-undo],[data-drill],[data-mapback],[data-mapopen]');
  if (!el || el.disabled) return;
  const { nav, toggle, run, act, reveal, row: pickId, n, undo: entry, drill: drillId, l, mapback, mapopen } = el.dataset;
  if (drillId) drill(drillId, Number(l), Number(n));
  else if (mapback) { const h = st.map[mapback]?.hist; if (h?.length > 1 && !st.map[mapback].busy) { h.pop(); render(); } }
  else if (mapopen) backend.reveal(st.map[mapopen]?.hist.at(-1)?.root).catch(() => {});
  else if (entry !== undefined) undoEntry(Number(entry));
  else if (pickId) { st.rows[pickId][n] = !st.rows[pickId][n]; render(); }
  else if (reveal) backend.reveal(st.res[reveal]?.rows?.[n]?.path).catch(() => {});
  else if (nav) { st.cur = nav; if (nav === 'journal') st.journal = await backend.journalRead().catch(() => []); render(); }
  else if (toggle) { st.sel[toggle] = !st.sel[toggle]; render(); }
  else if (run) {
    const i = st.items[run];
    if (run === 'shutdown-cancel') cancelShutdown();
    else if (i?.url) backend.openUrl(i.url);
    else if (i && (!i.irreversible || await confirmDialog([{ i, field: 'apply' }]))) execute([{ i, field: 'apply' }]);
  } else if (act === 'scan') scan();
  else if (act === 'advanced') setAdvanced(!st.adv);
  else if (act === 'noshutdown') cancelShutdown();
  else if (act === 'stop') { if (st.progress) { st.progress.stopping = true; renderBar(); backend.stop().catch((x) => fail(null, String(x))); } }
  else if (act === 'closeerror') { st.error = null; render(); }
  else if (act === 'apply') { const list = pending(); const ans = list.length && await confirmDialog(list); if (ans) execute(list, ans === 'rp'); }
  else if (act === 'export') exportProfile();
  else if (act === 'dellog') showDeletions();
  else if (act === 'import') importProfile();
  else if (act === 'later') { st.reboot = false; render(); }
  else if (act === 'reboot') { st.reboot = false; render(); backend.reboot(); }
});

(async () => {
  try {
    S = await (await fetch(`i18n/${lang}.json`)).json();
    st.mods = (await backend.catalog()).sort((a, b) => a.order - b.order);
  } catch (e) {
    $('list').textContent = t('loadError', { msg: e.message ?? e });
    return;
  }
  st.mods.forEach((m) => { st.byId[m.id] = m; });
  for (const m of st.mods) for (const i of m.items) {
    st.items[i.id] = i;
    if (!soon(i) && i.kind === 'clean') st.sel[i.id] = !!i.default; // switches take the position Windows reports
  }
  render();
})();
