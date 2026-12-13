/**
 * Pure, vendor-agnostic external link classification and launch-order routing for HarmonyOS.
 *
 * Strictly first-principles (zero hardcoded vendor domains or app-specific URI rewrites):
 * - Dangerous schemes (`javascript:`, `data:`, `vbscript:`, `blob:`, `file:`, `about:`) are blocked.
 * - Non-web app/action schemes (`mailto:`, `tel:`, custom deep links) go directly to the OS handler.
 * - Loopback/private/intranet HTTP(S) URLs skip native App Linking probing and open directly in
 *   Orbit's persistent-cookie in-app browser (with system browser fallback).
 * - Public HTTP(S) URLs try HarmonyOS native App Linking (`appLinkingOnly: true`) first, then fall
 *   back to Orbit's persistent-cookie in-app browser, then system browser.
 */

export type OrbitExternalLinkMode = 'smart' | 'system_browser';

export type OrbitExternalLinkClassification =
  | 'public_web'
  | 'local_or_private_web'
  | 'non_web_scheme'
  | 'blocked_or_invalid';

export type OrbitExternalLinkLaunchStep =
  | 'native_app_only'
  | 'in_app_browser'
  | 'system_browser';

const DANGEROUS_SCHEMES: ReadonlySet<string> = new Set<string>([
  'javascript',
  'data',
  'vbscript',
  'blob',
  'file',
  'about',
  'intent',
  'content',
  'android.resource',
  'android-app',
  'datashare',
  'fileability',
  'want'
]);

const INTERNAL_OR_EDITOR_SCHEMES: ReadonlySet<string> = new Set<string>([
  'vscode',
  'vscode-insiders',
  'cursor',
  'zed'
]);

const OPAQUE_SAFE_NON_WEB_SCHEMES: ReadonlySet<string> = new Set<string>([
  'mailto',
  'tel',
  'sms',
  'smsto',
  'facetime',
  'facetime-audio',
  'geo'
]);

const SCHEME_REGEX: RegExp = /^([A-Za-z][A-Za-z0-9+.-]*):/;

export function isDangerousNonFileLinkScheme(schemeLower: string): boolean {
  const clean = schemeLower.endsWith(':') ? schemeLower.slice(0, -1) : schemeLower;
  return clean !== 'file' && DANGEROUS_SCHEMES.has(clean);
}

export function isEditorFileLinkScheme(schemeLower: string): boolean {
  const clean = schemeLower.endsWith(':') ? schemeLower.slice(0, -1) : schemeLower;
  return INTERNAL_OR_EDITOR_SCHEMES.has(clean);
}

export function extractExternalLinkScheme(rawUrl: string): string {
  const trimmed = rawUrl.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const match = SCHEME_REGEX.exec(trimmed);
  if (match === null || match.length < 2) {
    return '';
  }
  return match[1].toLowerCase();
}

export function isDangerousExternalScheme(schemeLower: string): boolean {
  return DANGEROUS_SCHEMES.has(schemeLower.toLowerCase());
}

/**
 * Returns true for safe non-web URI schemes (`mailto:`, `tel:`, `sms:`, custom `app://...`)
 * while excluding single-letter Windows drives (`C:\...`), dangerous schemes, editor file schemes,
 * and bare `file:line` suffixes like `README:12` or `Makefile:42:5`.
 */
export function isSafeNonWebSchemeLink(rawUrl: string): boolean {
  const trimmed = rawUrl.trim();
  if (trimmed.length === 0) {
    return false;
  }
  const scheme = extractExternalLinkScheme(trimmed);
  if (
    scheme.length <= 1 ||
    scheme === 'http' ||
    scheme === 'https' ||
    DANGEROUS_SCHEMES.has(scheme) ||
    INTERNAL_OR_EDITOR_SCHEMES.has(scheme)
  ) {
    return false;
  }
  const afterColon = trimmed.slice(scheme.length + 1);
  if (afterColon.trim().length === 0) {
    return false;
  }
  if (afterColon.startsWith('//')) {
    const afterSlashes = afterColon.slice(2);
    return afterSlashes.length > 0 && !/^\s/.test(afterSlashes);
  }
  return OPAQUE_SAFE_NON_WEB_SCHEMES.has(scheme);
}

