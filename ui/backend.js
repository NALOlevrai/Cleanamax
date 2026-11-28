// The only place that talks to Rust. Outside Tauri (plain browser) it swaps in the fake.
const T = window.__TAURI__;
const call = (cmd, args) => T.core.invoke(cmd, args);

const real = {
  preview: false,
  catalog: () => call('read_catalog'),
  // field = "detect" | "apply" | "undo": returns {code, stdout, stderr}
  run: (item, field) => call('run_ps', { script: item[field] }),
  journal: (entries) => call('journal_append', { entries }),
  openUrl: (url) => call('open_url', { url }),
};

export const backend = T ? real : (await import('./fake-backend.js')).fake;
