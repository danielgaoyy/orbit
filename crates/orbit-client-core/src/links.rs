//! Unified Link Security Router, Workspace File-Link Parser, and Inline Artifact Directive Kernel.
//!
//! Consolidates link classification & parsing previously duplicated across:
//! - Desktop (`apps/desktop/src/lib/file-links.ts`, `inline-mentions.ts`, `inline-artifact-directives.ts`)
//! - Apple (`OrbitTerminalMathAndExternalLinkLogic.swift::OrbitExternalLinkLogic`)
//! - Android & HarmonyOS link routers.

use std::collections::HashMap;
use std::net::{Ipv4Addr, Ipv6Addr};

use serde::{Deserialize, Serialize};

const DANGEROUS_SCHEMES: &[&str] = &[
    "javascript",
    "data",
    "vbscript",
    "blob",
    "file",
    "about",
    "intent",
    "content",
    "android.resource",
    "android-app",
    "applescript",
    "smb",
    "afp",
    "ssh",
    "sftp",
    "telnet",
    "vnc",
    "rdp",
    "ftp",
    "ftps",
    "itms-services",
    "x-man-page",
    "help",
    "orbit",
    "nfs",
    "cifs",
    "ldap",
    "ldaps",
    "dict",
    "jar",
    "view-source",
    "ms-msdt",
    "search-ms",
];

const INTERNAL_OR_EDITOR_SCHEMES: &[&str] = &[
    "orbit-link",
    "orbit-math",
    "vscode",
    "vscode-insiders",
    "cursor",
    "zed",
];

const SAFE_AUTHORITY_NON_WEB_SCHEMES: &[&str] = &[
    "facetime",
    "facetime-audio",
    "maps",
    "calshow",
    "slack",
    "xcode",
    "linear",
    "notion",
    "figma",
    "github-mac",
    "x-github-client",
    "discord",
    "zoommtg",
    "zoomus",
    "msteams",
    "tg",
    "whatsapp",
    "signal",
    "obsidian",
    "raycast",
    "things",
    "bear",
    "craftdocs",
    "itms-apps",
    "spotify",
    "music",
    "podcasts",
    "shortcuts",
    "notes",
    "reminders",
    "lark",
    "feishu",
    "dingtalk",
    "weixin",
    "wechat",
];

const OPAQUE_SAFE_NON_WEB_SCHEMES: &[&str] = &[
    "mailto",
    "tel",
    "sms",
    "smsto",
    "facetime",
    "facetime-audio",
    "geo",
    "calshow",
    "maps",
];

const DISALLOWED_ORBIT_LINK_SCHEMES: &[&str] = &["javascript", "data", "vbscript", "blob", "about"];

const EDITOR_FILE_SCHEMES: &[&str] = &["vscode", "vscode-insiders", "zed", "cursor"];

/// Security classification for external URL launches (Apple / Mobile / Desktop parity).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExternalLinkClassification {
    Unsupported,
    PublicWeb,
    LocalOrPrivateWeb,
    NonWebScheme,
}

/// Extract a valid RFC 3986 URL scheme (`len >= 2` so Windows drive letters like `C:\` return `None`).
pub fn extract_valid_scheme(raw_url: &str) -> Option<String> {
    let trimmed = raw_url.trim();
    let colon_idx = trimmed.find(':')?;
    let scheme = &trimmed[..colon_idx];
    if scheme.len() <= 1 {
        return None;
    }
    let bytes = scheme.as_bytes();
    if !bytes[0].is_ascii_alphabetic() {
        return None;
    }
    if !bytes
        .iter()
        .all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'.' | b'-'))
    {
        return None;
    }
    Some(scheme.to_ascii_lowercase())
}

/// True if `raw_url` uses a blocked/dangerous URL scheme (`javascript:`, `data:`, `file:`, `ssh:`, etc.).
pub fn is_dangerous_scheme(raw_url: &str) -> bool {
    extract_valid_scheme(raw_url).is_some_and(|scheme| DANGEROUS_SCHEMES.contains(&scheme.as_str()))
}