/**
 * Pure string-based host extractor for `http://` and `https://` URLs (ArkTS strict-safe, zero
 * runtime `URL` constructor dependency). Strips optional `user:pass@`, IPv6 `[...]` brackets,
 * `:port`, and trailing `.`.
 */
export function extractNormalizedWebHost(rawUrl: string): string {
  const trimmed = rawUrl.trim();
  const scheme = extractExternalLinkScheme(trimmed);
  if (scheme !== 'http' && scheme !== 'https') {
    return '';
  }
  const afterScheme = trimmed.slice(scheme.length + 1);
  if (!afterScheme.startsWith('//')) {
    return '';
  }
  let rest = afterScheme.slice(2);
  let authorityEnd = rest.length;
  for (let i = 0; i < rest.length; i += 1) {
    const ch = rest.charAt(i);
    if (ch === '/' || ch === '\\' || ch === '?' || ch === '#') {
      authorityEnd = i;
      break;
    }
  }
  let authority = rest.slice(0, authorityEnd);
  if (authority.length === 0) {
    return '';
  }
  const atIdx = authority.lastIndexOf('@');
  if (atIdx >= 0) {
    authority = authority.slice(atIdx + 1);
  }
  if (authority.length === 0) {
    return '';
  }
  let host = '';
  if (authority.startsWith('[')) {
    const closeIdx = authority.indexOf(']');
    if (closeIdx <= 1) {
      return '';
    }
    const portSuffix = authority.slice(closeIdx + 1);
    if (portSuffix.length > 0 && (!portSuffix.startsWith(':') || !/^[0-9]+$/.test(portSuffix.slice(1)))) {
      return '';
    }
    host = authority.slice(1, closeIdx);
  } else {
    const colonIdx = authority.indexOf(':');
    if (colonIdx >= 0) {
      const portStr = authority.slice(colonIdx + 1);
      if (portStr.length === 0 || !/^[0-9]+$/.test(portStr)) {
        return '';
      }
      host = authority.slice(0, colonIdx);
    } else {
      host = authority;
    }
  }
  host = host.trim().toLowerCase();
  while (host.endsWith('.')) {
    host = host.slice(0, host.length - 1);
  }
  return host;
}

function parseIpv4Octets(host: string): number[] | null {
  const parts = host.split('.');
  if (parts.length !== 4) {
    return null;
  }
  const out: number[] = [];
  for (let i = 0; i < 4; i += 1) {
    const seg = parts[i];
    if (seg.length === 0 || seg.length > 3 || !/^[0-9]+$/.test(seg)) {
      return null;
    }
    const n = Number(seg);
    if (!Number.isInteger(n) || n < 0 || n > 255) {
      return null;
    }
    out.push(n);
  }
  return out;
}

function isPrivateIpv4Octets(octets: number[]): boolean {
  const a = octets[0];
  const b = octets[1];
  if (a === 127 || a === 10 || a === 0) {
    return true;
  }
  if (a === 192 && b === 168) {
    return true;
  }
  if (a === 172 && b >= 16 && b <= 31) {
    return true;
  }
  if (a === 169 && b === 254) {
    return true;
  }
  // RFC 6598 CGNAT / Tailscale overlay (100.64.0.0/10)
  if (a === 100 && b >= 64 && b <= 127) {
    return true;
  }
  return false;
}

function parseIpv4MappedIpv6Tail(host: string): number[] | null {
  const mappedPrefix = '::ffff:';
  const idx = host.indexOf(mappedPrefix);
  if (idx < 0) {
    return null;
  }
  const prefix = host.slice(0, idx);
  if (prefix.length > 0 && !/^(0+:)*0*$/.test(prefix)) {
    return null;
  }
  const tail = host.slice(idx + mappedPrefix.length);
  const dotted = parseIpv4Octets(tail);
  if (dotted !== null) {
    return dotted;
  }
  const hexParts = tail.split(':');
  if (hexParts.length === 2 && /^[0-9a-f]{1,4}$/.test(hexParts[0]) && /^[0-9a-f]{1,4}$/.test(hexParts[1])) {
    const hi = Number.parseInt(hexParts[0], 16);
    const lo = Number.parseInt(hexParts[1], 16);
    return [(hi >> 8) & 0xff, hi & 0xff, (lo >> 8) & 0xff, lo & 0xff];
  }
  return null;
}

