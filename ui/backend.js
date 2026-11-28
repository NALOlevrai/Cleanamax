// The only place that talks to Rust. Outside Tauri (plain browser) it swaps in the fake.
const T = window.__TAURI__;
const call = (cmd, args) => T.core.invoke(cmd, args);

const real = {
  preview: false,
  catalog: () => call('read_catalog'),
  // field = "detect" | "apply" | "undo": Rust runs that script of the item (by id). rows = row numbers of a pick list (never text). Returns {code, stdout, stderr}
  run: (item, field, rows) => call('run_item', { itemId: item.id, action: field, rows: rows ?? null }),
  journal: (itemId, undo) => call('journal_append', { itemId, undo }),
  reveal: (path) => call('reveal', { path }),
  reboot: () => call('reboot'),
  openUrl: (url) => call('open_url', { url }),
};

export const backend = T ? real : (await import('./fake-backend.js')).fake;