/// True strictly for allowlisted safe non-web external schemes (`mailto:`, `tel:`, `slack://`,
/// `linear://`, `lark://`, etc.) while blocking dangerous, internal, and editor file schemes.
pub fn is_safe_non_web_scheme_link(raw_url: &str) -> bool {
    let trimmed = raw_url.trim();
    if trimmed.chars().any(char::is_control) {
        return false;
    }
    let Some(scheme) = extract_valid_scheme(trimmed) else {
        return false;
    };
    if scheme == "http"
        || scheme == "https"
        || DANGEROUS_SCHEMES.contains(&scheme.as_str())
        || INTERNAL_OR_EDITOR_SCHEMES.contains(&scheme.as_str())
    {
        return false;
    }
    let after_colon = &trimmed[scheme.len() + 1..];
    if after_colon.trim().is_empty() {
        return false;
    }
    if let Some(rest) = after_colon.strip_prefix("//") {
        !rest.trim().is_empty() && SAFE_AUTHORITY_NON_WEB_SCHEMES.contains(&scheme.as_str())
    } else {
        OPAQUE_SAFE_NON_WEB_SCHEMES.contains(&scheme.as_str())
    }
}

/// Extract the lowercased, bracket-stripped, trailing-dot-stripped host from a `scheme://...` URL.
pub fn extract_normalized_host(raw_url: &str) -> Option<String> {
    let trimmed = raw_url.trim();
    let idx = trimmed.find("://")?;
    let after_scheme = &trimmed[idx + 3..];
    let authority_end = after_scheme
        .find(['/', '?', '#'])
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..authority_end];
    if authority.is_empty() {
        return None;
    }
    let host_port = match authority.rfind('@') {
        Some(at_idx) => &authority[at_idx + 1..],
        None => authority,
    };
    if host_port.is_empty() {
        return None;
    }
    let raw_host = if let Some(rest) = host_port.strip_prefix('[') {
        let close_idx = rest.find(']')?;
        &rest[..close_idx]
    } else {
        host_port.split(':').next().unwrap_or("")
    };
    let clean = raw_host.trim().trim_end_matches('.').to_ascii_lowercase();
    if clean.is_empty() { None } else { Some(clean) }
}

fn is_private_or_loopback_ipv4(ip: Ipv4Addr) -> bool {
    let [b0, b1, _, _] = ip.octets();
    b0 == 127
        || b0 == 10
        || b0 == 0
        || (b0 == 172 && (16..=31).contains(&b1))
        || (b0 == 192 && b1 == 168)
        || (b0 == 169 && b1 == 254)
        || (b0 == 100 && (64..=127).contains(&b1))
}

fn parse_ipv6_ignoring_zone(raw_host: &str) -> Option<Ipv6Addr> {
    let clean = raw_host.split('%').next().unwrap_or(raw_host);
    clean.parse::<Ipv6Addr>().ok()
}

/// True if `normalized_host` refers to loopback, RFC1918 private LAN, CGNAT/Tailscale,
/// link-local, single-label intranet, `.local`/`.internal`/`.ts.net`, or IPv6 ULA/loopback/
/// link-local/IPv4-mapped private addresses.
pub fn is_loopback_or_private_host(normalized_host: &str) -> bool {
    let host = normalized_host
        .trim()
        .trim_start_matches('[')
        .trim_end_matches(']')
        .trim_end_matches('.')
        .to_ascii_lowercase();
    if host.is_empty() {
        return false;
    }
    if host == "localhost"
        || host.ends_with(".localhost")
        || host.ends_with(".local")
        || host.ends_with(".internal")
        || host.ends_with(".lan")
        || host.ends_with(".home.arpa")
        || host.ends_with(".ts.net")
    {
        return true;
    }
    if !host.contains('.') && !host.contains(':') {
        // Single-label intranet hostname (e.g. `devbox`, `gitlab`, `jira`)
        return true;
    }
    if let Ok(v4) = host.parse::<Ipv4Addr>() {
        return is_private_or_loopback_ipv4(v4);
    }
    if host.contains(':')
        && let Some(v6) = parse_ipv6_ignoring_zone(&host)
    {
        let octets = v6.octets();
        // Unspecified `::`
        if octets.iter().all(|&b| b == 0) {
            return true;
        }
        // Loopback `::1`
        if octets[..15].iter().all(|&b| b == 0) && octets[15] == 1 {
            return true;
        }
        // Unique Local Address `fc00::/7`
        if (octets[0] & 0xFE) == 0xFC {
            return true;
        }
        // Link-Local `fe80::/10`
        if octets[0] == 0xFE && (octets[1] & 0xC0) == 0x80 {
            return true;
        }
        // IPv4-mapped `::ffff:0:0/96`
        let is_v4_mapped =
            octets[..10].iter().all(|&b| b == 0) && octets[10] == 0xFF && octets[11] == 0xFF;
        // Deprecated IPv4-compatible `::/96`
        let is_v4_compat = octets[..12].iter().all(|&b| b == 0);
        if is_v4_mapped || is_v4_compat {
            let mapped = Ipv4Addr::new(octets[12], octets[13], octets[14], octets[15]);
            return is_private_or_loopback_ipv4(mapped);
        }
        return false;
    }
    false
}

