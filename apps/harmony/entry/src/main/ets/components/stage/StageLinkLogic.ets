/**
 * Pure Markdown/Stage hyperlink parser & workspace file path resolver for HarmonyOS.
 * Parity with `apps/desktop/src/lib/file-links.ts`:
 * - `http://` / `https://` / `mailto:` -> external browser/handler
 * - `file://...`, `vscode://file/...`, `cursor://file/...`, `zed://file/...`, or bare file paths
 *   with optional `#L12-L40` / `#12` / `:12:5` / `:12-20` suffixes -> Orbit File Preview sheet
 * - `javascript:` / `data:` / `vbscript:` / `blob:` / `about:` -> safely rejected
 */

import { isSafeNonWebSchemeLink } from './OrbitExternalLinkLogic';

export type StageLinkTargetKind = 'external' | 'file' | 'anchor';

export interface StageLinkTarget {
  kind: StageLinkTargetKind;
  url: string;
  rawPath: string;
  startLine: number | null;
  endLine: number | null;
  fragment: string;
}

interface ParsedLineRange {
  startLine: number | null;
  endLine: number | null;
}

interface StrippedPathLine {
  path: string;
  startLine: number | null;
  endLine: number | null;
}

const DISALLOWED_SCHEMES: string[] = [
  'javascript:',
  'data:',
  'vbscript:',
  'blob:',
  'about:',
  'intent:',
  'content:',
  'android.resource:',
  'android-app:',
  'datashare:',
  'fileability:',
  'want:'
];

const EDITOR_FILE_SCHEMES: string[] = [
  'vscode:',
  'vscode-insiders:',
  'zed:',
  'cursor:'
];

function safeDecodeUriSegment(raw: string): string {
  try {
    return decodeURIComponent(raw);
  } catch (_err) {
    return raw;
  }
}

function parsePositiveInt(raw: string): number | null {
  if (raw.length === 0) {
    return null;
  }
  const n = Number.parseInt(raw, 10);
  if (!Number.isFinite(n) || n <= 0) {
    return null;
  }
  return n;
}

function normalizeRange(start: number | null, end: number | null): ParsedLineRange {
  if (start === null) {
    return { startLine: null, endLine: null };
  }
  if (end === null || end < start) {
    return { startLine: start, endLine: null };
  }
  return { startLine: start, endLine: end };
}

function parseLineHash(rawHash: string): ParsedLineRange {
  const clean = rawHash.startsWith('#') ? rawHash.substring(1).trim() : rawHash.trim();
  if (clean.length === 0) {
    return { startLine: null, endLine: null };
  }
  // `#L12-L40`, `#L12-40`, `#L12C5`, `#L12`
  const githubMatch = /^[lL](\d+)(?:[cC]\d+)?(?:-[lL]?(\d+)(?:[cC]\d+)?)?$/.exec(clean);
  if (githubMatch !== null) {
    return normalizeRange(
      parsePositiveInt(githubMatch[1]),
      githubMatch[2] !== undefined ? parsePositiveInt(githubMatch[2]) : null
    );
  }
  // `#12-40`, `#12:5`, `#12:5-40:8`, `#12`
  const plainMatch = /^(\d+)(?::\d+)?(?:-(\d+)(?::\d+)?)?$/.exec(clean);
  if (plainMatch !== null) {
    return normalizeRange(
      parsePositiveInt(plainMatch[1]),
      plainMatch[2] !== undefined ? parsePositiveInt(plainMatch[2]) : null
    );
  }
  return { startLine: null, endLine: null };
}

