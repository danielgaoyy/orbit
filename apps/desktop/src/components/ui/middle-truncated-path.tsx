import { memo } from "react";
import { splitMiddleTruncatedPath } from "@/lib/middle-truncate-path";
import { cn } from "@/lib/utils";

/**
 * Responsive middle-truncating file path display (`head` elides with `…`, `tail` stays pinned so
 * the filename and extension remain visible at any width, matching HarmonyOS `EllipsisMode.CENTER`).
 */
export const MiddleTruncatedPath = memo(function MiddleTruncatedPath({
  path,
  className,
}: {
  path: string;
  className?: string;
}) {
  const { head, tail } = splitMiddleTruncatedPath(path);
  if (!tail) {
    return (
      <span data-slot="middle-truncated-path" className={cn("min-w-0 truncate", className)}>
        {head}
      </span>
    );
  }
  return (
    <span
      data-slot="middle-truncated-path"
      className={cn("inline-flex min-w-0 max-w-full items-baseline", className)}
    >
      <span
        data-slot="middle-truncated-head"
        className="min-w-0 truncate group-hover/path-btn:underline"
      >
        {head}
      </span>
      <span
        data-slot="middle-truncated-tail"
        className="shrink-0 whitespace-nowrap group-hover/path-btn:underline"
      >
        {tail}
      </span>
    </span>
  );
});