/// Classify an untrusted URL for external link routing (`PublicWeb` / `LocalOrPrivateWeb` /
/// `NonWebScheme` / `Unsupported`).
pub fn classify_external_link(raw_url: &str) -> ExternalLinkClassification {
    let trimmed = raw_url.trim();
    if trimmed.is_empty() || trimmed.chars().any(char::is_control) {
        return ExternalLinkClassification::Unsupported;
    }
    let Some(scheme) = extract_valid_scheme(trimmed) else {
        return ExternalLinkClassification::Unsupported;
    };
    if DANGEROUS_SCHEMES.contains(&scheme.as_str())
        || INTERNAL_OR_EDITOR_SCHEMES.contains(&scheme.as_str())
    {
        return ExternalLinkClassification::Unsupported;
    }
    if scheme == "http" || scheme == "https" {
        let Some(host) = extract_normalized_host(trimmed) else {
            return ExternalLinkClassification::Unsupported;
        };
        return if is_loopback_or_private_host(&host) {
            ExternalLinkClassification::LocalOrPrivateWeb
        } else {
            ExternalLinkClassification::PublicWeb
        };
    }
    if is_safe_non_web_scheme_link(trimmed) {
        ExternalLinkClassification::NonWebScheme
    } else {
        ExternalLinkClassification::Unsupported
    }
}

/// Strictly validates external `https://` reference URLs (Composer `@web` mentions, PR links,
/// MCP sandbox external URLs):
/// - Must start with `https://` (case-insensitive)
/// - Must contain no whitespace or control characters
/// - Must contain no embedded userinfo (`user:pass@`)
/// - Must have a non-empty dotted hostname (or bracketed IPv6) with valid optional port
pub fn is_valid_https_reference_url(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.len() <= 8 || trimmed.len() > 2048 {
        return false;
    }
    if trimmed.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return false;
    }
    let Some(prefix) = trimmed.get(..8) else {
        return false;
    };
    if !prefix.eq_ignore_ascii_case("https://") {
        return false;
    }
    let after_scheme = &trimmed[8..];
    let authority_end = after_scheme
        .find(['/', '?', '#'])
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..authority_end];
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    let (host, port_opt) = if let Some(rest) = authority.strip_prefix('[') {
        let Some(close_idx) = rest.find(']') else {
            return false;
        };
        let ipv6_host = &rest[..close_idx];
        if ipv6_host.parse::<Ipv6Addr>().is_err() {
            return false;
        }
        let trailing = &rest[close_idx + 1..];
        if trailing.is_empty() {
            (ipv6_host, None)
        } else if let Some(p) = trailing.strip_prefix(':') {
            (ipv6_host, Some(p))
        } else {
            return false;
        }
    } else if let Some((h, p)) = authority.rsplit_once(':') {
        (h, Some(p))
    } else {
        (authority, None)
    };

    if let Some(port_str) = port_opt
        && (port_str.is_empty() || port_str.parse::<u16>().ok().filter(|&p| p > 0).is_none())
    {
        return false;
    }
    if host.is_empty() || host.starts_with('.') || host.ends_with('.') || host.contains("..") {
        return false;
    }
    if !host.contains(':') && !host.contains('.') {
        return false;
    }
    if !host.contains(':')
        && !host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.')
    {
        return false;
    }
    true
}

/// Normalized `(start_line, end_line)` pair (always 1-based, ascending, with `end_line = None` when equal).
pub fn normalize_line_range(
    start_line: Option<u32>,
    end_line: Option<u32>,
) -> (Option<u32>, Option<u32>) {
    let start = start_line.filter(|&n| n > 0);
    let end = end_line.filter(|&n| n > 0);
    match (start, end) {
        (None, Some(e)) => (Some(e), None),
        (None, None) => (None, None),
        (Some(s), None) => (Some(s), None),
        (Some(s), Some(e)) if e == s => (Some(s), None),
        (Some(s), Some(e)) if e > s => (Some(s), Some(e)),
        (Some(s), Some(e)) => (Some(e), Some(s)),
    }
}

/// Format a normalized line range into `L10` or `L10–25`.
pub fn format_line_range_label(start_line: Option<u32>, end_line: Option<u32>) -> Option<String> {
    let (s, e) = normalize_line_range(start_line, end_line);
    let start = s?;
    match e {
        Some(end) if end > start => Some(format!("L{start}–{end}")),
        _ => Some(format!("L{start}")),
    }
}

