import { OrbitCrossHostFileTarget, OrbitHostRootEntry } from '../dto/OrbitCommonDto';

function stripWindowsVerbatimPrefix(rawPath: string): string {
  if (rawPath.startsWith('\\\\?\\UNC\\') || rawPath.startsWith('\\\\?\\unc\\')) {
    return `\\\\${rawPath.substring(8)}`;
  }
  if (rawPath.startsWith('\\\\?\\')) {
    return rawPath.substring(4);
  }
  return rawPath;
}

export function basenameOfPath(rawPath: string): string {
  if (rawPath.trim().length === 0) {
    return '~';
  }
  const unprefixed = stripWindowsVerbatimPrefix(rawPath);
  if (unprefixed === '~' || unprefixed === '/' || unprefixed === '\\') {
    return unprefixed;
  }
  if (/^[A-Za-z]:[\\/]*$/.test(unprefixed)) {
    return unprefixed.length >= 3 ? unprefixed.substring(0, 3) : unprefixed;
  }
  let normalized = unprefixed.replace(/\\/g, '/');
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  const idx = normalized.lastIndexOf('/');
  if (idx >= 0 && idx < normalized.length - 1) {
    return normalized.substring(idx + 1);
  }
  return normalized;
}

export function compactPath(rawPath: string): string {
  if (rawPath.trim().length === 0 || rawPath.trim() === '~') {
    return '~';
  }
  const unprefixed = stripWindowsVerbatimPrefix(rawPath);
  if (unprefixed === '/' || unprefixed === '\\') {
    return unprefixed;
  }
  let clean = unprefixed.replace(/\\/g, '/');
  while (clean.length > 1 && clean.endsWith('/')) {
    clean = clean.substring(0, clean.length - 1);
  }
  if (/^[A-Za-z]:$/.test(clean)) {
    return `${clean}/`;
  }
  const winHomeMatch = /^[A-Za-z]:\/users\/[^/]+(?:\/(.*))?$/i.exec(clean);
  if (winHomeMatch !== null) {
    const rest = winHomeMatch[1] ?? '';
    return rest.length === 0 ? '~' : `~/${rest}`;
  }
  const posixHomeMatch = /^\/(?:Users|home)\/[^/]+(?:\/(.*))?$/.exec(clean);
  if (posixHomeMatch !== null) {
    const rest = posixHomeMatch[1] ?? '';
    return rest.length === 0 ? '~' : `~/${rest}`;
  }
  return clean;
}

/**
 * Returns `rawPath` verbatim when it contains at least one non-whitespace character, or `''`
 * when blank/nullish. Preserves legal trailing/leading spaces in POSIX directory & file names
 * (`repo `, `report.txt `) while still rejecting whitespace-only inputs (R14-P1-3).
 */
export function nonBlankPath(rawPath: string | null | undefined): string {
  if (rawPath === undefined || rawPath === null || rawPath.trim().length === 0) {
    return '';
  }
  return rawPath;
}

/**
 * Resolves the effective working directory for a scoped `(hostId, cwd)` operation without
 * ever mixing a foreign host ID with the currently selected host's global `activeCwd`.
 */
export function resolveScopedCwd(
  hostId: string | null | undefined,
  cwd: string | null | undefined,
  selectedHostId: string | null | undefined,
  activeCwd: string | null | undefined
): string {
  const cleanCwd = nonBlankPath(cwd);
  if (cleanCwd.length > 0) {
    return cleanCwd;
  }
  const cleanHost = (hostId ?? '').trim();
  const cleanSelected = (selectedHostId ?? '').trim();
  if (cleanHost.length === 0 || cleanHost === cleanSelected) {
    return nonBlankPath(activeCwd);
  }
  return '';
}

/**
 * Resolves the exact file path for a Git diff row action (Stage / Unstage / line quote).
 * Always uses the parsed literal `rowPath` when non-empty — NEVER substitutes `selectedPath`
 * based on filtered row count, because `selectedPath` may be a directory pathspec (e.g. `d`
 * containing `d/one` and `d/two`). Falls back to `selectedPath` only when `rowPath` is empty
 * (R14-P1-2).
 */
