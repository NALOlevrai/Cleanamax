// Browser-preview backend: sample detect results, nothing touches the system.
const DRIVES = [
  { letter: 'C:', label: 'Windows', free: 71.8e9, total: 510.8e9, type: 'SSD' },
  { letter: 'D:', label: 'Games', free: 464.7e9, total: 1000.2e9, type: 'HDD' },
];
const SAMPLES = {
  'temp-user': { bytes: 612e6, count: 4210 },
  'game-mode': { state: true },
  'game-bar': { state: false },
  'disk-free': { drives: DRIVES, ok: true },
  'home-free-space': { drives: DRIVES, ok: true },
  'big-folders': { rows: [{ path: 'D:\\Programmes', bytes: 464e9 }, { path: 'C:\\Users\\you\\AppData', bytes: 131e9 }], bytes: 595e9, count: 2 },
  'known-dev-caches': { rows: [{ path: 'C:\\Users\\you\\.gradle\\caches', bytes: 8.8e9 }], bytes: 8.8e9, count: 1 },
  'dev-package-caches': { bytes: 10.8e9, count: 72756, paths: ['C:\\Users\\you\\.gradle\\caches'] },
  'electron-caches': { bytes: 4.2e9, count: 5921, paths: ['C:\\Users\\you\\AppData\\Roaming\\Code\\Cache'], skipped: ['discord'] },
  'updater-folders': { bytes: 432e6, count: 9, paths: ['C:\\Users\\you\\AppData\\Local\\blockbench-updater', 'C:\\Users\\you\\AppData\\Local\\curseforge-updater'] },
  'gpu-shader-caches': { bytes: 9.5e9, count: 676, paths: ['C:\\Users\\you\\AppData\\Local\\NVIDIA\\DXCache'] },
  'godot-cache': { bytes: 26e6, count: 1470, paths: ['D:\\Projects\\game\\.godot\\imported', 'D:\\Projects\\game\\.godot\\shader_cache'] },
  'gradle-build': { bytes: 613e6, count: 2312, paths: ['D:\\Projects\\app\\build', 'D:\\Projects\\app\\app\\build'] },
  'big-videos': { rows: [{ path: 'D:\\Videos\\OBS\\2026-01-13 15-27-00.mp4', bytes: 1.96e9 }, { path: 'D:\\Videos\\OBS\\2025-11-16 16-48-23.mp4', bytes: 1.95e9 }], bytes: 3.9e9, count: 2 },
  'ram-speed': { text: '3200 / 3600 MT/s', ok: false },
  'usb-suspend': { hidden: true },
  'startup-apps': { rows: [{ key: 'run1', label: 'Discord', sub: 'HKCU Run - C:/Users/you/Update.exe', state: true }, { key: 'run2', label: 'Steam', sub: 'HKCU Run', state: false }] },
  'startup-tasks': { rows: [{ key: 't1', label: 'GoogleUpdateTaskMachineCore', sub: '-  GoogleUpdate.exe', state: true }] },
  'startup-services': { rows: [{ key: 's1', label: 'NVIDIA Display Container LS', sub: 'NVDisplay.ContainerLocalSystem - NVIDIA', state: true }] },
  bloatware: { rows: [{ key: 'a1', label: 'Clipchamp', sub: 'Clipchamp.Clipchamp 4.0', checked: false }, { key: 'a2', label: 'Solitaire Collection', sub: 'Microsoft.MicrosoftSolitaireCollection 4.2', checked: false }] },
  'reg-uninstalled': { rows: [{ key: 'u1', label: 'Old Tool 1.2', sub: 'Missing: C:/Program Files/OldTool', checked: true }] },
  'reg-run-paths': { rows: [{ key: 'r1', label: 'OldUpdater', sub: 'Missing: C:/Old/up.exe', checked: true }] },
  'reg-dead-shortcuts': { rows: [{ key: 'C:/Users/you/Desktop/Old.lnk', label: 'Old', sub: 'Target missing: D:/gone.exe', checked: true }] },
  'refresh-rate': { state: false, note: 'DISPLAY1 60/144 Hz' },
};
const toggles = {};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const ok = (o = {}) => ({ code: 0, stdout: JSON.stringify(o), stderr: '' });

export const fake = {
  preview: true,
  // Same files as the app, served by tools/preview.mjs at /__catalog.
  catalog: () => fetch('/__catalog').then((r) => r.json()),
  async run(item, field, rows) {
    await sleep(250);
    if (field === 'detect') return ok(item.id in toggles ? { state: toggles[item.id] } : SAMPLES[item.id]);
    if (item.kind === 'toggle') toggles[item.id] = field === 'apply';
    return ok(rows ? { moved: rows.length, failed: [] } : {});
  },
  journal: async (itemId, undo) => console.log('journal', itemId, undo),
  reveal: async (path) => console.log('reveal', path),
  reboot: async () => console.log('reboot'),
  openUrl: async (url) => console.log('openUrl', url),
};