/// Parsed Markdown / UI link destination matching Desktop `file-links.ts::OrbitLinkTarget`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum OrbitLinkTargetView {
    Anchor {
        fragment: String,
    },
    External {
        url: String,
    },
    Browser {
        url: String,
    },
    File {
        raw_path: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        start_line: Option<u32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        end_line: Option<u32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        column: Option<u32>,
    },
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn safe_percent_decode(input: &str) -> String {
    if !input.contains('%') {
        return input.to_string();
    }
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| input.to_string())
}

fn parse_pos_u32(s: &str) -> Option<u32> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<u32>().ok().filter(|&n| n > 0)
}

fn parse_line_col_token(tok: &str) -> Option<(u32, Option<u32>)> {
    let clean = tok.trim();
    let rest = clean
        .strip_prefix('L')
        .or_else(|| clean.strip_prefix('l'))
        .unwrap_or(clean);
    if let Some(sep_idx) = rest.find(['C', 'c', ':']) {
        let line = parse_pos_u32(&rest[..sep_idx])?;
        let col = parse_pos_u32(&rest[sep_idx + 1..])?;
        Some((line, Some(col)))
    } else {
        Some((parse_pos_u32(rest)?, None))
    }
}

fn parse_line_hash(raw_hash: &str) -> Option<(Option<u32>, Option<u32>, Option<u32>)> {
    let hash = raw_hash.strip_prefix('#').unwrap_or(raw_hash).trim();
    if hash.is_empty() {
        return None;
    }
    if let Some(dash_idx) = hash.find(['-', '–', '—']) {
        let dash_len = hash[dash_idx..].chars().next().map_or(1, char::len_utf8);
        let lhs = &hash[..dash_idx];
        let rhs = &hash[dash_idx + dash_len..];
        let (s, col) = parse_line_col_token(lhs)?;
        let (e, _) = parse_line_col_token(rhs)?;
        let (ns, ne) = normalize_line_range(Some(s), Some(e));
        return Some((ns, ne, col));
    }
    let (s, col) = parse_line_col_token(hash)?;
    Some((Some(s), None, col))
}

fn strip_path_line_suffix(raw_path: &str) -> (String, Option<u32>, Option<u32>, Option<u32>) {
    if let Some(hash_idx) = raw_path.find('#')
        && hash_idx > 0
    {
        let base = &raw_path[..hash_idx];
        let frag = &raw_path[hash_idx + 1..];
        let (clean_base, bs, be, bc) = strip_path_line_suffix(base);
        if let Some((hs, he, hc)) = parse_line_hash(frag) {
            return (clean_base, hs, he, hc);
        }
        return (clean_base, bs, be, bc);
    }

    // Try `:L?10(:5)?[-–—]L?25(:12)?`
    if let Some(dash_idx) = raw_path.rfind(['-', '–', '—']) {
        let dash_len = raw_path[dash_idx..]
            .chars()
            .next()
            .map_or(1, char::len_utf8);
        let before_dash = raw_path[..dash_idx].trim_end();
        let after_dash = raw_path[dash_idx + dash_len..].trim_start();
        if let Some((end_line, _)) = parse_line_col_token(after_dash) {
            // Find the colon starting the start_line token before the dash (supporting `:line` and `:line:col`)
            if let Some(last_colon) = before_dash.rfind(':') {
                let tail1 = &before_dash[last_colon + 1..];
                if let Some((s1, None)) = parse_line_col_token(tail1) {
                    // Check if preceded by another `:line` (meaning `tail1` is column)
                    let prefix1 = &before_dash[..last_colon];
                    if let Some(prev_colon) = prefix1.rfind(':')
                        && prev_colon > 0
                        && let Some((s0, None)) = parse_line_col_token(&prefix1[prev_colon + 1..])
                    {
                        let path_part = &prefix1[..prev_colon];
                        if !path_part.is_empty() {
                            let (ns, ne) = normalize_line_range(Some(s0), Some(end_line));
                            return (path_part.to_string(), ns, ne, Some(s1));
                        }
                    }
                    if !prefix1.is_empty() {
                        let (ns, ne) = normalize_line_range(Some(s1), Some(end_line));
                        return (prefix1.to_string(), ns, ne, None);
                    }
                }
            }
        }
    }

    // Try `:L?10:5` or `:L?10`
    if let Some(last_colon) = raw_path.rfind(':')
        && last_colon > 0
    {
        let tail = &raw_path[last_colon + 1..];
        let prefix = &raw_path[..last_colon];
        if let Some((n1, None)) = parse_line_col_token(tail) {
            if let Some(prev_colon) = prefix.rfind(':')
                && prev_colon > 0
                && let Some((n0, None)) = parse_line_col_token(&prefix[prev_colon + 1..])
            {
                let path_part = &prefix[..prev_colon];
                if !path_part.is_empty() {
                    return (path_part.to_string(), Some(n0), None, Some(n1));
                }
            }
            if !prefix.is_empty() {
                return (prefix.to_string(), Some(n1), None, None);
            }
        }
    }

    (raw_path.to_string(), None, None, None)
}

