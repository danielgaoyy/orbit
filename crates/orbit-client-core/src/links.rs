//! Unified Link Security Router, Workspace File-Link Parser, and Inline Artifact Directive Kernel.
//!
//! Consolidates link classification & parsing previously duplicated across:
//! - Desktop (`apps/desktop/src/lib/file-links.ts`, `inline-mentions.ts`, `inline-artifact-directives.ts`)
//! - Apple (`OrbitTerminalMathAndExternalLinkLogic.swift::OrbitExternalLinkLogic`)
//! - Android & HarmonyOS (`OrbitExternalLinkLogic.ets`) link routers.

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
    "datashare",
    "fileability",
    "want",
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

/// True if `raw_url` uses a blocked/dangerous URL scheme (`javascript:`, `data:`, `file:`, `want:`, `ssh:`, etc.),
/// including WHATWG §4.3 ASCII tab/newline obfuscations such as `java\tscript:alert(1)` or multiline `data:`.
pub fn is_dangerous_scheme(raw_url: &str) -> bool {
    let normalized: std::borrow::Cow<'_, str> =
        if raw_url.bytes().any(|b| matches!(b, b'\t' | b'\r' | b'\n')) {
            std::borrow::Cow::Owned(
                raw_url
                    .chars()
                    .filter(|c| !matches!(c, '\t' | '\r' | '\n'))
                    .collect(),
            )
        } else {
            std::borrow::Cow::Borrowed(raw_url)
        };
    extract_valid_scheme(&normalized)
        .is_some_and(|scheme| DANGEROUS_SCHEMES.contains(&scheme.as_str()))
}

/// True strictly for allowlisted safe non-web external schemes (`mailto:`, `tel:`, `slack://`,
/// `linear://`, `lark://`, etc.) while blocking dangerous, internal, and editor file schemes.
pub fn is_safe_non_web_scheme_link(raw_url: &str) -> bool {
    if raw_url.chars().any(char::is_control) {
        return false;
    }
    let trimmed = raw_url.trim();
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
        !rest.is_empty()
            && !rest.starts_with(|c: char| c.is_whitespace() || c == '/')
            && SAFE_AUTHORITY_NON_WEB_SCHEMES.contains(&scheme.as_str())
    } else {
        OPAQUE_SAFE_NON_WEB_SCHEMES.contains(&scheme.as_str())
    }
}

fn is_valid_strict_port(port_str: &str) -> bool {
    !port_str.is_empty()
        && port_str.bytes().all(|b| b.is_ascii_digit())
        && port_str.parse::<u16>().ok().is_some_and(|p| p > 0)
}

fn parse_whatwg_ipv4_part(part: &str) -> Option<u64> {
    if part.is_empty() {
        return None;
    }
    if let Some(hex) = part.strip_prefix("0x").or_else(|| part.strip_prefix("0X")) {
        // WHATWG URL §3.5 step 4: bare `"0x"` / `"0X"` parses as numeric 0.
        if hex.is_empty() {
            return Some(0);
        }
        if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        return u64::from_str_radix(hex, 16)
            .ok()
            .filter(|&v| v <= u32::MAX as u64);
    }
    if part.len() > 1 && part.starts_with('0') {
        if !part.bytes().all(|b| (b'0'..=b'7').contains(&b)) {
            return None;
        }
        return u64::from_str_radix(part, 8)
            .ok()
            .filter(|&v| v <= u32::MAX as u64);
    }
    if !part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    part.parse::<u64>().ok().filter(|&v| v <= u32::MAX as u64)
}

/// WHATWG URL §3.5 IPv4 host parser supporting 1–4 dot-separated decimal, `0`-octal, and `0x`-hex
/// segments (e.g. `127.1`, `0177.0.0.1`, `0x7f.0.0.1`, `2130706433`, `169.254.43518`).
pub fn parse_whatwg_ipv4(host: &str) -> Option<Ipv4Addr> {
    let clean = host.trim().trim_end_matches('.');
    if clean.is_empty() {
        return None;
    }
    let raw_parts: Vec<&str> = clean.split('.').collect();
    if raw_parts.is_empty() || raw_parts.len() > 4 {
        return None;
    }
    let mut numbers = Vec::with_capacity(raw_parts.len());
    for part in raw_parts {
        numbers.push(parse_whatwg_ipv4_part(part)?);
    }
    let count = numbers.len();
    for &n in &numbers[..count - 1] {
        if n > 255 {
            return None;
        }
    }
    let max_last: u64 = match count {
        1 => u32::MAX as u64,
        2 => 0x00FF_FFFF,
        3 => 0xFFFF,
        4 => 0xFF,
        _ => return None,
    };
    let last = numbers[count - 1];
    if last > max_last {
        return None;
    }
    let mut ipv4 = last as u32;
    for (idx, &n) in numbers[..count - 1].iter().enumerate() {
        ipv4 |= (n as u32) << (8 * (3 - idx));
    }
    Some(Ipv4Addr::from(ipv4))
}

