//! Project paths, workspace ownership, and Git metadata for the fleet sidebar.

use std::collections::HashMap;

use orbit_protocol::{DiscoveredProject, GitStatusSnapshot, NestedGitRepo, WorkspaceSummary};

use super::SidebarProjectGroupView;
use crate::contract::GitReposInspectionView;
use crate::viewmodel::cwd_paths_equivalent;

pub(crate) fn is_windows_drive_root(norm: &str) -> bool {
    norm.len() == 3 && norm.as_bytes()[0].is_ascii_alphabetic() && &norm[1..] == ":/"
}

pub(crate) fn is_windows_style_path(raw: &str) -> bool {
    let s = raw.trim();
    if s.starts_with("\\\\")
        || s.starts_with("\\??\\")
        || s.starts_with("//?/")
        || s.starts_with("~\\")
    {
        return true;
    }
    let bytes = s.as_bytes();
    bytes.len() >= 2
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes.len() == 2 || bytes[2] == b'\\' || bytes[2] == b'/')
}

pub fn normalize_project_path(raw: &str) -> String {
    if raw.trim().is_empty() || raw == "~" {
        return "~".to_string();
    }
    let norm = crate::viewmodel::normalize_cwd_trim(raw);
    if norm.is_empty() {
        "/".to_string()
    } else {
        norm
    }
}

pub fn basename_of_project_path(raw: &str) -> String {
    let clean = normalize_project_path(raw);
    basename_of_normalized_project_path(&clean).to_string()
}

pub fn is_bare_home_dir(raw: &str) -> bool {
    let norm = normalize_project_path(raw);
    if norm == "~" || norm == "/" || norm == "//" || norm == "/root" || is_windows_drive_root(&norm)
    {
        return true;
    }
    if let Some(rest) = norm.strip_prefix("/Users/") {
        return !rest.is_empty() && !rest.contains('/');
    }
    if let Some(rest) = norm.strip_prefix("/home/") {
        return !rest.is_empty() && !rest.contains('/');
    }
    if norm.len() > 9
        && norm.as_bytes()[0].is_ascii_alphabetic()
        && norm[1..].starts_with(":/")
        && norm.is_char_boundary(9)
        && norm[3..9].eq_ignore_ascii_case("Users/")
    {
        let rest = &norm[9..];
        return !rest.is_empty() && !rest.contains('/');
    }
    false
}

pub fn matches_project_directory(directories: &[String], cwd: &str) -> bool {
    let clean_cwd = normalize_project_path(cwd);
    let has_worktrees = clean_cwd.contains("/worktrees/");
    for dir in directories {
        let clean_dir = normalize_project_path(dir);
        if clean_dir == clean_cwd || cwd_paths_equivalent(&clean_dir, &clean_cwd) {
            return true;
        }
        if has_worktrees {
            let repo_base = basename_of_normalized_project_path(&clean_dir);
            if !repo_base.is_empty()
                && repo_base != "~"
                && clean_cwd.match_indices("/worktrees/").any(|(idx, _)| {
                    clean_cwd[idx + "/worktrees/".len()..]
                        .strip_prefix(repo_base)
                        .is_some_and(|rest| rest.starts_with('-'))
                })
            {
                return true;
            }
        }
    }
    false
}

fn basename_of_normalized_project_path(clean: &str) -> &str {
    if clean == "~" || clean == "/" || clean == "//" || is_windows_drive_root(clean) {
        return clean;
    }
    clean
        .rsplit('/')
        .next()
        .filter(|s| !s.is_empty())
        .unwrap_or(clean)
}

pub(super) fn path_is_inside_directory(dir: &str, candidate: &str) -> bool {
    let clean_dir = normalize_project_path(dir);
    let clean_cand = normalize_project_path(candidate);
    if clean_dir == "~" || clean_dir == "/" || is_bare_home_dir(&clean_dir) {
        return false;
    }
    clean_cand == clean_dir
        || cwd_paths_equivalent(&clean_dir, &clean_cand)
        || clean_cand
            .strip_prefix(clean_dir.as_str())
            .is_some_and(|rest| rest.starts_with('/'))
}

pub(super) fn workspace_project_root(ws: &WorkspaceSummary) -> &str {
    ws.project_root
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| ws.source_cwd.as_deref().filter(|s| !s.trim().is_empty()))
        .unwrap_or(&ws.cwd)
}