fn is_windows_drive_path(s: &str) -> bool {
    let bytes = s.as_bytes();
    bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && matches!(bytes[2], b'\\' | b'/')
}

fn strip_leading_slash_before_windows_drive(path: &str) -> &str {
    if let Some(rest) = path.strip_prefix('/')
        && is_windows_drive_path(rest)
    {
        return rest;
    }
    path
}

fn is_browser_local_host(host: &str) -> bool {
    host == "localhost"
        || host == "127.0.0.1"
        || host == "0.0.0.0"
        || host == "::1"
        || host.ends_with(".localhost")
}

/// Parse any Markdown/UI href into an authoritative [`OrbitLinkTargetView`] (matching Desktop
/// `file-links.ts::parseOrbitLinkTarget` while rejecting control characters and NUL bytes).
pub fn parse_orbit_link_target(raw_href: &str) -> Option<OrbitLinkTargetView> {
    if raw_href.contains('\0') {
        return None;
    }
    let mut trimmed = raw_href.trim().to_string();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.len() >= 8 && trimmed[..8].eq_ignore_ascii_case(r"\\?\UNC\") {
        trimmed = format!("//{}", &trimmed[8..]);
    } else if let Some(rest) = trimmed.strip_prefix(r"\\?\") {
        trimmed = rest.to_string();
    }
    if trimmed.is_empty() {
        return None;
    }

    if let Some(fragment) = trimmed.strip_prefix('#') {
        return Some(OrbitLinkTargetView::Anchor {
            fragment: fragment.to_string(),
        });
    }

    if !is_windows_drive_path(&trimmed)
        && let Some(scheme) = extract_valid_scheme(&trimmed)
    {
        if DISALLOWED_ORBIT_LINK_SCHEMES.contains(&scheme.as_str()) {
            return None;
        }
        if scheme == "mailto" {
            return Some(OrbitLinkTargetView::External { url: trimmed });
        }
        if scheme == "http" || scheme == "https" {
            let host = extract_normalized_host(&trimmed)?;
            return if is_browser_local_host(&host) {
                Some(OrbitLinkTargetView::Browser { url: trimmed })
            } else {
                Some(OrbitLinkTargetView::External { url: trimmed })
            };
        }
        if scheme == "file" {
            let after = trimmed.get(scheme.len() + 1..)?;
            let without_slashes = after.strip_prefix("//").unwrap_or(after);
            let (raw_part, hash_info) = match without_slashes.find('#') {
                Some(idx) => (
                    &without_slashes[..idx],
                    parse_line_hash(&without_slashes[idx + 1..]),
                ),
                None => (without_slashes, None),
            };
            let decoded = safe_percent_decode(raw_part);
            let normalized = if let Some(rest) = decoded.strip_prefix("localhost/") {
                format!("/{rest}")
            } else if decoded.starts_with('/') {
                strip_leading_slash_before_windows_drive(&decoded).to_string()
            } else if !decoded.is_empty() && !is_windows_drive_path(&decoded) {
                format!("//{decoded}")
            } else {
                decoded
            };
            let (path, ps, pe, pc) = strip_path_line_suffix(&normalized);
            if path.is_empty() {
                return None;
            }
            let (start_line, end_line) = normalize_line_range(
                hash_info.and_then(|h| h.0).or(ps),
                hash_info.and_then(|h| h.1).or(pe),
            );
            let column = hash_info.and_then(|h| h.2).or(pc);
            return Some(OrbitLinkTargetView::File {
                raw_path: path,
                start_line,
                end_line,
                column,
            });
        }
        if EDITOR_FILE_SCHEMES.contains(&scheme.as_str()) {
            let after = trimmed.get(scheme.len() + 1..)?.strip_prefix("//")?;
            let (host_and_path, hash_info) = match after.find('#') {
                Some(idx) => (&after[..idx], parse_line_hash(&after[idx + 1..])),
                None => (after, None),
            };
            let slash_idx = host_and_path.find('/')?;
            let authority = &host_and_path[..slash_idx];
            if !authority.eq_ignore_ascii_case("file") {
                return None;
            }
            let mut pathname = safe_percent_decode(&host_and_path[slash_idx..]);
            if pathname.starts_with("//") {
                pathname = pathname[1..].to_string();
            }
            pathname = strip_leading_slash_before_windows_drive(&pathname).to_string();
            let (path, ps, pe, pc) = strip_path_line_suffix(&pathname);
            if path.is_empty() {
                return None;
            }
            let (start_line, end_line) = normalize_line_range(
                hash_info.and_then(|h| h.0).or(ps),
                hash_info.and_then(|h| h.1).or(pe),
            );
            let column = hash_info.and_then(|h| h.2).or(pc);
            return Some(OrbitLinkTargetView::File {
                raw_path: path,
                start_line,
                end_line,
                column,
            });
        }
        if trimmed.contains("://") {
            return None;
        }
    }

    let (raw_path, start_line, end_line, column) = strip_path_line_suffix(&trimmed);
    let decoded = safe_percent_decode(&raw_path).trim().to_string();
    if decoded.is_empty() {
        return None;
    }
    Some(OrbitLinkTargetView::File {
        raw_path: decoded,
        start_line,
        end_line,
        column,
    })
}

