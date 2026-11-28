#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]
// Keep Rust tiny: all feature logic lives in catalog/*.json (PowerShell snippets).
// TODO(admin): the app runs unelevated for now. Later: add a requireAdministrator
// manifest (or relaunch elevated) for items that need HKLM / services / DISM.

use std::{fs, io::Write, os::windows::process::CommandExt, path::PathBuf, process::{Command, Stdio}};
use tauri::Manager;

const NO_WINDOW: u32 = 0x08000000;

#[derive(serde::Serialize)]
struct PsResult { code: i32, stdout: String, stderr: String }

/// Run a PowerShell snippet (fed through stdin, so no quoting problems).
#[tauri::command]
async fn run_ps(script: String) -> Result<PsResult, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let mut child = Command::new("powershell")
            .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", "-"])
            .creation_flags(NO_WINDOW)
            .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped())
            .spawn().map_err(|e| e.to_string())?;
        // $Drives = roots of every fixed disk (C:\, D:\...): scripts use it, never a hardcoded C:.
        let src = format!("[Console]::OutputEncoding=[Text.Encoding]::UTF8\n$Drives=@(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {{ $_.DeviceID + '\\' }})\n{script}\nexit $LASTEXITCODE\n");
        child.stdin.take().ok_or("no stdin")?.write_all(src.as_bytes()).map_err(|e| e.to_string())?;
        let out = child.wait_with_output().map_err(|e| e.to_string())?;
        Ok(PsResult {
            code: out.status.code().unwrap_or(-1),
            stdout: String::from_utf8_lossy(&out.stdout).trim().to_string(),
            stderr: String::from_utf8_lossy(&out.stderr).trim().to_string(),
        })
    }).await.map_err(|e| e.to_string())?
}

/// Every catalog/*.json file, parsed. Release: bundled resource dir. Dev: ../catalog.
#[tauri::command]
fn read_catalog(app: tauri::AppHandle) -> Result<Vec<serde_json::Value>, String> {
    let bundled = app.path().resource_dir().map_err(|e| e.to_string())?.join("catalog");
    let dir = if bundled.is_dir() { bundled } else { PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../catalog") };
    let mut out = vec![];
    for e in fs::read_dir(&dir).map_err(|e| format!("{}: {e}", dir.display()))? {
        let p = e.map_err(|e| e.to_string())?.path();
        if p.extension().is_some_and(|x| x == "json") {
            let text = fs::read_to_string(&p).map_err(|e| format!("{}: {e}", p.display()))?;
            out.push(serde_json::from_str(&text).map_err(|e| format!("{}: {e}", p.display()))?);
        }
    }
    Ok(out)
}

/// Append entries ({time,itemId,undo}) to %APPDATA%\Cleanamax\journal.json.
#[tauri::command]
fn journal_append(entries: Vec<serde_json::Value>) -> Result<(), String> {
    let dir = PathBuf::from(std::env::var("APPDATA").map_err(|e| e.to_string())?).join("Cleanamax");
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let file = dir.join("journal.json");
    let mut all: Vec<serde_json::Value> = fs::read_to_string(&file).ok()
        .and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default();
    all.extend(entries);
    fs::write(&file, serde_json::to_string_pretty(&all).unwrap()).map_err(|e| e.to_string())
}

#[tauri::command]
fn open_url(url: String) -> Result<(), String> {
    if !url.starts_with("https://") { return Err("only https:// links".into()); }
    Command::new("rundll32").args(["url.dll,FileProtocolHandler", &url])
        .creation_flags(NO_WINDOW).spawn().map(|_| ()).map_err(|e| e.to_string())
}

fn main() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![run_ps, read_catalog, journal_append, open_url])
        .run(tauri::generate_context!())
        .expect("error while running Cleanamax");
}
