#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]
// Keep Rust tiny: all feature logic lives in catalog/*.json (PowerShell snippets).
// Security: the webview never sends script text. It sends (item id, action) and Rust runs the
// script stored in the catalog embedded in this exe. Nothing from the UI is put in a script.
// Admin: the release exe carries a requireAdministrator manifest (build.rs), so HKLM / services / powercfg scripts just work.

use std::{collections::HashMap, ffi::c_void, fs, io::Write, os::windows::{io::{AsRawHandle, FromRawHandle, OwnedHandle}, process::CommandExt}, path::PathBuf, process::{Child, Command, Stdio}, sync::{Mutex, OnceLock}};

const NO_WINDOW: u32 = 0x08000000;
const PRELUDE: &str = include_str!("../prelude.ps1");
const CM_SRC: &str = include_str!("../cm.cs");
/// Links the app may open. Anything else is refused.
const LINKS: [&str; 1] = ["https://github.com/NALOlevrai/Cleanamax"];

#[derive(serde::Serialize)]
struct PsResult { code: i32, stdout: String, stderr: String }

/// Every catalog/*.json file, parsed. Embedded in the exe at build time (see build.rs).
fn catalog() -> Result<&'static Vec<serde_json::Value>, String> {
    static CAT: OnceLock<Result<Vec<serde_json::Value>, String>> = OnceLock::new();
    const FILES: &[&str] = &include!(concat!(env!("OUT_DIR"), "/catalog_files.rs"));
    CAT.get_or_init(|| FILES.iter().map(|t| serde_json::from_str(t).map_err(|e| e.to_string())).collect())
        .as_ref().map_err(|e| e.clone())
}

fn find_item(id: &str) -> Result<&'static serde_json::Value, String> {
    catalog()?.iter().filter_map(|m| m["items"].as_array()).flatten()
        .find(|i| i["id"] == id).ok_or_else(|| format!("unknown item: {id}"))
}

#[link(name = "kernel32")]
extern "system" {
    fn GetLogicalDrives() -> u32;
    fn GetDriveTypeW(root: *const u16) -> u32;
    fn CreateJobObjectW(attributes: *const u8, name: *const u16) -> *mut c_void;
    fn SetInformationJobObject(job: *mut c_void, class: i32, info: *const u64, len: u32) -> i32;
    fn AssignProcessToJobObject(job: *mut c_void, process: *mut c_void) -> i32;
}

/// A Windows job holding `child` and everything it starts. Windows kills them all when the handle closes: when it is dropped, or when the app ends in any way.
fn job_for(child: &Child) -> Result<OwnedHandle, String> {
    let fail = || format!("job object: {}", std::io::Error::last_os_error());
    unsafe {
        let raw = CreateJobObjectW(std::ptr::null(), std::ptr::null());
        if raw.is_null() { return Err(fail()); }
        let job = OwnedHandle::from_raw_handle(raw);
        let mut limits = [0u64; 18]; // JOBOBJECT_EXTENDED_LIMIT_INFORMATION (144 bytes on 64-bit), all zero but LimitFlags (byte 16)
        limits[2] = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if SetInformationJobObject(raw, 9, limits.as_ptr(), 144) == 0 || AssignProcessToJobObject(raw, child.as_raw_handle()) == 0 { return Err(fail()); }
        Ok(job)
    }
}

/// PowerShell array body of the roots of every fixed disk ('C:\','D:\'), asked to Windows once per run of the app (every script used to ask again, ~1 s each).
fn drives() -> &'static str {
    static D: OnceLock<String> = OnceLock::new();
    D.get_or_init(|| {
        let mask = unsafe { GetLogicalDrives() };
        (0..26u8).filter(|n| (mask >> n) & 1 == 1).map(|n| (b'A' + n) as char)
            .filter(|c| { let root: Vec<u16> = format!("{c}:\\").encode_utf16().chain([0]).collect(); unsafe { GetDriveTypeW(root.as_ptr()) == 3 } }) // DRIVE_FIXED
            .map(|c| format!("'{c}:\\'")).collect::<Vec<_>>().join(",")
    })
}