/// Parsed inline `<orbit-artifact ...>` / `<agent-embed ...>` directive.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InlineArtifactDirectiveView {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resource_uri: Option<String>,
    pub index: u32,
}

fn mask_markdown_code_regions(text: &str) -> String {
    let mut kept = String::with_capacity(text.len());
    let mut fence_char: Option<char> = None;
    let mut fence_len: usize = 0;

    for line in text.split_inclusive('\n') {
        let trimmed = line.trim_start();
        if let Some(fc) = fence_char {
            let run = trimmed.chars().take_while(|&c| c == fc).count();
            if run >= fence_len && trimmed[run..].trim().is_empty() {
                fence_char = None;
                fence_len = 0;
            }
            for ch in line.chars() {
                kept.push(if ch == '\n' { '\n' } else { ' ' });
            }
            continue;
        }
        if let Some(first) = trimmed.chars().next()
            && (first == '`' || first == '~')
        {
            let run = trimmed.chars().take_while(|&c| c == first).count();
            let info = &trimmed[run..];
            if run >= 3 && !(first == '`' && info.contains('`')) {
                fence_char = Some(first);
                fence_len = run;
                for ch in line.chars() {
                    kept.push(if ch == '\n' { '\n' } else { ' ' });
                }
                continue;
            }
        }
        kept.push_str(line);
    }

    // Mask inline backtick code spans while preserving character offsets.
    let chars: Vec<char> = kept.chars().collect();
    let mut out = String::with_capacity(kept.len());
    let mut i = 0;
    while i < chars.len() {
        if chars[i] != '`' {
            out.push(chars[i]);
            i += 1;
            continue;
        }
        let open_start = i;
        while i < chars.len() && chars[i] == '`' {
            i += 1;
        }
        let tick_len = i - open_start;
        let mut scan = i;
        let mut close_end = None;
        while scan < chars.len() {
            if chars[scan] == '`' {
                let run_start = scan;
                while scan < chars.len() && chars[scan] == '`' {
                    scan += 1;
                }
                if scan - run_start == tick_len {
                    close_end = Some(scan);
                    break;
                }
            } else {
                scan += 1;
            }
        }
        if let Some(end) = close_end {
            for _ in open_start..end {
                out.push(' ');
            }
            i = end;
        } else {
            for &ch in &chars[open_start..i] {
                out.push(ch);
            }
        }
    }
    out
}

fn find_quoted_tag_end(text: &str, start_byte: usize, max_bytes: usize) -> Option<usize> {
    let slice = text.get(start_byte..)?;
    let mut quote: Option<char> = None;
    for (rel, ch) in slice.char_indices() {
        if rel >= max_bytes {
            return None;
        }
        if let Some(q) = quote {
            if ch == q {
                quote = None;
            }
        } else if ch == '"' || ch == '\'' {
            quote = Some(ch);
        } else if ch == '>' {
            return Some(start_byte + rel);
        }
    }
    None
}

