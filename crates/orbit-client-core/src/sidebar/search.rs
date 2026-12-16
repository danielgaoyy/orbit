//! Sidebar search query parsing and matching for conversations and projects.

use orbit_protocol::WorkspaceSummary;

use super::projects::basename_of_project_path;
use super::{SidebarConversationView, SidebarProjectGroupView, SidebarThreadFilter};
use crate::viewmodel::AgentCardView;

pub(super) fn matches_conversation_filter(
    conv: &SidebarConversationView,
    filter: SidebarThreadFilter,
) -> bool {
    match filter {
        SidebarThreadFilter::All => true,
        SidebarThreadFilter::ActiveUnread => {
            conv.agent.is_running
                || conv.agent.has_background_tasks
                || conv.agent.has_armed_timers
                || conv.agent.has_running_subagents
                || conv.agent.has_pending_async_work
                || conv.agent.is_awaiting_permission
                || conv.is_unread
        }
    }
}

/// Parsed representation of `FleetSidebarRequest.query`, supporting free-text keywords
/// combined with optional `@host:<substring>` and `@provider:<substring>` inline tokens.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ParsedSidebarQuery {
    pub host_filters: Vec<String>,
    pub provider_filters: Vec<String>,
    pub terms: Vec<String>,
}

impl ParsedSidebarQuery {
    pub fn parse(raw: &str) -> Self {
        let mut parsed = Self::default();
        for tok in raw.split_whitespace() {
            let lower = tok.to_lowercase();
            if let Some(rest) = lower.strip_prefix("@host:") {
                if !rest.is_empty() {
                    parsed.host_filters.push(rest.to_string());
                }
            } else if let Some(rest) = lower.strip_prefix("@provider:") {
                if !rest.is_empty() {
                    parsed.provider_filters.push(rest.to_string());
                }
            } else if !lower.is_empty() {
                parsed.terms.push(lower);
            }
        }
        parsed
    }

    pub fn is_empty(&self) -> bool {
        self.host_filters.is_empty() && self.provider_filters.is_empty() && self.terms.is_empty()
    }

    pub fn matches_host(&self, host_id: &str, host_name: &str) -> bool {
        if self.host_filters.is_empty() {
            return true;
        }
        self.host_filters.iter().all(|f| {
            contains_case_insensitive(host_name, f) || contains_case_insensitive(host_id, f)
        })
    }

    pub fn matches_provider(&self, agent: &AgentCardView) -> bool {
        if self.provider_filters.is_empty() {
            return true;
        }
        let slug = agent.provider.slug();
        let acp = agent.acp_agent_id.as_deref().unwrap_or("");
        self.provider_filters.iter().all(|f| {
            contains_case_insensitive(&agent.provider_label, f)
                || contains_case_insensitive(slug, f)
                || (!acp.is_empty() && contains_case_insensitive(acp, f))
        })
    }
}

#[inline]
fn contains_case_insensitive(haystack: &str, lower_needle: &str) -> bool {
    if lower_needle.is_empty() {
        return true;
    }
    if haystack.is_ascii() && lower_needle.is_ascii() {
        let nb = lower_needle.as_bytes();
        return haystack
            .as_bytes()
            .windows(nb.len())
            .any(|w| w.eq_ignore_ascii_case(nb));
    }
    haystack.to_lowercase().contains(lower_needle)
}

#[inline]
fn opt_contains(opt: Option<&str>, needle: &str) -> bool {
    opt.is_some_and(|s| contains_case_insensitive(s, needle))
}

pub(super) struct SidebarAgentSearchTarget<'a> {
    pub(super) host_id: &'a str,
    pub(super) host_name: &'a str,
    pub(super) agent: &'a AgentCardView,
    pub(super) ws_meta: Option<&'a WorkspaceSummary>,
    pub(super) project_name: Option<&'a str>,
    pub(super) project_cwd: Option<&'a str>,
    pub(super) project_branch: Option<&'a str>,
}

pub(super) fn matches_agent_query_full(
    parsed: &ParsedSidebarQuery,
    target: &SidebarAgentSearchTarget<'_>,
) -> bool {
    let SidebarAgentSearchTarget {
        host_id,
        host_name,
        agent,
        ws_meta,
        project_name,
        project_cwd,
        project_branch,
    } = *target;
    if parsed.is_empty() {
        return true;
    }
    if !parsed.matches_host(host_id, host_name) || !parsed.matches_provider(agent) {
        return false;
    }
    if parsed.terms.is_empty() {
        return true;
    }

    let title = if agent.title.trim().is_empty() {
        agent.provider_label.as_str()
    } else {
        agent.title.as_str()
    };
    let prov_slug = agent.provider.slug();
    let label_wt_branch = agent
        .labels
        .get("orbit.worktree_branch")
        .map(String::as_str);

    parsed.terms.iter().all(|term| {
        contains_case_insensitive(title, term)
            || contains_case_insensitive(&agent.cwd, term)
            || contains_case_insensitive(&agent.provider_label, term)
            || contains_case_insensitive(prov_slug, term)
            || contains_case_insensitive(host_name, term)
            || contains_case_insensitive(host_id, term)
            || opt_contains(agent.acp_agent_id.as_deref(), term)
            || opt_contains(agent.handle.as_deref(), term)
            || opt_contains(agent.worktree_branch.as_deref(), term)
            || opt_contains(label_wt_branch, term)
            || opt_contains(ws_meta.map(|w| w.title.as_str()), term)
            || opt_contains(ws_meta.and_then(|w| w.mission_goal.as_deref()), term)
            || opt_contains(ws_meta.and_then(|w| w.git_branch.as_deref()), term)
            || opt_contains(project_name, term)
            || opt_contains(project_cwd, term)
            || opt_contains(project_branch, term)
            || contains_case_insensitive(&basename_of_project_path(&agent.cwd), term)
    })
}

pub(super) fn matches_project_query(
    parsed: &ParsedSidebarQuery,
    host_id: &str,
    host_name: &str,
    group: &SidebarProjectGroupView,
    curated_ws: &[&WorkspaceSummary],
) -> bool {
    if parsed.is_empty() {
        return true;
    }
    if !parsed.matches_host(host_id, host_name) || !parsed.provider_filters.is_empty() {
        return false;
    }
    if parsed.terms.is_empty() {
        return true;
    }
    parsed.terms.iter().all(|term| {
        contains_case_insensitive(&group.name, term)
            || contains_case_insensitive(&group.primary_cwd, term)
            || contains_case_insensitive(host_name, term)
            || contains_case_insensitive(host_id, term)
            || opt_contains(group.git_branch.as_deref(), term)
            || curated_ws.iter().any(|w| {
                contains_case_insensitive(&w.title, term)
                    || opt_contains(w.mission_goal.as_deref(), term)
                    || opt_contains(w.git_branch.as_deref(), term)
            })
    })
}