function stripPathLineSuffix(rawPath: string): StrippedPathLine {
  let working = rawPath;
  let startLine: number | null = null;
  let endLine: number | null = null;

  // Strip `#L12-L40` / `#12` hash suffix first
  const hashIdx = working.indexOf('#');
  if (hashIdx >= 0) {
    const hashPart = working.substring(hashIdx);
    const parsedHash = parseLineHash(hashPart);
    startLine = parsedHash.startLine;
    endLine = parsedHash.endLine;
    working = working.substring(0, hashIdx);
  }

  // Strip `?query` if present
  const queryIdx = working.indexOf('?');
  if (queryIdx >= 0) {
    working = working.substring(0, queryIdx);
  }

  // Strip trailing `:L10-L20` / `:L10` / `:L10C5-L20C8` (never stripping Windows drive `C:\`)
  const colonLRangeMatch = /^(.*?):[lL](\d+)(?:[cC]\d+)?(?:-[lL]?(\d+)(?:[cC]\d+)?)?$/.exec(working);
  if (colonLRangeMatch !== null && colonLRangeMatch[1].length > 1) {
    const lineStart = parsePositiveInt(colonLRangeMatch[2]);
    const lineEnd = colonLRangeMatch[3] !== undefined ? parsePositiveInt(colonLRangeMatch[3]) : null;
    if (lineStart !== null) {
      working = colonLRangeMatch[1];
      if (startLine === null) {
        const range = normalizeRange(lineStart, lineEnd);
        startLine = range.startLine;
        endLine = range.endLine;
      }
    }
  } else {
    // Strip trailing `:12:5-20:8`, `:12:5-20`, `:12-20:8`, `:12-20`, `:12:5`, or `:12`
    const colonRangeMatch = /^(.*?):(\d+)(?::(\d+))?(?:-(\d+)(?::(\d+))?)?$/.exec(working);
    if (colonRangeMatch !== null && colonRangeMatch[1].length > 1) {
      const lineStart = parsePositiveInt(colonRangeMatch[2]);
      const lineEnd = colonRangeMatch[4] !== undefined ? parsePositiveInt(colonRangeMatch[4]) : null;
      if (lineStart !== null) {
        working = colonRangeMatch[1];
        if (startLine === null) {
          const range = normalizeRange(lineStart, lineEnd);
          startLine = range.startLine;
          endLine = range.endLine;
        }
      }
    }
  }

  return {
    path: working,
    startLine: startLine,
    endLine: endLine
  };
}

function normalizeWindowsDriveLeadingSlash(pathVal: string): string {
  if (/^\/[a-zA-Z]:[\\/]/.test(pathVal)) {
    return pathVal.substring(1);
  }
  return pathVal;
}

function parseFileSchemeUri(rawUri: string): StageLinkTarget | null {
  // Handle `file:///abs/path#L10-L20`, `FILE://LOCALHOST/abs/path`, `file://rel/path`
  const rest = rawUri.substring('file:'.length);
  const localhostPrefix = '//localhost/';
  let body = rest;
  if (body.startsWith('///')) {
    body = body.substring(2); // Keep single leading `/`
  } else if (
    body.length >= localhostPrefix.length &&
    body.substring(0, localhostPrefix.length).toLowerCase() === localhostPrefix
  ) {
    body = body.substring('//localhost'.length); // Keep leading `/`
  } else if (body.startsWith('//')) {
    body = body.substring(2);
  }
  const stripped = stripPathLineSuffix(body);
  const decoded = normalizeWindowsDriveLeadingSlash(safeDecodeUriSegment(stripped.path));
  if (decoded.trim().length === 0) {
    return null;
  }
  return {
    kind: 'file',
    url: '',
    rawPath: decoded,
    startLine: stripped.startLine,
    endLine: stripped.endLine,
    fragment: ''
  };
}