fn parse_directive_attributes(raw_attrs: &str) -> HashMap<String, String> {
    let mut attrs = HashMap::new();
    let chars: Vec<(usize, char)> = raw_attrs.char_indices().collect();
    let n = chars.len();
    let mut i = 0;
    while i < n {
        while i < n && chars[i].1.is_whitespace() {
            i += 1;
        }
        if i >= n {
            break;
        }
        let key_start = chars[i].0;
        while i < n && !chars[i].1.is_whitespace() && chars[i].1 != '=' && chars[i].1 != '/' {
            i += 1;
        }
        let key_end = if i < n { chars[i].0 } else { raw_attrs.len() };
        let key = raw_attrs[key_start..key_end].trim().to_ascii_lowercase();
        if key.is_empty() {
            i += 1;
            continue;
        }
        while i < n && chars[i].1.is_whitespace() {
            i += 1;
        }
        if i >= n || chars[i].1 != '=' {
            attrs.insert(key, "true".to_string());
            continue;
        }
        i += 1;
        while i < n && chars[i].1.is_whitespace() {
            i += 1;
        }
        if i >= n {
            break;
        }
        let val = if chars[i].1 == '"' || chars[i].1 == '\'' {
            let q = chars[i].1;
            i += 1;
            let val_start = if i < n { chars[i].0 } else { raw_attrs.len() };
            while i < n && chars[i].1 != q {
                i += 1;
            }
            let val_end = if i < n { chars[i].0 } else { raw_attrs.len() };
            if i < n {
                i += 1;
            }
            raw_attrs[val_start..val_end].to_string()
        } else {
            let val_start = chars[i].0;
            while i < n && !chars[i].1.is_whitespace() {
                i += 1;
            }
            let val_end = if i < n { chars[i].0 } else { raw_attrs.len() };
            raw_attrs[val_start..val_end].to_string()
        };
        attrs.insert(key, val);
    }
    attrs
}

