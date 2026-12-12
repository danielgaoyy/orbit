import type { GitBranchInfo } from "./ipc/types.ts";

const MAX_BRANCH_NAME_BYTES = 256;
const utf8Encoder = new TextEncoder();

export interface BranchDraftValidation {
  valid: boolean;
  normalized: string;
  reason?: "empty" | "whitespace" | "invalid_syntax";
}

export interface CreateBranchEligibility {
  canCreate: boolean;
  normalizedName: string;
  exactMatchExists: boolean;
  invalidReason?: "whitespace" | "invalid_syntax";
}

function hasControlCharacter(value: string): boolean {
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) {
      return true;
    }
  }
  return false;
}

/**
 * Validates a user-typed local branch name draft before showing `+ Create & switch`
 * or dispatching `gitCheckoutBranch(..., { create: true })`.
 * Mirrors daemon `validate_branch_name` and `git check-ref-format --branch` rules.
 */
export function validateLocalBranchDraft(raw: string): BranchDraftValidation {
  const normalized = raw.trim();
  if (!normalized) {
    return { valid: false, normalized: "", reason: "empty" };
  }
  if (/\s/.test(normalized) || hasControlCharacter(normalized)) {
    return { valid: false, normalized, reason: "whitespace" };
  }
  if (utf8Encoder.encode(normalized).byteLength > MAX_BRANCH_NAME_BYTES) {
    return { valid: false, normalized, reason: "invalid_syntax" };
  }
  if (
    normalized === "@" ||
    normalized.startsWith("-") ||
    normalized.startsWith("+") ||
    normalized.startsWith(":") ||
    normalized.startsWith("/") ||
    normalized.endsWith("/") ||
    normalized.endsWith(".") ||
    normalized.includes("..") ||
    normalized.includes("//") ||
    normalized.includes("@{") ||
    /[:~^?*[\]\\]/.test(normalized)
  ) {
    return { valid: false, normalized, reason: "invalid_syntax" };
  }

  const segments = normalized.split("/");
  for (const segment of segments) {
    if (
      !segment ||
      segment === "." ||
      segment === ".." ||
      segment.startsWith(".") ||
      segment.endsWith(".lock")
    ) {
      return { valid: false, normalized, reason: "invalid_syntax" };
    }
  }

  return { valid: true, normalized };
}

/**
 * Case-insensitively filters and ranks local branches while preserving recent
 * committer-date order within each match tier (exact -> prefix -> substring).
 */
export function filterAndOrderBranches(
  branches: readonly GitBranchInfo[],
  query: string,
): GitBranchInfo[] {
  const needle = query.trim().toLowerCase();
  if (!needle) {
    return [...branches].sort((a, b) => Number(Boolean(b.is_current)) - Number(Boolean(a.is_current)));
  }

  const scored: Array<{ branch: GitBranchInfo; tier: number; idx: number }> = [];
  for (let idx = 0; idx < branches.length; idx += 1) {
    const branch = branches[idx];
    const lower = branch.name.toLowerCase();
    if (!lower.includes(needle)) continue;
    const tier = lower === needle ? 0 : lower.startsWith(needle) ? 1 : 2;
    scored.push({ branch, tier, idx });
  }

  scored.sort((a, b) => (a.tier !== b.tier ? a.tier - b.tier : a.idx - b.idx));
  return scored.map((entry) => entry.branch);
}

/**
 * Determines whether the inline branch picker should present a dynamic
 * `+ Create & switch "<branch>"` action for the current search input.
 */
export function canOfferCreateBranch(
  query: string,
  branches: readonly GitBranchInfo[],
): CreateBranchEligibility {
  const validation = validateLocalBranchDraft(query);
  const exactMatchExists =
    validation.normalized.length > 0 &&
    branches.some((branch) => branch.name === validation.normalized);
  const canCreate = validation.valid && !exactMatchExists;

  return {
    canCreate,
    normalizedName: validation.normalized,
    exactMatchExists,
    invalidReason:
      !validation.valid && validation.reason && validation.reason !== "empty"
        ? validation.reason
        : undefined,
  };
}

/**
 * Formats an absolute worktree path down to its trailing two segments for
 * compact inline hints (`.../parent/worktree-dir`).
 */
export function formatWorktreeShortPath(path: string): string {
  const trimmed = path.trim();
  if (!trimmed) return "";
  const segments = trimmed.split(/[/\\]+/).filter(Boolean);
  if (segments.length <= 2) {
    return trimmed;
  }
  return `…/${segments.slice(-2).join("/")}`;
}
