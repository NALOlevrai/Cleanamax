// Browser-preview backend: sample detect results, nothing touches the system.
const DRIVES = [
  { letter: 'C:', label: 'Windows', free: 71.8e9, total: 510.8e9, type: 'SSD' },
  { letter: 'D:', label: 'Games', free: 464.7e9, total: 1000.2e9, type: 'HDD' },
];
const DRIVES_MAP = [{ path: 'C:\\' }, { path: 'D:\\' }];
const SAMPLES = {
  'temp-user': { bytes: 612e6, count: 4210 },
  'game-mode': { state: true },
  'game-bar': { state: false },
  'disk-map': { rows: [{ path: 'C:\\', bytes: 439e9, label: 'C: Windows', lvl: 0, drill: true }, { path: 'D:\\', bytes: 535e9, label: 'D: Games', lvl: 0, drill: true }] },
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
  'video-compress': { rows: [{ key: 'v1', label: '2026-01-13 15-27-00.mp4', sub: '1,8 Go · H264 · gain estimé ~55 % (1,0 Go) · D:/Videos/OBS', checked: false }, { key: 'v2', label: 'old-hevc.mkv', sub: '0,9 Go · HEVC · déjà compressée, gain faible', checked: false }], note: 'Encodeur : av1_nvenc (carte graphique) · gain estimé 1,0 Go' },
  'ffmpeg-download': { hidden: true },
  uninstaller: { rows: [{ key: 'a1', label: 'Aseprite 1.3', sub: 'Igara Studio · 0,1 Go', checked: false }, { key: 'a2', label: 'Audacity 3.7', sub: 'Audacity Team · 0,1 Go', checked: false }] },
  duplicates: { rows: [{ key: 'd1', label: '[1] clip.mp4', sub: '14 Mo · copie gardée', checked: false }, { key: 'd2', label: '[1] clip (copie).mp4', sub: '14 Mo · copie', checked: false }], note: '1 groupe(s), 14 Mo en double' },
  'recycle-bin': { bytes: 3.9e9, count: 120 },
  'browser-caches': { bytes: 1.2e9, count: 900, paths: [] },
  'gpu-shader-caches-off': null,
  'winget-upgrade': { rows: [], accept: 'winget-accept', note: 'winget demande d’accepter les conditions de ses sources.' },
  'shutdown-when-done': { state: false },
  'ram-speed': { text: '3200 / 3600 MT/s', ok: false },
  'usb-suspend': { hidden: true },
  'startup-apps': { rows: [{ key: 'run1', label: 'Discord', sub: 'HKCU Run - C:/Users/you/Update.exe', state: true }, { key: 'run2', label: 'Steam', sub: 'HKCU Run', state: false }] },
  'startup-tasks': { rows: [{ key: 't1', label: 'GoogleUpdateTaskMachineCore', sub: '-  GoogleUpdate.exe', state: true }] },
  'startup-services': { rows: [{ key: 's1', label: 'NVIDIA Display Container LS', sub: 'NVDisplay.ContainerLocalSystem - NVIDIA', state: true }] },
  bloatware: { rows: [{ key: 'a1', label: 'Clipchamp', sub: 'Clipchamp.Clipchamp 4.0', checked: false }, { key: 'a2', label: 'Solitaire Collection', sub: 'Microsoft.MicrosoftSolitaireCollection 4.2', checked: false }] },
  'reg-uninstalled': { rows: [{ key: 'u1', label: 'Old Tool 1.2', sub: 'Missing: C:/Program Files/OldTool', checked: false }] },
  'reg-run-paths': { rows: [{ key: 'r1', label: 'OldUpdater', sub: 'Missing: C:/Old/up.exe', checked: false }] },
  'reg-dead-shortcuts': { rows: [{ key: 'C:/Users/you/Desktop/Old.lnk', label: 'Old', sub: 'Target missing: D:/gone.exe', checked: false }] },
  'refresh-rate': { state: false, note: 'DISPLAY1 60/144 Hz' },
};
// Disk map: the drives, then a made-up map for any folder asked (levels 1 and 2 like the real script).
const MAPROWS = (root) => {
  const g = (label, gb, kids) => [{ path: root + label, bytes: gb * 1e9, label, lvl: 1, drill: true }, ...kids.map(([k, b]) => ({ path: root + label + '\\' + k, bytes: b * 1e9, label: k, lvl: 2, p: 0, drill: true }))];
  const rows = [], add = (label, gb, kids) => { const at = rows.length; for (const r of g(label, gb, kids)) rows.push(r.lvl === 2 ? { ...r, p: at } : r); };
  add('Programmes', 465, [['Steam', 210], ['Unity', 120], ['Blender', 60], ['Godot', 40]]);
  add('Users', 180, [['AppData', 131], ['Documents', 30], ['Downloads', 19]]);
  add('Windows', 38, [['WinSxS', 14], ['System32', 12], ['Installer', 8]]);
  add('Videos', 31, [['OBS', 25], ['Export', 6]]);
  add('ProgramData', 12, []); add('Temp', 3, []);
  rows.push({ path: root, bytes: 2e9, label: '(fichiers ici)', lvl: 1, drill: false });
  return { root, bytes: rows.filter((r) => r.lvl === 1).reduce((s, r) => s + r.bytes, 0), rows };
};
const toggles = {};
let prog = '', stopAsked = false;
const log = [];
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const ok = (o = {}) => ({ code: 0, stdout: JSON.stringify(o), stderr: '' });

