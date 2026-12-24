import { OrbitGlyph, OrbitSymbolSource } from '../../theme/OrbitSymbolFont';
import { TimerConditionDto } from '../dto/OrbitAutomationsDto';
import { CustomSessionModeDto } from '../dto/OrbitCommonDto';
import { WorkspaceScriptInfoDto } from '../dto/OrbitWorkspaceDto';
import { basenameOfPath } from './OrbitPathHelpers';

export function formatProviderLabel(provider: string): string {
  const clean = provider.trim().toLowerCase();
  if (clean === 'antigravity' || clean === 'agy') {
    return 'Antigravity';
  }
  if (clean === 'codex' || clean === 'openai') {
    return 'Codex';
  }
  if (clean === 'claude_code' || clean === 'claude-code' || clean === 'claude') {
    return 'Claude Code';
  }
  if (clean === 'opencode' || clean === 'open_code' || clean === 'open-code') {
    return 'OpenCode';
  }
  if (clean === 'gemini_cli' || clean === 'gemini-cli' || clean === 'gemini') {
    return 'Gemini CLI';
  }
  if (clean === 'cursor_agent' || clean === 'cursor-agent' || clean === 'cursor') {
    return 'Cursor Agent';
  }
  if (clean === 'copilot' || clean === 'github_copilot' || clean === 'github-copilot' || clean === 'gh-copilot') {
    return 'GitHub Copilot';
  }
  if (clean === 'goose') {
    return 'Goose';
  }
  if (clean === 'pi' || clean === 'pi-coding-agent' || clean === 'pi_coding_agent') {
    return 'Pi';
  }
  if (clean === 'kimi' || clean === 'kimi_cli' || clean === 'kimi-cli') {
    return 'Kimi CLI';
  }
  if (clean === 'cline') {
    return 'Cline';
  }
  if (clean === 'mistral_vibe' || clean === 'mistral-vibe' || clean === 'vibe' || clean === 'vibe_acp' || clean === 'vibe-acp') {
    return 'Mistral Vibe';
  }
  if (clean === 'augment' || clean === 'auggie' || clean === 'augment_code' || clean === 'augment-code') {
    return 'Augment';
  }
  if (clean === 'dsh' || clean === 'deepseek' || clean === 'deepseek-harness' || clean === 'deepseek_harness') {
    return 'DeepSeek Harness';
  }
  if (clean === 'acp') {
    return 'ACP Agent';
  }
  if (clean.startsWith('acp:')) {
    const rawName = provider.trim().slice(4).trim();
    if (rawName.length > 0) {
      return rawName
        .split(/[-_]+/)
        .filter((seg: string): boolean => seg.length > 0)
        .map((seg: string): string => seg.charAt(0).toUpperCase() + seg.slice(1))
        .join(' ');
    }
    return 'ACP Agent';
  }
  if (clean.length === 0) {
    return 'Antigravity';
  }
  return provider
    .trim()
    .split(/[-_]+/)
    .filter((seg: string): boolean => seg.length > 0)
    .map((seg: string): string => seg.charAt(0).toUpperCase() + seg.slice(1))
    .join(' ');
}

export function formatEffortLabel(effort: string | null | undefined): string {
  if (effort === null || effort === undefined || effort.length === 0) {
    return '';
  }
  const clean = effort.trim().toLowerCase();
  if (clean === 'off') {
    return 'Off';
  }
  if (clean === 'low') {
    return 'Low';
  }
  if (clean === 'medium') {
    return 'Medium';
  }
  if (clean === 'xhigh' || clean === 'extra_high') {
    return 'Extra High';
  }
  if (clean === 'max') {
    return 'Max';
  }
  if (clean === 'ultra') {
    return 'Ultra';
  }
  if (clean === 'high') {
    return 'High';
  }
  return effort;
}

export function formatShortEffortLabel(effort: string | null | undefined): string {
  if (effort === null || effort === undefined || effort.length === 0) {
    return '';
  }
  const clean = effort.trim().toLowerCase();
  if (clean === 'off') {
    return 'Off';
  }
  if (clean === 'low') {
    return 'Low';
  }
  if (clean === 'medium') {
    return 'Med';
  }
  if (clean === 'xhigh' || clean === 'extra_high') {
    return 'XHigh';
  }
  if (clean === 'max') {
    return 'Max';
  }
  if (clean === 'ultra') {
    return 'Ultra';
  }
  if (clean === 'high') {
    return 'High';
  }
  return effort;
}

export function normalizeModeSlug(raw: string | CustomSessionModeDto | null | undefined): string {
  if (raw === null || raw === undefined) {
    return 'accept_edits';
  }
  if (typeof raw === 'string') {
    if (raw === 'plan' || raw.length === 0) {
      return 'default';
    }
    return raw;
  }
  if (raw.custom !== undefined && raw.custom.length > 0) {
    return raw.custom;
  }
  return 'default';
}