/// Seconds a catalog script may run before it is killed: the item's "timeout", else 2 min for quick things, 10 min for slow scans, cleans and lists.
fn timeout_secs(item: &serde_json::Value) -> u64 {
    item["timeout"].as_u64().unwrap_or(if item["slow"] == true || item["kind"] == "clean" || item["kind"] == "list" { 600 } else { 120 })
}

/// Run PowerShell source (fed through stdin, so no quoting problems). After `timeout` seconds the whole process tree is killed and the result is a failure (code -1).
/// `analysed` (hex of the newline-separated paths) becomes $AnalysedHex, `prev` (hex of the JSON saved when the item was applied) becomes $PrevHex:
/// hex has no quote or syntax characters, so neither can change the script.
/// `tied`: the script and its children (ffmpeg...) die with the app, and nothing it started outlives it. Not for other applies: a half-run one could leave
/// services stopped, and some open a window that must stay (Disk Cleanup).
fn powershell(script: &str, analysed: Option<&str>, prev: Option<&str>, timeout: u64, tied: bool) -> Result<PsResult, String> {
    let mut child = Command::new("powershell")
        .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", "-"])
        .creation_flags(NO_WINDOW)
        .env("CM_SRC", CM_SRC) // C# helpers used by the prelude, compiled on demand
        .env("CM_DRYRUN", "") // dry run is for tools/run-item.mjs only
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped())
        .spawn().map_err(|e| e.to_string())?;
    // Before the script is sent, so it cannot start anything outside the job. Closed (everything left is killed) when this function returns.
    let _job = match tied.then(|| job_for(&child)).transpose() { Ok(j) => j, Err(e) => { let _ = child.kill(); return Err(e); } };
    // $Drives = roots of every fixed disk (C:\, D:\...): scripts use it, never a hardcoded C:.
    let hex = analysed.map(|h| format!("$AnalysedHex='{h}'\n")).unwrap_or_default()
        + &prev.map(|h| format!("$PrevHex='{h}'\n")).unwrap_or_default();
    let src = format!("[Console]::OutputEncoding=[Text.Encoding]::UTF8\n$Drives=@({d})\n{hex}{PRELUDE}\n{script}\nexit $LASTEXITCODE\n", d = drives());
    child.stdin.take().ok_or("no stdin")?.write_all(src.as_bytes()).map_err(|e| e.to_string())?;
    let pid = child.id();
    let (done, finished) = std::sync::mpsc::channel::<()>();
    let timed_out = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let flag = timed_out.clone();
    std::thread::spawn(move || {
        if finished.recv_timeout(std::time::Duration::from_secs(timeout)) == Err(std::sync::mpsc::RecvTimeoutError::Timeout) {
            flag.store(true, std::sync::atomic::Ordering::SeqCst);
            let _ = Command::new("taskkill").args(["/PID", &pid.to_string(), "/T", "/F"]).creation_flags(NO_WINDOW).output();
        }
    });
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    let _ = done.send(());
    if timed_out.load(std::sync::atomic::Ordering::SeqCst) {
        return Ok(PsResult { code: -1, stdout: String::new(), stderr: format!("timeout after {timeout} s") });
    }
    Ok(PsResult {
        code: out.status.code().unwrap_or(-1),
        stdout: String::from_utf8_lossy(&out.stdout).trim().to_string(),
        stderr: String::from_utf8_lossy(&out.stderr).trim().to_string(),
    })
}

/// Last detect result per "bin" item: the folders "Appliquer" may send to the Recycle Bin. Never taken from the UI.
fn analysed() -> &'static Mutex<HashMap<String, Vec<String>>> {
    static A: OnceLock<Mutex<HashMap<String, Vec<String>>>> = OnceLock::new();
    A.get_or_init(Default::default)
}

