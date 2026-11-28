// Which items a button may act on. Pure (no DOM), so tools/test-queue.mjs can check it.
// An item that is not shown is never applied by any button: pending() and the rows both go through this.
export const shown = (i, adv) => !i.internal && (!i.advanced || adv);

// What "Appliquer" would do: this page, only analysed modules, only what is shown, was read and differs from the detected state.
// Home covers every page but only the safe, non-advanced cleans: it does not show the rows anything else would act on.
export function pending(st, soon) {
  const out = [], home = st.cur === 'home';
  for (const m of st.mods.filter((x) => home || x.id === st.cur)) {
    if (!st.scanned[m.id]) continue;
    for (const i of m.items) {
      if (!shown(i, st.adv) || soon(i) || st.res[i.id]?.hidden || (home && !(i.kind === 'clean' && i.risk === 'safe' && !i.advanced))) continue;
      const on = !!st.sel[i.id], r = st.res[i.id];
      // A detect that failed gives no size and no state: nothing to do.
      if (i.kind === 'clean' && on && r?.bytes > 0) out.push({ i, field: 'apply' });
      if (i.kind === 'toggle' && r?.state !== undefined && on !== r.state) out.push({ i, field: on ? 'apply' : 'undo' });
      if (i.pick) { // rows that differ from the detected state; "undo" first so that the "apply" entry is the newest in the journal
        const sel = st.rows[i.id] ?? [], off = [], onn = [];
        (st.res[i.id]?.rows ?? []).forEach((r, n) => { if (!!sel[n] !== (i.pick === 'switch' && !!r.state)) (sel[n] ? onn : off).push(n); });
        if (i.pick === 'switch' && onn.length) out.push({ i, field: 'undo', rows: onn });
        if (i.pick === 'switch' ? off.length : onn.length) out.push({ i, field: 'apply', rows: i.pick === 'switch' ? off : onn });
      }
    }
  }
  // The Recycle Bin first: emptied in the middle of a run it would swallow what this run had just moved there.
  return out.sort((a, b) => (b.i.id === 'recycle-bin') - (a.i.id === 'recycle-bin'));
}
