import { Play } from "lucide-react";
import { cn } from "@/lib/utils";

/**
 * Chrome DevTools-style Live Debug stream toggle button.
 * - Idle (OFF): right-pointing play triangle; streaming & refreshing stopped.
 * - Active (ON): red circle with inner red square (matching Chrome DevTools);
 *   real-time 30+ FPS frame streaming & live interactive control active.
 */
export function LiveDebugButton({
  active,
  disabled = false,
  onToggle,
  fps,
  titleOn = "Stop live debug stream",
  titleOff = "Start live debug stream",
}: {
  active: boolean;
  disabled?: boolean;
  onToggle: () => void;
  fps?: number;
  titleOn?: string;
  titleOff?: string;
}) {
  return (
    <button
      type="button"
      title={active ? (fps && fps > 0 ? `${titleOn} (${fps} fps)` : titleOn) : titleOff}
      aria-pressed={active}
      disabled={disabled}
      onClick={onToggle}
      className={cn(
        "inline-flex h-[24px] w-[24px] shrink-0 cursor-pointer items-center justify-center rounded-md transition-colors disabled:cursor-default disabled:opacity-35",
        active
          ? "bg-red-500/12 text-red-500 hover:bg-red-500/20"
          : "text-muted-foreground hover:text-foreground hover:bg-accent",
      )}
    >
      {active ? (
        <svg
          viewBox="0 0 16 16"
          className="h-[14px] w-[14px]"
          fill="none"
          aria-hidden="true"
        >
          <circle cx="8" cy="8" r="6.25" stroke="currentColor" strokeWidth="1.6" />
          <rect x="5.4" y="5.4" width="5.2" height="5.2" rx="0.9" fill="currentColor" />
        </svg>
      ) : (
        <Play className="h-[12px] w-[12px] translate-x-[0.5px] fill-current" />
      )}
    </button>
  );
}