function parseEditorFileSchemeUri(rawUri: string, schemeLength: number): StageLinkTarget | null {
  const rest = rawUri.substring(schemeLength);
  if (!rest.startsWith('//')) {
    return null;
  }
  const afterSlashes = rest.substring(2);
  const slashIdx = afterSlashes.indexOf('/');
  if (slashIdx < 0) {
    return null;
  }
  const host = afterSlashes.substring(0, slashIdx).toLowerCase();
  if (host !== 'file') {
    return null;
  }
  let pathname = afterSlashes.substring(slashIdx);
  if (pathname.startsWith('//')) {
    pathname = pathname.substring(1);
  }
  const stripped = stripPathLineSuffix(pathname);
  const decoded = normalizeWindowsDriveLeadingSlash(safeDecodeUriSegment(stripped.path));
  if (decoded.trim().length === 0) {
    return null;
  }
  return {
    kind: 'file',
    url: '',
    rawPath: decoded,
    startLine: stripped.startLine,
    endLine: stripped.endLine,
    fragment: ''
  };
}

export function parseStageLinkTarget(rawHref: string): StageLinkTarget | null {
  const trimmed = rawHref.trim();
  if (trimmed.length === 0) {
    return null;
  }
  if (trimmed.startsWith('#')) {
    return {
      kind: 'anchor',
      url: '',
      rawPath: '',
      startLine: null,
      endLine: null,
      fragment: trimmed.substring(1)
    };
  }

  const schemeMatch = /^([a-zA-Z][a-zA-Z0-9+.-]*):/.exec(trimmed);
  const hasWindowsDrive = /^[a-zA-Z]:[\\/]/.test(trimmed);

  if (schemeMatch !== null && !hasWindowsDrive) {
    const scheme = `${schemeMatch[1].toLowerCase()}:`;
    if (DISALLOWED_SCHEMES.indexOf(scheme) >= 0) {
      return null;
    }
    if (scheme === 'http:' || scheme === 'https:' || scheme === 'mailto:') {
      return {
        kind: 'external',
        url: trimmed,
        rawPath: '',
        startLine: null,
        endLine: null,
        fragment: ''
      };
    }
    if (scheme === 'file:') {
      return parseFileSchemeUri(trimmed);
    }
    if (EDITOR_FILE_SCHEMES.indexOf(scheme) >= 0) {
      return parseEditorFileSchemeUri(trimmed, scheme.length);
    }
    if (isSafeNonWebSchemeLink(trimmed)) {
      return {
        kind: 'external',
        url: trimmed,
        rawPath: '',
        startLine: null,
        endLine: null,
        fragment: ''
      };
    }
    if (trimmed.indexOf('://') >= 0) {
      return null;
    }
  }

  // Bare file path (`apps/harmony/...`, `./foo.ets#L10`, `/abs/path/file.rs:42`, `~/notes.md`)
  const stripped = stripPathLineSuffix(trimmed);
  const decoded = safeDecodeUriSegment(stripped.path);
  if (decoded.trim().length === 0) {
    return null;
  }
  return {
    kind: 'file',
    url: '',
    rawPath: decoded,
    startLine: stripped.startLine,
    endLine: stripped.endLine,
    fragment: ''
  };
}

function normalizeSlashes(input: string): string {
  if (input.trim().length === 0) {
    return '';
  }
  return input.replace(/\\/g, '/');
}

function resolveAgainstBaseFile(linkPath: string, baseFilePath: string): string {
  const cleanLink = normalizeSlashes(linkPath);
  const cleanBase = normalizeSlashes(baseFilePath);
  if (
    cleanBase.length === 0 ||
    cleanLink.startsWith('/') ||
    cleanLink.startsWith('~/') ||
    /^[a-zA-Z]:\//.test(cleanLink)
  ) {
    return cleanLink;
  }
  const lastSlash = cleanBase.lastIndexOf('/');
  if (lastSlash < 0) {
    return cleanLink;
  }
  const baseDir = cleanBase.substring(0, lastSlash);
  const combined: string[] = [];
  const baseParts = baseDir.split('/');
  for (let i = 0; i < baseParts.length; i++) {
    if (baseParts[i].length > 0) {
      combined.push(baseParts[i]);
    }
  }
  const linkParts = cleanLink.split('/');
  for (let i = 0; i < linkParts.length; i++) {
    const seg = linkParts[i];
    if (seg.length === 0 || seg === '.') {
      continue;
    }
    if (seg === '..') {
      if (combined.length > 0 && combined[combined.length - 1] !== '..') {
        combined.pop();
      } else if (!cleanBase.startsWith('/')) {
        combined.push('..');
      }
    } else {
      combined.push(seg);
    }
  }
  const prefix = cleanBase.startsWith('/') ? '/' : '';
  const joined = `${prefix}${combined.join('/')}`;
  return joined.length > 0 ? joined : cleanLink;
}