export function resolveGitDiffRowActionPath(rowPath: string, selectedPath: string | null): string {
  if (rowPath.length > 0) {
    return rowPath;
  }
  if (selectedPath !== null && selectedPath.length > 0) {
    return selectedPath;
  }
  return rowPath;
}

interface NormalizedAbsoluteHostPath {
  cleanPath: string;
  matchKey: string;
}

interface CrossHostBestMatch {
  target: OrbitCrossHostFileTarget;
  matchKeyLen: number;
}

function isAsciiAlphaChar(ch: string): boolean {
  return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z');
}

function normalizeAbsoluteHostPathForCrossHost(raw: string): NormalizedAbsoluteHostPath | null {
  const trimmed = raw.trim();
  if (trimmed.length === 0 || trimmed.startsWith('~')) {
    return null;
  }
  const slash = trimmed.split('\\').join('/');
  const isWinDrive =
    slash.length >= 3 &&
    isAsciiAlphaChar(slash.charAt(0)) &&
    slash.charAt(1) === ':' &&
    slash.charAt(2) === '/';
  const isUnc = slash.length > 2 && slash.startsWith('//');
  const isPosix = slash.startsWith('/') && !isUnc;
  if (!isWinDrive && !isUnc && !isPosix) {
    return null;
  }

  const rawParts = slash.split('/');
  const segments: string[] = [];
  for (let i = 0; i < rawParts.length; i++) {
    const seg = rawParts[i];
    if (seg.length === 0 || seg === '.') {
      continue;
    }
    if (seg === '..') {
      return null;
    }
    segments.push(seg);
  }
  if (segments.length < 2) {
    return null;
  }

  const cleanPath = isWinDrive
    ? segments.join('/')
    : (isUnc ? `//${segments.join('/')}` : `/${segments.join('/')}`);
  const matchKey = isWinDrive || isUnc ? cleanPath.toLowerCase() : cleanPath;
  return {
    cleanPath: cleanPath,
    matchKey: matchKey
  };
}

/**
 * Resolves an absolute path against known workspaces/projects/agents across all hosts when a
 * markdown link omits or mismatches the owning host. Returns a target only when strictly one
 * distinct host matches so ambiguous paths (e.g. `/tmp/foo.txt`) never misroute.
 */
export function resolveUniqueCrossHostFileTarget(
  rawPath: string,
  hostEntries: OrbitHostRootEntry[],
  excludeHostId?: string
): OrbitCrossHostFileTarget | null {
  const target = normalizeAbsoluteHostPathForCrossHost(rawPath);
  if (target === null) {
    return null;
  }
  const cleanExclude = excludeHostId !== undefined ? excludeHostId.trim() : '';
  const matchesByHost: Map<string, CrossHostBestMatch> = new Map<string, CrossHostBestMatch>();

  for (let i = 0; i < hostEntries.length; i++) {
    const entry = hostEntries[i];
    const entryHostId = entry.hostId.trim();
    if (entryHostId.length === 0 || (cleanExclude.length > 0 && entryHostId === cleanExclude)) {
      continue;
    }
    for (let j = 0; j < entry.roots.length; j++) {
      const root = normalizeAbsoluteHostPathForCrossHost(entry.roots[j]);
      if (root === null) {
        continue;
      }
      if (
        target.matchKey !== root.matchKey &&
        !target.matchKey.startsWith(`${root.matchKey}/`)
      ) {
        continue;
      }
      const prev = matchesByHost.get(entryHostId);
      if (prev === undefined || root.matchKey.length > prev.matchKeyLen) {
        matchesByHost.set(entryHostId, {
          target: {
            hostId: entryHostId,
            cwd: root.cleanPath,
            path: target.cleanPath
          },
          matchKeyLen: root.matchKey.length
        });
      }
    }
  }

  if (matchesByHost.size !== 1) {
    return null;
  }
  let matched: OrbitCrossHostFileTarget | null = null;
  matchesByHost.forEach((item: CrossHostBestMatch): void => {
    matched = item.target;
  });
  return matched;
}