export function formatModeLabel(modeSlug: string): string {
  if (modeSlug === 'default' || modeSlug === 'plan') {
    return 'Always Ask';
  }
  if (modeSlug === 'auto') {
    return 'Auto';
  }
  if (modeSlug === 'accept_edits') {
    return 'Accept Edits';
  }
  if (modeSlug === 'full_access') {
    return 'Full Access';
  }
  return modeSlug;
}

export function formatTimerConditionLabel(cond: TimerConditionDto): string {
  if (cond.kind === 'any_message') {
    return 'until any message';
  }
  if (cond.kind === 'all_subagents_settled') {
    return 'until subagents settle';
  }
  if (cond.kind === 'all_peers_settled') {
    return 'until workspace peers settle';
  }
  if (cond.kind === 'sender' && cond.sender_id !== undefined && cond.sender_id.length > 0) {
    return `until ${cond.sender_id}`;
  }
  if (cond.kind === 'file_changed' && cond.path !== undefined && cond.path.length > 0) {
    return `until ${basenameOfPath(cond.path)} changes`;
  }
  return 'fixed timer';
}

export function formatWorkflowKindLabel(kind: string): string {
  if (kind === 'batch_csv') {
    return 'Batch CSV';
  }
  if (kind === 'best_of_n') {
    return 'Best-of-N';
  }
  return 'DAG';
}

export function isHostConnectionOnline(state: string | null | undefined): boolean {
  if (typeof state !== 'string') {
    return false;
  }
  const clean = state.trim().toLowerCase();
  return clean === 'online_direct' || clean === 'online_relay';
}

export function isHostConnectionConnecting(state: string | null | undefined): boolean {
  if (typeof state !== 'string') {
    return false;
  }
  const clean = state.trim().toLowerCase();
  return clean === 'connecting_direct' || clean === 'connecting_relay' || clean === 'connecting';
}

/**
 * Passive refresh actions (pull-to-refresh, host switching) should only initiate
 * `connectHost` when the host is disconnected/offline. Online or already-connecting
 * hosts preserve their live session so in-band refresh requests run immediately
 * without flashing offline or forcing a new Noise/Relay handshake.
 */
export function shouldConnectHostOnRefresh(state: string | null | undefined): boolean {
  return !isHostConnectionOnline(state) && !isHostConnectionConnecting(state);
}

export function formatRouteModeLabel(routeMode: string): string {
  if (routeMode === 'direct_only') {
    return 'Direct Only';
  }
  if (routeMode === 'ssh_tunnel') {
    return 'SSH Tunnel';
  }
  if (routeMode === 'relay_only') {
    return 'Relay Only';
  }
  return 'Auto';
}

export function formatQuotaResetCountdown(resetsAt: string | null | undefined): string {
  if (resetsAt === null || resetsAt === undefined) {
    return '';
  }
  const clean = resetsAt.trim();
  if (clean.length === 0) {
    return '';
  }
  let targetMs: number = NaN;
  if (/^\d+$/.test(clean)) {
    const num = Number(clean);
    targetMs = num < 100000000000 ? num * 1000 : num;
  } else {
    targetMs = Date.parse(clean);
  }
  if (Number.isNaN(targetMs)) {
    return clean.toLowerCase().startsWith('reset') ? clean : `Resets ${clean}`;
  }
  const diffMs = targetMs - Date.now();
  if (diffMs <= 0) {
    return 'Resets soon';
  }
  const totalMins = Math.max(1, Math.floor(diffMs / 60000));
  if (totalMins < 60) {
    return `Resets in ${totalMins}m`;
  }
  const hrs = Math.floor(totalMins / 60);
  const mins = totalMins % 60;
  if (hrs < 24) {
    return mins > 0 ? `Resets in ${hrs}h ${mins}m` : `Resets in ${hrs}h`;
  }
  const days = Math.floor(hrs / 24);
  const remHrs = hrs % 24;
  return remHrs > 0 ? `Resets in ${days}d ${remHrs}h` : `Resets in ${days}d`;
}

