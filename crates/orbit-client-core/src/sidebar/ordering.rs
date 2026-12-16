//! Conversation order for sidebar groups and host details.

use std::collections::HashMap;

use chrono::DateTime;

use super::{SidebarConversationView, SidebarProjectSort};
use crate::viewmodel::AgentCardView;

pub(super) fn parse_rfc3339_ms(raw: &str) -> i64 {
    DateTime::parse_from_rfc3339(raw.trim())
        .map(|dt| dt.timestamp_millis())
        .unwrap_or(0)
}

/// Effective timestamp (ms) used to order conversations in default `Recent` mode.
/// Strictly prefers daemon-authoritative `last_human_prompt_at_rfc3339`, falling back to
/// immutable `created_at_rfc3339` (or `0` when both are absent) and NEVER `updated_at_rfc3339`.
/// Assistant replies, streaming finalization, worker receipts, permission/status changes,
/// auto-naming, workspace moves, and board edits therefore never cause conversations to jump.
pub fn effective_human_prompt_sort_ms(agent: &AgentCardView) -> i64 {
    agent
        .last_human_prompt_at_rfc3339
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .map(parse_rfc3339_ms)
        .filter(|&ms| ms > 0)
        .or_else(|| {
            agent
                .created_at_rfc3339
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .map(parse_rfc3339_ms)
                .filter(|&ms| ms > 0)
        })
        .unwrap_or(0)
}

/// Canonical comparator for default `Recent` conversation ordering across sidebar unclassified
/// lists, curated Workspace groups, and `HostDetailView.agents` (shared with iOS/Android/Harmony).
/// Tie-breaks strictly by immutable `created_at_rfc3339` DESC then `agent_id` ASC (never
/// `latest_seq` or `updated_at_rfc3339`) so streaming or worker events never flip tied rows.
pub fn compare_agent_cards_by_recent_human_prompt(
    a: &AgentCardView,
    b: &AgentCardView,
) -> std::cmp::Ordering {
    effective_human_prompt_sort_ms(b)
        .cmp(&effective_human_prompt_sort_ms(a))
        .then_with(|| conversation_created_ms(b).cmp(&conversation_created_ms(a)))
        .then_with(|| a.agent_id.cmp(&b.agent_id))
}

fn conversation_created_ms(agent: &AgentCardView) -> i64 {
    agent
        .created_at_rfc3339
        .as_deref()
        .map(parse_rfc3339_ms)
        .unwrap_or(0)
}

fn conversation_recency(agent: &AgentCardView) -> (i64, i64) {
    (
        effective_human_prompt_sort_ms(agent),
        conversation_created_ms(agent),
    )
}

pub(super) fn apply_manual_thread_order(
    list: &mut Vec<SidebarConversationView>,
    manual_ids: Option<&Vec<String>>,
) {
    let Some(ids) = manual_ids else {
        return;
    };
    if ids.is_empty() || list.len() <= 1 {
        return;
    }
    let rank: HashMap<&str, usize> = ids
        .iter()
        .enumerate()
        .map(|(i, id)| (id.as_str(), i))
        .collect();
    let mut unordered: Vec<SidebarConversationView> = Vec::new();
    let mut ordered: Vec<(usize, SidebarConversationView)> = Vec::new();
    for item in list.drain(..) {
        if let Some(&idx) = rank.get(item.agent.agent_id.as_str()) {
            ordered.push((idx, item));
        } else {
            unordered.push(item);
        }
    }
    ordered.sort_by_key(|(idx, _)| *idx);
    list.extend(unordered);
    list.extend(ordered.into_iter().map(|(_, item)| item));
}

pub(super) fn sort_sidebar_conversations(
    conversations: &mut Vec<SidebarConversationView>,
    sort: SidebarProjectSort,
) {
    if conversations.len() <= 1 {
        return;
    }
    if sort == SidebarProjectSort::Alphabetical {
        let mut keyed: Vec<(String, i64, i64, SidebarConversationView)> = conversations
            .drain(..)
            .map(|c| {
                let title_l = c.agent.title.to_lowercase();
                let (sort_ms, created_ms) = conversation_recency(&c.agent);
                (title_l, sort_ms, created_ms, c)
            })
            .collect();
        keyed.sort_by(|(ta, sa, ca, a), (tb, sb, cb, b)| {
            ta.cmp(tb)
                .then_with(|| sb.cmp(sa))
                .then_with(|| cb.cmp(ca))
                .then_with(|| a.agent.agent_id.cmp(&b.agent.agent_id))
        });
        conversations.extend(keyed.into_iter().map(|(_, _, _, c)| c));
    } else {
        let mut keyed: Vec<(i64, i64, SidebarConversationView)> = conversations
            .drain(..)
            .map(|c| {
                let (sort_ms, created_ms) = conversation_recency(&c.agent);
                (sort_ms, created_ms, c)
            })
            .collect();
        keyed.sort_by(|(sa, ca, a), (sb, cb, b)| {
            sb.cmp(sa)
                .then_with(|| cb.cmp(ca))
                .then_with(|| a.agent.agent_id.cmp(&b.agent.agent_id))
        });
        conversations.extend(keyed.into_iter().map(|(_, _, c)| c));
    }
}