/// Extract `<orbit-artifact ...>` / `<agent-embed ...>` directives from Markdown while ignoring
/// fenced code blocks and inline code spans and handling `>` inside quoted attributes (max 16).
pub fn extract_inline_artifact_directives(text: &str) -> Vec<InlineArtifactDirectiveView> {
    let lower_raw = text.to_ascii_lowercase();
    if !lower_raw.contains("<orbit-artifact") && !lower_raw.contains("<agent-embed") {
        return Vec::new();
    }

    let scrubbed = mask_markdown_code_regions(text);
    let lower = scrubbed.to_ascii_lowercase();
    let tags = ["orbit-artifact", "agent-embed"];
    let mut out = Vec::new();
    let mut cursor = 0usize;

    while cursor < lower.len() && out.len() < 16 {
        let mut best: Option<(usize, &str)> = None;
        for tag in tags {
            let needle = format!("<{tag}");
            let mut from = cursor;
            while let Some(rel) = lower[from..].find(&needle) {
                let idx = from + rel;
                let after_idx = idx + needle.len();
                let boundary_ok = lower[after_idx..]
                    .chars()
                    .next()
                    .is_none_or(|c| c.is_whitespace() || c == '>' || c == '/');
                if boundary_ok {
                    if best.is_none_or(|(b_idx, _)| idx < b_idx) {
                        best = Some((idx, tag));
                    }
                    break;
                }
                from = after_idx;
            }
        }

        let Some((best_idx, best_tag)) = best else {
            break;
        };
        let attr_start = best_idx + 1 + best_tag.len();
        let Some(tag_end) = find_quoted_tag_end(&scrubbed, attr_start, 4096) else {
            cursor = attr_start;
            continue;
        };

        let attrs = parse_directive_attributes(&scrubbed[attr_start..tag_end]);
        let pick = |keys: &[&str]| -> Option<String> {
            keys.iter()
                .find_map(|k| attrs.get(*k))
                .map(|v| v.trim().to_string())
                .filter(|v| !v.is_empty())
        };
        let char_index = scrubbed[..best_idx].chars().count() as u32;
        out.push(InlineArtifactDirectiveView {
            id: pick(&["id", "artifact_id"]),
            title: pick(&["title", "name"]),
            resource_uri: pick(&["resource_uri", "resourceuri", "uri", "src"]),
            index: char_index,
        });
        cursor = tag_end + 1;
    }

    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn external_link_classifier_enforces_scheme_and_rfc1918_ipv6_boundaries() {
        assert_eq!(
            classify_external_link("https://docs.rs/tokio"),
            ExternalLinkClassification::PublicWeb
        );
        assert_eq!(
            classify_external_link("http://localhost:3000/app"),
            ExternalLinkClassification::LocalOrPrivateWeb
        );
        assert_eq!(
            classify_external_link("http://192.168.1.5:8080"),
            ExternalLinkClassification::LocalOrPrivateWeb
        );
        assert_eq!(
            classify_external_link("http://100.64.0.1/status"),
            ExternalLinkClassification::LocalOrPrivateWeb
        );
        assert_eq!(
            classify_external_link("http://[::ffff:127.0.0.1]:8000"),
            ExternalLinkClassification::LocalOrPrivateWeb
        );
        assert_eq!(
            classify_external_link("http://[fd00::1]/"),
            ExternalLinkClassification::LocalOrPrivateWeb
        );
        assert_eq!(
            classify_external_link("https://devbox.ts.net/dashboard"),
            ExternalLinkClassification::LocalOrPrivateWeb
        );
        assert_eq!(
            classify_external_link("mailto:dev@example.com"),
            ExternalLinkClassification::NonWebScheme
        );
        assert_eq!(
            classify_external_link("slack://open"),
            ExternalLinkClassification::NonWebScheme
        );
        for blocked in [
            "javascript:alert(1)",
            "data:text/html,<h1>x</h1>",
            "file:///etc/passwd",
            "applescript://x",
            "ssh://root@host",
            "orbit://pair?token=secret",
            "vscode://file/tmp/a.rs",
            "C:\\Users\\demo\\a.rs",
        ] {
            assert_eq!(
                classify_external_link(blocked),
                ExternalLinkClassification::Unsupported,
                "expected Unsupported for {blocked}"
            );
        }
    }

    #[test]
    fn https_reference_url_validation_matches_desktop_security_vectors() {
        assert!(is_valid_https_reference_url("https://docs.rs/tokio"));
        assert!(is_valid_https_reference_url(
            "https://github.com/org/repo/pull/42#issue-1"
        ));
        assert!(!is_valid_https_reference_url("http://example.com"));
        assert!(!is_valid_https_reference_url("file:///etc/passwd"));
        assert!(!is_valid_https_reference_url("javascript:alert(1)"));
        assert!(!is_valid_https_reference_url(
            "https://user:pass@example.com"
        ));
        assert!(!is_valid_https_reference_url(
            "https://example.com/has space"
        ));
        assert!(!is_valid_https_reference_url("https://notadomain"));
    }

    #[test]
    fn orbit_link_target_parses_anchors_local_browser_external_editors_and_line_ranges() {
        assert_eq!(
            parse_orbit_link_target("#section-2"),
            Some(OrbitLinkTargetView::Anchor {
                fragment: "section-2".into()
            })
        );
        assert_eq!(
            parse_orbit_link_target("http://localhost:5173/demo"),
            Some(OrbitLinkTargetView::Browser {
                url: "http://localhost:5173/demo".into()
            })
        );
        assert_eq!(
            parse_orbit_link_target("https://example.com/doc"),
            Some(OrbitLinkTargetView::External {
                url: "https://example.com/doc".into()
            })
        );
        assert_eq!(parse_orbit_link_target("javascript:alert(1)"), None);
        assert_eq!(
            parse_orbit_link_target("src/lib.rs:25:4-10:1"),
            Some(OrbitLinkTargetView::File {
                raw_path: "src/lib.rs".into(),
                start_line: Some(10),
                end_line: Some(25),
                column: Some(4),
            })
        );
        assert_eq!(
            parse_orbit_link_target("file:///C:/Users/dev/app.rs#L12C3-L20"),
            Some(OrbitLinkTargetView::File {
                raw_path: "C:/Users/dev/app.rs".into(),
                start_line: Some(12),
                end_line: Some(20),
                column: Some(3),
            })
        );
        assert_eq!(
            parse_orbit_link_target("vscode://file//Users/dev/my%20file.rs:42:7"),
            Some(OrbitLinkTargetView::File {
                raw_path: "/Users/dev/my file.rs".into(),
                start_line: Some(42),
                end_line: None,
                column: Some(7),
            })
        );
    }

    #[test]
    fn inline_artifact_directives_skip_fences_and_inline_code_and_handle_quoted_gt() {
        let md = concat!(
            "Example in code: `<orbit-artifact id=\"fake\" />`\n",
            "```html\n<agent-embed id=\"fenced\" />\n```\n",
            "Real: <orbit-artifact id=\"art_1\" title=\"A > B Chart\" uri=\"ui://demo/chart\" />\n",
            "Second: <agent-embed artifact_id='art_2' name='Summary' />\n"
        );
        let refs = extract_inline_artifact_directives(md);
        assert_eq!(refs.len(), 2);
        assert_eq!(refs[0].id.as_deref(), Some("art_1"));
        assert_eq!(refs[0].title.as_deref(), Some("A > B Chart"));
        assert_eq!(refs[0].resource_uri.as_deref(), Some("ui://demo/chart"));
        assert_eq!(refs[1].id.as_deref(), Some("art_2"));
        assert_eq!(refs[1].title.as_deref(), Some("Summary"));
    }
}
