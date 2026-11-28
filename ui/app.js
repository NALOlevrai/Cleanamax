// UI generated from catalog/*.json. To add or change a feature, edit the catalog, not this file.
import { backend } from './backend.js';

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
  while (b >= 1000 && i < 4) { b /= 1000; i++; }
  return `${i > 1 ? b.toFixed(1) : Math.round(b)} ${UNITS[i]}`;
};

const st = {
  mods: [], byId: {}, items: {}, cur: 'home',
  res: {},      // item id -> last detect result
  sel: {},      // item id -> checked / switched on
  rows: {},     // pick-list item id -> per-row checked / switched on
  scanned: {},  // module id -> true after "Analyser"
  busy: false, reboot: false,
  progress: null, // {title, start, done, total, key, detail} of the item being analysed / applied
  slow: new Set(), // ids of "slow" items still being analysed (their row says "analyse…")
  journal: [],  // entries of the Journal screen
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

async function detect(i) {
  try {
    const r = await backend.run(i, 'detect');
    st.res[i.id] = r.code === 0 && r.stdout ? JSON.parse(r.stdout) : {};
  } catch { st.res[i.id] = {}; }
  if (i.kind === 'toggle' && st.res[i.id].state !== undefined) st.sel[i.id] = st.res[i.id].state;
  // Pick lists: one switch (state) or checkbox (checked) per row.
  if (i.pick) st.rows[i.id] = (st.res[i.id].rows ?? []).map((r) => (i.pick === 'switch' ? !!r.state : !!r.checked));
}

// Once a second: elapsed seconds, and what a long apply (video compression...) says it is doing. The scripts run in Rust, the UI stays free.
async function tickBar() {
  if (st.progress?.key === 'applying') {
    try { const raw = await backend.progress(); st.progress.detail = raw ? JSON.parse(raw) : null; } catch { /* no detail */ }
  }
  renderBar();
}

// Detects are independent, so POOL of them run at once; items flagged "slow" in the catalog go last and show "analyse…" until they land.
const POOL = 5;
async function scan(mods = st.cur === 'home' ? st.mods : [st.byId[st.cur]]) {
  st.busy = true; render();
  const tick = setInterval(tickBar, 1000);
  try {
    const todo = mods.flatMap((m) => m.items.filter((i) => i.detect && !soon(i))).sort((a, b) => !!a.slow - !!b.slow); // stable: fast first
    todo.forEach((i) => { if (i.slow) st.slow.add(i.id); });
    st.progress = { title: '', start: Date.now(), done: 0, total: todo.length, key: 'scanning' };
    let next = 0;
    const worker = async () => {
      while (next < todo.length) {
        const i = todo[next++];
        st.progress.title = L(i.title);
        await detect(i);
        st.slow.delete(i.id); st.progress.done++;
        render();
      }
    };
    await Promise.all(Array.from({ length: POOL }, worker));
    mods.forEach((m) => { st.scanned[m.id] = true; });
  } catch (e) { toast(t('errorMsg', { msg: String(e?.message ?? e) })); }
  finally { clearInterval(tick); st.progress = null; st.slow.clear(); st.busy = false; render(); }
}

// What "Appliquer" would do: only analysed modules, only what differs from the detected state.
function pending() {
  const out = [];
  for (const m of st.mods) {
    if (!st.scanned[m.id]) continue;
    for (const i of m.items) {
      if (soon(i) || st.res[i.id]?.hidden) continue;
      const on = !!st.sel[i.id];
      if (i.kind === 'clean' && on && st.res[i.id]?.bytes !== 0) out.push({ i, field: 'apply' });
      if (i.kind === 'toggle') {
        const cur = st.res[i.id]?.state;
        if (cur === undefined ? on : on !== cur) out.push({ i, field: on ? 'apply' : 'undo' });
      }
      if (i.pick) { // rows that differ from the detected state; "undo" first so that the "apply" entry is the newest in the journal
        const sel = st.rows[i.id] ?? [], off = [], onn = [];
        (st.res[i.id]?.rows ?? []).forEach((r, n) => { if (!!sel[n] !== (i.pick === 'switch' && !!r.state)) (sel[n] ? onn : off).push(n); });
        if (i.pick === 'switch' && onn.length) out.push({ i, field: 'undo', rows: onn });
        if (i.pick === 'switch' ? off.length : onn.length) out.push({ i, field: 'apply', rows: i.pick === 'switch' ? off : onn });
      }
    }
  }
  return out;
}

async function execute(list, restorePoint = false) {
  st.busy = true; render();
  const done = [], sums = []; // sums: {moved, failed:[{path,reason}]} reported by clean scripts
  const tick = setInterval(tickBar, 1000);
  let rpNote = '', crash = null;
  try { // whatever happens, the bar resets and the user gets a toast
  if (restorePoint) { // Windows allows one per 24 h: the script says when it skipped
    const rp = st.items['restore-point'];
    st.progress = { title: L(rp.title), start: Date.now(), done: 0, total: list.length, key: 'applying' }; renderBar();
    const r = await backend.run(rp, 'apply').catch((e) => ({ code: -1, stderr: String(e) }));
    try { rpNote = r.code === 0 ? JSON.parse(r.stdout).note ?? '' : t('restorePointFailed'); } catch { rpNote = ''; }
  }
  for (const { i, field, rows } of list) {
    st.progress = { title: L(i.title), start: Date.now(), done: done.length, total: list.length, key: 'applying' }; renderBar();
    const r = await backend.run(i, field, rows).catch((e) => ({ code: -1, stderr: String(e) }));
    if (r.code !== 0) {
      const why = String(r.stderr ?? '').trim().split(/\r?\n/).pop().slice(0, 200);
      toast(/scan first/.test(r.stderr ?? '') ? t('scanItemFirst', { name: L(i.title) }) : t('failed', { name: L(i.title) }) + (why ? ` (${why})` : '')); break;
    }
    let o = {};
    try {
      o = JSON.parse(r.stdout);
      if (o.moved !== undefined) sums.push({ i, ...o, failed: o.failed ?? [] });
      if (o.note) st.res[i.id] = { ...st.res[i.id], note: o.note }; // actions (speed test, sfc...) show their result under the row
    } catch { /* toggles print nothing */ }
    // Journal entry: how to revert this change later, and what the Journal screen shows.
    await backend.journal(i.id, i[opposite(field)] ? opposite(field) : null, rows?.length ?? o.moved ?? null, o.bytes > 0 ? Math.round(o.bytes) : null, field);
    done.push({ i, field });
    if (i.reboot) st.reboot = true;
  }
  clearInterval(tick); st.progress = null;
  for (const { i } of done) {
    if (i.detect) await detect(i);
    if (i.then) await detect(st.items[i.then]); // e.g. the uninstaller: its leftovers appear as a new list
  }
  } catch (e) { crash = e; } finally { clearInterval(tick); st.progress = null; st.busy = false; render(); }
  if (crash) return toast(t('errorMsg', { msg: String(crash?.message ?? crash) }));
  const rpHtml = rpNote ? `<div>${esc(rpNote)}</div>` : '';
  if (done.length) {
    // A pick row switched back on is undone by switching it off again, not by the toast (the row numbers move after a new analysis).
    const undoable = done.filter(({ i, field }) => i[opposite(field)] && !(i.pick && field === 'undo'));
    if (sums.length) {
      const failed = sums.flatMap((s) => s.failed);
      const key = sums.every((s) => s.i.bin) ? 'movedBin' : 'cleaned';
      const rows = failed.map((f) => `<div>${esc(f.path)} <em>${esc(f.reason ?? '')}</em></div>`).join('');
      const freed = sums.reduce((n, s) => n + (s.bytes ?? 0), 0);
      toast(t(key, { n: sums.reduce((n, s) => n + s.moved, 0), f: sums.reduce((n, s) => n + (s.ignored ?? s.failed.length), 0) }) + (freed > 0 ? ` · ${t('freedNow', { size: fmt(freed) })}` : ''), undoable.length ? () => undo(undoable) : null,
        (failed.length ? `<details class="paths"><summary>${t('showFailed')}</summary>${rows}</details>` : '') + rpHtml);
    } else toast(t('applied', { n: done.length }), undoable.length ? () => undo(undoable) : null, rpHtml);
  }
}

async function undo(done) {
  st.busy = true; render();
  const tick = setInterval(tickBar, 1000);
  let n = 0;
  try {
    for (const { i, field } of [...done].reverse()) {
      st.progress = { title: L(i.title), start: Date.now(), done: n++, total: done.length, key: 'applying' }; renderBar();
      const r = await backend.run(i, opposite(field)).catch(() => ({ code: -1 }));
      if (r.code === 0) await backend.journal(i.id, null, null, null, 'undo'); // the Journal screen then stops offering this undo
      if (i.detect) await detect(i);
    }
  } catch (e) { toast(t('errorMsg', { msg: String(e?.message ?? e) })); return; } finally { clearInterval(tick); st.progress = null; st.busy = false; render(); }
  toast(t('undone'));
}

const rowLabels = (i, rows) => rows.map((n) => st.res[i.id].rows[n].label).join(', ');

function confirmDialog(list) {
  const d = $('confirm');
  const lost = list.filter(({ i, field }) => !i[opposite(field)] && !i.bin);
  const names = (l) => l.map(({ i, rows }) => (rows ? rowLabels(i, rows) : L(i.title))).join(', ');
  const own = lost.filter(({ i }) => i.irreversible); // items that say it in their own words (e.g. "reinstallable from the Store")
  const rowsOf = ({ i, rows }) => (rows ? `<ul>${rows.map((n) => `<li>${esc(st.res[i.id].rows[n].label)}</li>`).join('')}</ul>` : '');
  d.innerHTML = `<form method="dialog"><h2>${t('confirmTitle')}</h2>
    <ul>${list.map((e) => `<li>${esc(L(e.i.title))}${e.tag ? ` · ${esc(e.tag)}` : ''}${rowsOf(e)}</li>`).join('')}</ul>
    ${list.some(({ i }) => i.reboot) ? `<p class="note">${t('confirmRebootNote')}</p>` : ''}
    ${list.some(({ i }) => i.bin) ? `<p class="note">${t('confirmBin')}</p>` : ''}
    ${lost.length > own.length ? `<p class="note">${esc(t('confirmIrreversible', { names: names(lost.filter(({ i }) => !i.irreversible)) }))}</p>` : ''}
    ${own.map((e) => `<p class="note">${esc(L(e.i.irreversible).replace('{names}', names([e])))}</p>`).join('')}
    <label class="check"><input type="checkbox" id="rp"> ${t('restorePoint')}</label><p class="note">${t('restorePointNote')}</p>
    <div class="btns"><button class="btn" value="cancel">${t('cancel')}</button><button class="btn primary" value="ok" autofocus>${t('confirmOk')}</button></div></form>`;
  d.returnValue = ''; // Esc keeps the previous value, which would read as "ok"
  // false = cancelled, 'ok' = apply, 'rp' = apply after a restore point
  return new Promise((res) => { d.onclose = () => res(d.returnValue === 'ok' ? (d.querySelector('#rp').checked ? 'rp' : 'ok') : false); d.showModal(); });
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
const diskWidget = () => drives().map((d) => `<div class="disk"><div><span>${esc(d.letter)} ${esc(d.label || '')}${d.type ? ` · ${d.type}` : ''}</span><span>${fmt(d.free)}</span></div><div class="meter"><i style="width:${d.total ? Math.round(100 - (d.free / d.total) * 100) : 0}%"></i></div></div>`).join('');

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
    + (r.skipped?.length ? `<div class="desc warn">${esc(t('skippedRunning', { names: r.skipped.join(', ') }))}</div>` : '')
    + (r.paths?.length ? `<details class="paths"><summary>${t('pathsFound', { n: r.paths.length })}</summary>${r.paths.map((p) => `<div>${esc(p)}</div>`).join('')}</details>` : '');
}

// Read-only list items: one row per {path, bytes}, with an "Ouvrir" button.
function listRows(i) {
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
  const end = {
    toggle: `<button class="switch" role="switch" aria-checked="${!!st.sel[i.id]}" aria-label="${name}" data-toggle="${i.id}"${off}></button>`,
    action: `<button class="btn" data-run="${i.id}"${off}>${t('run')}</button>`,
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
    const items = m.items.filter((i) => i.group === g && !i.internal && !st.res[i.id]?.hidden); // a detect can say {hidden:true}: not relevant on this PC
    return items.length ? `<section><div class="group-head">${esc(L(m.groups?.[g]) || g)}</div><div class="panel">${items.map(row).join('')}</div></section>` : '';
  }).join('');
}

