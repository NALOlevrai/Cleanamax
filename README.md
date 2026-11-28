# Cleanamax

Free open-source Windows cleaner and optimizer, by LAON Studio. Tauri v2 app: plain HTML/CSS/JS frontend, tiny Rust side.
Every feature is one entry in `catalog/`. The UI is generated from it.

![Cleanamax, "Smoothness & latency" page](docs/screenshots/performance.png)

![Disk space: biggest folders and developer caches, with an Open button](docs/screenshots/space.png)

![Cleaning: leftovers of your projects (browser preview, sample data)](docs/screenshots/cleaning.png)

**Status: pre-release.** All modules are implemented (only the local AI explanations are still "bientôt"). The actions that need administrator rights have not all been tested on real PCs yet. The UI is French/English.

An **Advanced mode** switch (off by default, remembered) shows the items for people who know what they change. They are never pre-ticked, and nothing hidden is ever applied; a settings import lists them in its confirmation.

## Download

Get the single `Cleanamax.exe` from the [Releases](https://github.com/NALOlevrai/Cleanamax/releases) page. No installer, nothing to extract. Needs WebView2 (already in Windows 10/11). Nothing runs until you click "Analyser", and nothing changes until you confirm.

## Security model

The window never sends script text to the system. It sends `(item id, detect|apply|undo[, row numbers])` and Rust runs the PowerShell stored in the catalog embedded in the exe. The webview has a strict CSP (no remote content), only 6 allowed commands, and `open_url` only opens the project's GitHub page. `reveal(path)` (the "Ouvrir" button) only accepts an existing absolute local path (drive letter, no UNC, no `..`, no quotes) and runs `explorer.exe /select,<path>` without a shell. Items marked `bin` move to the Recycle Bin; pure caches (Windows temp, Windows Update cache, thumbnails, crash dumps) are deleted for good, skipping locked files, and emptying the Recycle Bin is off by default with a warning. The bin helper refuses relative paths and drive roots. For items marked `bin`, Rust remembers the folders of the last "Analyser" in memory and "Appliquer" works on those only (re-checked as existing absolute local paths, handed to the script as hex, never as script text); without an analysis it refuses. One folder that cannot be moved does not stop the others: apply returns `{"moved":N,"failed":[{path,reason}]}`.

## Run

Needs Node, Rust (MSVC toolchain) and WebView2.

```
npm install
npm run dev       # the desktop app
npm run build     # single exe: src-tauri/target/release/cleanamax.exe
npm run check     # validate the catalog
npm run preview   # browser preview at http://localhost:5173 (fake data, changes nothing)
```

## Layout

- `catalog/<module>.json`: modules and their items. The only place to add or edit features.
- `ui/`: frontend (`app.js` builds the screens, `i18n/` holds the app strings, `fake-backend.js` is the browser-preview fake).
- Logo: `ui/logo.svg` (and `tools/logo-16.svg`, the 3x3 version for 16 px). After a change run `node tools/make-icon.mjs` to rebuild `src-tauri/icons/icon.ico`.
- `src-tauri/src/main.rs`: six commands (run a catalog item by id, read catalog, write journal, open an allow-listed link, reveal a path in Explorer, reboot). `prelude.ps1` (PowerShell helpers: `Remove-ToBin`, `Write-Stats`, project finders...) and `cm.cs` (fast folder walker, Recycle Bin call) are embedded too and prepended to every script. `cm.cs` is compiled once to `%LOCALAPPDATA%Cleanamaxcachecm-<hash>.dll` and loaded only if its SHA-256 matches the one stored next to it (otherwise rebuilt; if the cache cannot be used it is compiled in memory). Scripts never show a dialog: the Recycle Bin call is silent and refuses what does not fit in the bin ("Trop gros pour la corbeille") instead of deleting it for good. No feature logic.
- `tools/`: `validate-catalog.mjs`, `test-restore.mjs` (checks undo ignores foreign journal keys), `new-item.mjs`, `preview.mjs`, `time-all.mjs [--conc=5]` (times every detect like "Tout analyser": total and the 5 slowest), `test-dummies.ps1` (real tests of the batch E cleaners on dummy folders only), `test-logic.ps1` (risky script logic on made-up data, nothing changed), `test-queue.mjs` (what the blue button may apply), `run-item.mjs <id> [detect|apply|undo] [--dry] [--only=<text>]` (runs one item the way the app does, prints the time; `--keys=<folder>` on a `drill` item opens that folder like a click on the map; `--only` picks the rows of a pick list whose key contains the text; `apply`/`undo` are real, `--dry` only prints what would change).

Everything removed is also listed in `%APPDATA%\Cleanamax\deletions.log` (tab separated: date, item id, how, path or name, note; 5 MB, then rotated to `deletions.old.log`), opened from the Journal screen. `Remove-ToBin`, `Invoke-FileClean`, `Invoke-TempClean` and `Write-Reg` log by themselves; a new item that removes something another way passes `-Removes "<what>"` to `Invoke-Row` or calls `Write-DelLog`.

Applied changes are logged in `%APPDATA%\Cleanamax\journal.json` as `{time, itemId, undo, prev?}` (`undo` = the action that reverts it, run later by id). An `apply` may print `{"prev": ...}` (what it replaced); Rust stores it in the journal and hands it back to the item's `undo` as `$Prev`, so undo restores the previous value, not a default. Without a journal entry, `undo` falls back to a fixed "off" value. The journal is a user-writable file and the exe runs as admin, so `undo` scripts only accept `$Prev` entries for keys, services, plans and displays they own (`Restore-Regs`, `Restore-Plan`...).

## How to add a feature

1. `node tools/new-item.mjs performance my-new-setting` (appends a template item), or copy any item in `catalog/performance.json`.
2. Fill the fields, then `npm run check`.

Optional flags: `slow: true` (a heavy scan: "Analyser" runs it last and its row says "analyse…" until it lands; the other detects run 5 at a time), `timeout: <seconds>` (Rust kills the script and its child processes after this; default 120 s, 600 s for slow, clean and list items), `bin: true` when apply sends to the Recycle Bin (keys must then be plain paths); `freed: true` when apply prints `{"bytes":N}` for the Home counter; `internal: true` for an item only the app calls; `advanced: true` for an item shown in advanced mode only (never `default` or `recommended`); `toBin: true` for an item that moves things to the Recycle Bin without being `bin`. Move-to-bin items are never counted as freed. An apply may print `"unchanged":true` (nothing to do: no journal entry, the `note` is shown) or `"noUndo":true` (no "Annuler" for this run). Scripts must be ASCII. `then: "<item id>"` to re-run another item's detect after apply (uninstaller, then its leftovers). Fields: `id` (unique, kebab-case), `title` and `desc` (fr + en; `desc` is the grey line), `kind`, `group` (must exist in the module's `groups`), `risk`, `recommended`, `reboot`, `default`, and the PowerShell scripts.

