//! Wire types for the Orbit Skills Ecosystem & Managed Skills CRUD manager.

use serde::{Deserialize, Serialize};

/// Discovery source / ownership origin of a `SKILL.md` skill.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SkillSource {
    OrbitUser,
    OrbitProject,
    ClaudeUser,
    ClaudeProject,
    CodexUser,
    AntigravityUser,
    Builtin,
}

impl SkillSource {
    /// Stable lowercase identifier used in skill IDs and wire projections.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::OrbitUser => "orbit_user",
            Self::OrbitProject => "orbit_project",
            Self::ClaudeUser => "claude_user",
            Self::ClaudeProject => "claude_project",
            Self::CodexUser => "codex_user",
            Self::AntigravityUser => "antigravity_user",
            Self::Builtin => "builtin",
        }
    }

    /// Whether skills from this source are directly editable and deletable by Orbit.
    pub const fn is_editable(self) -> bool {
        matches!(self, Self::OrbitUser | Self::OrbitProject)
    }
}

/// Target storage scope when creating, editing, or importing an Orbit-managed skill.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SkillWriteScope {
    User,
    Project,
}

/// Unified metadata projection for any discovered or managed `SKILL.md` skill on a host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManagedSkillRecord {
    pub id: String,
    pub slug: String,
    pub name: String,
    pub description: String,
    pub source: SkillSource,
    pub path: String,
    pub enabled: bool,
    pub editable: bool,
    #[serde(default)]
    pub triggers: Vec<String>,
    #[serde(default)]
    pub allowed_tools: Vec<String>,
    #[serde(default)]
    pub has_scripts: bool,
    #[serde(default)]
    pub has_references: bool,
    #[serde(default)]
    pub approx_tokens: u32,
    #[serde(default)]
    pub updated_at_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub argument_hint: Option<String>,
    #[serde(default)]
    pub is_command: bool,
}

/// Strip optional YAML frontmatter (`---\n...\n---`) from a Markdown command template
/// and substitute `$1`..`$9` positional arguments as well as `$ARGUMENTS` placeholders cleanly.
///
/// Security invariant: NEVER executes shell subcommands (`` !`cmd` `` is left verbatim as inert text).
/// If the template contains neither `$ARGUMENTS` nor `$1`..`$9` and `arguments` is non-empty,
/// appends the trimmed arguments after a blank line so caller arguments are never dropped.
pub fn expand_command_arguments(template_content: &str, arguments: &str) -> String {
    expand_command_template(template_content, arguments)
}

/// Scope of workspace Git changes to bundle for a `/review` invocation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ReviewDiffScope {
    /// Inspect uncommitted changes if the working tree is dirty; otherwise diff `HEAD` against base branch.
    #[default]
    Smart,
    /// Working tree + staged + untracked summary.
    Uncommitted,
    /// Staged (`git diff --cached`) changes only.
    Staged,
    /// Merge-base diff against `base_ref` (or repository default base branch when `None`).
    BaseBranch {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        base_ref: Option<String>,
    },
    /// Changes introduced by a single commit SHA.
    Commit { sha: String },
}

impl ReviewDiffScope {
    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::Smart => "smart",
            Self::Uncommitted => "uncommitted",
            Self::Staged => "staged",
            Self::BaseBranch { .. } => "base_branch",
            Self::Commit { .. } => "commit",
        }
    }
}

/// Optional structured server-side slash command / skill / review invocation attached to
/// [`crate::CreateAgentRequest`] or [`crate::SendPromptRequest`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct SlashCommandInvocation {
    /// Managed command ID (e.g. `claude_project:cmd:ops:deploy`) to read and expand on the daemon.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command_skill_id: Option<String>,
    /// Raw argument string typed after `/<command>`.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub command_args: String,
    /// Invoked skill IDs or slugs (daemon injects `<SKILL_INSTRUCTIONS>` when stored in Orbit/provider-blind roots).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub skill_ids: Vec<String>,
    /// Optional server-assembled 48 KiB structured review diff bundle scope.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub review_scope: Option<ReviewDiffScope>,
}