/**
 * Normalizes a parsed file link path against the active workspace `cwd` and optional cached
 * workspace file list so both absolute `file:///repo/a/b.ets` and shortened relative paths
 * (`b.ets` or `panel/b.ets`) open directly in Orbit's File Preview.
 */
export function resolveStageFileLinkPath(
  rawPath: string,
  activeCwd: string,
  workspaceFiles?: string[],
  baseFilePath?: string
): string {
  let candidate = normalizeSlashes(rawPath);
  if (candidate.length === 0) {
    return '';
  }
  if (
    baseFilePath !== undefined &&
    baseFilePath.trim().length > 0 &&
    (candidate.startsWith('./') || candidate.startsWith('../'))
  ) {
    candidate = resolveAgainstBaseFile(candidate, baseFilePath);
  }
  if (candidate.startsWith('./')) {
    candidate = candidate.substring(2);
  }

  const cleanCwd = (activeCwd.trim().length > 0 ? activeCwd.replace(/\\/g, '/') : '').replace(/\/+$/, '');
  if (cleanCwd.length > 0 && cleanCwd !== '~' && candidate.startsWith(`${cleanCwd}/`)) {
    candidate = candidate.substring(cleanCwd.length + 1);
  }

  if (workspaceFiles !== undefined && workspaceFiles.length > 0) {
    const stripped = candidate.replace(/^\.\//, '').replace(/^\/+/, '');
    if (stripped.length > 0) {
      for (let i = 0; i < workspaceFiles.length; i++) {
        if (workspaceFiles[i] === stripped) {
          return stripped;
        }
      }
      const suffix = `/${stripped}`;
      let uniqueMatch: string | null = null;
      for (let i = 0; i < workspaceFiles.length; i++) {
        const f = workspaceFiles[i];
        if (f === stripped || f.endsWith(suffix)) {
          if (uniqueMatch !== null && uniqueMatch !== f) {
            uniqueMatch = null;
            break;
          }
          uniqueMatch = f;
        }
      }
      if (uniqueMatch !== null) {
        return uniqueMatch;
      }
    }
  }

  return candidate;
}

const DIRECT_IMAGE_PREVIEW_EXTENSIONS: string[] = [
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'ico',
  'heic',
  'heif',
  'avif',
  'tif',
  'tiff'
];

/**
 * Returns `true` when `rawPath` refers to a raster image file that should open directly in
 * Orbit's native full-screen image viewer without passing through the half-sheet file viewer.
 *
 * Intentionally excludes `.svg`, which the daemon serves as `content_kind = "text"` XML source.
 */
export function isDirectImagePreviewPath(rawPath: string): boolean {
  const trimmed = rawPath.trim();
  if (trimmed.length === 0) {
    return false;
  }
  const stripped = stripPathLineSuffix(trimmed).path;
  const queryIdx = stripped.indexOf('?');
  const withoutQuery = queryIdx >= 0 ? stripped.substring(0, queryIdx) : stripped;
  const normalized = withoutQuery.replace(/\\/g, '/');
  const slashIdx = normalized.lastIndexOf('/');
  const filename = slashIdx >= 0 ? normalized.substring(slashIdx + 1) : normalized;
  const dotIdx = filename.lastIndexOf('.');
  if (dotIdx <= 0 || dotIdx + 1 >= filename.length) {
    return false;
  }
  const ext = filename.substring(dotIdx + 1).toLowerCase();
  return DIRECT_IMAGE_PREVIEW_EXTENSIONS.indexOf(ext) >= 0;
}