/// Items with "drill" (the disk map): the folder paths of every level of the map the user is looking at, one list per level (the drives, then each folder opened).
/// A drill detect gets row numbers [level, row] and the folder is looked up here, never taken from the UI.
fn drill_stack() -> &'static Mutex<HashMap<String, Vec<Vec<String>>>> {
    static D: OnceLock<Mutex<HashMap<String, Vec<Vec<String>>>>> = OnceLock::new();
    D.get_or_init(Default::default)
}

/// The folder at stack[level][row]: an existing absolute local directory, else an error.
fn drill_path(stack: &[Vec<String>], level: usize, row: usize) -> Result<String, String> {
    let p = stack.get(level).and_then(|l| l.get(row)).ok_or("scan first")?;
    if reveal_ok(p) && std::path::Path::new(p).is_dir() { Ok(p.clone()) } else { Err("not a folder".into()) }
}

/// The "path" of every row of a detect result ("" when a row has none).
fn detected_row_paths(stdout: &str) -> Vec<String> {
    serde_json::from_str::<serde_json::Value>(stdout).ok()
        .and_then(|v| v["rows"].as_array().cloned()).unwrap_or_default()
        .iter().map(|r| r["path"].as_str().unwrap_or("").to_string()).collect()
}

/// "prev" saved by the last apply of each item, waiting for journal_append to write it into the journal.
fn pending_prev() -> &'static Mutex<HashMap<String, serde_json::Value>> {
    static P: OnceLock<Mutex<HashMap<String, serde_json::Value>>> = OnceLock::new();
    P.get_or_init(Default::default)
}

fn journal_file() -> Result<PathBuf, String> {
    Ok(PathBuf::from(std::env::var("APPDATA").map_err(|e| e.to_string())?).join("Cleanamax").join("journal.json"))
}

/// Its presence asks the running "stop" item (compression) to stop: the script then removes only its own temp file.
fn stop_file() -> Result<PathBuf, String> { Ok(journal_file()?.with_file_name("stop")) }

#[tauri::command]
fn stop() -> Result<(), String> {
    let f = stop_file()?;
    fs::create_dir_all(f.parent().unwrap()).and_then(|_| fs::write(&f, "")).map_err(|e| e.to_string())
}

/// The "prev" of the newest journal entry of this item (what it looked like before the last apply), as hex of {"prev": ...} (read by the scripts as $Prev.prev).
/// A newer entry without "prev" (an undo, or a clean) means nothing to restore.
fn last_prev_hex(item_id: &str) -> Option<String> {
    let all: Vec<serde_json::Value> = serde_json::from_str(&fs::read_to_string(journal_file().ok()?).ok()?).ok()?;
    let prev = newest_change(&all, item_id)?.get("prev")?;
    (!prev.is_null()).then(|| serde_json::json!({ "prev": prev }).to_string().bytes().map(|b| format!("{b:02x}")).collect())
}

/// The newest journal entry of this item that records a change (error entries changed nothing we could restore from).
fn newest_change<'a>(all: &'a [serde_json::Value], item_id: &str) -> Option<&'a serde_json::Value> {
    all.iter().rev().find(|e| e["itemId"] == item_id && e["error"].is_null())
}

/// Running total of what clean applies freed: the file content after adding the `bytes` of an apply output, None if it reports none.
fn freed_after(old: Option<&str>, stdout: &str) -> Option<String> {
    let add = serde_json::from_str::<serde_json::Value>(stdout).ok()?["bytes"].as_u64()?;
    let total = old.and_then(|t| serde_json::from_str::<serde_json::Value>(t).ok()).and_then(|v| v["bytes"].as_u64()).unwrap_or(0);
    Some(serde_json::json!({ "bytes": total.saturating_add(add) }).to_string())
}

/// Items whose apply prints {"bytes": N} (what it freed) that goes into the Home counter: cleans, and items flagged "freed".
/// What only moves to the Recycle Bin ("bin") frees nothing yet: it counts when the bin is emptied.
fn frees(item: &serde_json::Value) -> bool { item["bin"] != true && (item["kind"] == "clean" || item["freed"] == true) }

