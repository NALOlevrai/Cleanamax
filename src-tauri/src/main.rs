#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]
// Keep Rust tiny: all feature logic lives in catalog/*.json (PowerShell snippets).
// Security: the webview never sends script text. It sends (item id, action) and Rust runs the
// script stored in the catalog embedded in this exe. Nothing from the UI is put in a script.
// TODO(admin): the app runs unelevated for now. Later: add a requireAdministrator
// manifest (or relaunch elevated) for items that need HKLM / services / DISM.

use std::{fs, io::Write, os::windows::process::CommandExt, path::PathBuf, process::{Command, Stdio}, sync::OnceLock};

const NO_WINDOW: u32 = 0x08000000;
/// Links the app may open. Anything else is refused.
const PRELUDE: &str = include_str!("../prelude.ps1");
const CM_SRC: &str = include_str!("../cm.cs");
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

/// Run PowerShell source (fed through stdin, so no quoting problems).
fn powershell(script: &str) -> Result<PsResult, String> {
    let mut child = Command::new("powershell")
        .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", "-"])
        .creation_flags(NO_WINDOW)
        .env("CM_SRC", CM_SRC) // C# helpers used by the prelude, compiled on demand
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped())
        .spawn().map_err(|e| e.to_string())?;
    // $Drives = roots of every fixed disk (C:\, D:\...): scripts use it, never a hardcoded C:.
    let src = format!("[Console]::OutputEncoding=[Text.Encoding]::UTF8\n$Drives=@(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {{ $_.DeviceID + '\' }})\n{PRELUDE}\n{script}\nexit $LASTEXITCODE\n");
    child.stdin.take().ok_or("no stdin")?.write_all(src.as_bytes()).map_err(|e| e.to_string())?;
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    Ok(PsResult {
        code: out.status.code().unwrap_or(-1),
        stdout: String::from_utf8_lossy(&out.stdout).trim().to_string(),
        stderr: String::from_utf8_lossy(&out.stderr).trim().to_string(),
    })
}

/// Run one catalog script: action is "detect", "apply" or "undo".
#[tauri::command]
async fn run_item(item_id: String, action: String) -> Result<PsResult, String> {
    if !["detect", "apply", "undo"].contains(&action.as_str()) { return Err("bad action".into()); }
    let script = find_item(&item_id)?[action.as_str()].as_str().ok_or("item has no such script")?;
    tauri::async_runtime::spawn_blocking(move || powershell(script)).await.map_err(|e| e.to_string())?
}

#[tauri::command]
fn read_catalog() -> Result<&'static Vec<serde_json::Value>, String> { catalog() }

/// Append {time, itemId, undo} to %APPDATA%\Cleanamax\journal.json. `undo` is the action that reverts it
/// ("apply" | "undo"), or null if it cannot be reverted. Undo later goes through run_item, never script text.
#[tauri::command]
fn journal_append(item_id: String, undo: Option<String>) -> Result<(), String> {
    find_item(&item_id)?;
    if undo.as_deref().is_some_and(|u| u != "apply" && u != "undo") { return Err("bad undo".into()); }
    let dir = PathBuf::from(std::env::var("APPDATA").map_err(|e| e.to_string())?).join("Cleanamax");
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let file = dir.join("journal.json");
    let mut all: Vec<serde_json::Value> = fs::read_to_string(&file).ok()
        .and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default();
    let secs = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
    all.push(serde_json::json!({ "time": secs, "itemId": item_id, "undo": undo }));
    fs::write(&file, serde_json::to_string_pretty(&all).unwrap()).map_err(|e| e.to_string())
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
        .invoke_handler(tauri::generate_handler![run_item, read_catalog, journal_append, open_url, reveal, reboot])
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
    fn catalog_embedded() { assert!(find_item("game-mode").is_ok() && find_item("nope").is_err()); }
}