export const fake = {
  preview: true,
  // Same files as the app, served by tools/preview.mjs at /__catalog.
  catalog: () => fetch('/__catalog').then((r) => r.json()),
  async run(item, field, rows) {
    await sleep(250);
    if (field === 'detect' && item.drill && rows) { await sleep(600); return ok(MAPROWS(rows[0] === 0 ? DRIVES_MAP[rows[1]].path : 'D:\\Programmes\\')); }
    // a switch with no sample is simply off; hibernation stands for a state that cannot be read
    if (field === 'detect') return ok(item.id in toggles ? { state: toggles[item.id] } : SAMPLES[item.id] ?? (item.kind === 'toggle' && item.id !== 'hibernation' ? { state: false } : {}));
    if (item.id === 'shutdown-now') return ok();
    if (item.id === 'shutdown-cancel') return ok({ note: 'Extinction annulée.' });
    if (item.id === 'winget-accept') { SAMPLES['winget-upgrade'] = { rows: [{ key: 'w1', label: '7-Zip', sub: '24.0 -> 25.0', checked: false }] }; return ok(); }
    if (item.id === 'dns-fastest') return ok(field === 'apply' ? { unchanged: true, note: 'Ta box est la plus rapide ici : rien n’a changé.' } : {});
    if (item.id === 'restore-point') return { code: 1, stdout: '', stderr: 'System Restore is turned off' };
    if (item.id === 'deletion-log') return ok({ path: 'C:\\Users\\you\\AppData\\Roaming\\Cleanamax\\deletions.log' });
    if (item.stop) { // pretend files with progress like the real script's, Stop, and one failure to see the error display
      stopAsked = false;
      const of = rows.length + 1;
      for (let n = 1; n <= of && !stopAsked; n++) for (let f = 0; f <= 100 && !stopAsked; f += 5) { prog = JSON.stringify({ file: `sample-${n}.mp4`, n, of, filePct: f, pct: Math.floor((100 * (n - 1) + f) / of) }); await sleep(500); }
      prog = '';
      return ok(stopAsked ? { moved: 0, failed: [], stopped: true } : { moved: of - 1, bytes: 9e8, shutdown: item.id === 'video-compress' && !!toggles['shutdown-when-done'], failed: [{ path: 'D:\\Videos\\old-hevc.mkv', reason: 'not smaller by 10 % or more: original kept' }] });
    }
    if (item.kind === 'toggle') toggles[item.id] = field === 'apply';
    if (item.kind === 'clean') return ok({ moved: 10, failed: [], bytes: SAMPLES[item.id]?.bytes ?? 0 });
    return ok(rows ? { moved: rows.length, failed: [] } : {});
  },
  journal: async (...a) => { console.log('journal', ...a); log.push({ time: Math.floor(Date.now() / 1000), itemId: a[0], undo: a[1], rows: a[2], bytes: a[3], action: a[4], error: a[5] }); },
  journalRead: async () => log,
  progress: async () => prog,
  stop: async () => { stopAsked = true; },
  reveal: async (path) => console.log('reveal', path),
  reboot: async () => console.log('reboot'),
  openUrl: async (url) => console.log('openUrl', url),
};