| kind | looks like | needs |
|---|---|---|
| `toggle` | switch | `apply` (turn on) and `undo` (turn off); `detect` returns `{"state":true}` |
| `clean` | checkbox + size | `apply`; `detect` returns `{"bytes":123,"count":4}` |
| `check` | read-only value | `detect` returns `{"text":"..."}` or `{"bytes":123}`, plus optional `"ok":true/false` (green/orange) |
| `action` | "Run" button | `apply` (or `url` to open an https link). `apply` may print `{"note":"..."}`: shown under the row. `irreversible` (fr + en) makes the button ask for a confirmation first |
| `list` | rows "path · size" + "Ouvrir" button | `detect` returns `{"rows":[{"path","bytes"}]}`, read-only (no `apply`). Rows `{"label","value","ok"}` give plain text rows instead (DNS benchmark, disk health), plus an optional header `text`/`ok` |
| `list` + `pick` | a switch (`"switch"`) or checkbox (`"check"`) per row | `detect` returns `{"rows":[{"key","label","sub","state"|"checked"}]}`, plus `apply` (and `undo` for `switch`). See below |
| `info` | plain text | nothing |
| `list` + `drill` | a treemap (disk map) | read-only. `detect` with no key returns the drives `{"rows":[{path,bytes,label,lvl:0}]}`; with a key (Rust hands over the folder of the clicked row, the UI sends `[level, row]` only) it returns `{root,bytes,rows:[{path,bytes,label,lvl:1|2,p,drill}]}`. Rust keeps one list of paths per level |

Pick lists (startup entries, bloatware, registry leftovers): `key` is an opaque string (fields joined by a tab) that only the scripts read. Rust remembers the keys of the last detect and the UI sends row numbers; Rust hands the picked keys to the script as `$AnalysedHex` (`Get-PickedKeys`). `apply`/`undo` print `{"moved":N,"failed":[{path,reason}],"prev":[...]}`; an `undo` with no rows (the "Annuler" toast) works from the journal `prev`. For `switch` lists, switching a row off runs `apply`, back on runs `undo`. Optional `irreversible` (fr + en, `{names}`) replaces the generic "no undo" line in the confirmation. Helpers in `prelude.ps1`: `Write-ListRows`, `Get-Targets`, `Invoke-Each`, `Invoke-Row` (dry-run aware).