/// Tokenize a command argument string into positional arguments (`$1`..`$9`), honoring single
/// quotes, double quotes, and `\` escapes without invoking a shell.
pub fn split_command_positional_args(arguments: &str) -> Vec<String> {
    let mut args = Vec::new();
    let mut current = String::new();
    let mut in_token = false;
    let mut quote: Option<char> = None;
    let mut chars = arguments.chars().peekable();

    while let Some(ch) = chars.next() {
        match quote {
            Some('\'') => {
                if ch == '\'' {
                    quote = None;
                } else {
                    current.push(ch);
                }
            }
            Some('"') => {
                if ch == '"' {
                    quote = None;
                } else if ch == '\\' {
                    if let Some(&next) = chars.peek()
                        && matches!(next, '"' | '\\' | '$')
                    {
                        current.push(next);
                        let _ = chars.next();
                    } else {
                        current.push(ch);
                    }
                } else {
                    current.push(ch);
                }
            }
            _ => {
                if ch.is_whitespace() {
                    if in_token {
                        args.push(std::mem::take(&mut current));
                        in_token = false;
                    }
                } else if ch == '\'' || ch == '"' {
                    in_token = true;
                    quote = Some(ch);
                } else if ch == '\\' {
                    in_token = true;
                    if let Some(next) = chars.next() {
                        current.push(next);
                    } else {
                        current.push('\\');
                    }
                } else {
                    in_token = true;
                    current.push(ch);
                }
            }
        }
    }
    if in_token {
        args.push(current);
    }
    args
}

/// Expand a Markdown command template with `$1`..`$9` positional tokens and `$ARGUMENTS`.
pub fn expand_command_template(template_content: &str, arguments: &str) -> String {
    let normalized = template_content
        .strip_prefix('\u{feff}')
        .unwrap_or(template_content);
    let body = if let Some(rest) = normalized
        .strip_prefix("---\n")
        .or_else(|| normalized.strip_prefix("---\r\n"))
    {
        let mut offset = 0usize;
        let mut body_start = None;
        for line in rest.split_inclusive('\n') {
            let stripped = line.trim_end_matches(['\r', '\n']);
            if stripped == "---" || stripped == "..." {
                body_start = Some(offset + line.len());
                break;
            }
            offset += line.len();
        }
        body_start.map_or(normalized, |start| &rest[start..])
    } else {
        normalized
    };

    let clean_body = body.trim();
    let clean_args = arguments.trim();
    let positional = split_command_positional_args(clean_args);

    let has_all_placeholder = clean_body.contains("$ARGUMENTS");
    let mut has_positional_placeholder = false;
    for idx in 1..=9u8 {
        let marker = format!("${idx}");
        if clean_body.contains(&marker) {
            has_positional_placeholder = true;
            break;
        }
    }

    if has_all_placeholder || has_positional_placeholder {
        let mut out = String::with_capacity(clean_body.len() + clean_args.len() + 16);
        let bytes = clean_body.as_bytes();
        let mut i = 0usize;
        while i < bytes.len() {
            if bytes[i] == b'$' {
                if clean_body[i..].starts_with("$ARGUMENTS") {
                    out.push_str(clean_args);
                    i += "$ARGUMENTS".len();
                    continue;
                }
                if i + 1 < bytes.len() && (b'1'..=b'9').contains(&bytes[i + 1]) {
                    let next_is_digit = i + 2 < bytes.len() && bytes[i + 2].is_ascii_digit();
                    if !next_is_digit {
                        let slot = usize::from(bytes[i + 1] - b'1');
                        if let Some(val) = positional.get(slot) {
                            out.push_str(val);
                        }
                        i += 2;
                        continue;
                    }
                }
            }
            if let Some(ch) = clean_body[i..].chars().next() {
                out.push(ch);
                i += ch.len_utf8();
            } else {
                break;
            }
        }
        out.trim().to_string()
    } else if clean_args.is_empty() {
        clean_body.to_string()
    } else if clean_body.is_empty() {
        clean_args.to_string()
    } else {
        format!("{clean_body}\n\n{clean_args}")
    }
}

