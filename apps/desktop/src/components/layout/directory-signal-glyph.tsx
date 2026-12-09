import { memo } from "react";
import { AlarmClock } from "lucide-react";
import type { ProviderKind } from "@/lib/orbit-ipc";
import type { SessionSignalKind } from "@/lib/workspace-navigation";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { ProviderIcon } from "@/components/ui/provider-icons";

export const DirectorySignalGlyph = memo(function DirectorySignalGlyph({
  signal,
  provider,
  isSelected,
}: {
  signal: SessionSignalKind;
  provider: ProviderKind;
  isSelected: boolean;
}) {
  if (signal === "awaiting_permission") {
    return <span className="bg-signal-warning size-[6.5px] shrink-0 rounded-full" />;
  }
  if (signal === "error") {
    return <span className="bg-signal-danger size-[6.5px] shrink-0 rounded-full" />;
  }
  if (signal === "running") {
    return <OrbitSpinner size={12} className="text-ink-secondary shrink-0" />;
  }
  if ((signal === "manual_unread" || signal === "unread") && !isSelected) {
    return <span className="bg-signal-info size-[6.5px] shrink-0 rounded-full" />;
  }
  if (signal === "timer") {
    return <AlarmClock className="text-ink-muted size-[12px] shrink-0 stroke-[1.7]" />;
  }
  return <ProviderIcon provider={provider} className="size-[12.5px] shrink-0 opacity-80" />;
});