/// A folder a clean may touch: absolute local path (see reveal_ok), below a drive root, still existing.
fn trash_ok(p: &str) -> bool { reveal_ok(p) && std::path::Path::new(p).components().count() > 2 }

/// The "key" of every row of a detect result (items with "pick"). Keys with a newline would break the hand-over, so they are dropped.
fn detected_keys(stdout: &str) -> Vec<String> {
    serde_json::from_str::<serde_json::Value>(stdout).ok()
        .and_then(|v| v["rows"].as_array().cloned()).unwrap_or_default()
        .iter().map(|r| r["key"].as_str().filter(|k| !k.contains('\n')).unwrap_or("").to_string()).collect()
}

/// The keys of the rows the UI picked (row numbers into the last detect). Numbers out of range or empty keys are dropped; a bin item keeps only valid folders/files.
fn pick_keys(keys: &[String], rows: &[usize], bin: bool) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    rows.iter().filter(|n| seen.insert(**n)).filter_map(|n| keys.get(*n)).filter(|k| !k.is_empty() && (!bin || trash_ok(k))).cloned().collect()
}

/// The "paths" of a detect result that pass trash_ok.
fn detected_paths(stdout: &str) -> Vec<String> {
    serde_json::from_str::<serde_json::Value>(stdout).ok()
        .and_then(|v| v["paths"].as_array().cloned()).unwrap_or_default()
        .iter().filter_map(|p| p.as_str()).filter(|p| trash_ok(p)).map(String::from).collect()
}

/// Run one catalog script: action is "detect", "apply" or "undo".
/// Items with "bin": true: detect remembers its paths here; apply works on those paths only, and refuses without a detect.
/// Items with "pick" (lists with a switch or a checkbox per row): detect remembers the row keys; apply/undo get `rows` (row numbers, never text) and work on those keys only.
/// A pick undo without `rows` (the "Annuler" toast) works from the journal's prev.
#[tauri::command]
async fn run_item(item_id: String, action: String, rows: Option<Vec<usize>>) -> Result<PsResult, String> {
    if !["detect", "apply", "undo"].contains(&action.as_str()) { return Err("bad action".into()); }
    let item = find_item(&item_id)?;
    // $ItemId names the item in the deletion log (item_id equals a catalog id here: find_item).
    let script = format!("$ItemId='{item_id}'\n{}", item[action.as_str()].as_str().ok_or("item has no such script")?);
    let timeout = timeout_secs(item);
    let bin = item["bin"] == true;
    let pick = item["pick"].is_string();
    let drill = item["drill"] == true && action == "detect";
    if rows.is_some() && !(pick && action != "detect") && !drill { return Err("bad rows".into()); }
    let hex = if drill {
        match rows.as_deref() { // [level, row]: open that folder; no rows: start again from the drives
            None => None,
            Some(&[l, n]) => Some(drill_path(drill_stack().lock().unwrap().get(&item_id).map(|s| s.as_slice()).unwrap_or(&[]), l, n)?.bytes().map(|b| format!("{b:02x}")).collect::<String>()),
            Some(_) => return Err("bad rows".into()),
        }
    } else if pick && action != "detect" && rows.is_some() {
        let all = analysed().lock().unwrap();
        let keys = pick_keys(all.get(&item_id).ok_or("scan first")?, rows.as_deref().unwrap_or_default(), bin);
        if keys.is_empty() { return Err("nothing picked".into()); }
        Some(keys.join("\n").bytes().map(|b| format!("{b:02x}")).collect::<String>())
    } else if pick && action == "apply" { return Err("pick rows first".into());
    } else if bin && action == "apply" {
        let paths: Vec<String> = analysed().lock().unwrap().get(&item_id).ok_or("scan first")?
            .iter().filter(|p| trash_ok(p)).cloned().collect();
        Some(paths.join("\n").bytes().map(|b| format!("{b:02x}")).collect::<String>())
    } else { None };
    let prev = if action == "undo" { last_prev_hex(&item_id) } else { None };
    if item["stop"] == true && action == "apply" { let _ = fs::remove_file(stop_file()?); } // an old Stop must not end this run
    let tied = action == "detect" || item["stop"] == true;
    let res = tauri::async_runtime::spawn_blocking(move || powershell(&script, hex.as_deref(), prev.as_deref(), timeout, tied)).await.map_err(|e| e.to_string())??;
    // An apply may print {"prev": ...}: what it replaced. It goes to the journal with the next journal_append, never through the UI.
    if action == "apply" && res.code == 0 {
        if let Some(p) = serde_json::from_str::<serde_json::Value>(&res.stdout).ok().and_then(|v| v.get("prev").cloned()) {
            pending_prev().lock().unwrap().insert(item_id.clone(), p);
        }
    }
    if action == "apply" && res.code == 0 && frees(item) {
        if let Ok(file) = journal_file().map(|f| f.with_file_name("freed.json")) {
            if let Some(new) = freed_after(fs::read_to_string(&file).ok().as_deref(), &res.stdout) { let _ = fs::write(file, new); }
        }
    }
    if drill && res.code == 0 {
        let list = detected_row_paths(&res.stdout);
        let mut all = drill_stack().lock().unwrap();
        let st = all.entry(item_id.clone()).or_default();
        match rows.as_deref() { Some(&[l, _]) => { st.truncate(l + 1); st.push(list); } _ => *st = vec![list] }
    }
    if (bin || pick) && action == "detect" && res.code == 0 {
        analysed().lock().unwrap().insert(item_id, if pick { detected_keys(&res.stdout) } else { detected_paths(&res.stdout) });
    }
    Ok(res)
}