fn looks_like_numeric_label(label: &str) -> bool {
    if label.is_empty() {
        return false;
    }
    if let Some(hex) = label
        .strip_prefix("0x")
        .or_else(|| label.strip_prefix("0X"))
    {
        return hex.bytes().all(|b| b.is_ascii_hexdigit());
    }
    label.bytes().all(|b| b.is_ascii_digit())
}

fn is_valid_dns_host(host: &str) -> bool {
    if host.is_empty() || host.len() > 253 || host.starts_with('.') || host.contains("..") {
        return false;
    }
    let labels: Vec<&str> = host.split('.').collect();
    for label in &labels {
        if label.is_empty() || label.len() > 63 {
            return false;
        }
        let bytes = label.as_bytes();
        if bytes[0] == b'-' || bytes[bytes.len() - 1] == b'-' {
            return false;
        }
        if !bytes
            .iter()
            .all(|&b| b.is_ascii_alphanumeric() || b == b'-')
        {
            return false;
        }
    }
    // Per WHATWG URL §3.5, if a dotted host ends in a numeric/hex label (e.g. `127.0.0.256`),
    // it is an invalid IPv4 address rather than a valid DNS domain.
    !(labels.len() > 1 && labels.last().is_some_and(|l| looks_like_numeric_label(l)))
}

/// Extract and strictly validate the lowercased, bracket-stripped, trailing-dot-stripped host
/// from an anchored `scheme://authority...` URL.
///
/// Enforces WHATWG authority termination on `'/'`, `'\\'`, `'?'`, and `'#'` to prevent
/// backslash authority-confusion SSRF (`https://127.0.0.1\@evil.com`), rejects control/whitespace
/// characters, rejects malformed ports (`:0`, `:65536`, `:+443`, `:abc`), and validates DNS/IP syntax.
pub fn extract_normalized_host(raw_url: &str) -> Option<String> {
    if raw_url.chars().any(char::is_control) {
        return None;
    }
    let trimmed = raw_url.trim();
    let scheme = extract_valid_scheme(trimmed)?;
    let after_scheme = trimmed.get(scheme.len() + 1..)?.strip_prefix("//")?;
    let authority_end = after_scheme
        .find(['/', '\\', '?', '#'])
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..authority_end];
    if authority.is_empty()
        || authority
            .chars()
            .any(|c| c.is_whitespace() || c.is_control())
    {
        return None;
    }
    let host_port = match authority.rfind('@') {
        Some(at_idx) => &authority[at_idx + 1..],
        None => authority,
    };
    if host_port.is_empty() {
        return None;
    }
    if let Some(rest) = host_port.strip_prefix('[') {
        let close_idx = rest.find(']')?;
        let inner = &rest[..close_idx];
        let trailing = &rest[close_idx + 1..];
        if !trailing.is_empty() {
            let port_str = trailing.strip_prefix(':')?;
            if !is_valid_strict_port(port_str) {
                return None;
            }
        }
        parse_ipv6_ignoring_zone(inner)?;
        let clean = inner.to_ascii_lowercase();
        return if clean.is_empty() { None } else { Some(clean) };
    }

    if host_port.contains('[') || host_port.contains(']') {
        return None;
    }
    let raw_host = match host_port.split_once(':') {
        Some((h, p)) => {
            if p.contains(':') || !is_valid_strict_port(p) {
                return None;
            }
            h
        }
        None => host_port,
    };
    if raw_host.is_empty() || raw_host.starts_with('.') || raw_host.contains("..") {
        return None;
    }
    let clean = raw_host
        .strip_suffix('.')
        .unwrap_or(raw_host)
        .to_ascii_lowercase();
    if clean.is_empty() {
        return None;
    }
    if parse_whatwg_ipv4(&clean).is_some() || is_valid_dns_host(&clean) {
        Some(clean)
    } else {
        None
    }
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
    if let Some((addr, zone)) = raw_host.split_once('%') {
        if zone.is_empty()
            || !zone
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~' | b'%'))
        {
            return None;
        }
        return addr.parse::<Ipv6Addr>().ok();
    }
    raw_host.parse::<Ipv6Addr>().ok()
}