export function slashCommandSymbol(id: string): OrbitSymbolSource {
  if (id === 'plan') {
    return $r('sys.symbol.list_checkmark');
  }
  if (id === 'review') {
    return $r('sys.symbol.doc_text_badge_magnifyingglass');
  }
  if (id === 'verify') {
    return $r('sys.symbol.checkmark_shield');
  }
  if (id === 'diff') {
    return OrbitGlyph.GIT_COMPARE;
  }
  if (id === 'compact') {
    return OrbitGlyph.FOLD_VERTICAL;
  }
  if (id === 'ask' || id === 'supervised') {
    return $r('sys.symbol.security_shield');
  }
  if (id === 'auto') {
    return $r('sys.symbol.checkmark_shield');
  }
  if (id === 'edits') {
    return $r('sys.symbol.doc_plaintext_and_pencil');
  }
  if (id === 'full') {
    return $r('sys.symbol.key_shield_slash');
  }
  if (id === 'terminal') {
    return OrbitGlyph.TERMINAL_SQUARE;
  }
  if (id === 'fork') {
    return OrbitGlyph.GIT_FORK;
  }
  if (id === 'btw') {
    return $r('sys.symbol.questionmark_circle');
  }
  if (id === 'goal') {
    return $r('sys.symbol.dart_target');
  }
  if (id === 'files') {
    return $r('sys.symbol.folder');
  }
  if (id === 'browser') {
    return $r('sys.symbol.website');
  }
  if (id === 'export') {
    return $r('sys.symbol.arrow_down_to_line');
  }
  if (id === 'copy') {
    return $r('sys.symbol.doc_text_on_doc_text');
  }
  if (id === 'fast') {
    return $r('sys.symbol.bolt');
  }
  if (id === 'orbit') {
    return $r('sys.symbol.square_stack_3d');
  }
  if (id === 'orbit-handoff') {
    return $r('sys.symbol.arrow_up_circle');
  }
  if (id === 'orbit-committee') {
    return $r('sys.symbol.person_2');
  }
  if (id === 'orbit-advisor' || id.startsWith('skill:')) {
    return $r('sys.symbol.wand_and_stars');
  }
  if (id === 'new') {
    return $r('sys.symbol.notepad_badge_plus');
  }
  if (id === 'settings') {
    return $r('sys.symbol.gearshape');
  }
  return OrbitGlyph.TERMINAL;
}

export function parseRfc3339Ms(rfc3339: string): number {
  const trimmed = rfc3339.trim();
  if (trimmed.length === 0) {
    return 0;
  }
  const ms = Date.parse(trimmed);
  return Number.isFinite(ms) ? ms : 0;
}

export function formatCompactRelativeTime(rfc3339: string): string {
  const ms = parseRfc3339Ms(rfc3339);
  if (ms <= 0) {
    return '';
  }
  const deltaSecs = Math.max(0, Math.floor((Date.now() - ms) / 1000));
  if (deltaSecs < 60) {
    return 'now';
  }
  if (deltaSecs < 3600) {
    return `${Math.floor(deltaSecs / 60)}m`;
  }
  if (deltaSecs < 86400) {
    return `${Math.floor(deltaSecs / 3600)}h`;
  }
  if (deltaSecs < 604800) {
    return `${Math.floor(deltaSecs / 86400)}d`;
  }
  return `${Math.floor(deltaSecs / 604800)}w`;
}

// --- M2-Core & Full Feature Parity DTOs ---

/**
 * Formats a concise status/endpoint/error/command summary strictly from `WorkspaceScriptInfoDto`
 * fields (`last_error`, `proxy_url`, `port`, `command`). Note: `WorkspaceScriptInfoDto` carries
 * script runtime metadata rather than raw stdout logs.
 */
export function formatWorkspaceScriptStatusSummary(script: WorkspaceScriptInfoDto): string {
  const err = (script.last_error ?? '').trim();
  if (err.length > 0) {
    return err;
  }
  const url = (script.proxy_url ?? '').trim();
  if (url.length > 0) {
    return url;
  }
  if (script.port !== undefined && script.port !== null && script.port > 0) {
    return `:${script.port} · ${script.command}`;
  }
  return script.command;
}

export function formatWorkspaceScriptSummary(script: WorkspaceScriptInfoDto): string {
  return formatWorkspaceScriptStatusSummary(script);
}

/**
 * Compare two strings in Unicode scalar value (`codePointAt`) order, which is mathematically
 * identical to Rust `str::cmp` (UTF-8 lexicographical byte order) — avoiding UTF-16 surrogate
 * inversions such as `🚀` (`0xD83D < 0xFF21` in UTF-16, but `U+1F680 > U+FF21` in UTF-8) (`R5-Nit-2`).
 */
export function compareUnicodeCodePoints(a: string, b: string): number {
  let i = 0;
  let j = 0;
  const lenA = a.length;
  const lenB = b.length;
  while (i < lenA && j < lenB) {
    const cpA = a.codePointAt(i) ?? 0;
    const cpB = b.codePointAt(j) ?? 0;
    if (cpA !== cpB) {
      return cpA < cpB ? -1 : 1;
    }
    i += cpA > 0xFFFF ? 2 : 1;
    j += cpB > 0xFFFF ? 2 : 1;
  }
  if (i < lenA) {
    return 1;
  }
  if (j < lenB) {
    return -1;
  }
  return 0;
}
