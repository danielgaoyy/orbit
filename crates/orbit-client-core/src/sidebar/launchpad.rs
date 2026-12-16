//! Project candidates for opening a conversation from Launchpad.

use super::projects::{
    basename_of_project_path, is_bare_home_dir, normalize_project_path, resolve_branch_for_path,
    resolve_git_capability_for_path,
};
use super::{LaunchpadProjectView, SidebarHostInput};
use crate::viewmodel::{ClientProjectView, cwd_paths_equivalent};

pub(super) fn launchpad_projects_for_host(
    host: &SidebarHostInput<'_>,
    host_pinned: &[&ClientProjectView],
    active_cwd: Option<&str>,
) -> Vec<LaunchpadProjectView> {
    let host_id = host.host_id;
    let mut host_lp: Vec<LaunchpadProjectView> = Vec::new();
    let push_lp = |host_lp: &mut Vec<LaunchpadProjectView>,
                   id: String,
                   name: &str,
                   raw_path: &str,
                   branch: Option<String>| {
        let clean = normalize_project_path(raw_path);
        if clean.is_empty() {
            return;
        }
        if host_lp
            .iter()
            .any(|p| cwd_paths_equivalent(&p.path, &clean))
        {
            return;
        }
        let resolved_name = if name.trim().is_empty() {
            basename_of_project_path(&clean)
        } else {
            name.trim().to_string()
        };
        let resolved_branch = branch.filter(|b| !b.trim().is_empty()).or_else(|| {
            resolve_branch_for_path(
                host.workspaces,
                host.discovered_projects,
                active_cwd,
                host.active_git_branch.as_deref(),
                &clean,
            )
        });
        let (is_git_repo, nested_git_repos) = resolve_git_capability_for_path(
            host.git_repos_by_cwd,
            host.discovered_projects,
            host.workspaces,
            &clean,
        );
        host_lp.push(LaunchpadProjectView {
            id,
            host_id: host_id.to_string(),
            name: resolved_name,
            path: clean,
            branch: resolved_branch,
            is_git_repo,
            nested_git_repos,
        });
    };

    let project_name_for_path = |clean_path: &str| -> String {
        if let Some(dp) = host
            .discovered_projects
            .iter()
            .find(|p| cwd_paths_equivalent(&p.path, clean_path))
            && !dp.name.trim().is_empty()
        {
            return dp.name.trim().to_string();
        }
        basename_of_project_path(clean_path)
    };

    // 4a. Pinned projects always come first with their explicit user-facing project name.
    for proj in host_pinned {
        if let Some(primary) = proj.directories.first() {
            push_lp(
                &mut host_lp,
                proj.project_id.clone(),
                &proj.name,
                primary,
                None,
            );
        }
    }

    // 4b. Active workspace project roots (derived strictly from directory path, NEVER `ws.title`).
    //     Skip archived, background, bare-home, and raw worktree paths.
    for ws in host.workspaces {
        if ws.archived_at.is_some() || ws.background {
            continue;
        }
        let raw_root = ws
            .project_root
            .as_deref()
            .or(ws.source_cwd.as_deref())
            .unwrap_or(&ws.cwd);
        let clean_root = normalize_project_path(raw_root);
        if (ws.is_worktree && ws.project_root.is_none() && ws.source_cwd.is_none())
            || is_bare_home_dir(&clean_root)
            || clean_root.contains("/worktrees/")
        {
            continue;
        }
        let proj_name = project_name_for_path(&clean_root);
        let branch = if cwd_paths_equivalent(&ws.cwd, &clean_root) && !ws.is_worktree {
            ws.git_branch.clone()
        } else {
            None
        };
        push_lp(
            &mut host_lp,
            format!("{host_id}::{clean_root}"),
            &proj_name,
            &clean_root,
            branch,
        );
    }

    // 4c. Discovered directories on this host (excluding bare home & worktrees).
    for dp in host.discovered_projects {
        let clean_dp = normalize_project_path(&dp.path);
        if !is_bare_home_dir(&clean_dp) && !clean_dp.contains("/worktrees/") {
            push_lp(
                &mut host_lp,
                format!("{host_id}::{clean_dp}"),
                &dp.name,
                &clean_dp,
                dp.git_branch.clone(),
            );
        }
    }

    // 4d. Currently selected active directory if not already represented.
    if let Some(a_cwd) = active_cwd
        && !a_cwd.trim().is_empty()
    {
        let clean_active = normalize_project_path(a_cwd);
        if !is_bare_home_dir(&clean_active) && !clean_active.contains("/worktrees/") {
            let proj_name = project_name_for_path(&clean_active);
            push_lp(
                &mut host_lp,
                format!("{host_id}::{clean_active}"),
                &proj_name,
                &clean_active,
                host.active_git_branch.clone(),
            );
        }
    }

    if host_lp.is_empty()
        && let Some(first_dp) = host.discovered_projects.first()
    {
        let clean_dp = normalize_project_path(&first_dp.path);
        push_lp(
            &mut host_lp,
            format!("{host_id}::{clean_dp}"),
            &first_dp.name,
            &clean_dp,
            first_dp.git_branch.clone(),
        );
    }
    host_lp
}
