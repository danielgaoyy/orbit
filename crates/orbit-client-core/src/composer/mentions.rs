//! File, peer, and context suggestions for the Composer mention menu.

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

use crate::stage::basename_of_path;

use super::{is_valid_https_reference_url, short_web_url_label};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MentionCandidateView {
    pub key: String,
    pub kind: String,
    pub token_label: String,
    pub title: String,
    pub subtitle: String,
    pub file_path: String,
    pub git_status: String,
    pub score: i32,
}

fn score_file_match(full_lower: &str, base_lower: &str, q: &str) -> i32 {
    if q.is_empty() {
        return 10;
    }
    if base_lower == q {
        return 125;
    }
    let stem_lower = base_lower
        .rsplit_once('.')
        .map(|(stem, _)| stem)
        .unwrap_or(base_lower);
    if stem_lower == q {
        return 115;
    }
    if base_lower.starts_with(q) {
        return 100;
    }
    if base_lower.contains(q) {
        return 80;
    }
    if full_lower.contains(q) {
        return 60;
    }
    let q_bytes = q.as_bytes();
    let mut qi = 0usize;
    for &b in full_lower.as_bytes() {
        if qi < q_bytes.len() && b == q_bytes[qi] {
            qi += 1;
        }
    }
    if qi == q_bytes.len() { 36 } else { -1 }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkspacePeerMentionInput {
    pub handle: String,
    pub title: String,
    pub status_label: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PathRuleMentionInput {
    pub name: String,
    pub description: String,
    pub relative_path: String,
    pub trigger_label: String,
}

pub fn rank_mention_candidates(
    query: &str,
    workspace_files: &[String],
    git_files: &[(String, String)],
    limit: usize,
) -> Vec<MentionCandidateView> {
    rank_mention_candidates_with_peers_and_rules(query, workspace_files, git_files, &[], &[], limit)
}

pub fn rank_mention_candidates_with_peers(
    query: &str,
    workspace_files: &[String],
    git_files: &[(String, String)],
    workspace_peers: &[WorkspacePeerMentionInput],
    limit: usize,
) -> Vec<MentionCandidateView> {
    rank_mention_candidates_with_peers_and_rules(
        query,
        workspace_files,
        git_files,
        workspace_peers,
        &[],
        limit,
    )
}

pub fn rank_mention_candidates_with_peers_and_rules(
    query: &str,
    workspace_files: &[String],
    git_files: &[(String, String)],
    workspace_peers: &[WorkspacePeerMentionInput],
    path_rules: &[PathRuleMentionInput],
    limit: usize,
) -> Vec<MentionCandidateView> {
    let max_items = if limit == 0 { 40 } else { limit.min(200) };
    let raw_trimmed_query = query.trim();
    let q = raw_trimmed_query.to_ascii_lowercase();
    let mut out: Vec<MentionCandidateView> = Vec::new();

    // Explicit `@folder:<subquery>` directory picker mode
    if let Some(folder_q) = q.strip_prefix("folder:") {
        let mut dir_counts: HashMap<std::borrow::Cow<'_, str>, usize> = HashMap::new();
        for raw_path in workspace_files
            .iter()
            .chain(git_files.iter().map(|(p, _)| p))
        {
            let trimmed = raw_path.trim();
            if trimmed.contains('\\') {
                let clean = trimmed.replace('\\', "/");
                let mut cursor = clean.as_str();
                while let Some((parent, _)) = cursor.rsplit_once('/') {
                    if parent.is_empty() {
                        break;
                    }
                    if let Some(count) = dir_counts.get_mut(parent) {
                        *count += 1;
                    } else {
                        dir_counts.insert(std::borrow::Cow::Owned(parent.to_string()), 1);
                    }
                    cursor = parent;
                }
            } else {
                let mut cursor = trimmed;
                while let Some((parent, _)) = cursor.rsplit_once('/') {
                    if parent.is_empty() {
                        break;
                    }
                    *dir_counts
                        .entry(std::borrow::Cow::Borrowed(parent))
                        .or_insert(0) += 1;
                    cursor = parent;
                }
            }
        }
        let fq = folder_q.trim().trim_end_matches('/');
        let mut dir_lower_buf = String::new();
        let mut scored_dirs: Vec<(i32, std::borrow::Cow<'_, str>, usize)> =
            Vec::with_capacity(dir_counts.len());
        for (dir, count) in dir_counts {
            let depth_penalty = (dir.bytes().filter(|&b| b == b'/').count() as i32) * 3;
            let base_score = if fq.is_empty() {
                100 - depth_penalty
            } else {
                dir_lower_buf.clear();
                dir_lower_buf.push_str(dir.as_ref());
                dir_lower_buf.make_ascii_lowercase();
                let base_lower = dir_lower_buf
                    .rsplit('/')
                    .next()
                    .unwrap_or(dir_lower_buf.as_str());
                let s = score_file_match(&dir_lower_buf, base_lower, fq);
                if s < 0 { -1 } else { s + 900 - depth_penalty }
            };
            if base_score >= 0 {
                scored_dirs.push((base_score, dir, count));
            }
        }
        let dir_cmp = |a: &(i32, std::borrow::Cow<'_, str>, usize),
                       b: &(i32, std::borrow::Cow<'_, str>, usize)| {
            b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1))
        };
        if scored_dirs.len() > max_items {
            scored_dirs.select_nth_unstable_by(max_items, dir_cmp);
            scored_dirs.truncate(max_items);
        }
        scored_dirs.sort_by(dir_cmp);
        return scored_dirs
            .into_iter()
            .map(|(score, dir, count)| {
                let dir_owned = dir.into_owned();
                let file_label = if count == 1 {
                    "1 file".to_string()
                } else {
                    format!("{count} files")
                };
                MentionCandidateView {
                    key: format!("folder::{dir_owned}"),
                    kind: "folder".into(),
                    token_label: format!("@folder:{dir_owned}"),
                    title: format!("{dir_owned}/"),
                    subtitle: file_label,
                    file_path: dir_owned,
                    git_status: String::new(),
                    score,
                }
            })
            .collect();
    }

    // Explicit `@web:https://...` or `@https://...` external HTTPS URL reference chip (zero SSRF)
    let raw_web_candidate = raw_trimmed_query
        .strip_prefix("web:")
        .or_else(|| raw_trimmed_query.strip_prefix("WEB:"))
        .map(str::trim)
        .unwrap_or(raw_trimmed_query);
    if is_valid_https_reference_url(raw_web_candidate) {
        let clean_url = raw_web_candidate.to_string();
        let short_label = short_web_url_label(&clean_url);
        out.push(MentionCandidateView {
            key: format!("web::{clean_url}"),
            kind: "web".into(),
            token_label: format!("@web:{clean_url}"),
            title: short_label,
            subtitle: clean_url.clone(),
            file_path: clean_url,
            git_status: "HTTPS".into(),
            score: 1080,
        });
        out.truncate(max_items);
        return out;
    }

    if !path_rules.is_empty() {
        let rule_query = q.strip_prefix("rule:");
        let mut rule_candidates: Vec<MentionCandidateView> = Vec::new();
        for rule in path_rules {
            let name_lower = rule.name.to_ascii_lowercase();
            let desc_lower = rule.description.to_ascii_lowercase();
            let full_slug = format!("rule:{name_lower}");
            let score = if let Some(rq) = rule_query {
                if rq.is_empty() {
                    1030
                } else if name_lower == rq {
                    1060
                } else if name_lower.starts_with(rq) {
                    1045
                } else if name_lower.contains(rq) || desc_lower.contains(rq) {
                    1025
                } else {
                    -1
                }
            } else if q.is_empty() {
                -1
            } else if "rule:".starts_with(&q) || full_slug.starts_with(&q) {
                1015
            } else if name_lower == q {
                950
            } else if name_lower.starts_with(&q) {
                940
            } else if full_slug.contains(&q) {
                930
            } else {
                -1
            };
            if score >= 0 {
                let token = format!("@rule:{}", rule.name);
                let subtitle = if !rule.description.trim().is_empty() {
                    rule.description.trim().to_string()
                } else {
                    format!("{} · {}", rule.trigger_label, rule.relative_path)
                };
                rule_candidates.push(MentionCandidateView {
                    key: format!("rule::{}", rule.relative_path),
                    kind: "path_rule".into(),
                    token_label: token.clone(),
                    title: token,
                    subtitle,
                    file_path: rule.relative_path.clone(),
                    git_status: rule.trigger_label.clone(),
                    score,
                });
            }
        }
        rule_candidates.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.title.cmp(&b.title)));
        out.extend(rule_candidates);
    }

    if !workspace_peers.is_empty() {
        let mut peer_candidates: Vec<MentionCandidateView> = Vec::new();
        for peer in workspace_peers {
            let slug = peer
                .handle
                .trim()
                .trim_start_matches('@')
                .to_ascii_lowercase();
            if slug.is_empty() {
                continue;
            }
            let title_lower = peer.title.to_ascii_lowercase();
            let score = if q.is_empty() {
                992
            } else if slug == q {
                1040
            } else if slug.starts_with(&q) {
                1020
            } else if slug.contains(&q) || title_lower.contains(&q) {
                995
            } else {
                -1
            };
            if score >= 0 {
                let token = format!("@{slug}");
                peer_candidates.push(MentionCandidateView {
                    key: format!("peer::{slug}"),
                    kind: "workspace_peer".into(),
                    token_label: token.clone(),
                    title: token,
                    subtitle: format!("{} · {}", peer.title, peer.status_label),
                    file_path: String::new(),
                    git_status: String::new(),
                    score,
                });
            }
        }
        let all_score = if q.is_empty() {
            988
        } else if "all" == q {
            1035
        } else if "all".starts_with(&q) || "broadcast".contains(&q) {
            1010
        } else {
            -1
        };
        if all_score >= 0 {
            peer_candidates.push(MentionCandidateView {
                key: "peer::all".into(),
                kind: "workspace_peer".into(),
                token_label: "@all".into(),
                title: "@all".into(),
                subtitle: "Broadcast to all peers in this group".into(),
                file_path: String::new(),
                git_status: String::new(),
                score: all_score,
            });
        }
        peer_candidates.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.title.cmp(&b.title)));
        out.extend(peer_candidates);
    }

    for (key, kind, token, subtitle, base_order) in [
        (
            "builtin_working_diff",
            "git_diff",
            "@working-diff",
            "Working Tree Diff",
            980i32,
        ),
        (
            "builtin_staged_diff",
            "staged",
            "@staged-diff",
            "Staged Diff",
            970i32,
        ),
        (
            "builtin_terminal",
            "terminal",
            "@terminal",
            "Active Terminal Output",
            960i32,
        ),
        (
            "builtin_folder",
            "folder_hint",
            "@folder:",
            "Workspace Folder Tree",
            956i32,
        ),
        (
            "builtin_pr",
            "pr",
            "@pr",
            "Active GitHub Pull Request",
            954i32,
        ),
        (
            "builtin_web",
            "web_hint",
            "@web:https://",
            "Reference an https:// URL",
            952i32,
        ),
    ] {
        let token_slug = token.trim_start_matches('@').trim_end_matches(':');
        let matched_score = if q.is_empty() {
            base_order
        } else if token_slug.starts_with(&q)
            || (kind == "web_hint"
                && ("web".starts_with(&q) || "https".starts_with(&q) || q.starts_with("web:")))
            || (kind == "folder_hint" && ("folder".starts_with(&q) || "dir".starts_with(&q)))
            || (kind == "pr" && ("pr".starts_with(&q) || "pull".starts_with(&q)))
        {
            base_order + 20
        } else if token_slug.contains(&q) || subtitle.to_ascii_lowercase().contains(&q) {
            base_order - 20
        } else {
            -1
        };
        if matched_score >= 0 {
            let display_title = match kind {
                "folder_hint" => "@folder",
                "web_hint" => "@web",
                _ => token,
            };
            out.push(MentionCandidateView {
                key: key.into(),
                kind: kind.into(),
                token_label: token.into(),
                title: display_title.into(),
                subtitle: subtitle.into(),
                file_path: String::new(),
                git_status: String::new(),
                score: matched_score,
            });
        }
    }

    let remaining_slots = max_items.saturating_sub(out.len());
    if remaining_slots == 0 {
        out.truncate(max_items);
        return out;
    }

    let git_status_map: HashMap<&str, &str> = git_files
        .iter()
        .map(|(p, st)| (p.as_str(), st.as_str()))
        .collect();

    let total_input_files = workspace_files.len().saturating_add(git_files.len());
    let mut seen_paths: HashSet<&str> = HashSet::with_capacity(total_input_files);
    let mut scored_files: Vec<(i32, &str, &str)> = Vec::new();
    let mut lower_buf = String::new();

    for raw_path in workspace_files
        .iter()
        .chain(git_files.iter().map(|(p, _)| p))
    {
        let clean = raw_path.trim();
        if clean.is_empty() || !seen_paths.insert(clean) {
            continue;
        }
        let mut score = if q.is_empty() {
            10
        } else {
            lower_buf.clear();
            lower_buf.push_str(clean);
            lower_buf.make_ascii_lowercase();
            let trimmed_lower = lower_buf.trim_end_matches(['/', '\\']);
            let base_lower = trimmed_lower
                .rsplit(['/', '\\'])
                .next()
                .unwrap_or(trimmed_lower);
            score_file_match(&lower_buf, base_lower, &q)
        };
        if score < 0 {
            continue;
        }
        let git_status = git_status_map.get(clean).copied().unwrap_or("");
        if !git_status.is_empty() {
            score += 12;
        }
        scored_files.push((score, clean, git_status));
    }

    let file_cmp =
        |a: &(i32, &str, &str), b: &(i32, &str, &str)| b.0.cmp(&a.0).then_with(|| a.1.cmp(b.1));
    if scored_files.len() > remaining_slots {
        scored_files.select_nth_unstable_by(remaining_slots, file_cmp);
        scored_files.truncate(remaining_slots);
    }
    scored_files.sort_by(file_cmp);

    out.extend(scored_files.into_iter().map(|(score, clean, git_status)| {
        let base = basename_of_path(clean);
        let subtitle = clean
            .rsplit_once('/')
            .map(|(dir, _)| dir.to_string())
            .unwrap_or_default();
        MentionCandidateView {
            key: format!("file::{clean}"),
            kind: "file".into(),
            token_label: format!("@{base}"),
            title: base,
            subtitle,
            file_path: clean.to_string(),
            git_status: git_status.to_string(),
            score,
        }
    }));
    out.truncate(max_items);
    out
}
