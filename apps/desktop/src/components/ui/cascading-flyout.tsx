import type * as React from "react";
import { Check, ChevronRight } from "lucide-react";
import { cn } from "@/lib/utils";

export const HOVER_INTENT_MS = 90;

/**
 * Computes vertical offset and left/right flip for a sub-flyout anchored beside a row
 * inside a floating menu card without overflowing viewport bounds.
 */
export function computeFlyoutPosition(
  anchorEl: HTMLElement,
  rowEl: HTMLElement,
  flyoutEl: HTMLElement,
  originTopOffset = 0,
  forceFlipLeft = false,
): { top: number; flipLeft: boolean } {
  const anchorRect = anchorEl.getBoundingClientRect();
  const rowRect = rowEl.getBoundingClientRect();
  const originY = anchorRect.top + originTopOffset;
  const edgeMargin = 12;
  const desiredTop = rowRect.top - originY - 5;
  const clampedTop = Math.round(
    Math.max(
      edgeMargin - originY,
      Math.min(desiredTop, window.innerHeight - edgeMargin - originY - flyoutEl.offsetHeight),
    ),
  );
  const w = flyoutEl.offsetWidth;
  const flipLeft =
    forceFlipLeft ||
    (anchorRect.right + w + 8 > window.innerWidth - edgeMargin &&
      anchorRect.left - w - 8 >= edgeMargin);
  return { top: clampedTop, flipLeft };
}

/**
 * Handles vertical arrow navigation and Left/Escape dismissal inside a cascading flyout.
 */
export function handleFlyoutKeyboard(
  e: React.KeyboardEvent,
  container: HTMLElement | null,
  itemSelector: string,
  onCloseBack: () => void,
): void {
  if (e.key === "ArrowLeft" || e.key === "Escape") {
    e.preventDefault();
    e.stopPropagation();
    onCloseBack();
    return;
  }
  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    const buttons = Array.from(container?.querySelectorAll<HTMLButtonElement>(itemSelector) ?? []);
    if (buttons.length === 0) return;
    e.preventDefault();
    e.stopPropagation();
    const cur = buttons.indexOf(document.activeElement as HTMLButtonElement);
    const delta = e.key === "ArrowDown" ? 1 : -1;
    buttons[cur < 0 ? 0 : (cur + delta + buttons.length) % buttons.length]?.focus();
  }
}

/**
 * Trailing checkmark / flyout chevron slot shared by cascading model pickers.
 */
export function FlyoutTrailingIndicator({
  hasFlyout,
  isActive,
  isOpen,
  ariaLabel,
  hoverGroupClass,
  onMouseEnter,
  onClick,
}: {
  hasFlyout: boolean;
  isActive: boolean;
  isOpen: boolean;
  ariaLabel: string;
  hoverGroupClass: { hideCheck: string; showChevron: string; textHover: string };
  onMouseEnter: () => void;
  onClick: (e: React.MouseEvent) => void;
}) {
  if (hasFlyout) {
    return (
      <button
        type="button"
        aria-label={ariaLabel}
        aria-expanded={isOpen}
        onMouseEnter={onMouseEnter}
        onClick={onClick}
        className={cn(
          "text-ink-muted mr-0.5 inline-flex size-[22px] shrink-0 cursor-pointer items-center justify-center rounded-[5px] transition-colors",
          hoverGroupClass.textHover,
        )}
      >
        {isActive ? (
          <span className="relative inline-flex size-3.5 items-center justify-center">
            <Check
              className={cn(
                "text-ink-primary size-3.5 stroke-[1.9] transition-opacity duration-120",
                isOpen ? "opacity-0" : cn("opacity-100", hoverGroupClass.hideCheck),
              )}
            />
            <ChevronRight
              className={cn(
                "absolute inset-0 size-3.5 stroke-[1.75] transition-opacity duration-120",
                isOpen ? "opacity-100" : cn("opacity-0", hoverGroupClass.showChevron),
              )}
            />
          </span>
        ) : (
          <ChevronRight className="size-3.5 shrink-0 stroke-[1.75]" />
        )}
      </button>
    );
  }
  return isActive ? (
    <span className="mr-0.5 inline-flex size-[22px] shrink-0 items-center justify-center">
      <Check className="text-ink-primary size-3.5 shrink-0 stroke-[1.9]" />
    </span>
  ) : null;
}
