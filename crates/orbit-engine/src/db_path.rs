//! Authoritative platform-aware client SQLite database path resolution for Orbit Native v3.
//!
//! Coordinates CLI (`orbit sync`) and Native macOS (`OrbitApp`) so:
//! 1. Active Keychain-keyed macOS GUI database (`macos-client.sqlite`) is discovered automatically
//!    when present.
//! 2. Pre-GUI CLI sync operations (and Linux CLI-only hosts) use `client-state.sqlite` (or
//!    existing legacy `desktop-client.sqlite`) without pre-creating an unkeyed file at
//!    `macos-client.sqlite` that would block first-launch `backup_seed_from` encryption seeding.

use std::path::{Path, PathBuf};

pub const MACOS_CLIENT_DB_FILENAME: &str = "macos-client.sqlite";
pub const CLI_CLIENT_DB_FILENAME: &str = "client-state.sqlite";
pub const LEGACY_TAURI_DB_FILENAME: &str = "desktop-client.sqlite";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClientDbPlatform {
    MacOs,
    LinuxCli,
}

impl ClientDbPlatform {
    pub const fn current() -> Self {
        if cfg!(target_os = "macos") {
            Self::MacOs
        } else {
            Self::LinuxCli
        }
    }
}

fn is_nonempty_file(path: &Path) -> bool {
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.len() > 0)
}

/// Resolve the active client SQLite database path inside `orbit_home` for CLI & shared tools.
pub fn resolve_client_db_path(orbit_home: &Path) -> PathBuf {
    resolve_client_db_path_for_platform(orbit_home, ClientDbPlatform::current())
}

pub fn resolve_client_db_path_for_platform(
    orbit_home: &Path,
    platform: ClientDbPlatform,
) -> PathBuf {
    match platform {
        ClientDbPlatform::MacOs => {
            let mac_db = orbit_home.join(MACOS_CLIENT_DB_FILENAME);
            if is_nonempty_file(&mac_db) {
                return mac_db;
            }
        }
        ClientDbPlatform::LinuxCli => {}
    }

    let cli_db = orbit_home.join(CLI_CLIENT_DB_FILENAME);
    if is_nonempty_file(&cli_db) {
        return cli_db;
    }
    let legacy_db = orbit_home.join(LEGACY_TAURI_DB_FILENAME);
    if is_nonempty_file(&legacy_db) {
        return legacy_db;
    }
    cli_db
}

/// Canonical keyed database target for native desktop GUI applications (`OrbitApp` on macOS).
pub fn resolve_native_gui_db_path(orbit_home: &Path, platform: ClientDbPlatform) -> PathBuf {
    match platform {
        ClientDbPlatform::MacOs => orbit_home.join(MACOS_CLIENT_DB_FILENAME),
        ClientDbPlatform::LinuxCli => orbit_home.join(CLI_CLIENT_DB_FILENAME),
    }
}

/// Locate an existing unkeyed source database (`client-state.sqlite` or legacy
/// `desktop-client.sqlite`) suitable for first-launch SQLite Online Backup seeding into
/// `macos-client.sqlite` (preferring `client-state.sqlite` when CLI `orbit sync` ran prior to
/// first GUI launch).
pub fn resolve_legacy_seed_db_path(orbit_home: &Path) -> Option<PathBuf> {
    for candidate in [CLI_CLIENT_DB_FILENAME, LEGACY_TAURI_DB_FILENAME] {
        let p = orbit_home.join(candidate);
        if is_nonempty_file(&p) {
            return Some(p);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn client_db_path_prefers_active_native_gui_db_and_preserves_first_launch_seed_safety() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let home = tmp.path();

        assert_eq!(
            resolve_client_db_path_for_platform(home, ClientDbPlatform::MacOs),
            home.join(CLI_CLIENT_DB_FILENAME)
        );
        assert_eq!(resolve_legacy_seed_db_path(home), None);

        std::fs::write(home.join(LEGACY_TAURI_DB_FILENAME), b"sqlite3-legacy")
            .expect("write legacy");
        assert_eq!(
            resolve_client_db_path_for_platform(home, ClientDbPlatform::MacOs),
            home.join(LEGACY_TAURI_DB_FILENAME)
        );
        assert_eq!(
            resolve_legacy_seed_db_path(home),
            Some(home.join(LEGACY_TAURI_DB_FILENAME))
        );

        std::fs::write(home.join(MACOS_CLIENT_DB_FILENAME), b"sqlite3-keychain")
            .expect("write mac");
        assert_eq!(
            resolve_client_db_path_for_platform(home, ClientDbPlatform::MacOs),
            home.join(MACOS_CLIENT_DB_FILENAME)
        );
        assert_eq!(
            resolve_client_db_path_for_platform(home, ClientDbPlatform::LinuxCli),
            home.join(LEGACY_TAURI_DB_FILENAME)
        );
    }
}
