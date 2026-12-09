import { memo } from "react";
import { AlarmClock, FolderPlus, GitBranch } from "lucide-react";
import {
  type AgentCardView,
  type HostCardView,
} from "@/lib/orbit-ipc";
import { useSidebarRelativeClock } from "@/lib/live-clock";
import { resolveSessionSignal } from "@/lib/workspace-navigation";
import { useI18n } from "@/lib/i18n";
import { isLocalHostCard } from "@/lib/projects";
import { IconButton } from "@/components/ui/icon-button";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuTrigger,
} from "@/components/ui/overlays";
import { HostStatusIndicator } from "@/components/ui/status-indicator";
import { orbitActions } from "@/state/orbit-store";

export { useSidebarRelativeClock };

export function formatCompactRelativeTime(rfc3339: string, nowMs: number): string {
  const ts = Date.parse(rfc3339);
  if (Number.isNaN(ts)) return "";
  const diffSec = Math.max(0, Math.floor((nowMs - ts) / 1000));
  if (diffSec < 45) return "now";
  const mins = Math.floor(diffSec / 60);
  if (mins < 60) return `${mins}m`;
  const hours = Math.floor(mins / 60);
  if (hours < 24) return `${hours}h`;
  const days = Math.floor(hours / 24);
  if (days < 7) return `${days}d`;
  const weeks = Math.floor(days / 7);
  if (days < 30) return `${weeks}w`;
  const months = Math.floor(days / 30);
  if (days < 365) return `${Math.max(1, months)}mo`;
  const years = Math.max(1, Math.floor(days / 365));
  return `${years}y`;
}

export const SidebarRelativeTime = memo(function SidebarRelativeTime({
  rfc3339,
  className,
}: {
  rfc3339: string;
  className?: string;
}) {
  const nowMs = useSidebarRelativeClock(true);
  return <span className={className}>{formatCompactRelativeTime(rfc3339, nowMs)}</span>;
});

export const ConversationStatusGlyph = memo(function ConversationStatusGlyph({
  agent,
  isWorktree,
  isUnread,
}: {
  agent: AgentCardView;
  isWorktree: boolean;
  isUnread: boolean;
}) {
  const { t } = useI18n();
  // Sidebar rows render the running spinner in the trailing slot, so pass running=false semantics via signal check
  const signal = resolveSessionSignal({ agent, isUnread, isWorktree });
  if (signal === "awaiting_permission") {
    return (
      <span
        title={t("sidebar.waitingForApproval")}
        className="bg-signal-warning size-[6px] shrink-0 rounded-full"
      />
    );
  }
  if (signal === "error") {
    return (
      <span
        title={t("sidebar.error")}
        className="bg-signal-danger size-[6px] shrink-0 rounded-full"
      />
    );
  }
  if (signal === "manual_unread" || signal === "unread") {
    return <span className="bg-signal-info size-[6px] shrink-0 rounded-full" />;
  }
  if (signal === "timer") {
    return (
      <span
        title={t("sidebar.timerArmed")}
        className="inline-flex shrink-0 items-center justify-center"
      >
        <AlarmClock
          aria-label={t("sidebar.timerArmed")}
          className="text-ink-faint size-[11.5px] shrink-0 stroke-[1.7]"
        />
      </span>
    );
  }
  if (signal === "worktree" || (signal === "running" && isWorktree)) {
    return (
      <span
        title={agent.worktree_branch || t("peerStrip.worktree")}
        className="inline-flex shrink-0 items-center justify-center"
      >
        <GitBranch className="text-ink-faint size-[12px] shrink-0 stroke-[1.75]" />
      </span>
    );
  }
  return null;
});

export const AddProjectButton = memo(function AddProjectButton({
  hosts,
}: {
  hosts: HostCardView[];
}) {
  const { t } = useI18n();

  if (hosts.length === 0) {
    return (
      <IconButton
        size="xs"
        tooltip={t("sidebar.connectHost")}
        onClick={() => orbitActions.openSettings("hosts")}
      >
        <FolderPlus className="size-[14px] stroke-[1.75]" />
      </IconButton>
    );
  }

  if (hosts.length === 1) {
    return (
      <IconButton
        size="xs"
        tooltip={t("sidebar.addProject")}
        onClick={() => void orbitActions.promptAddProject(hosts[0].host_id)}
      >
        <FolderPlus className="size-[14px] stroke-[1.75]" />
      </IconButton>
    );
  }

  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <IconButton size="xs" tooltip={t("sidebar.addProject")}>
          <FolderPlus className="size-[14px] stroke-[1.75]" />
        </IconButton>
      </DropdownMenuTrigger>

      <DropdownMenuContent align="start" sideOffset={6} className="min-w-[208px] max-w-[260px]">
        <DropdownMenuGroup>
          <DropdownMenuLabel>{t("sidebar.addProjectFrom")}</DropdownMenuLabel>
          {hosts.map((h) => {
            const isLocal = isLocalHostCard(h);
            return (
              <DropdownMenuItem
                key={h.host_id}
                onSelect={() => void orbitActions.promptAddProject(h.host_id)}
              >
                <span className="flex min-w-0 items-center gap-2">
                  <HostStatusIndicator state={h.connection_state} />
                  <span className="truncate">{h.display_name}</span>
                </span>
                <span className="text-ink-tertiary shrink-0 text-[11px]">
                  {isLocal ? t("sidebar.hostLocal") : h.ssh_alias ? "SSH" : t("sidebar.hostRemote")}
                </span>
              </DropdownMenuItem>
            );
          })}
        </DropdownMenuGroup>
      </DropdownMenuContent>
    </DropdownMenu>
  );
});
