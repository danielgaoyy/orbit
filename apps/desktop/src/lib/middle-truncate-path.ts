/**
 * Pure file-path middle-truncation helper (DOM- and React-free for direct Node unit tests).
 *
 * Aligns Desktop step rows and file badges with HarmonyOS mobile's `EllipsisMode.CENTER` path
 * rendering so directory prefixes elide in the middle while the filename and file suffix stay
 * visible at every viewport width.
 */

export interface MiddleTruncatedPathParts {
  head: string;
  tail: string;
}

const MAX_UNSPLIT_TAIL_CHARS = 26;
const MIN_BARE_SPLIT_LENGTH = 16;

export function isFilePathStepKind(kind: string): boolean {
  return (
    kind === "file_read" ||
    kind === "file_edit" ||
    kind === "file_create" ||
    kind === "read" ||
    kind === "edit" ||
    kind === "create" ||
    kind === "write"
  );
}

function resolveLongFilenameTailLength(filename: string): number {
  const dotIdx = filename.lastIndexOf(".");
  let extLen = 0;
  if (dotIdx > 0 && filename.length - dotIdx <= 12) {
    extLen = filename.length - dotIdx;
    // Preserve compound suffixes like `.test.ts`, `.spec.tsx`, `.d.ts`, `.tar.gz`.
    const prevDotIdx = filename.lastIndexOf(".", dotIdx - 1);
    if (prevDotIdx > 0 && filename.length - prevDotIdx <= 14) {
      extLen = filename.length - prevDotIdx;
    }
  }
  const preferred = Math.max(extLen + 12, 16);
  return Math.min(preferred, MAX_UNSPLIT_TAIL_CHARS, Math.floor(filename.length * 0.65));
}

/**
 * Split `rawPath` into `(head, tail)` so `head` can truncate with CSS `text-overflow: ellipsis`
 * while `tail` stays `flex-shrink: 0`, producing responsive middle-ellipsis that always preserves
 * the filename and extension (e.g. `/home/.../crates/…/account_slots.rs`).
 */
export function splitMiddleTruncatedPath(rawPath: string): MiddleTruncatedPathParts {
  if (!rawPath) return { head: "", tail: "" };
  const sepIdx = Math.max(rawPath.lastIndexOf("/"), rawPath.lastIndexOf("\\"));

  if (sepIdx > 0 && sepIdx < rawPath.length - 1) {
    const tailWithSep = rawPath.slice(sepIdx);
    if (tailWithSep.length <= MAX_UNSPLIT_TAIL_CHARS) {
      return {
        head: rawPath.slice(0, sepIdx),
        tail: tailWithSep,
      };
    }
    const basename = rawPath.slice(sepIdx + 1);
    const tailLen = resolveLongFilenameTailLength(basename);
    if (tailLen > 0 && tailLen < rawPath.length) {
      return {
        head: rawPath.slice(0, rawPath.length - tailLen),
        tail: rawPath.slice(rawPath.length - tailLen),
      };
    }
  }

  if (rawPath.length < MIN_BARE_SPLIT_LENGTH) {
    return { head: rawPath, tail: "" };
  }
  const tailLen = resolveLongFilenameTailLength(rawPath);
  if (tailLen <= 0 || tailLen >= rawPath.length) {
    return { head: rawPath, tail: "" };
  }
  return {
    head: rawPath.slice(0, rawPath.length - tailLen),
    tail: rawPath.slice(rawPath.length - tailLen),
  };
}