export function isLoopbackOrPrivateHost(rawHost: string): boolean {
  let host = rawHost.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.slice(1, host.length - 1);
  }
  while (host.endsWith('.')) {
    host = host.slice(0, host.length - 1);
  }
  if (host.length === 0) {
    return false;
  }
  if (
    host === 'localhost' ||
    host.endsWith('.localhost') ||
    host.endsWith('.local') ||
    host.endsWith('.internal') ||
    host.endsWith('.lan') ||
    host.endsWith('.home.arpa') ||
    host.endsWith('.ts.net')
  ) {
    return true;
  }
  if (
    host === '::1' ||
    host === '::' ||
    host === '0:0:0:0:0:0:0:1' ||
    host === '0:0:0:0:0:0:0:0' ||
    /^(0+:)+:1$/.test(host) ||
    /^(0+:)+:$/.test(host)
  ) {
    return true;
  }
  if (host.indexOf(':') >= 0) {
    const mappedIpv4 = parseIpv4MappedIpv6Tail(host);
    if (mappedIpv4 !== null) {
      return isPrivateIpv4Octets(mappedIpv4);
    }
    // IPv6 ULA (fc00::/7) and link-local (fe80::/10)
    if (host.startsWith('fc') || host.startsWith('fd')) {
      return true;
    }
    if (
      host.startsWith('fe8') ||
      host.startsWith('fe9') ||
      host.startsWith('fea') ||
      host.startsWith('feb')
    ) {
      return true;
    }
    return false;
  }
  if (host.indexOf('.') < 0) {
    // Single-label intranet hostname (e.g., `gitlab`, `devbox`, `jira`)
    return true;
  }
  const octets = parseIpv4Octets(host);
  if (octets === null) {
    return false;
  }
  return isPrivateIpv4Octets(octets);
}

export function classifyExternalLink(rawUrl: string): OrbitExternalLinkClassification {
  const trimmed = rawUrl.trim();
  if (trimmed.length === 0) {
    return 'blocked_or_invalid';
  }
  for (let i = 0; i < trimmed.length; i += 1) {
    const code = trimmed.charCodeAt(i);
    if (code <= 0x1f || code === 0x7f) {
      return 'blocked_or_invalid';
    }
  }
  const scheme = extractExternalLinkScheme(trimmed);
  if (
    scheme.length <= 1 ||
    isDangerousExternalScheme(scheme) ||
    INTERNAL_OR_EDITOR_SCHEMES.has(scheme)
  ) {
    return 'blocked_or_invalid';
  }
  if (scheme === 'http' || scheme === 'https') {
    const host = extractNormalizedWebHost(trimmed);
    if (host.length === 0) {
      return 'blocked_or_invalid';
    }
    return isLoopbackOrPrivateHost(host) ? 'local_or_private_web' : 'public_web';
  }
  return isSafeNonWebSchemeLink(trimmed) ? 'non_web_scheme' : 'blocked_or_invalid';
}

export function resolveExternalLinkLaunchOrder(
  classification: OrbitExternalLinkClassification,
  mode: OrbitExternalLinkMode = 'smart'
): OrbitExternalLinkLaunchStep[] {
  if (classification === 'blocked_or_invalid') {
    return [];
  }
  if (classification === 'non_web_scheme') {
    return ['system_browser'];
  }
  if (mode === 'system_browser') {
    return ['system_browser'];
  }
  if (classification === 'local_or_private_web') {
    return ['in_app_browser', 'system_browser'];
  }
  return ['native_app_only', 'in_app_browser', 'system_browser'];
}

export function extractDisplayHost(rawUrl: string): string {
  const host = extractNormalizedWebHost(rawUrl);
  if (host.length > 0) {
    return host;
  }
  return rawUrl.trim();
}