#[tauri::command]
fn read_catalog() -> Result<&'static Vec<serde_json::Value>, String> { catalog() }

/// Append {time, itemId, undo, rows, bytes, action[, prev][, error]} to %APPDATA%\Cleanamax\journal.json. `prev` = the state the last apply replaced. `undo` is the action that reverts it
/// ("apply" | "undo"), or null if it cannot be reverted. Undo later goes through run_item, never script text.
/// rows / bytes / action ("apply" | "undo": what was run) are only shown in the Journal screen.
/// error = what a failed run said (shown in the Journal, never run). Such an entry offers no undo and takes no "prev".
#[tauri::command]
fn journal_append(item_id: String, undo: Option<String>, rows: Option<u64>, bytes: Option<u64>, action: Option<String>, error: Option<String>) -> Result<(), String> {
    find_item(&item_id)?;
    if undo.as_deref().is_some_and(|u| u != "apply" && u != "undo") { return Err("bad undo".into()); }
    if action.as_deref().is_some_and(|u| u != "apply" && u != "undo") { return Err("bad action".into()); }
    let file = journal_file()?;
    fs::create_dir_all(file.parent().unwrap()).map_err(|e| e.to_string())?;
    let mut all: Vec<serde_json::Value> = fs::read_to_string(&file).ok()
        .and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default();
    let secs = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
    let mut entry = serde_json::json!({ "time": secs, "itemId": item_id, "undo": undo, "rows": rows, "bytes": bytes, "action": action });
    match error {
        Some(e) => entry["error"] = e.chars().take(2000).collect::<String>().into(),
        None => if let Some(p) = pending_prev().lock().unwrap().remove(&item_id) { entry["prev"] = p; },
    }
    all.push(entry);
    fs::write(&file, serde_json::to_string_pretty(&all).unwrap()).map_err(|e| e.to_string())
}

/// The journal, as written by journal_append (empty list if there is none yet).
#[tauri::command]
fn journal_read() -> Result<Vec<serde_json::Value>, String> {
    Ok(fs::read_to_string(journal_file()?).ok().and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default())
}

