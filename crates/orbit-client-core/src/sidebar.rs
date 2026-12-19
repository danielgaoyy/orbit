//! Unified Fleet Sidebar project tree, Launchpad workspace candidates, Attention & Pinned lists
//! shared across Desktop, iOS, Android, and HarmonyOS.

use std::collections::{BTreeMap, HashMap, HashSet};

use orbit_protocol::{
    AttentionState, DiscoveredProject, NestedGitRepo, SidebarFilterMode, SidebarSortMode,
    WorkspaceSummary,
};
use serde::{Deserialize, Serialize};

use crate::contract::GitReposInspectionView;
use crate::viewmodel::{AgentCardView, ClientProjectView};

mod launchpad;
mod ordering;
mod projects;

mod search;

use launchpad::launchpad_projects_for_host;
use ordering::{apply_manual_thread_order, parse_rfc3339_ms, sort_sidebar_conversations};
pub use ordering::{compare_agent_cards_by_recent_human_prompt, effective_human_prompt_sort_ms};

pub(crate) use projects::is_windows_style_path;
pub use projects::{
    active_git_branch_from_state, basename_of_project_path, is_bare_home_dir,
    matches_project_directory, normalize_project_path, resolve_branch_for_path,
    resolve_workspace_project_group_index,
};
use projects::{
    path_is_inside_directory, resolve_git_capability_for_path, resolve_worktree_base_path,
    workspace_project_root,
};

pub use search::ParsedSidebarQuery;
use search::{
    SidebarAgentSearchTarget, matches_agent_query_full, matches_conversation_filter,
    matches_project_query,
};

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SidebarProjectSort {
    #[default]
    Recent,
    Alphabetical,
    Manual,
}

impl From<SidebarSortMode> for SidebarProjectSort {
    fn from(v: SidebarSortMode) -> Self {
        match v {
            SidebarSortMode::Recent => Self::Recent,
            SidebarSortMode::Alphabetical => Self::Alphabetical,
            SidebarSortMode::Manual => Self::Manual,
        }
    }
}