A `toggle` detect may also return `"note":"..."` (grey line under the row, e.g. current refresh rate) or `{"hidden":true}` (not relevant on this PC: no such GPU, service or setting, the row disappears). `prelude.ps1` has the helpers for settings (`Set-Regs` / `Restore-Regs`, power plans, services, displays); every write goes through `Invoke-Change`, which only prints `[dry] ...` when `CM_DRYRUN=1` (`run-item.mjs --dry`).

A `clean` apply may print `"bytes":N` (size of what it removed): Rust adds it to the total in `%APPDATA%Cleanamaxreed.json` (the "freed since the start" counter on Home). Measures (`boot-time`, `timer-latency`, `ram-in-use`) keep their first value in `%APPDATA%Cleanamaxaseline.json` and show the gap later.

A `clean` detect may also return `"paths":[...]` (folders listed under the row) and `"skipped":[...]` (apps left alone because they run). Helpers from `prelude.ps1` do the usual work: `Write-Stats (Get-DevCaches)` for detect, `Remove-AllToBin (Get-DevCaches)` for apply.

Never hardcode `C:`. Every script gets `$Drives` (computed once by Rust: roots of all fixed disks, e.g. `C:\`, `D:\`): loop over it to scan or clean any drive. A `detect` may return `{"drives":[{"letter","label","free","total","type"}]}` (see `disk-free`): the row and the sidebar widget then list every drive.

An item without the scripts its kind needs shows as "soon" and is disabled. `default` is the starting position before the first analysis; after "Analyser", toggles show the real Windows state.

Full example (a working toggle):

```json
{
  "id": "game-mode",
  "title": { "fr": "Priorité à l'appli en plein écran", "en": "Priority to the fullscreen app" },
  "desc": { "fr": "Moins de tâches de fond (« Mode Jeu » dans Windows)", "en": "Fewer background tasks (\"Game Mode\" in Windows)" },
  "kind": "toggle",
  "group": "auto",
  "risk": "safe",
  "recommended": true,
  "reboot": false,
  "default": true,
  "detect": "$v=(Get-ItemProperty -Path 'HKCU:\\Software\\Microsoft\\GameBar' -Name 'AutoGameModeEnabled' -ErrorAction SilentlyContinue).AutoGameModeEnabled; if($null -eq $v){$v=1}; @{state=($v -eq 1)} | ConvertTo-Json -Compress",
  "apply": "Set-ItemProperty -Path 'HKCU:\\Software\\Microsoft\\GameBar' -Name 'AutoGameModeEnabled' -Type DWord -Value 1",
  "undo": "Set-ItemProperty -Path 'HKCU:\\Software\\Microsoft\\GameBar' -Name 'AutoGameModeEnabled' -Type DWord -Value 0"
}
```

New module: add `catalog/<id>.json` (`id` = file name, `icon` = inner SVG markup, `order`, `title`, `groups`, `items`).

## Notes

- Nothing runs at startup. Detect scripts run only on "Analyser".
- Admin: the release exe has a `requireAdministrator` manifest (`src-tauri/admin-manifest.xml`, applied in `build.rs` for release only), so Windows asks UAC at launch and HKLM / services / powercfg items work. `npm run dev` (debug) stays unelevated: those items fail there unless the terminal is run as administrator. Elevation assumes the signed-in user is the admin (same HKCU).
- Journal screen (sidebar footer), settings export/import (switches only, import goes through the confirm dialog) and the "restore point first" checkbox in the confirm dialog are built. The restore point is the hidden item `restore-point` (`internal: true`); Windows allows one per 24 h and the script says when it skipped.
- Compressor: ffmpeg from PATH, else `%LOCALAPPDATA%Cleanamaxfmpeg` (downloaded from a pinned gyan.dev build, SHA-256 checked before extracting). Encoder = first of AV1/HEVC GPU then CPU that passes a 1-second test encode. A long apply writes `%APPDATA%Cleanamaxprogress.json`, which the bottom bar shows. There is no PNG optimizer, so no lossless-images row.
- Some Health reads need admin (disk wear counters, the boot-time event log): they come back empty or hidden in an unelevated `npm run dev`.

## License

GPL-3.0-only, see `LICENSE`.