/// Authoritative single-owner workspace-to-project-group matcher shared across `build_fleet_sidebar`
/// (curated active workspaces AND archived/named workspaces for project menus):
/// 1. Resolves single authoritative root (`project_root ?? source_cwd ?? cwd`).
/// 2. Matches `matches_project_directory` (exact / equivalent / legacy `/worktrees/<repo>-`) on
///    `clean_root` first, then falls back to `matches_project_directory` on `ws.cwd`.
/// 3. Finally falls back to longest enclosing directory prefix (`path_is_inside_directory`) on `clean_root`.
/// 4. On any tie (shared directory alias or equal-length prefix), deterministically selects the
///    group with the lexicographically smallest `(normalize_project_path(primary_cwd), id)` key so
///    ownership is 100% independent of insertion or UI display sort order (`R4-Nit`).
pub fn resolve_workspace_project_group_index(
    groups: &[SidebarProjectGroupView],
    ws: &WorkspaceSummary,
) -> Option<usize> {
    let clean_root = normalize_project_path(workspace_project_root(ws));
    let clean_ws_cwd = normalize_project_path(&ws.cwd);

    let canonical_key = |idx: usize| -> (String, &str) {
        let g = &groups[idx];
        (normalize_project_path(&g.primary_cwd), g.id.as_str())
    };

    groups
        .iter()
        .enumerate()
        .filter(|(_, g)| matches_project_directory(&g.directories, &clean_root))
        .min_by(|(ia, _), (ib, _)| canonical_key(*ia).cmp(&canonical_key(*ib)))
        .map(|(idx, _)| idx)
        .or_else(|| {
            groups
                .iter()
                .enumerate()
                .filter(|(_, g)| matches_project_directory(&g.directories, &clean_ws_cwd))
                .min_by(|(ia, _), (ib, _)| canonical_key(*ia).cmp(&canonical_key(*ib)))
                .map(|(idx, _)| idx)
        })
        .or_else(|| {
            groups
                .iter()
                .enumerate()
                .filter_map(|(idx, g)| {
                    g.directories
                        .iter()
                        .filter(|d| path_is_inside_directory(d, &clean_root))
                        .map(|d| (idx, normalize_project_path(d).len()))
                        .max_by_key(|(_, len)| *len)
                })
                .min_by(|(ia, len_a), (ib, len_b)| {
                    len_b
                        .cmp(len_a)
                        .then_with(|| canonical_key(*ia).cmp(&canonical_key(*ib)))
                })
                .map(|(idx, _)| idx)
        })
}

pub(super) fn resolve_git_capability_for_path(
    git_repos_by_cwd: &HashMap<String, GitReposInspectionView>,
    discovered_projects: &[DiscoveredProject],
    workspaces: &[WorkspaceSummary],
    raw_path: &str,
) -> (bool, Vec<NestedGitRepo>) {
    let clean = normalize_project_path(raw_path);
    if let Some(insp) = git_repos_by_cwd.get(&clean).or_else(|| {
        git_repos_by_cwd
            .iter()
            .find(|(k, _)| cwd_paths_equivalent(k, &clean))
            .map(|(_, v)| v)
    }) {
        return (insp.is_git_repo, insp.nested_git_repos.clone());
    }
    if let Some(dp) = discovered_projects
        .iter()
        .find(|p| cwd_paths_equivalent(&p.path, &clean))
    {
        return (dp.is_git_repo, dp.nested_git_repos.clone());
    }
    if workspaces
        .iter()
        .any(|w| !w.is_worktree && cwd_paths_equivalent(&w.cwd, &clean) && w.git_branch.is_some())
    {
        return (true, Vec::new());
    }
    (false, Vec::new())
}

pub(super) fn resolve_worktree_base_path(raw_path: &str, known_repo_bases: &[String]) -> String {
    let clean = normalize_project_path(raw_path);
    if clean == "~" || clean == "/" || clean == "//" || is_windows_drive_root(&clean) {
        return clean;
    }
    if let Some(exact_parent) = known_repo_bases.iter().find(|base| {
        let norm_base = normalize_project_path(base);
        clean == norm_base
            || clean
                .strip_prefix(norm_base.as_str())
                .is_some_and(|rest| rest.starts_with('/'))
    }) {
        return normalize_project_path(exact_parent);
    }
    if let Some(idx) = clean.find("/worktrees/") {
        let after = &clean[idx + "/worktrees/".len()..];
        let seg = after.split('/').next().unwrap_or("");
        if !seg.is_empty()
            && let Some(matched) = known_repo_bases.iter().find(|base| {
                let repo_name = basename_of_project_path(base);
                seg == repo_name
                    || seg
                        .strip_prefix(repo_name.as_str())
                        .is_some_and(|rest| rest.starts_with('-'))
            })
        {
            return normalize_project_path(matched);
        }
    }
    clean
}

pub fn resolve_branch_for_path(
    workspaces: &[WorkspaceSummary],
    discovered_projects: &[DiscoveredProject],
    active_cwd: Option<&str>,
    active_git_branch: Option<&str>,
    raw_path: &str,
) -> Option<String> {
    if let (Some(a_cwd), Some(branch)) = (active_cwd, active_git_branch)
        && !branch.trim().is_empty()
        && cwd_paths_equivalent(raw_path, a_cwd)
    {
        return Some(branch.trim().to_string());
    }
    if let Some(ws) = workspaces
        .iter()
        .find(|w| !w.is_worktree && cwd_paths_equivalent(&w.cwd, raw_path))
        && let Some(ref b) = ws.git_branch
        && !b.trim().is_empty()
    {
        return Some(b.trim().to_string());
    }
    if let Some(ws) = workspaces
        .iter()
        .find(|w| cwd_paths_equivalent(&w.cwd, raw_path))
        && let Some(ref b) = ws.git_branch
        && !b.trim().is_empty()
    {
        return Some(b.trim().to_string());
    }
    if let Some(dp) = discovered_projects
        .iter()
        .find(|p| cwd_paths_equivalent(&p.path, raw_path))
        && let Some(ref b) = dp.git_branch
        && !b.trim().is_empty()
    {
        return Some(b.trim().to_string());
    }
    None
}

pub fn active_git_branch_from_state(
    git_status: Option<&GitStatusSnapshot>,
    workspaces: &[WorkspaceSummary],
    discovered_projects: &[DiscoveredProject],
    cwd: &str,
) -> Option<String> {
    if let Some(st) = git_status
        && let Some(ref b) = st.branch
        && !b.trim().is_empty()
    {
        return Some(b.trim().to_string());
    }
    resolve_branch_for_path(workspaces, discovered_projects, None, None, cwd)
}
