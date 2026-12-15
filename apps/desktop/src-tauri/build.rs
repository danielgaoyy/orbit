fn main() {
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    if target_os == "windows" {
        // `tauri-build` 2.7 embeds the Common Controls v6 application manifest via
        // `embed_resource::compile` (`cargo:rustc-link-arg-bins`), which omits `--lib` unit-test
        // executables on Windows and causes `STATUS_ENTRYPOINT_NOT_FOUND` (0xc0000139) at startup
        // when `comctl32.dll` v5 loads instead of v6. Keep icons & version metadata in `tauri-build`
        // (without a duplicate manifest) and compile the exact Common Controls v6 manifest once via
        // `compile_for_everything` so both `orbit-desktop.exe` and unit-test binaries receive it.
        let attrs = tauri_build::Attributes::new()
            .windows_attributes(tauri_build::WindowsAttributes::new_without_app_manifest());
        if let Err(error) = tauri_build::try_build(attrs) {
            eprintln!("{error:#}");
            std::process::exit(1);
        }
        if let Err(error) = embed_windows_common_controls_manifest_for_all_targets() {
            eprintln!("failed to embed Windows Common Controls v6 manifest: {error}");
            std::process::exit(1);
        }
    } else {
        tauri_build::build();
    }
}

fn embed_windows_common_controls_manifest_for_all_targets() -> Result<(), String> {
    let out_dir = std::env::var_os("OUT_DIR")
        .map(std::path::PathBuf::from)
        .ok_or_else(|| "OUT_DIR is not set".to_string())?;
    let manifest_rc = out_dir.join("orbit_manifest.rc");
    // Mirrors `tauri-build`'s default `windows-app-manifest.xml` (RT_MANIFEST id 1, type 24)
    // using RC double-quote escaping (`""`) so both MSVC `rc.exe` and `llvm-rc`/`windres` accept it.
    let rc_content = concat!(
        "#pragma code_page(65001)\n",
        "1 24\n",
        "{\n",
        "\" <assembly xmlns=\"\"urn:schemas-microsoft-com:asm.v1\"\" manifestVersion=\"\"1.0\"\"> \"\n",
        "\" <dependency> \"\n",
        "\" <dependentAssembly> \"\n",
        "\" <assemblyIdentity \"\n",
        "\" type=\"\"win32\"\" \"\n",
        "\" name=\"\"Microsoft.Windows.Common-Controls\"\" \"\n",
        "\" version=\"\"6.0.0.0\"\" \"\n",
        "\" processorArchitecture=\"\"*\"\" \"\n",
        "\" publicKeyToken=\"\"6595b64144ccf1df\"\" \"\n",
        "\" language=\"\"*\"\" \"\n",
        "\" /> \"\n",
        "\" </dependentAssembly> \"\n",
        "\" </dependency> \"\n",
        "\" </assembly> \"\n",
        "}\n",
    );
    std::fs::write(&manifest_rc, rc_content)
        .map_err(|err| format!("failed to write {}: {err}", manifest_rc.display()))?;
    embed_resource::compile_for_everything(&manifest_rc, embed_resource::NONE)
        .manifest_required()
        .map_err(|err| err.to_string())
}