export function normalizeGitRelPathSegments(rawPath: string): string {
  if (rawPath.length === 0) {
    return '';
  }
  const parts = rawPath.split('/');
  const out: string[] = [];
  for (let i = 0; i < parts.length; i++) {
    const seg = parts[i];
    if (seg.length === 0 || seg === '.') {
      continue;
    }
    out.push(seg);
  }
  return out.join('/');
}

/**
 * Normalizes a POSIX workspace path for exact per-host comparison without ever stripping
 * `/home/<user>`, `/Users/<user>`, `/root` prefixes, or legal trailing spaces (R3-P0-1 /
 * R3-P1-6 / R14-P1-3).
 * Expands leading `~` or `~/...` ONLY when an explicit absolute `hostHomeDir` is supplied.
 */
export function normalizeAbsoluteCwd(rawPath: string, hostHomeDir?: string | null): string {
  let clean = nonBlankPath(rawPath);
  if (clean.length === 0) {
    return '';
  }
  const cleanHome = nonBlankPath(hostHomeDir);
  if (cleanHome.length > 0 && cleanHome.startsWith('/')) {
    let normHome = cleanHome.replace(/\/+/g, '/');
    while (normHome.length > 1 && normHome.endsWith('/')) {
      normHome = normHome.substring(0, normHome.length - 1);
    }
    if (clean === '~') {
      clean = normHome;
    } else if (clean.startsWith('~/')) {
      clean = `${normHome}/${clean.substring(2)}`;
    }
  }
  clean = clean.replace(/\/+/g, '/');
  const isAbs = clean.startsWith('/');
  const rawParts = clean.split('/');
  const normParts: string[] = [];
  for (let i = 0; i < rawParts.length; i++) {
    const part = rawParts[i];
    if (part.length === 0 || part === '.') {
      continue;
    }
    normParts.push(part);
  }
  if (isAbs) {
    return normParts.length === 0 ? '/' : `/${normParts.join('/')}`;
  }
  return normParts.join('/');
}

export function cwdPathsEquivalent(
  pathA: string,
  pathB: string,
  hostHomeDir?: string | null
): boolean {
  const a = normalizeAbsoluteCwd(pathA, hostHomeDir);
  const b = normalizeAbsoluteCwd(pathB, hostHomeDir);
  if (a.length === 0 || b.length === 0) {
    return false;
  }
  return a === b;
}

/**
 * Normalizes a workspace-relative file path for exact receipt/target matching (R3-P1-1 / R14-P1-3).
 * Strips a matching `cwd/` prefix if present; preserves leading `/` for paths outside `cwd` and
 * preserves trailing spaces in filenames/cwds.
 */
export function normalizeWorkspaceRelPath(rawPath: string, cwd?: string | null): string {
  let clean = nonBlankPath(rawPath).replace(/\/+/g, '/');
  if (clean.length === 0) {
    return '';
  }
  if (cwd !== undefined && cwd !== null && cwd.trim().length > 0) {
    const normCwd = normalizeAbsoluteCwd(cwd);
    if (normCwd.length > 1 && clean.startsWith(`${normCwd}/`)) {
      clean = clean.substring(normCwd.length + 1);
    } else if (normCwd === '/' && clean.startsWith('/')) {
      clean = clean.substring(1);
    }
  }
  const isAbs = clean.startsWith('/');
  const rawParts = clean.split('/');
  const normParts: string[] = [];
  for (let i = 0; i < rawParts.length; i++) {
    const part = rawParts[i];
    if (part.length === 0 || part === '.') {
      continue;
    }
    normParts.push(part);
  }
  if (isAbs) {
    return normParts.length === 0 ? '/' : `/${normParts.join('/')}`;
  }
  return normParts.join('/');
}

