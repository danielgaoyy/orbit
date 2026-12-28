import { memo } from "react";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import type { HostConnectionState } from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";

const HOST_STATE_META: Record<
  HostConnectionState,
  { label: string; dotClass: string; textClass: string; spinning?: boolean }
> = {
  online_direct: {
    label: "Direct",
    dotClass: "bg-signal-success",
    textClass: "text-signal-success",
  },
  online_relay: {
    label: "Relay",
    dotClass: "bg-signal-relay",
    textClass: "text-signal-relay",
  },
  connecting_direct: {
    label: "Connecting",
    dotClass: "bg-signal-warning",
    textClass: "text-signal-warning",
    spinning: true,
  },
  connecting_relay: {
    label: "Connecting relay",
    dotClass: "bg-signal-relay",
    textClass: "text-signal-relay",
    spinning: true,
  },
  disconnected: {
    label: "Offline",
    dotClass: "bg-ink-muted/55",
    textClass: "text-ink-tertiary",
  },
};

/**
 * Single canonical host connectivity indicator (replaces duplicate `HostStateDot` & `HostStatusIndicator`).
 */
export const HostStatusIndicator = memo(function HostStatusIndicator({
  state,
  showLabel = false,
  className,
}: {
  state: HostConnectionState;
  showLabel?: boolean;
  className?: string;
}) {
  const meta = HOST_STATE_META[state] ?? HOST_STATE_META.disconnected;

  return (
    <span
      title={meta.label}
      className={cn("inline-flex shrink-0 items-center gap-1.5", className)}
    >
      {meta.spinning ? (
        <OrbitSpinner size={11} className={cn("transition-[color,opacity] duration-150 motion-reduce:transition-none", meta.textClass)} />
      ) : (
        <span aria-hidden="true" className={cn("size-[6px] shrink-0 rounded-full transition-[background-color,opacity] duration-150 motion-reduce:transition-none", meta.dotClass)} />
      )}
      {showLabel && (
        <span className={cn("text-[12px] leading-none font-medium transition-colors duration-150 motion-reduce:transition-none", meta.textClass)}>
          {meta.label}
        </span>
      )}
    </span>
  );
});
