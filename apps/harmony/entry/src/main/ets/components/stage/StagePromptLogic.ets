import { PromptBadgeDto } from '../../model/OrbitTypes';

function normalizeSlashBadge(raw: string): string {
  const trimmed = raw.trim();
  if (trimmed.length === 0) {
    return '';
  }
  return trimmed.startsWith('/') ? trimmed : `/${trimmed}`;
}

export interface SeparatedPromptBadges {
  slashDirective: string;
  attachmentBadges: PromptBadgeDto[];
}

/**
 * Separates `slash` badges from attachment badges so slash directives render ONCE
 * (aligned with desktop `stage-prompt-controls.tsx:940-964`).
 */
export function separatePromptBadges(
  explicitSlashDirective: string,
  badges: PromptBadgeDto[]
): SeparatedPromptBadges {
  let slashDirective = normalizeSlashBadge(explicitSlashDirective);
  const attachmentBadges: PromptBadgeDto[] = [];
  for (let i = 0; i < badges.length; i++) {
    const b = badges[i];
    if (b.kind === 'slash') {
      if (slashDirective.length === 0 && b.label.trim().length > 0) {
        slashDirective = normalizeSlashBadge(b.label);
      }
      continue;
    }
    attachmentBadges.push(b);
  }
  return {
    slashDirective: slashDirective,
    attachmentBadges: attachmentBadges
  };
}

/**
 * Strips a duplicated leading slash directive from body text when the pill already displays
 * the identical command (case-insensitive), preventing `/plan` from rendering twice.
 */
export function stripDuplicatedLeadingDirective(bodyText: string, slashDirective: string): string {
  const trimmedBody = bodyText.trim();
  const normalizedDir = normalizeSlashBadge(slashDirective);
  if (trimmedBody.length === 0 || normalizedDir.length === 0) {
    return trimmedBody;
  }
  if (trimmedBody.toLowerCase() === normalizedDir.toLowerCase()) {
    return '';
  }
  if (trimmedBody.length > normalizedDir.length) {
    const prefix = trimmedBody.substring(0, normalizedDir.length);
    const nextChar = trimmedBody.charAt(normalizedDir.length);
    if (prefix.toLowerCase() === normalizedDir.toLowerCase() && /\s/.test(nextChar)) {
      return trimmedBody.substring(normalizedDir.length).trim();
    }
  }
  return trimmedBody;
}
