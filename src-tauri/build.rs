// 1) Embed every catalog/*.json in the exe so it runs standalone: writes a list of include_str! entries.
// 2) Declare our commands so capabilities/default.json can allow exactly these and nothing else.
fn main() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../catalog");
    println!("cargo:rerun-if-changed={}", dir.display());
    let mut files: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|x| x == "json")).collect();
    files.sort();
    let list: String = files.iter()
        .map(|p| format!("include_str!({:?}),\n", std::fs::canonicalize(p).unwrap().to_string_lossy().trim_start_matches(r"\?\")))
        .collect();
    let out = std::path::PathBuf::from(std::env::var("OUT_DIR").unwrap()).join("catalog_files.rs");
    std::fs::write(out, format!("[{list}]")).unwrap();
    // Release exe always runs elevated (HKLM, services, powercfg). Debug stays a normal user so `npm run dev` and tests start without UAC.
    let mut windows = tauri_build::WindowsAttributes::new();
    if std::env::var("PROFILE").is_ok_and(|p| p == "release") {
        windows = windows.app_manifest(include_str!("admin-manifest.xml"));
    }
    println!("cargo:rerun-if-changed=admin-manifest.xml");
    tauri_build::try_build(tauri_build::Attributes::new().windows_attributes(windows).app_manifest(
        tauri_build::AppManifest::new().commands(&["run_item", "read_catalog", "journal_append", "journal_read", "progress", "stop", "open_url", "reveal", "reboot"]),
    )).unwrap()
}
