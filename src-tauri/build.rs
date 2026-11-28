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
    tauri_build::try_build(tauri_build::Attributes::new().app_manifest(
        tauri_build::AppManifest::new().commands(&["run_item", "read_catalog", "journal_append", "open_url", "reveal", "reboot"]),
    )).unwrap()
}
