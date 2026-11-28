// Browser-preview backend: sample detect results, nothing touches the system.
const SAMPLES = {
  'temp-user': { bytes: 612e6, count: 4210 },
  'game-mode': { state: true },
  'game-bar': { state: false },
  'disk-free': { bytes: 218e9, ok: true },
  'home-free-space': { bytes: 218e9, ok: true },
  'ram-speed': { text: '3200 / 3600 MT/s', ok: false },
};
const toggles = {};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const ok = (o = {}) => ({ code: 0, stdout: JSON.stringify(o), stderr: '' });

export const fake = {
  preview: true,
  // Same files as the app, served by tools/preview.mjs at /__catalog.
  catalog: () => fetch('/__catalog').then((r) => r.json()),
  async run(item, field) {
    await sleep(250);
    if (field === 'detect') return ok(item.id in toggles ? { state: toggles[item.id] } : SAMPLES[item.id]);
    if (item.kind === 'toggle') toggles[item.id] = field === 'apply';
    return ok();
  },
  journal: async (entries) => console.log('journal', entries),
  openUrl: async (url) => console.log('openUrl', url),
};
