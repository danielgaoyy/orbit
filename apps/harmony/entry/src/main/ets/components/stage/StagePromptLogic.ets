import { PromptBadgeDto } from '../../model/OrbitTypes';

export const PROMPT_COLLAPSED_MAX_LINES: number = 5;

const STAGE_MAX_READING_WIDTH_VP: number = 740;
const STAGE_HORIZONTAL_PADDING_VP: number = 32;
const PROMPT_BUBBLE_MAX_WIDTH_RATIO: number = 0.86;
const PROMPT_BUBBLE_HORIZONTAL_PADDING_VP: number = 28;
const PROMPT_BODY_FONT_SIZE_VP: number = 14;
const PROMPT_BODY_LETTER_SPACING_VP: number = 0.1;
const PROMPT_BODY_MAX_FONT_SCALE: number = 2.0;
const PROMPT_BODY_MIN_FONT_SCALE: number = 0.85;
const PROMPT_LATIN_ADVANCE_RATIO: number = 0.54;
const PROMPT_CJK_CHAR_UNIT_WEIGHT: number = 1.85;
const PROMPT_WRAP_SLACK_RATIO: number = 0.95;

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

/**
 * CJK-weighted, viewport-width and font-scale aware pre-measurement heuristic predicting
 * whether `body` wraps beyond `maxLines` inside a right-aligned `StagePromptBubble`.
 * Eliminates first-frame collapse/expand flash on CJK prose, large accessibility font scales,
 * and wide tablet/desktop viewports before `onAreaChange` provides exact layout metrics.
 */
export function isLongPromptHeuristic(
  body: string,
  viewportWidthVp: number = 390,
  fontScale: number = 1.0,
  maxLines: number = PROMPT_COLLAPSED_MAX_LINES
): boolean {
  if (body.length === 0) {
    return false;
  }
  const safeMaxLines: number = Number.isFinite(maxLines) && maxLines >= 1
    ? Math.floor(maxLines)
    : PROMPT_COLLAPSED_MAX_LINES;
  const safeViewportVp: number = Number.isFinite(viewportWidthVp) && viewportWidthVp > 0
    ? viewportWidthVp
    : 390;
  const safeScale: number = Number.isFinite(fontScale) && fontScale > 0
    ? Math.max(PROMPT_BODY_MIN_FONT_SCALE, Math.min(PROMPT_BODY_MAX_FONT_SCALE, fontScale))
    : 1.0;

  const stageWidthVp: number = Math.min(
    STAGE_MAX_READING_WIDTH_VP,
    Math.max(200, safeViewportVp - STAGE_HORIZONTAL_PADDING_VP)
  );
  const bubbleContentWidthVp: number = Math.max(
    120,
    stageWidthVp * PROMPT_BUBBLE_MAX_WIDTH_RATIO - PROMPT_BUBBLE_HORIZONTAL_PADDING_VP
  );
  const latinAdvanceVp: number =
    PROMPT_BODY_FONT_SIZE_VP * safeScale * PROMPT_LATIN_ADVANCE_RATIO + PROMPT_BODY_LETTER_SPACING_VP;
  const unitsPerLine: number = Math.max(
    8,
    (bubbleContentWidthVp / latinAdvanceVp) * PROMPT_WRAP_SLACK_RATIO
  );

  let visualLines: number = 0;
  let lineUnits: number = 0;
  const len: number = body.length;
  for (let i = 0; i < len; i++) {
    const code: number = body.charCodeAt(i);
    if (code === 10) {
      visualLines += lineUnits <= 0 ? 1 : Math.max(1, Math.ceil(lineUnits / unitsPerLine));
      if (visualLines > safeMaxLines) {
        return true;
      }
      lineUnits = 0;
      continue;
    }
    if (code === 13) {
      continue;
    }
    if (code >= 0xD800 && code <= 0xDBFF && i + 1 < len) {
      const nextCode: number = body.charCodeAt(i + 1);
      if (nextCode >= 0xDC00 && nextCode <= 0xDFFF) {
        i += 1;
      }
      lineUnits += PROMPT_CJK_CHAR_UNIT_WEIGHT;
    } else if (code >= 0x2E80) {
      lineUnits += PROMPT_CJK_CHAR_UNIT_WEIGHT;
    } else if (code === 9) {
      lineUnits += 4;
    } else {
      lineUnits += 1;
    }
    const projectedLines: number = visualLines + Math.max(1, Math.ceil(lineUnits / unitsPerLine));
    if (projectedLines > safeMaxLines) {
      return true;
    }
  }
  visualLines += lineUnits <= 0 ? 1 : Math.max(1, Math.ceil(lineUnits / unitsPerLine));
  return visualLines > safeMaxLines;
}