function homeModules() {
  const rows = st.mods.filter((m) => m.id !== 'home').map((m) => {
    const items = m.items.filter((i) => st.res[i.id] && !st.res[i.id].hidden);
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
const footer = () => `<div class="foot"><button class="nav small${st.cur === 'journal' ? ' on' : ''}" data-nav="journal">${t('journal')}</button><button class="nav small" data-act="export">${t('exportProfile')}</button><button class="nav small" data-act="import">${t('importProfile')}</button></div>`;

// Journal: newest first. "Annuler" only on the newest entry of an item that can be reverted (an older one would restore stale values).
function journalRows() {
  const newest = {};
  st.journal.forEach((e, n) => { newest[e.itemId] = n; });
  const rows = st.journal.map((e, n) => {
    const i = st.items[e.itemId];
    const can = e.undo && e.action !== 'undo' && newest[e.itemId] === n && i?.[e.undo];
    const when = new Date(e.time * 1000).toLocaleString(lang);
    const parts = [when, e.rows != null ? t('journalRows', { n: e.rows }) : '', e.bytes ? t('freedNow', { size: fmt(e.bytes) }) : ''].filter(Boolean).join(' · ');
    const badge = e.action === 'undo' ? `<span class="badge">${t('journalUndone')}</span>` : '';
    return `<div class="row"><div class="txt"><div class="title">${esc(i ? L(i.title) : e.itemId)}${badge}</div><div class="desc">${esc(parts)}</div></div>${can ? `<button class="btn" data-undo="${n}">${t('undo')}</button>` : `<span class="val">${t('journalNoUndo')}</span>`}</div>`;
  });
  return rows.length ? `<section><div class="panel">${rows.reverse().join('')}</div></section>` : `<p class="desc">${t('journalEmpty')}</p>`;
}

async function undoEntry(n) {
  const e = st.journal[n], i = st.items[e?.itemId];
  if (!i?.[e.undo] || st.busy) return;
  st.busy = true; render();
  let r = { code: -1 };
  try {
    r = await backend.run(i, e.undo).catch(() => ({ code: -1 }));
    if (r.code === 0) await backend.journal(i.id, null, null, null, 'undo');
    st.journal = await backend.journalRead().catch(() => st.journal);
    if (r.code === 0 && st.res[i.id] && i.detect) await detect(i); // keep the shown state true
  } catch { r = { code: -1 }; } finally { st.busy = false; render(); }
  toast(r.code === 0 ? t('undone') : t('failed', { name: L(i.title) }));
}

// Settings profile: the on/off state of every switch, as JSON. Import only knows the ids of this catalog and goes through the normal confirm dialog.
const profileToggles = () => st.mods.flatMap((m) => m.items).filter((i) => i.kind === 'toggle' && !soon(i) && !i.internal);

async function readToggles() { // detect only the switches not read yet (not a whole scan)
  const todo = profileToggles().filter((i) => !st.res[i.id]);
  if (!todo.length) return;
  st.busy = true; render();
  const tick = setInterval(tickBar, 1000);
  let n = 0;
  try { for (const i of todo) { st.progress = { title: L(i.title), start: Date.now(), done: n++, total: todo.length, key: 'scanning' }; renderBar(); await detect(i); } }
  finally { clearInterval(tick); st.progress = null; st.busy = false; render(); }
}

async function exportProfile() {
  await readToggles();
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
    await readToggles();
    const ok = (id, v) => typeof v === 'boolean' && st.items[id]?.kind === 'toggle' && !soon(st.items[id]) && !st.items[id].internal && st.res[id]?.state !== undefined;
    const known = Object.entries(prof.toggles).filter(([id, v]) => ok(id, v));
    const list = known.filter(([id, v]) => st.res[id].state !== v).map(([id, v]) => ({ i: st.items[id], field: v ? 'apply' : 'undo', tag: t(v ? 'turnOn' : 'turnOff') }));
    if (!list.length) return toast(t('profileSame', { n: Object.keys(prof.toggles).length - known.length }));
    const ans = await confirmDialog(list);
    if (ans) execute(list, ans === 'rp');
  };
  inp.click();
}

function render() {
  const m = st.byId[st.cur];
  const list = $('list').scrollTop;
  $('side').innerHTML = st.mods.map((x) => `<button class="nav${x.id === st.cur ? ' on' : ''}" data-nav="${x.id}">${svg(x.icon)}${esc(L(x.title))}</button>`).join('') + diskWidget() + footer();
  $('head').innerHTML = `<h1>${esc(m ? L(m.title) : t('journal'))}</h1>${st.cur === 'home' ? `<p>${t('homeSub')}</p>` : ''}${backend.preview ? `<p>${t('preview')}</p>` : ''}`;
  $('list').innerHTML = m ? groups(m) + (st.cur === 'home' ? homeModules() : '') : journalRows();
  $('list').scrollTop = list;
  $('bar').hidden = st.cur === 'journal'; // nothing to analyse or apply there
  $('banner').hidden = !st.reboot;
  $('banner').innerHTML = `<span>${t('rebootBanner')}</span><div class="btns"><button class="btn" data-act="later">${t('rebootLater')}</button><button class="btn primary" data-act="reboot">${t('rebootNow')}</button></div>`;
  renderBar();
}

function renderBar() {
  const n = pending().reduce((s, e) => s + (e.rows?.length ?? 1), 0);
  const scanned = st.cur === 'home' ? st.mods.some((x) => st.scanned[x.id]) : st.scanned[st.cur];
  const p = st.busy && st.progress, d = p?.detail; // d = {text, pct} from a long script (which file, how far)
  const s = p ? Math.floor((Date.now() - p.start) / 1000) : 0;
  const info = p ? (d ? t('progressDetail', { name: p.title, text: d.text, s }) : t(p.key, { name: p.title, s })) : scanned ? (n ? t('selected', { n }) : t('nothingSelected')) : t('scanFirst');
  const pct = p ? Math.round(((p.done + (d ? d.pct / 100 : 0)) / p.total) * 100) : 0;
  $('bar').innerHTML = `${p ? `<div class="prog" role="progressbar" aria-valuemin="0" aria-valuemax="100" aria-valuenow="${pct}"><i style="width:${pct}%"></i></div>` : ''}<span class="info">${esc(info)}</span>
    <div class="btns"><button class="btn" data-act="scan"${st.busy ? ' disabled' : ''}>${st.busy ? t('analyzing') : t(st.cur === 'home' ? 'analyzeAll' : 'analyze')}</button>
    <button class="btn primary" data-act="apply"${st.busy || !n ? ' disabled' : ''}>${t('apply')}</button></div>`;
}

document.addEventListener('click', async (e) => {
  const el = e.target.closest('[data-nav],[data-toggle],[data-run],[data-act],[data-reveal],[data-row],[data-undo]');
  if (!el || el.disabled) return;
  const { nav, toggle, run, act, reveal, row: pickId, n, undo: entry } = el.dataset;
  if (entry !== undefined) undoEntry(Number(entry));
  else if (pickId) { st.rows[pickId][n] = !st.rows[pickId][n]; render(); }
  else if (reveal) backend.reveal(st.res[reveal]?.rows?.[n]?.path).catch(() => {});
  else if (nav) { st.cur = nav; if (nav === 'journal') st.journal = await backend.journalRead().catch(() => []); render(); }
  else if (toggle) { st.sel[toggle] = !st.sel[toggle]; render(); }
  else if (run) {
    const i = st.items[run];
    if (i?.url) backend.openUrl(i.url);
    else if (i && (!i.irreversible || await confirmDialog([{ i, field: 'apply' }]))) execute([{ i, field: 'apply' }]);
  } else if (act === 'scan') scan();
  else if (act === 'apply') { const list = pending(); const ans = list.length && await confirmDialog(list); if (ans) execute(list, ans === 'rp'); }
  else if (act === 'export') exportProfile();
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
    if (!soon(i) && (i.kind === 'toggle' || i.kind === 'clean')) st.sel[i.id] = !!i.default;
  }
  render();
})();