/// True if `normalized_host` refers to loopback, RFC1918 private LAN, CGNAT/Tailscale,
/// link-local, single-label intranet, `.local`/`.internal`/`.ts.net`, WHATWG shorthand/octal/hex
/// private IPv4 (`127.1`, `0177.0.0.1`, `0x7f.0.0.1`, `169.254.43518`), or IPv6 ULA/loopback/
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
    if let Some(v4) = parse_whatwg_ipv4(&host) {
        return is_private_or_loopback_ipv4(v4);
    }
    if !host.contains('.') && !host.contains(':') {
        // Single-label intranet hostname (e.g. `devbox`, `gitlab`, `jira`)
        return true;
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
    if raw_url.chars().any(char::is_control) {
        return ExternalLinkClassification::Unsupported;
    }
    let trimmed = raw_url.trim();
    if trimmed.is_empty() {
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
/// - Rejects ANY whitespace (including leading/trailing spaces), control chars, or HTML-special `[<>"']`
/// - Must start with `https://` (case-insensitive)
/// - Must contain no embedded userinfo (`user:pass@`) or backslash authority bypasses
/// - Must have a valid dotted DNS host (no leading/trailing hyphens) or valid IPv4/IPv6 with valid optional port
pub fn is_valid_https_reference_url(raw: &str) -> bool {
    if raw.len() <= 8 || raw.len() > 2048 {
        return false;
    }
    if raw
        .chars()
        .any(|c| c.is_whitespace() || c.is_control() || matches!(c, '<' | '>' | '"' | '\''))
    {
        return false;
    }
    let Some(prefix) = raw.get(..8) else {
        return false;
    };
    if !prefix.eq_ignore_ascii_case("https://") {
        return false;
    }
    let after_scheme = &raw[8..];
    let authority_end = after_scheme
        .find(['/', '\\', '?', '#'])
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..authority_end];
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    // Reject backslash immediately after authority (WHATWG authority confusion).
    if after_scheme.as_bytes().get(authority_end) == Some(&b'\\') {
        return false;
    }
    let Some(host) = extract_normalized_host(raw) else {
        return false;
    };
    if host.contains('%') {
        return false;
    }
    // Require a dotted host or bracketed IPv6 (reject single-label hosts like `https://notadomain`).
    host.contains('.') || host.contains(':')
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

fn parse_line_token(tok: &str) -> Option<u32> {
    let clean = tok.trim();
    let rest = clean
        .strip_prefix('L')
        .or_else(|| clean.strip_prefix('l'))
        .unwrap_or(clean);
    parse_pos_u32(rest)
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

    // Try `:L?10(:5)?[-–—]L?25(:12)?` (columns are strictly plain digits, never `L`-prefixed).
    if let Some(dash_idx) = raw_path.rfind(['-', '–', '—']) {
        let dash_len = raw_path[dash_idx..]
            .chars()
            .next()
            .map_or(1, char::len_utf8);
        let before_dash = raw_path[..dash_idx].trim_end();
        let after_dash = raw_path[dash_idx + dash_len..].trim_start();
        let end_line_opt = if let Some((el, ec)) = after_dash.split_once(':') {
            parse_line_token(el).filter(|_| parse_pos_u32(ec).is_some())
        } else {
            parse_line_token(after_dash)
        };
        if let Some(end_line) = end_line_opt
            && let Some(last_colon) = before_dash.rfind(':')
        {
            let tail1 = &before_dash[last_colon + 1..];
            let prefix1 = &before_dash[..last_colon];
            if let Some(col) = parse_pos_u32(tail1)
                && let Some(prev_colon) = prefix1.rfind(':')
                && prev_colon > 0
                && let Some(start_line) = parse_line_token(&prefix1[prev_colon + 1..])
            {
                let path_part = &prefix1[..prev_colon];
                if !path_part.is_empty() {
                    let (ns, ne) = normalize_line_range(Some(start_line), Some(end_line));
                    return (path_part.to_string(), ns, ne, Some(col));
                }
            }
            if let Some(start_line) = parse_line_token(tail1)
                && !prefix1.is_empty()
            {
                let (ns, ne) = normalize_line_range(Some(start_line), Some(end_line));
                return (prefix1.to_string(), ns, ne, None);
            }
        }
    }

    // Try `:L?10:5` (plain numeric column) or `:L?10`
    if let Some(last_colon) = raw_path.rfind(':')
        && last_colon > 0
    {
        let tail = &raw_path[last_colon + 1..];
        let prefix = &raw_path[..last_colon];
        if let Some(col) = parse_pos_u32(tail)
            && let Some(prev_colon) = prefix.rfind(':')
            && prev_colon > 0
            && let Some(line) = parse_line_token(&prefix[prev_colon + 1..])
        {
            let path_part = &prefix[..prev_colon];
            if !path_part.is_empty() {
                return (path_part.to_string(), Some(line), None, Some(col));
            }
        }
        if let Some(line) = parse_line_token(tail)
            && !prefix.is_empty()
        {
            return (prefix.to_string(), Some(line), None, None);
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
    if host == "localhost" || host.ends_with(".localhost") {
        return true;
    }
    if let Some(v4) = parse_whatwg_ipv4(host) {
        let [b0, b1, b2, b3] = v4.octets();
        return b0 == 127 || (b0 == 0 && b1 == 0 && b2 == 0 && b3 == 0);
    }
    if host.contains(':')
        && let Some(v6) = parse_ipv6_ignoring_zone(host)
    {
        let octets = v6.octets();
        let is_loopback = octets[..15].iter().all(|&b| b == 0) && octets[15] == 1;
        let is_unspec = octets.iter().all(|&b| b == 0);
        let is_v4_mapped_local = octets[..10].iter().all(|&b| b == 0)
            && octets[10] == 0xFF
            && octets[11] == 0xFF
            && (octets[12] == 127
                || (octets[12] == 0 && octets[13] == 0 && octets[14] == 0 && octets[15] == 0));
        return is_loopback || is_unspec || is_v4_mapped_local;
    }
    false
}

/// Parse any Markdown/UI href into an authoritative [`OrbitLinkTargetView`] (matching Desktop
/// `file-links.ts::parseOrbitLinkTarget` while rejecting control characters and percent-encoded NUL/controls).
pub fn parse_orbit_link_target(raw_href: &str) -> Option<OrbitLinkTargetView> {
    if raw_href.chars().any(char::is_control) {
        return None;
    }
    let mut trimmed = raw_href.trim().to_string();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed
        .get(..8)
        .is_some_and(|p| p.eq_ignore_ascii_case(r"\\?\UNC\"))
    {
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
            let body = trimmed.get(scheme.len() + 1..)?.trim();
            if body.is_empty() {
                return None;
            }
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
            let (before_hash, hash_info) = match without_slashes.find('#') {
                Some(idx) => (
                    &without_slashes[..idx],
                    parse_line_hash(&without_slashes[idx + 1..]),
                ),
                None => (without_slashes, None),
            };
            let raw_part = match before_hash.find('?') {
                Some(q_idx) => &before_hash[..q_idx],
                None => before_hash,
            };
            let decoded = safe_percent_decode(raw_part);
            if decoded.chars().any(char::is_control) {
                return None;
            }
            let normalized = if decoded
                .get(..10)
                .is_some_and(|p| p.eq_ignore_ascii_case("localhost/"))
            {
                let rest = format!("/{}", &decoded[10..]);
                strip_leading_slash_before_windows_drive(&rest).to_string()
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
            let (before_hash, hash_info) = match after.find('#') {
                Some(idx) => (&after[..idx], parse_line_hash(&after[idx + 1..])),
                None => (after, None),
            };
            let host_and_path = match before_hash.find('?') {
                Some(q_idx) => &before_hash[..q_idx],
                None => before_hash,
            };
            let slash_idx = host_and_path.find('/')?;
            let authority = &host_and_path[..slash_idx];
            if !authority.eq_ignore_ascii_case("file") {
                return None;
            }
            let mut pathname = safe_percent_decode(&host_and_path[slash_idx..]);
            if pathname.chars().any(char::is_control) {
                return None;
            }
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
    let decoded = safe_percent_decode(&raw_path);
    if decoded.chars().any(char::is_control) {
        return None;
    }
    let clean = decoded.trim().to_string();
    if clean.is_empty() {
        return None;
    }
    Some(OrbitLinkTargetView::File {
        raw_path: clean,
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
    fn external_link_classifier_enforces_scheme_ssrf_and_authority_boundaries() {
        assert_eq!(
            classify_external_link("https://docs.rs/tokio"),
            ExternalLinkClassification::PublicWeb
        );
        // Backslash authority termination (WHATWG) — `evil.com` is the authority, NOT `127.0.0.1`:
        assert_eq!(
            classify_external_link("https://evil.com\\@127.0.0.1"),
            ExternalLinkClassification::PublicWeb
        );
        // Backslash SSRF payloads targeting loopback MUST classify as LocalOrPrivateWeb:
        for private_url in [
            "http://localhost:3000/app",
            "http://192.168.1.5:8080",
            "http://100.64.0.1/status",
            "http://[::ffff:127.0.0.1]:8000",
            "http://[fd00::1]/",
            "https://devbox.ts.net/dashboard",
            "https://127.0.0.1\\@evil.com",
            "http://127.0.0.1\\evil.com",
            "http://127.1",
            "http://127.0.1",
            "http://0177.0.0.1",
            "http://0x7f.0.0.1",
            "http://0x7f.1",
            "http://10.1",
            "http://192.168.1",
            "http://169.254.43518",
            "http://2130706433",
            "http://0x7f000001",
            "http://127.0x",
            "http://10.0x",
            "http://[fe80::1%25en0]/status",
        ] {
            assert_eq!(
                classify_external_link(private_url),
                ExternalLinkClassification::LocalOrPrivateWeb,
                "expected LocalOrPrivateWeb for {private_url}"
            );
        }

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
            "want://ability",
            "datashare://foo",
            "fileability://bar",
            "vscode://file/tmp/a.rs",
            "C:\\Users\\demo\\a.rs",
            "http:/127.0.0.1/?next=://example.com",
            "https://example.com:65536",
            "https://example.com:0",
            "https://example.com:notaport",
            "https://example.com:80:443",
            "https://example.com:+443",
            "https://[not.an.ip]junk",
            "https://[2001:db8::1]garbage",
            "https://[2001:db8::1%not!a@zone]",
            "https://[2001:db8::1%]",
            "http://bad.0x",
            "https://bad host.com",
            "https://-bad.com",
            "https://..example.com",
            "https://127.0.0.256",
            "https://example.com\r\n",
            "mailto:a@b.com\r\n",
            "slack://   open",
            "slack:///open",
        ] {
            assert_eq!(
                classify_external_link(blocked),
                ExternalLinkClassification::Unsupported,
                "expected Unsupported for {blocked}"
            );
        }
        assert!(is_dangerous_scheme("want://ability"));
        assert!(is_dangerous_scheme("datashare://x"));
        assert!(is_dangerous_scheme("fileability://y"));
        assert!(is_dangerous_scheme("javascript:\talert(1)"));
        assert!(is_dangerous_scheme("java\tscript:alert(1)"));
        assert!(is_dangerous_scheme(
            "data:text/html,\n<script>alert(1)</script>"
        ));
    }

    #[test]
    fn https_reference_url_validation_matches_desktop_security_vectors() {
        assert!(is_valid_https_reference_url("https://docs.rs/tokio"));
        assert!(is_valid_https_reference_url(
            "https://github.com/org/repo/pull/42#issue-1"
        ));
        for bad in [
            "http://example.com",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "https://user:pass@example.com",
            "https://example.com/has space",
            "https://notadomain",
            " https://example.com",
            "https://example.com ",
            "https://example.com\r\n",
            "https://example.com:+443",
            "https://-bad.com",
            "https://bad-.com",
            "https://example.com/<script>\"",
            "https://127.0.0.1\\@evil.com",
            "https://[::1%evil]",
            "https://[fe80::1%25en0]",
        ] {
            assert!(
                !is_valid_https_reference_url(bad),
                "expected false for {bad}"
            );
        }
    }

    #[test]
    fn orbit_link_target_is_utf8_safe_blocks_nul_controls_and_matches_file_links_parity() {
        // UTF-8 CJK paths that cross byte 8 MUST NEVER panic!
        assert_eq!(
            parse_orbit_link_target("你好世界"),
            Some(OrbitLinkTargetView::File {
                raw_path: "你好世界".into(),
                start_line: None,
                end_line: None,
                column: None,
            })
        );
        assert_eq!(
            parse_orbit_link_target("文档/设计方案.md#L12"),
            Some(OrbitLinkTargetView::File {
                raw_path: "文档/设计方案.md".into(),
                start_line: Some(12),
                end_line: None,
                column: None,
            })
        );

        assert_eq!(
            parse_orbit_link_target("#section-2"),
            Some(OrbitLinkTargetView::Anchor {
                fragment: "section-2".into()
            })
        );
        // Backslash & shorthand IPv4 / IPv6 loopback route to Browser:
        for local_url in [
            "http://localhost:5173/demo",
            "http://localhost\\@evil.com",
            "http://127.1:3000",
            "http://127.0x:3000",
            "http://[0::1]:3000/app",
        ] {
            assert_eq!(
                parse_orbit_link_target(local_url),
                Some(OrbitLinkTargetView::Browser {
                    url: local_url.into()
                }),
                "expected Browser for {local_url}"
            );
        }
        assert_eq!(
            parse_orbit_link_target("https://example.com/doc"),
            Some(OrbitLinkTargetView::External {
                url: "https://example.com/doc".into()
            })
        );

        // Control chars, percent-encoded NUL/CRLF, empty mailto:, malformed http: MUST return None:
        for rejected in [
            "javascript:alert(1)",
            "java\tscript:alert(1)",
            "https://example.com/\r\nInjected",
            "mailto:a@b.com\r\nBcc:evil@x.com",
            "mailto:",
            "http:foo?x=://example.com",
            "src/foo.rs%00.txt",
            "file:///etc/passwd%00.rs",
            "vscode://file//etc/passwd%00.rs",
            "src/foo.rs%0a.txt",
        ] {
            assert_eq!(
                parse_orbit_link_target(rejected),
                None,
                "expected None for {rejected}"
            );
        }

        // Case-insensitive file://LOCALHOST + Windows drive + query stripping:
        assert_eq!(
            parse_orbit_link_target("file://LOCALHOST/C:/Users/dev/app.rs?v=1#L12C3-L20"),
            Some(OrbitLinkTargetView::File {
                raw_path: "C:/Users/dev/app.rs".into(),
                start_line: Some(12),
                end_line: Some(20),
                column: Some(3),
            })
        );
        assert_eq!(
            parse_orbit_link_target("vscode://file//Users/dev/my%20file.rs?windowId=_blank#L42"),
            Some(OrbitLinkTargetView::File {
                raw_path: "/Users/dev/my file.rs".into(),
                start_line: Some(42),
                end_line: None,
                column: None,
            })
        );
        assert_eq!(
            parse_orbit_link_target("src/lib.rs:25:4-10:1"),
            Some(OrbitLinkTargetView::File {
                raw_path: "src/lib.rs".into(),
                start_line: Some(10),
                end_line: Some(25),
                column: Some(4),
            })
        );
        // Column must NOT accept `L` prefix:
        assert_eq!(
            parse_orbit_link_target("src/foo.rs:10:L5"),
            Some(OrbitLinkTargetView::File {
                raw_path: "src/foo.rs:10".into(),
                start_line: Some(5),
                end_line: None,
                column: None,
            })
        );
    }

    #[test]
    fn inline_artifact_directives_skip_fences_inline_code_utf8_and_tag_boundaries() {
        let md = concat!(
            "中文前缀🚀 `<orbit-artifact id=\"fake\" />`\n",
            "````md\n```html\n<agent-embed id=\"nested_fenced\" />\n```\n````\n",
            "<orbit-artifact-extra id=\"wrong_tag\" />\n",
            "Real: <orbit-artifact id=\"art_1\" title=\"A > B Chart\" uri=\"ui://demo/chart\" />\n",
            "Second: <agent-embed artifact_id='art_2' name='Summary' />\n",
            "Unclosed: <orbit-artifact id=\"unclosed\n"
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
