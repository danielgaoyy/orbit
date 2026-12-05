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
  imageBadges: PromptBadgeDto[];
  attachmentBadges: PromptBadgeDto[];
}

/**
 * Separates `slash`, `image`, and non-image attachment badges so:
 * - `slashDirective` renders ONCE inside the prompt bubble;
 * - `imageBadges` render as right-aligned rounded thumbnails cleanly ABOVE the prompt bubble;
 * - `attachmentBadges` render inside the top of the prompt bubble (aligned with desktop
 *   `stage-prompt-controls.tsx:940-964`).
 */
export function separatePromptBadges(
  explicitSlashDirective: string,
  badges: PromptBadgeDto[]
): SeparatedPromptBadges {
  let slashDirective = normalizeSlashBadge(explicitSlashDirective);
  const imageBadges: PromptBadgeDto[] = [];
  const attachmentBadges: PromptBadgeDto[] = [];
  for (let i = 0; i < badges.length; i++) {
    const b = badges[i];
    if (b.kind === 'slash') {
      if (slashDirective.length === 0 && b.label.trim().length > 0) {
        slashDirective = normalizeSlashBadge(b.label);
      }
      continue;
    }
    if (b.kind === 'image') {
      imageBadges.push(b);
      continue;
    }
    attachmentBadges.push(b);
  }
  return {
    slashDirective: slashDirective,
    imageBadges: imageBadges,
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
    if (prefix.toLowerCase() === normalizedDir.toLowerCase() && nextChar.trim().length === 0) {
      return trimmedBody.substring(normalizedDir.length).trim();
    }
  }
  return trimmedBody;
}
