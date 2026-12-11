import * as React from "react";
import { cn } from "@/lib/utils";

/**
 * Total horizontal inset (1px border + horizontal padding) for each inline rename preset.
 * Shared with display wrappers/gaps so entering edit mode keeps text anchored at 0px shift.
 */
export const INLINE_RENAME_INSET_PX = {
  header: 8,
  tab: 5,
  row: 6,
} as const;

export const TOPBAR_TITLE_FRAME_INSET_PX = INLINE_RENAME_INSET_PX.header;

export type InlineRenameInputSize = keyof typeof INLINE_RENAME_INSET_PX;
export type InlineRenameInputSurface = "base" | "recessed";

export interface InlineRenameInputProps
  extends Omit<React.InputHTMLAttributes<HTMLInputElement>, "size"> {
  size?: InlineRenameInputSize;
  surface?: InlineRenameInputSurface;
}

const SIZE_CLASSES: Record<InlineRenameInputSize, string> = {
  header: "h-[24px] rounded-[6px] px-[7px] py-0 text-[13px] leading-[22px] font-medium",
  tab: "h-[22px] rounded-[5px] px-[4px] py-0 text-[12.5px] leading-[20px] font-medium",
  row: "h-[22px] rounded-[5px] px-[5px] py-0 text-[13px] leading-[20px]",
};

const SURFACE_CLASSES: Record<InlineRenameInputSurface, string> = {
  base: "bg-surface-base",
  recessed: "bg-surface-recessed",
};

/**
 * Border-box inline rename input that keeps its 1px border inside layout bounds
 * (avoiding outer `ring-1` clipping under `overflow-hidden`) and pairs with exact
 * display-state frame insets so switching into rename never shifts text horizontally.
 */
export const InlineRenameInput = React.forwardRef<HTMLInputElement, InlineRenameInputProps>(
  function InlineRenameInput(
    { size = "row", surface = "base", type = "text", className, ...props },
    ref,
  ) {
    return (
      <input
        ref={ref}
        type={type}
        data-slot="inline-rename-input"
        data-size={size}
        className={cn(
          "border-border-strong text-ink-primary placeholder:text-ink-faint min-w-0 flex-1 border outline-none",
          SURFACE_CLASSES[surface],
          SIZE_CLASSES[size],
          className,
        )}
        {...props}
      />
    );
  },
);