/// What a long apply (video compression...) is doing: the {text, pct} its script keeps in %APPDATA%\Cleanamax\progress.json. "" when nothing runs
/// (a file older than 2 minutes is a leftover of a crash).
#[tauri::command]
fn progress() -> String {
    let Ok(file) = journal_file().map(|f| f.with_file_name("progress.json")) else { return String::new() };
    let fresh = fs::metadata(&file).and_then(|m| m.modified()).ok().and_then(|t| t.elapsed().ok()).is_some_and(|e| e.as_secs() < 120);
    if fresh { fs::read_to_string(file).unwrap_or_default().trim_start_matches('\u{feff}').to_string() } else { String::new() }
}

fn link_ok(url: &str) -> bool {
    LINKS.iter().any(|l| url == *l || url.strip_prefix(l).is_some_and(|r| r.starts_with('/')))
        && url.chars().all(|c| c.is_ascii_alphanumeric() || "-._~:/?#=&%".contains(c))
}

#[tauri::command]
fn open_url(url: String) -> Result<(), String> {
    if !link_ok(&url) { return Err("link not allowed".into()); }
    Command::new("rundll32").args(["url.dll,FileProtocolHandler", &url])
        .creation_flags(NO_WINDOW).spawn().map(|_| ()).map_err(|e| e.to_string())
}

/// A path "Ouvrir" may reveal: absolute, local drive letter (no UNC, no device paths), no "..", no quotes, exists.
fn reveal_ok(p: &str) -> bool {
    use std::path::{Component, Path, Prefix};
    let path = Path::new(p);
    let mut parts = path.components();
    matches!(parts.next(), Some(Component::Prefix(x)) if matches!(x.kind(), Prefix::Disk(_)))
        && matches!(parts.next(), Some(Component::RootDir))
        && parts.all(|c| matches!(c, Component::Normal(_)))
        && !p.contains('"') && path.exists()
}

/// Show a file or folder in Explorer (selected). No shell involved.
#[tauri::command]
fn reveal(path: String) -> Result<(), String> {
    if !reveal_ok(&path) { return Err("path not allowed".into()); }
    Command::new("explorer.exe").raw_arg(format!("/select,\"{path}\""))
        .creation_flags(NO_WINDOW).spawn().map(|_| ()).map_err(|e| e.to_string())
}

#[tauri::command]
fn reboot() -> Result<(), String> {
    Command::new("shutdown").args(["/r", "/t", "10"]).creation_flags(NO_WINDOW).spawn().map(|_| ()).map_err(|e| e.to_string())
}