impl From<SidebarProjectSort> for SidebarSortMode {
    fn from(v: SidebarProjectSort) -> Self {
        match v {
            SidebarProjectSort::Recent => Self::Recent,
            SidebarProjectSort::Alphabetical => Self::Alphabetical,
            SidebarProjectSort::Manual => Self::Manual,
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SidebarThreadFilter {
    #[default]
    All,
    ActiveUnread,
}

impl From<SidebarFilterMode> for SidebarThreadFilter {
    fn from(v: SidebarFilterMode) -> Self {
        match v {
            SidebarFilterMode::All => Self::All,
            SidebarFilterMode::ActiveUnread => Self::ActiveUnread,
        }
    }
}

impl From<SidebarThreadFilter> for SidebarFilterMode {
    fn from(v: SidebarThreadFilter) -> Self {
        match v {
            SidebarThreadFilter::All => Self::All,
            SidebarThreadFilter::ActiveUnread => Self::ActiveUnread,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SidebarConversationView {
    pub host_id: String,
    pub agent: AgentCardView,
    pub is_worktree: bool,
    pub is_pinned: bool,
    pub is_unread: bool,
    pub seen_seq: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SidebarWorkspaceGroupView {
    pub workspace_id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mission_goal: Option<String>,
    pub cwd: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_branch: Option<String>,
    pub is_worktree: bool,
    #[serde(default)]
    pub board_revision: u64,
    #[serde(default)]
    pub has_conflict: bool,
    pub peer_count: u32,
    pub running_count: u32,
    #[serde(default)]
    pub awaiting_count: u32,
    pub unread_count: u32,
    pub is_multi_agent: bool,
    #[serde(default)]
    pub is_curated: bool,
    /// Canonical scope key (`ws:{host_id}::{workspace_id}`) used for manual thread ordering.
    #[serde(default)]
    pub scope_key: String,
    /// Effective collapsed state (automatically forced `false` while search/filter is active).
    #[serde(default)]
    pub is_collapsed: bool,
    pub conversations: Vec<SidebarConversationView>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SidebarProjectGroupView {
    pub id: String,
    pub host_id: String,
    pub name: String,
    pub primary_cwd: String,
    pub directories: Vec<String>,
    pub git_branch: Option<String>,
    #[serde(default)]
    pub is_git_repo: bool,
    #[serde(default)]
    pub nested_git_repos: Vec<NestedGitRepo>,
    pub pinned_project_id: Option<String>,
    pub is_home_workspace: bool,
    pub sort_weight_ms: i64,
    #[serde(default)]
    pub sort_order_key: String,
    /// Canonical scope key (`proj:{host_id}::{norm_primary_cwd}`) used for manual thread ordering.
    #[serde(default)]
    pub scope_key: String,
    /// Effective collapsed state (automatically forced `false` while search/filter is active).
    #[serde(default)]
    pub is_collapsed: bool,
    pub conversations: Vec<SidebarConversationView>,
    #[serde(default)]
    pub workspaces: Vec<SidebarWorkspaceGroupView>,
    /// Authoritative workspace IDs (both active and archived, non-background) belonging to this
    /// project group, computed by `resolve_workspace_project_group_index` for project menus.
    #[serde(default)]
    pub workspace_ids: Vec<String>,
    #[serde(default)]
    pub unclassified_conversations: Vec<SidebarConversationView>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LaunchpadProjectView {
    pub id: String,
    pub host_id: String,
    pub name: String,
    pub path: String,
    pub branch: Option<String>,
    #[serde(default)]
    pub is_git_repo: bool,
    #[serde(default)]
    pub nested_git_repos: Vec<NestedGitRepo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FleetSidebarView {
    pub revision: u64,
    #[serde(default)]
    pub sort: SidebarProjectSort,
    #[serde(default)]
    pub filter: SidebarThreadFilter,
    pub projects: Vec<SidebarProjectGroupView>,
    pub launchpad_projects: Vec<LaunchpadProjectView>,
    pub needs_attention: Vec<SidebarConversationView>,
    pub pinned_conversations: Vec<SidebarConversationView>,
}

/// Optional synced UI state applied centrally by `build_fleet_sidebar_with_ui_prefs`.
#[derive(Debug, Clone, Copy, Default)]
pub struct SidebarUiStateOverlay<'a> {
    pub hidden_project_keys: Option<&'a HashSet<String>>,
    pub collapsed_project_ids: Option<&'a HashSet<String>>,
    pub collapsed_workspace_ids: Option<&'a HashSet<String>>,
    pub thread_manual_order: Option<&'a BTreeMap<String, Vec<String>>>,
}

pub struct SidebarHostInput<'a> {
    pub host_id: &'a str,
    pub host_name: &'a str,
    pub workspaces: &'a [WorkspaceSummary],
    pub discovered_projects: &'a [DiscoveredProject],
    pub agents: Vec<(AgentCardView, i64)>,
    pub active_git_branch: Option<String>,
    pub git_repos_by_cwd: &'a HashMap<String, GitReposInspectionView>,
    pub workspace_conflict_ids: &'a HashSet<String>,
}

pub struct FleetSidebarParams<'a> {
    pub revision: u64,
    pub hosts: Vec<SidebarHostInput<'a>>,
    pub pinned_projects: &'a [ClientProjectView],
    pub project_order: &'a [String],
    pub sort: SidebarProjectSort,
    pub filter: SidebarThreadFilter,
    pub query: &'a str,
    pub active_host_id: Option<&'a str>,
    pub active_agent_id: Option<&'a str>,
    pub active_cwd: Option<&'a str>,
}

fn project_hidden_lookup_key(host_id: &str, primary_cwd: &str) -> String {
    format!("{host_id}::{}", normalize_project_path(primary_cwd))
}

fn project_thread_scope_key(host_id: &str, primary_cwd: &str) -> String {
    format!("proj:{host_id}::{}", normalize_project_path(primary_cwd))
}

fn workspace_thread_scope_key(host_id: &str, workspace_id: &str) -> String {
    format!("ws:{host_id}::{workspace_id}")
}

/// Insert or look up an auto-created `SidebarProjectGroupView` for `clean_path` on `host`.
fn ensure_auto_project_group(
    host: &SidebarHostInput<'_>,
    active_cwd: Option<&str>,
    host_groups: &mut Vec<SidebarProjectGroupView>,
    group_idx_by_id: &mut HashMap<String, usize>,
    clean_path: String,
    initial_sort_weight_ms: i64,
) -> usize {
    let host_id = host.host_id;
    let id = format!("{host_id}::{clean_path}");
    if let Some(&existing_idx) = group_idx_by_id.get(&id) {
        return existing_idx;
    }
    let branch = resolve_branch_for_path(
        host.workspaces,
        host.discovered_projects,
        active_cwd,
        host.active_git_branch.as_deref(),
        &clean_path,
    );
    let (is_git_repo, nested_git_repos) = resolve_git_capability_for_path(
        host.git_repos_by_cwd,
        host.discovered_projects,
        host.workspaces,
        &clean_path,
    );
    let is_home = is_bare_home_dir(&clean_path);
    let name = if is_home {
        "Workspace (~)".to_string()
    } else {
        basename_of_project_path(&clean_path)
    };
    let idx = host_groups.len();
    let scope_key = project_thread_scope_key(host_id, &clean_path);
    group_idx_by_id.insert(id.clone(), idx);
    host_groups.push(SidebarProjectGroupView {
        id: id.clone(),
        host_id: host_id.to_string(),
        name,
        is_home_workspace: is_home,
        primary_cwd: clean_path.clone(),
        directories: vec![clean_path],
        git_branch: branch,
        is_git_repo,
        nested_git_repos,
        pinned_project_id: None,
        sort_weight_ms: initial_sort_weight_ms,
        sort_order_key: id,
        scope_key,
        is_collapsed: false,
        conversations: Vec::new(),
        workspaces: Vec::new(),
        workspace_ids: Vec::new(),
        unclassified_conversations: Vec::new(),
    });
    idx
}

pub fn build_fleet_sidebar(params: FleetSidebarParams<'_>) -> FleetSidebarView {
    build_fleet_sidebar_with_ui_prefs(params, SidebarUiStateOverlay::default())
}

pub fn build_fleet_sidebar_with_ui_prefs(
    params: FleetSidebarParams<'_>,
    overlay: SidebarUiStateOverlay<'_>,
) -> FleetSidebarView {
    let parsed_query = ParsedSidebarQuery::parse(params.query);
    let force_expanded =
        !parsed_query.is_empty() || params.filter == SidebarThreadFilter::ActiveUnread;
    let mut all_groups: Vec<SidebarProjectGroupView> = Vec::new();
    let mut fallback_discovered_groups: Vec<(String, SidebarProjectGroupView)> = Vec::new();
    let mut has_any_real_project = false;
    let mut launchpad_projects: Vec<LaunchpadProjectView> = Vec::new();
    let mut needs_attention: Vec<SidebarConversationView> = Vec::new();
    let mut pinned_with_order: Vec<(i64, SidebarConversationView)> = Vec::new();

    // Pre-resolve root ancestor conversations for any active Subagent awaiting permission across
    // the Fleet so subagent permission gates bubble onto their root Conversation in `Needs Attention`
    // without leaking subagents as standalone Left Sidebar threads.
    let mut subagent_approval_roots: HashSet<(String, String)> = HashSet::new();
    let has_awaiting_subagent = params.hosts.iter().any(|h| {
        h.agents.iter().any(|(a, _)| {
            !a.background
                && a.archived_at_rfc3339.is_none()
                && a.is_subagent()
                && a.is_awaiting_permission
        })
    });
    if has_awaiting_subagent {
        let fleet_by_key: HashMap<(&str, &str), &AgentCardView> = params
            .hosts
            .iter()
            .flat_map(|h| {
                h.agents
                    .iter()
                    .map(move |(a, _)| ((h.host_id, a.agent_id.as_str()), a))
            })
            .collect();
        for h in &params.hosts {
            for (a, _) in &h.agents {
                if a.background
                    || a.archived_at_rfc3339.is_some()
                    || !a.is_subagent()
                    || !a.is_awaiting_permission
                {
                    continue;
                }
                let mut cur_host = h.host_id;
                let mut cur_agent = a;
                let mut visited: HashSet<(&str, &str)> = HashSet::new();
                visited.insert((cur_host, cur_agent.agent_id.as_str()));
                for _ in 0..crate::subagents::MAX_SUBAGENT_LINEAGE_DEPTH {
                    let Some(pid) = cur_agent
                        .parent_agent_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    else {
                        break;
                    };
                    let phost = cur_agent
                        .parent_host_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or(cur_host);
                    if !visited.insert((phost, pid)) {
                        break;
                    }
                    let Some(parent_ag) = fleet_by_key.get(&(phost, pid)).copied() else {
                        break;
                    };
                    cur_host = phost;
                    cur_agent = parent_ag;
                    if !cur_agent.is_subagent() {
                        if !cur_agent.background && cur_agent.archived_at_rfc3339.is_none() {
                            subagent_approval_roots
                                .insert((cur_host.to_string(), cur_agent.agent_id.clone()));
                        }
                        break;
                    }
                }
            }
        }
    }

    for host in &params.hosts {
        let host_id = host.host_id;
        let host_name = host.host_name;
        let host_pinned: Vec<&ClientProjectView> = params
            .pinned_projects
            .iter()
            .filter(|p| p.host_id == host_id)
            .collect();

        // Build known repository base paths longest-first so worktrees nest cleanly under parents.
        let mut non_worktree_bases: Vec<String> = Vec::new();
        let mut seen_bases: HashSet<String> = HashSet::new();
        for proj in &host_pinned {
            for dir in &proj.directories {
                let norm = normalize_project_path(dir);
                if !is_bare_home_dir(&norm)
                    && !norm.contains("/worktrees/")
                    && seen_bases.insert(norm.clone())
                {
                    non_worktree_bases.push(norm);
                }
            }
        }
        for dp in host.discovered_projects {
            let norm = normalize_project_path(&dp.path);
            if !is_bare_home_dir(&norm)
                && !norm.contains("/worktrees/")
                && seen_bases.insert(norm.clone())
            {
                non_worktree_bases.push(norm);
            }
        }
        for ws in host.workspaces {
            if !ws.is_worktree {
                let norm = normalize_project_path(&ws.cwd);
                if !is_bare_home_dir(&norm)
                    && !norm.contains("/worktrees/")
                    && seen_bases.insert(norm.clone())
                {
                    non_worktree_bases.push(norm);
                }
            }
        }
        non_worktree_bases.sort_by_key(|b| std::cmp::Reverse(b.len()));

        let ws_by_id: HashMap<&str, &WorkspaceSummary> = host
            .workspaces
            .iter()
            .map(|w| (w.workspace_id.as_str(), w))
            .collect();
        let ws_worktree_map: HashMap<String, bool> = host
            .workspaces
            .iter()
            .map(|w| (normalize_project_path(&w.cwd), w.is_worktree))
            .collect();

        let mut host_groups: Vec<SidebarProjectGroupView> = Vec::new();
        let mut group_idx_by_id: HashMap<String, usize> = HashMap::new();

        // 1. Pinned projects
        for proj in &host_pinned {
            let primary =
                normalize_project_path(proj.directories.first().map(String::as_str).unwrap_or("~"));
            let dirs: Vec<String> = if proj.directories.is_empty() {
                vec![primary.clone()]
            } else {
                proj.directories
                    .iter()
                    .map(|d| normalize_project_path(d))
                    .collect()
            };
            let name = if proj.name.trim().is_empty() {
                basename_of_project_path(&primary)
            } else {
                proj.name.clone()
            };
            let branch = resolve_branch_for_path(
                host.workspaces,
                host.discovered_projects,
                params.active_cwd,
                host.active_git_branch.as_deref(),
                &primary,
            );
            let (is_git_repo, nested_git_repos) = resolve_git_capability_for_path(
                host.git_repos_by_cwd,
                host.discovered_projects,
                host.workspaces,
                &primary,
            );
            let scope_key = project_thread_scope_key(host_id, &primary);
            let group = SidebarProjectGroupView {
                id: proj.project_id.clone(),
                host_id: host_id.to_string(),
                name,
                is_home_workspace: is_bare_home_dir(&primary),
                primary_cwd: primary,
                directories: dirs,
                git_branch: branch,
                is_git_repo,
                nested_git_repos,
                pinned_project_id: Some(proj.project_id.clone()),
                sort_weight_ms: proj.updated_at_ms.max(1),
                sort_order_key: proj.project_id.clone(),
                scope_key,
                is_collapsed: false,
                conversations: Vec::new(),
                workspaces: Vec::new(),
                workspace_ids: Vec::new(),
                unclassified_conversations: Vec::new(),
            };
            group_idx_by_id.insert(group.id.clone(), host_groups.len());
            host_groups.push(group);
        }

        // 2. Group active primary conversations (strictly excluding background/automation tasks and subagents)
        for (raw_agent, pinned_order) in &host.agents {
            if raw_agent.background
                || raw_agent.archived_at_rfc3339.is_some()
                || raw_agent.is_subagent()
                || raw_agent.session_tier() == orbit_protocol::SessionTier::Automation
            {
                continue;
            }
            let mut agent = raw_agent.clone();
            let is_selected = params.active_host_id == Some(host_id)
                && params.active_agent_id == Some(agent.agent_id.as_str());
            if is_selected || agent.is_running || agent.is_awaiting_permission {
                agent.is_unread = false;
            } else if matches!(
                agent.attention,
                AttentionState::ManualUnread | AttentionState::Error | AttentionState::Permission
            ) {
                agent.is_unread = true;
            } else if agent.has_pending_async_work
                || agent.has_running_subagents
                || agent.has_background_tasks
                || agent.has_armed_timers
            {
                agent.is_unread = false;
            } else if agent.attention != AttentionState::None {
                agent.is_unread = true;
            }
            if subagent_approval_roots.contains(&(host_id.to_string(), agent.agent_id.clone())) {
                agent.is_awaiting_permission = true;
            }

            let clean_cwd = normalize_project_path(&agent.cwd);
            let ws_meta = ws_by_id.get(agent.workspace_id.as_str()).copied();
            let is_worktree = agent.worktree_branch.is_some()
                || agent.labels.contains_key("orbit.worktree_branch")
                || ws_meta.is_some_and(|w| w.is_worktree)
                || ws_worktree_map
                    .get(&clean_cwd)
                    .copied()
                    .unwrap_or_else(|| clean_cwd.contains("/worktrees/"));

            let conv = SidebarConversationView {
                host_id: host_id.to_string(),
                is_pinned: agent.is_pinned,
                is_unread: agent.is_unread,
                seen_seq: agent.seen_seq,
                is_worktree,
                agent,
            };

            if conv.agent.is_awaiting_permission
                && matches_agent_query_full(
                    &parsed_query,
                    &SidebarAgentSearchTarget {
                        host_id,
                        host_name,
                        agent: &conv.agent,
                        ws_meta,
                        project_name: None,
                        project_cwd: None,
                        project_branch: None,
                    },
                )
            {
                needs_attention.push(conv.clone());
            }

            // The Personal Agent has its own top-level sidebar entry, so its conversation is
            // never listed under Pinned or Projects (it still surfaces in Needs Attention).
            if crate::personal_agent::is_personal_agent_card(&conv.agent) {
                continue;
            }
            if conv.agent.is_pinned
                && matches_conversation_filter(&conv, params.filter)
                && matches_agent_query_full(
                    &parsed_query,
                    &SidebarAgentSearchTarget {
                        host_id,
                        host_name,
                        agent: &conv.agent,
                        ws_meta,
                        project_name: None,
                        project_cwd: None,
                        project_branch: None,
                    },
                )
            {
                pinned_with_order.push((*pinned_order, conv.clone()));
            }

            // Prefer explicit Mission Workspace `project_root` (so nested-repo worktrees fold cleanly
            // under their parent non-git project), then direct directory match, then source_cwd match.
            let ws_project_root = ws_meta
                .and_then(|w| w.project_root.as_deref())
                .map(normalize_project_path)
                .filter(|p| !p.is_empty() && !is_bare_home_dir(p));
            let ws_source_cwd = conv
                .agent
                .labels
                .get("orbit.worktree_source_cwd")
                .map(String::as_str)
                .or_else(|| ws_meta.and_then(|w| w.source_cwd.as_deref()))
                .map(normalize_project_path)
                .filter(|p| !p.is_empty() && !is_bare_home_dir(p));

            let mut matched_idx = ws_project_root
                .as_deref()
                .and_then(|root| {
                    host_groups
                        .iter()
                        .position(|g| matches_project_directory(&g.directories, root))
                })
                .or_else(|| {
                    host_groups
                        .iter()
                        .position(|g| matches_project_directory(&g.directories, &clean_cwd))
                })
                .or_else(|| {
                    ws_source_cwd.as_deref().and_then(|src| {
                        host_groups
                            .iter()
                            .position(|g| matches_project_directory(&g.directories, src))
                    })
                })
                .or_else(|| {
                    // Fold nested git repo worktrees under enclosing pinned/known project directories
                    // (pick the most specific / longest matching directory).
                    ws_source_cwd.as_deref().and_then(|src| {
                        host_groups
                            .iter()
                            .enumerate()
                            .filter_map(|(idx, g)| {
                                g.directories
                                    .iter()
                                    .filter(|d| path_is_inside_directory(d, src))
                                    .map(|d| (idx, d.len()))
                                    .max_by_key(|(_, len)| *len)
                            })
                            .max_by_key(|(_, len)| *len)
                            .map(|(idx, _)| idx)
                    })
                });

            if matched_idx.is_none() && (is_worktree || ws_project_root.is_some()) {
                let candidate_repo = ws_project_root
                    .clone()
                    .or_else(|| ws_source_cwd.clone())
                    .or_else(|| {
                        host.workspaces
                            .iter()
                            .find(|w| {
                                !w.is_worktree
                                    && matches_project_directory(
                                        std::slice::from_ref(&w.cwd),
                                        &clean_cwd,
                                    )
                            })
                            .map(|w| w.cwd.clone())
                    })
                    .or_else(|| {
                        host.discovered_projects
                            .iter()
                            .find(|dp| {
                                matches_project_directory(
                                    std::slice::from_ref(&dp.path),
                                    &clean_cwd,
                                )
                            })
                            .map(|dp| dp.path.clone())
                    })
                    .or_else(|| {
                        let base = resolve_worktree_base_path(&clean_cwd, &non_worktree_bases);
                        (base != clean_cwd).then_some(base)
                    });

                if let Some(raw_repo) = candidate_repo {
                    let clean_repo = normalize_project_path(&raw_repo);
                    matched_idx = Some(ensure_auto_project_group(
                        host,
                        params.active_cwd,
                        &mut host_groups,
                        &mut group_idx_by_id,
                        clean_repo,
                        0,
                    ));
                }
            }

            let target_idx = match matched_idx {
                Some(idx) => idx,
                None => ensure_auto_project_group(
                    host,
                    params.active_cwd,
                    &mut host_groups,
                    &mut group_idx_by_id,
                    clean_cwd,
                    0,
                ),
            };

            let ts_ms = parse_rfc3339_ms(&conv.agent.updated_at_rfc3339);
            let group = &mut host_groups[target_idx];
            if ts_ms > group.sort_weight_ms {
                group.sort_weight_ms = ts_ms;
            }
            group.conversations.push(conv);
        }

        // 2.5 Ensure empty curated Mission Workspaces attach to or create their enclosing Project Group
        let mut curated_ws_by_group_idx: HashMap<usize, Vec<&WorkspaceSummary>> = HashMap::new();
        for ws in host.workspaces {
            if !ws.is_curated || ws.archived_at.is_some() || ws.background {
                continue;
            }
            let clean_root = normalize_project_path(workspace_project_root(ws));

            let matched_idx = resolve_workspace_project_group_index(&host_groups, ws);

            let ws_ts = ws.updated_at.timestamp_millis();
            let target_idx = match matched_idx {
                Some(idx) => idx,
                None => ensure_auto_project_group(
                    host,
                    params.active_cwd,
                    &mut host_groups,
                    &mut group_idx_by_id,
                    clean_root,
                    ws_ts,
                ),
            };

            if ws_ts > host_groups[target_idx].sort_weight_ms {
                host_groups[target_idx].sort_weight_ms = ws_ts;
            }
            curated_ws_by_group_idx
                .entry(target_idx)
                .or_default()
                .push(ws);
        }

        // 2.6 Project authoritative `workspace_ids` (both active AND archived non-background
        //     workspaces) onto each host project group using the exact same matcher (R3-P1-2 / R4-Nit).
        if !host_groups.is_empty() {
            let mut assignments: Vec<(usize, String)> = Vec::new();
            for ws in host.workspaces {
                if ws.background {
                    continue;
                }
                if let Some(idx) = resolve_workspace_project_group_index(&host_groups, ws) {
                    assignments.push((idx, ws.workspace_id.clone()));
                }
            }
            for (idx, ws_id) in assignments {
                if !host_groups[idx].workspace_ids.contains(&ws_id) {
                    host_groups[idx].workspace_ids.push(ws_id);
                }
            }
        }

        // 3. Collect fallback discovered repositories only for hosts with neither pinned projects
        //    nor active sessions/curated workspaces. These are ONLY surfaced later when the ENTIRE
        //    fleet has zero real projects (first-time onboarding), so adding a fresh unused host
        //    never floods an already-populated multi-host sidebar with auto-scanned directories.
        if !host_groups.is_empty() {
            has_any_real_project = true;
        } else {
            let mut added = 0usize;
            for dp in host.discovered_projects {
                if added >= 4 {
                    break;
                }
                let clean_path = normalize_project_path(&dp.path);
                if is_bare_home_dir(&clean_path) && host.discovered_projects.len() > 1 {
                    continue;
                }
                let id = format!("{host_id}::{clean_path}");
                if group_idx_by_id.contains_key(&id) {
                    continue;
                }
                let name = if dp.name.trim().is_empty() {
                    basename_of_project_path(&clean_path)
                } else {
                    dp.name.clone()
                };
                group_idx_by_id.insert(id.clone(), fallback_discovered_groups.len());
                let scope_key = project_thread_scope_key(host_id, &clean_path);
                fallback_discovered_groups.push((
                    host_name.to_string(),
                    SidebarProjectGroupView {
                        id: id.clone(),
                        host_id: host_id.to_string(),
                        name,
                        is_home_workspace: is_bare_home_dir(&clean_path),
                        primary_cwd: clean_path.clone(),
                        directories: vec![clean_path],
                        git_branch: dp.git_branch.clone(),
                        is_git_repo: dp.is_git_repo,
                        nested_git_repos: dp.nested_git_repos.clone(),
                        pinned_project_id: None,
                        sort_weight_ms: dp.last_modified_unix * 1000,
                        sort_order_key: id,
                        scope_key,
                        is_collapsed: false,
                        conversations: Vec::new(),
                        workspaces: Vec::new(),
                        workspace_ids: Vec::new(),
                        unclassified_conversations: Vec::new(),
                    },
                ));
                added += 1;
            }
        }

        // Apply conversation filter + search query + Curated Mission Workspace & Unfiled grouping
        for (group_idx, mut group) in host_groups.into_iter().enumerate() {
            group
                .conversations
                .retain(|c| matches_conversation_filter(c, params.filter));
            sort_sidebar_conversations(&mut group.conversations, params.sort);

            let project_curated_ws = curated_ws_by_group_idx
                .remove(&group_idx)
                .unwrap_or_default();

            if !parsed_query.is_empty() {
                if !parsed_query.matches_host(host_id, host_name) {
                    continue;
                }
                let proj_match = matches_project_query(
                    &parsed_query,
                    host_id,
                    host_name,
                    &group,
                    &project_curated_ws,
                );
                let project_name = Some(group.name.as_str());
                let project_cwd = Some(group.primary_cwd.as_str());
                let project_branch = group.git_branch.as_deref();
                group.conversations.retain(|c| {
                    matches_agent_query_full(
                        &parsed_query,
                        &SidebarAgentSearchTarget {
                            host_id,
                            host_name,
                            agent: &c.agent,
                            ws_meta: ws_by_id.get(c.agent.workspace_id.as_str()).copied(),
                            project_name,
                            project_cwd,
                            project_branch,
                        },
                    )
                });
                if group.conversations.is_empty() && !proj_match {
                    continue;
                }
            }

            if params.filter == SidebarThreadFilter::ActiveUnread && group.conversations.is_empty()
            {
                continue;
            }

            if let Some(max_thread_ts) = group
                .conversations
                .iter()
                .map(|c| parse_rfc3339_ms(&c.agent.updated_at_rfc3339))
                .max()
                && max_thread_ts > group.sort_weight_ms
            {
                group.sort_weight_ms = max_thread_ts;
            }

            // Partition conversations into Curated Mission Workspaces vs Unfiled inbox
            let mut curated_ws_buckets: HashMap<String, Vec<SidebarConversationView>> =
                HashMap::new();
            let mut curated_ws_seen: HashSet<String> = HashSet::new();
            let mut curated_ws_list: Vec<(i64, String, SidebarWorkspaceGroupView)> = Vec::new();
            let mut unclassified: Vec<SidebarConversationView> = Vec::new();

            for conv in &group.conversations {
                let ws_id = conv.agent.workspace_id.as_str();
                if ws_by_id
                    .get(ws_id)
                    .is_some_and(|w| w.is_curated && w.archived_at.is_none())
                {
                    curated_ws_buckets
                        .entry(ws_id.to_string())
                        .or_default()
                        .push(conv.clone());
                } else {
                    unclassified.push(conv.clone());
                }
            }
            group.unclassified_conversations = unclassified;
            if params.sort == SidebarProjectSort::Manual
                && let Some(manual_map) = overlay.thread_manual_order
            {
                let order = manual_map
                    .get(group.scope_key.as_str())
                    .or_else(|| manual_map.get(group.id.as_str()));
                apply_manual_thread_order(&mut group.unclassified_conversations, order);
                apply_manual_thread_order(&mut group.conversations, order);
            }

            // Include ALL curated workspaces belonging to this project (0, 1, or N conversations!)
            let mut all_curated_ids: Vec<String> = Vec::new();
            for ws in &project_curated_ws {
                if curated_ws_seen.insert(ws.workspace_id.clone()) {
                    all_curated_ids.push(ws.workspace_id.clone());
                }
            }
            for ws_id in curated_ws_buckets.keys() {
                if curated_ws_seen.insert(ws_id.clone()) {
                    all_curated_ids.push(ws_id.clone());
                }
            }

            for ws_id in all_curated_ids {
                let mut convs = curated_ws_buckets.remove(&ws_id).unwrap_or_default();
                let ws_scope_key = workspace_thread_scope_key(host_id, &ws_id);
                if params.sort == SidebarProjectSort::Manual
                    && let Some(manual_map) = overlay.thread_manual_order
                {
                    let order = manual_map
                        .get(ws_scope_key.as_str())
                        .or_else(|| manual_map.get(ws_id.as_str()));
                    apply_manual_thread_order(&mut convs, order);
                }
                let ws_meta = ws_by_id.get(ws_id.as_str()).copied();
                if params.filter == SidebarThreadFilter::ActiveUnread && convs.is_empty() {
                    continue;
                }
                if !parsed_query.is_empty() && convs.is_empty() {
                    let single_ws = ws_meta.into_iter().collect::<Vec<_>>();
                    if !matches_project_query(&parsed_query, host_id, host_name, &group, &single_ws)
                    {
                        continue;
                    }
                }
                let peer_count = convs.len() as u32;
                let awaiting_count = convs
                    .iter()
                    .filter(|c| c.agent.is_awaiting_permission)
                    .count() as u32;
                let running_count = convs
                    .iter()
                    .filter(|c| {
                        c.agent.is_running
                            || c.agent.has_running_subagents
                            || c.agent.is_awaiting_permission
                    })
                    .count() as u32;
                let unread_count = convs.iter().filter(|c| c.is_unread).count() as u32;
                let title = ws_meta
                    .map(|w| w.title.clone())
                    .filter(|t| !t.trim().is_empty())
                    .or_else(|| convs.first().map(|c| c.agent.title.clone()))
                    .unwrap_or_else(|| "Workspace".into());
                let git_branch = ws_meta
                    .and_then(|w| w.git_branch.clone())
                    .or_else(|| convs.first().and_then(|c| c.agent.worktree_branch.clone()));
                let is_worktree = ws_meta.is_some_and(|w| w.is_worktree)
                    || (!convs.is_empty() && convs.iter().all(|c| c.is_worktree));
                let has_conflict = host.workspace_conflict_ids.contains(&ws_id);
                let sort_ts = convs
                    .iter()
                    .map(|c| effective_human_prompt_sort_ms(&c.agent))
                    .max()
                    .unwrap_or(0);
                let ws_is_collapsed = !force_expanded
                    && overlay
                        .collapsed_workspace_ids
                        .is_some_and(|set| set.contains(ws_id.as_str()));
                let title_lower = title.to_lowercase();
                curated_ws_list.push((
                    sort_ts,
                    title_lower,
                    SidebarWorkspaceGroupView {
                        workspace_id: ws_id,
                        title,
                        mission_goal: ws_meta.and_then(|w| w.mission_goal.clone()),
                        cwd: ws_meta
                            .map(|w| w.cwd.clone())
                            .or_else(|| convs.first().map(|c| c.agent.cwd.clone()))
                            .unwrap_or_else(|| group.primary_cwd.clone()),
                        git_branch,
                        is_worktree,
                        board_revision: ws_meta.map(|w| w.board_revision).unwrap_or(0),
                        has_conflict,
                        peer_count,
                        running_count,
                        awaiting_count,
                        unread_count,
                        is_multi_agent: peer_count > 1,
                        is_curated: true,
                        scope_key: ws_scope_key,
                        is_collapsed: ws_is_collapsed,
                        conversations: convs,
                    },
                ));
            }
            curated_ws_list.sort_by(|(ta, la, wa), (tb, lb, wb)| {
                if params.sort == SidebarProjectSort::Alphabetical {
                    la.cmp(lb)
                        .then_with(|| tb.cmp(ta))
                        .then_with(|| wa.workspace_id.cmp(&wb.workspace_id))
                } else {
                    tb.cmp(ta)
                        .then_with(|| la.cmp(lb))
                        .then_with(|| wa.workspace_id.cmp(&wb.workspace_id))
                }
            });
            group.workspaces = curated_ws_list.into_iter().map(|(_, _, w)| w).collect();

            let is_active_target = params.active_host_id == Some(host_id)
                && params
                    .active_cwd
                    .is_some_and(|cwd| matches_project_directory(&group.directories, cwd));
            let hidden_key = project_hidden_lookup_key(host_id, &group.primary_cwd);
            let is_hidden_empty = group.conversations.is_empty()
                && group.workspaces.is_empty()
                && group.pinned_project_id.is_none()
                && !is_active_target
                && overlay.hidden_project_keys.is_some_and(|set| {
                    set.contains(hidden_key.as_str())
                        || set.contains(group.id.as_str())
                        || set.contains(group.scope_key.as_str())
                });
            if is_hidden_empty {
                continue;
            }
            group.is_collapsed = !force_expanded
                && overlay
                    .collapsed_project_ids
                    .is_some_and(|set| set.contains(group.id.as_str()));

            all_groups.push(group);
        }

        if params.active_host_id.is_none() || params.active_host_id == Some(host_id) {
            launchpad_projects.extend(launchpad_projects_for_host(
                host,
                &host_pinned,
                params.active_cwd,
            ));
        }
    }

    if !has_any_real_project && params.filter == SidebarThreadFilter::All {
        for (fb_host_name, mut group) in fallback_discovered_groups {
            if !parsed_query.is_empty()
                && !matches_project_query(&parsed_query, &group.host_id, &fb_host_name, &group, &[])
            {
                continue;
            }
            let hidden_key = project_hidden_lookup_key(&group.host_id, &group.primary_cwd);
            let is_active_target = params.active_host_id == Some(group.host_id.as_str())
                && params
                    .active_cwd
                    .is_some_and(|cwd| matches_project_directory(&group.directories, cwd));
            if !is_active_target
                && overlay.hidden_project_keys.is_some_and(|set| {
                    set.contains(hidden_key.as_str())
                        || set.contains(group.id.as_str())
                        || set.contains(group.scope_key.as_str())
                })
            {
                continue;
            }
            group.is_collapsed = !force_expanded
                && overlay
                    .collapsed_project_ids
                    .is_some_and(|set| set.contains(group.id.as_str()));
            all_groups.push(group);
        }
    }

    // Projects ALWAYS follow stable manual order (representing project priority).
    // Conversation / Workspace activity NEVER reorders Projects automatically.
    let order_index: HashMap<&str, usize> = params
        .project_order
        .iter()
        .enumerate()
        .map(|(i, k)| (k.as_str(), i))
        .collect();
    let lookup_order = |g: &SidebarProjectGroupView| -> Option<usize> {
        order_index
            .get(g.sort_order_key.as_str())
            .or_else(|| order_index.get(g.id.as_str()))
            .or_else(|| {
                let fallback_key = format!("{}::{}", g.host_id, g.primary_cwd);
                order_index.get(fallback_key.as_str())
            })
            .copied()
    };
    all_groups.sort_by(|a, b| {
        let oa = lookup_order(a);
        let ob = lookup_order(b);
        match (oa, ob) {
            (Some(ia), Some(ib)) => ia.cmp(&ib),
            (Some(_), None) => std::cmp::Ordering::Less,
            (None, Some(_)) => std::cmp::Ordering::Greater,
            (None, None) => a
                .is_home_workspace
                .cmp(&b.is_home_workspace)
                .then_with(|| {
                    a.pinned_project_id
                        .is_none()
                        .cmp(&b.pinned_project_id.is_none())
                })
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
                .then_with(|| a.primary_cwd.cmp(&b.primary_cwd)),
        }
    });

    needs_attention.sort_by(|a, b| {
        let ta = parse_rfc3339_ms(&a.agent.updated_at_rfc3339);
        let tb = parse_rfc3339_ms(&b.agent.updated_at_rfc3339);
        tb.cmp(&ta)
    });

    pinned_with_order.sort_by(|(ord_a, ca), (ord_b, cb)| {
        ord_b.cmp(ord_a).then_with(|| {
            let ta = parse_rfc3339_ms(&ca.agent.updated_at_rfc3339);
            let tb = parse_rfc3339_ms(&cb.agent.updated_at_rfc3339);
            tb.cmp(&ta)
        })
    });
    let pinned_conversations = pinned_with_order.into_iter().map(|(_, c)| c).collect();

    FleetSidebarView {
        revision: params.revision,
        sort: params.sort,
        filter: params.filter,
        projects: all_groups,
        launchpad_projects,
        needs_attention,
        pinned_conversations,
    }
}

#[cfg(test)]
mod tests;