/// Returns `true` when a workspace-relative path matches sensitive secret/credential patterns
/// that must NEVER be auto-inlined by project command `@file` template expansion.
pub fn is_blocked_template_secret_path(rel_path: &str) -> bool {
    let normalized = rel_path.trim().replace('\\', "/");
    if normalized.is_empty() || normalized.starts_with('/') || normalized.contains("..") {
        return true;
    }
    let lower = normalized.to_ascii_lowercase();
    for seg in lower.split('/').filter(|s| !s.is_empty()) {
        if seg == ".git"
            || seg == ".ssh"
            || seg == ".aws"
            || seg == ".gnupg"
            || seg == ".env"
            || seg.starts_with(".env.")
            || seg.ends_with(".pem")
            || seg.ends_with(".key")
            || seg.ends_with(".p12")
            || seg.ends_with(".pfx")
            || seg.ends_with(".keystore")
            || seg.starts_with("id_rsa")
            || seg.starts_with("id_ed25519")
            || seg.starts_with("id_ecdsa")
            || seg.contains("credentials")
            || seg.contains("secret")
            || seg == ".npmrc"
            || seg == ".pypirc"
            || seg == ".netrc"
        {
            return true;
        }
    }
    false
}

/// Extract bounded `@relative/path` file tokens referenced inside an expanded command template.
pub fn extract_template_file_refs(expanded: &str) -> Vec<String> {
    let mut out = Vec::new();
    for raw_tok in expanded.split_whitespace() {
        let trimmed = raw_tok.trim_matches(|c: char| {
            matches!(c, ',' | ';' | ')' | '(' | '[' | ']' | '`' | '"' | '\'')
        });
        let Some(after_at) = trimmed.strip_prefix('@') else {
            continue;
        };
        if after_at.is_empty()
            || after_at.contains("://")
            || after_at.starts_with("folder:")
            || after_at.starts_with("web:")
            || after_at.starts_with("pr")
            || after_at == "working-diff"
            || after_at == "staged-diff"
            || after_at == "terminal"
            || after_at == "all"
        {
            continue;
        }
        // Require either a path separator or a file extension so `@username` prose isn't treated as a file.
        if !(after_at.contains('/') || after_at.contains('.')) {
            continue;
        }
        if !after_at
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '.' | '_' | '-'))
        {
            continue;
        }
        if is_blocked_template_secret_path(after_at) {
            continue;
        }
        let s = after_at.to_string();
        if !out.contains(&s) {
            out.push(s);
            if out.len() >= 8 {
                break;
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expand_command_template_supports_positional_and_leaves_shell_bang_inert() {
        let tpl =
            "---\ndescription: Deploy\n---\nDeploy `$1` tag `$2` (all: `$ARGUMENTS`) !`rm -rf /`";
        let out = expand_command_template(tpl, "staging \"v1.2.0-rc1\"");
        assert_eq!(
            out,
            "Deploy `staging` tag `v1.2.0-rc1` (all: `staging \"v1.2.0-rc1\"`) !`rm -rf /`"
        );
    }

    #[test]
    fn template_file_refs_blocks_secrets_and_extracts_safe_workspace_files() {
        assert!(is_blocked_template_secret_path(".env"));
        assert!(is_blocked_template_secret_path("config/.env.production"));
        assert!(is_blocked_template_secret_path("certs/server.pem"));
        assert!(is_blocked_template_secret_path(".git/config"));
        assert!(is_blocked_template_secret_path("../outside.txt"));
        assert!(!is_blocked_template_secret_path("src/auth/mod.rs"));

        let refs = extract_template_file_refs(
            "Audit @src/auth/mod.rs and @.env and @.git/config plus @Cargo.toml for @alice",
        );
        assert_eq!(refs, vec!["src/auth/mod.rs", "Cargo.toml"]);
    }
}