fn main() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![run_item, read_catalog, journal_append, journal_read, progress, stop, open_url, reveal, reboot])
        .run(tauri::generate_context!())
        .expect("error while running Cleanamax");
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn links() {
        assert!(link_ok("https://github.com/NALOlevrai/Cleanamax/releases"));
        assert!(!link_ok("https://github.com/NALOlevrai/Cleanamax-evil"));
        assert!(!link_ok("https://evil.com/https://github.com/NALOlevrai/Cleanamax"));
        assert!(!link_ok("https://github.com/NALOlevrai/Cleanamax/ calc.exe"));
    }
    #[test]
    fn reveal_paths() {
        assert!(reveal_ok(r"C:\Windows"));
        assert!(!reveal_ok(r"\\server\share"));
        assert!(!reveal_ok(r"C:\Windows\..\Windows"));
        assert!(!reveal_ok(r"\\?\C:\Windows"));
        assert!(!reveal_ok("Windows"));
        assert!(!reveal_ok(r"C:\no-such-folder-xyz"));
        assert!(!reveal_ok("C:\\Windows\"x"));
    }
    #[test]
    fn detected_paths_are_filtered() {
        let out = r#"{"paths":["C:\\Windows","C:\\","C:\\Windows\\..\\Windows","relative","C:\\nope-xyz",7],"bytes":1}"#;
        assert_eq!(detected_paths(out), vec![r"C:\Windows".to_string()]);
        assert!(detected_paths("not json").is_empty());
    }
    #[test]
    fn bin_apply_needs_a_scan() {
        let r = tauri::async_runtime::block_on(run_item("dev-package-caches".into(), "apply".into(), None));
        assert_eq!(r.err().as_deref(), Some("scan first"));
    }
    #[test]
    fn pick_apply_needs_rows_and_a_scan() {
        let run = |a: &str, rows: Option<Vec<usize>>| tauri::async_runtime::block_on(run_item("startup-apps".into(), a.into(), rows)).err();
        assert_eq!(run("apply", None).as_deref(), Some("pick rows first"));
        assert_eq!(run("apply", Some(vec![0])).as_deref(), Some("scan first"));
        assert_eq!(run("detect", Some(vec![0])).as_deref(), Some("bad rows"));
        let r = tauri::async_runtime::block_on(run_item("temp-user".into(), "apply".into(), Some(vec![0])));
        assert_eq!(r.err().as_deref(), Some("bad rows"));
    }
    #[test]
    fn picked_rows_are_keys_of_the_last_detect() {
        let keys: Vec<String> = ["a\tb", "", r"C:\Windows", "../x"].map(String::from).to_vec();
        assert_eq!(pick_keys(&keys, &[0, 0, 1, 9], false), vec!["a\tb".to_string()]);
        assert_eq!(pick_keys(&keys, &[0, 2, 3], true), vec![r"C:\Windows".to_string()]);
        let out = r#"{"rows":[{"key":"x\ty"},{"key":"bad\nkey"},{"label":"no key"}]}"#;
        assert_eq!(detected_keys(out), vec!["x\ty".to_string(), String::new(), String::new()]);
        assert!(detected_keys("not json").is_empty());
    }
    #[test]
    fn drill_opens_only_listed_folders() {
        let out = r#"{"rows":[{"path":"C:\\Windows"},{"label":"no path"},{"path":"C:\\nope-xyz"},{"path":"C:\\Windows\\..\\Windows"}]}"#;
        let stack = vec![detected_row_paths(out)];
        assert_eq!(stack[0].len(), 4);
        assert_eq!(drill_path(&stack, 0, 0).unwrap(), r"C:\Windows");
        for (l, n) in [(0, 1), (0, 2), (0, 3), (0, 9), (1, 0)] { assert!(drill_path(&stack, l, n).is_err(), "{l},{n}"); }
        assert!(detected_row_paths("not json").is_empty());
    }
    #[test]
    fn drill_rows_are_checked() {
        let r = |rows: Option<Vec<usize>>| tauri::async_runtime::block_on(run_item("disk-map".into(), "detect".into(), rows)).err();
        assert_eq!(r(Some(vec![0])).as_deref(), Some("bad rows"));
        assert_eq!(r(Some(vec![0, 0])).as_deref(), Some("scan first"));
        let a = tauri::async_runtime::block_on(run_item("disk-map".into(), "apply".into(), Some(vec![0, 0])));
        assert_eq!(a.err().as_deref(), Some("item has no such script"));
    }
    #[test]
    fn toggles_have_apply_and_undo() {
        for m in catalog().unwrap() { for i in m["items"].as_array().unwrap() {
            if i["kind"] == "toggle" { assert_eq!(i["apply"].is_string(), i["undo"].is_string(), "{}", i["id"]); }
        } }
    }
    #[test]
    fn freed_counter_adds_up() {
        assert_eq!(freed_after(None, r#"{"moved":2,"bytes":1500}"#).as_deref(), Some(r#"{"bytes":1500}"#));
        assert_eq!(freed_after(Some(r#"{"bytes":500}"#), r#"{"bytes":1500}"#).as_deref(), Some(r#"{"bytes":2000}"#));
        assert_eq!(freed_after(Some("junk"), r#"{"bytes":7}"#).as_deref(), Some(r#"{"bytes":7}"#));
        assert!(freed_after(Some(r#"{"bytes":5}"#), r#"{"moved":1}"#).is_none() && freed_after(None, "not json").is_none());
    }
    #[test]
    fn freed_counter_items() {
        for id in ["temp-user", "recycle-bin", "windows-old", "old-drivers"] { assert!(frees(find_item(id).unwrap()), "{id}"); }
        for id in ["browser-caches", "video-compress", "duplicates", "uninstall-leftovers", "big-files", "game-mode"] { assert!(!frees(find_item(id).unwrap()), "{id}"); }
    }
    #[test]
    fn internal_and_follow_up_items_exist() {
        for m in catalog().unwrap() { for i in m["items"].as_array().unwrap() {
            if let Some(t) = i["then"].as_str() { assert!(find_item(t).is_ok(), "{}", i["id"]); }
        } }
        assert_eq!(find_item("restore-point").unwrap()["internal"], true);
        assert!(find_item("restore-point").unwrap()["apply"].is_string());
    }
    #[test]
    fn journal_append_rejects_bad_values() {
        assert_eq!(journal_append("nope".into(), None, None, None, None, None).err().as_deref(), Some("unknown item: nope"));
        assert_eq!(journal_append("game-mode".into(), Some("rm".into()), None, None, None, None).err().as_deref(), Some("bad undo"));
        assert_eq!(journal_append("game-mode".into(), None, None, None, Some("x".into()), None).err().as_deref(), Some("bad action"));
    }
    #[test]
    fn error_entries_keep_the_previous_state() {
        let all: Vec<serde_json::Value> = serde_json::from_str(r#"[{"itemId":"a","prev":1},{"itemId":"a","error":"boom"}]"#).unwrap();
        assert_eq!(newest_change(&all, "a").unwrap()["prev"], 1);
        assert!(newest_change(&all, "b").is_none());
    }
    #[test]
    fn compressor_can_be_stopped() { for id in ["video-compress", "audio-flac"] { assert_eq!(find_item(id).unwrap()["stop"], true); } }
    #[test]
    fn drives_are_fixed_disk_roots() {
        let d = drives();
        assert!(d.starts_with('\'') && d.contains(r":\'"), "{d}");
    }
    #[test]
    fn timeouts() {
        assert_eq!(timeout_secs(find_item("game-mode").unwrap()), 120);
        assert_eq!(timeout_secs(find_item("temp-user").unwrap()), 600);
        assert_eq!(timeout_secs(find_item("sfc").unwrap()), 3600);
    }
    #[test]
    fn slow_script_is_killed() {
        let r = powershell("Start-Sleep -Seconds 30", None, None, 2, false).unwrap();
        assert_eq!(r.code, -1);
        assert!(r.stderr.starts_with("timeout"));
        assert_eq!(powershell("'ok'", None, None, 30, false).unwrap().stdout, "ok");
    }
    #[test]
    fn tied_scripts_leave_no_child_behind() {
        let start = "(Start-Process ping -ArgumentList '-n','20','127.0.0.1' -WindowStyle Hidden -PassThru).Id";
        assert_eq!(powershell("Start-Job { 'in a job' } | Wait-Job | Receive-Job", None, None, 60, true).unwrap().stdout, "in a job"); // the DNS test needs it
        for (tied, alive) in [(true, "False"), (false, "True")] {
            let pid: u32 = powershell(start, None, None, 30, tied).unwrap().stdout.parse().unwrap();
            let check = format!("Start-Sleep -Milliseconds 500; [bool](Get-Process -Id {pid} -ErrorAction SilentlyContinue); Stop-Process -Id {pid} -ErrorAction SilentlyContinue");
            assert!(powershell(&check, None, None, 30, false).unwrap().stdout.starts_with(alive), "tied={tied}");
        }
    }
    #[test]
    fn catalog_embedded() { assert!(find_item("game-mode").is_ok() && find_item("nope").is_err()); }
}