export function isAutoCollapsedDiffPath(rawPath: string): boolean {
  const clean = rawPath.trim();
  if (clean.length === 0) {
    return false;
  }
  const lower = clean.toLowerCase();
  const base = basenameOfPath(clean).toLowerCase();
  if (
    base === 'cargo.lock' ||
    base === 'package-lock.json' ||
    base === 'pnpm-lock.yaml' ||
    base === 'yarn.lock' ||
    base === 'podfile.lock' ||
    base === 'oh-package-lock.json5'
  ) {
    return true;
  }
  if (lower.indexOf('uniffi') >= 0) {
    return true;
  }
  if (lower.startsWith('generated/') || lower.indexOf('/generated/') >= 0) {
    return true;
  }
  if (base.endsWith('.pbxproj')) {
    return true;
  }
  return false;
}

export function stripWorkspacePrefix(path: string, cwd: string): string {
  const cleanPath = nonBlankPath(path);
  let cleanCwd = nonBlankPath(cwd);
  while (cleanCwd.length > 1 && cleanCwd.endsWith('/')) {
    cleanCwd = cleanCwd.substring(0, cleanCwd.length - 1);
  }
  if (cleanPath.length === 0 || cleanCwd.length === 0 || cleanCwd === '~') {
    return cleanPath;
  }
  if (cleanPath === cleanCwd) {
    return '.';
  }
  if (cleanPath.startsWith(`${cleanCwd}/`)) {
    return cleanPath.substring(cleanCwd.length + 1);
  }
  return cleanPath;
}

function isAsciiLetter(code: number): boolean {
  return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
}

function hasWindowsDrivePrefix(path: string): boolean {
  return path.length >= 2 && isAsciiLetter(path.charCodeAt(0)) && path.charAt(1) === ':';
}

export function normalizeConflictFilePath(raw: string): string {
  let trimmed = raw.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const lowerPrefix = trimmed.slice(0, 8).toLowerCase();
  if (lowerPrefix === '\\\\?\\unc\\') {
    trimmed = '\\\\' + trimmed.slice(8);
  } else if (trimmed.startsWith('\\\\?\\')) {
    trimmed = trimmed.slice(4);
  }
  const isUnc = trimmed.startsWith('\\\\') || trimmed.startsWith('//');
  let norm = trimmed.replace(/\\/g, '/');
  while (norm.indexOf('//') >= 0) {
    norm = norm.replace(/\/\//g, '/');
  }
  if (isUnc && norm.startsWith('/')) {
    norm = '/' + norm;
  }
  while (norm.startsWith('./')) {
    norm = norm.slice(2);
  }
  while (norm.length > 1 && norm.endsWith('/')) {
    const isDriveRoot = norm.length === 3 && hasWindowsDrivePrefix(norm) && norm.charAt(2) === '/';
    if (isDriveRoot || norm === '//') {
      break;
    }
    norm = norm.slice(0, norm.length - 1);
  }
  return norm;
}

export function conflictFilePathKey(raw: string, caseInsensitive: boolean = false): string {
  const norm = normalizeConflictFilePath(raw);
  if (norm.length === 0) {
    return '';
  }
  const isWinAbs = norm.startsWith('//') || hasWindowsDrivePrefix(norm);
  return (caseInsensitive || isWinAbs) ? norm.toLowerCase() : norm;
}

export function shortConflictFileLabel(path: string, rootCwd: string): string {
  const normPath = normalizeConflictFilePath(path);
  if (normPath.length === 0) {
    return '';
  }
  const normRoot = normalizeConflictFilePath(rootCwd);
  if (normRoot.length > 0) {
    const caseFold = (hasWindowsDrivePrefix(normPath) || normPath.startsWith('//')) &&
      (hasWindowsDrivePrefix(normRoot) || normRoot.startsWith('//'));
    if (normPath === normRoot || (caseFold && normPath.toLowerCase() === normRoot.toLowerCase())) {
      return '.';
    }
    const prefix = normRoot === '/' || normRoot.endsWith('/') ? normRoot : `${normRoot}/`;
    if (caseFold) {
      if (normPath.toLowerCase().startsWith(prefix.toLowerCase())) {
        const rel = normPath.slice(prefix.length);
        return rel.length > 0 ? rel : '.';
      }
    } else if (normPath.startsWith(prefix)) {
      const rel = normPath.slice(prefix.length);
      return rel.length > 0 ? rel : '.';
    }
  }
  return normPath;
}
