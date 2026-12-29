//! Core wire types, state machines, timeline events, git/worktree models, orchestration models, and binary terminal framing.

pub mod accounts;
pub mod acp;
pub mod agent;
pub mod artifacts;
pub mod binary_tlv;
pub mod browser;
pub mod git_collab;
pub mod goals;
pub mod guardian;
pub mod handoff;
pub mod hooks;
pub mod im_channels;
pub mod instructions;
pub mod lsp;
pub mod mcp_servers;
pub mod media;
pub mod orchestration;
pub mod permission_rules;
pub mod plan_approval;
pub mod plugins;
pub mod push;
pub mod router;
pub mod routing;
pub mod rules;
pub mod runtime_notice;
pub mod side_question;
pub mod skills;
pub mod timeline;
pub mod timers;
pub mod triggers;
pub mod ui_prefs;
pub mod usage;
pub mod voice;
pub mod wire;
pub mod workflows;
pub mod workspace;

pub use accounts::*;
pub use acp::*;
pub use agent::*;
pub use artifacts::*;
pub use binary_tlv::*;
pub use browser::*;
pub use git_collab::*;
pub use goals::*;
pub use guardian::*;
pub use handoff::*;
pub use hooks::*;
pub use im_channels::*;
pub use instructions::*;
pub use lsp::*;
pub use mcp_servers::*;
pub use media::*;
pub use orchestration::*;
pub use permission_rules::*;
pub use plan_approval::*;
pub use plugins::*;
pub use push::*;
pub use router::*;
pub use routing::*;
pub use rules::*;
pub use runtime_notice::*;
pub use side_question::*;
pub use skills::*;
pub use timeline::*;
pub use timers::*;
pub use triggers::*;
pub use ui_prefs::*;
pub use usage::*;
pub use voice::*;
pub use wire::*;
pub use workflows::*;
pub use workspace::*;

pub const PROTOCOL_VERSION: u32 = 4;

/// Canonical default GitHub repository (`owner/repo`) for Orbit releases, self-updates,
/// and remote installer bootstrapping.
///
/// Forks and organizations can override this in one place at runtime or compile time via
/// `ORBIT_GITHUB_REPO=owner/repo` (validated by [`configured_github_repo`]).
pub const DEFAULT_GITHUB_REPO: &str = "danielgaoyy/orbit";

/// Validate a GitHub `owner/repo` slug against strict safe ASCII characters
/// (`^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$`), rejecting `.` segments, `..` traversal,
/// extra slashes, whitespace, or shell/URL injection characters.
pub fn is_valid_github_repo(raw: &str) -> bool {
    let Some((owner, repo)) = raw.split_once('/') else {
        return false;
    };
    if owner.is_empty() || repo.is_empty() || owner.len() > 100 || repo.len() > 100 {
        return false;
    }
    if owner == "." || repo == "." || owner.contains("..") || repo.contains("..") {
        return false;
    }
    let is_safe_segment = |part: &str| {
        part.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    };
    is_safe_segment(owner) && is_safe_segment(repo)
}

pub(crate) fn resolve_github_repo_from(
    runtime_env: Option<&str>,
    compile_env: Option<&str>,
) -> String {
    if let Some(val) = runtime_env
        && is_valid_github_repo(val)
    {
        return val.to_string();
    }
    if let Some(val) = compile_env
        && is_valid_github_repo(val)
    {
        return val.to_string();
    }
    DEFAULT_GITHUB_REPO.to_string()
}

/// Resolve the configured GitHub repository (`owner/repo`) for release downloads and updates.
///
/// Precedence:
/// 1. Runtime `ORBIT_GITHUB_REPO` environment variable (if strictly valid).
/// 2. Compile-time `option_env!("ORBIT_GITHUB_REPO")` (if strictly valid).
/// 3. [`DEFAULT_GITHUB_REPO`] (`"danielgaoyy/orbit"`).
pub fn configured_github_repo() -> String {
    let runtime = std::env::var("ORBIT_GITHUB_REPO").ok();
    resolve_github_repo_from(runtime.as_deref(), option_env!("ORBIT_GITHUB_REPO"))
}

pub(crate) fn wire_is_false(v: &bool) -> bool {
    !*v
}

#[cfg(test)]
mod tests;
