import { memo, useCallback, useEffect, useState } from "react";
import { ComposerBranchPill } from "@/components/composer/composer-branch-pill";
import { ComposerQuotaPill } from "@/components/composer/composer-quota-pill";
import { ComposerTelemetryPill } from "@/components/composer/composer-telemetry-pill";
import { ContextOccupancyPill } from "@/components/composer/context-occupancy-pill";
import type { FooterDensityTier } from "@/lib/composer-footer-prefs";
import type { ProviderKind } from "@/lib/orbit-ipc";
import { useOrbitSelector } from "@/state/orbit-store";

export interface ComposerFooterBarProps {
  variant: "docked" | "hero";
  densityTier: FooterDensityTier;
  effectiveProvider: ProviderKind;
  effectiveModel?: string | null;
  selectedHostId: string;
  selectedAgentId: string | null;
  isPersonalAgentSession: boolean;
}

type FooterPanel = "branch" | "stats" | "tokens" | "quota" | "context";

/**
 * Frameless, canvas-integrated footer strip positioned directly outside below `.composer-surface`
 * on `--surface-base`. Hosts optional click-only Git Branch Switcher on the left, plus
 * customizable runtime telemetry (TPS / TTFT / Tokens / Cache / Cost), read-only current provider
 * quota, and Context Occupancy on the right. Automatically collapses to zero height when empty.
 */
export const ComposerFooterBar = memo(function ComposerFooterBar({
  variant,
  densityTier,
  effectiveProvider,
  effectiveModel = null,
  selectedHostId,
  selectedAgentId,
  isPersonalAgentSession,
}: ComposerFooterBarProps) {
  const prefs = useOrbitSelector((s) => s.composerFooterMetrics);
  const [activePanel, setActivePanel] = useState<FooterPanel | null>(null);

  useEffect(() => {
    setActivePanel(null);
  }, [selectedHostId, selectedAgentId, variant]);

  const handlePanelOpenChange = useCallback((panel: FooterPanel, nextOpen: boolean) => {
    if (nextOpen) {
      setActivePanel(panel);
    } else {
      setActivePanel((cur) => (cur === panel ? null : cur));
    }
  }, []);

  const handleBranchOpenChange = useCallback(
    (nextOpen: boolean) => handlePanelOpenChange("branch", nextOpen),
    [handlePanelOpenChange],
  );
  const handleQuotaOpenChange = useCallback(
    (nextOpen: boolean) => handlePanelOpenChange("quota", nextOpen),
    [handlePanelOpenChange],
  );
  const handleContextOpenChange = useCallback(
    (nextOpen: boolean) => handlePanelOpenChange("context", nextOpen),
    [handlePanelOpenChange],
  );

  const branchContextKey = useOrbitSelector((s): string => {
    if (variant !== "docked" || isPersonalAgentSession || !prefs.branch || !selectedHostId) {
      return "\0";
    }
    const detail = s.hostDetails[selectedHostId];
    const ag = selectedAgentId
      ? (detail?.agents.find((a) => a.agent_id === selectedAgentId) ?? null)
      : null;
    const effectiveCwd = ag?.cwd || s.selectedWorkspaceCwd || "";
    if (!effectiveCwd) {
      const fallbackBranch = ag?.worktree_branch ?? "";
      return `${fallbackBranch}\0`;
    }
    const scope = `${selectedHostId}::${effectiveCwd}`;
    const liveReviewBranch = s.gitReviews[scope]?.status?.branch;
    const repoCacheBranch = s.gitReposCache[scope]?.git_branch;
    const wsBranch = ag?.workspace_id
      ? detail?.workspaces?.find((w) => w.workspace_id === ag.workspace_id)?.git_branch
      : undefined;
    const discBranch = detail?.discovered_projects?.find((p) => p.path === effectiveCwd)?.git_branch;
    const sideBranch = s.sidebarView?.projects.find(
      (p) =>
        p.host_id === selectedHostId &&
        (p.primary_cwd === effectiveCwd || p.directories.includes(effectiveCwd)),
    )?.git_branch;
    const branch =
      liveReviewBranch ||
      repoCacheBranch ||
      wsBranch ||
      discBranch ||
      sideBranch ||
      ag?.worktree_branch ||
      "";
    return `${branch}\0${effectiveCwd}`;
  });

  const sepIdx = branchContextKey.indexOf("\0");
  const branchLabel = sepIdx >= 0 ? branchContextKey.slice(0, sepIdx) : "";
  const effectiveCwd = sepIdx >= 0 ? branchContextKey.slice(sepIdx + 1) : "";

  const isCompact = densityTier === "compact";
  const showDockedTelemetry = variant === "docked" && Boolean(selectedHostId) && Boolean(selectedAgentId);
  const showBranch =
    variant === "docked" &&
    !isPersonalAgentSession &&
    prefs.branch &&
    Boolean(branchLabel) &&
    Boolean(effectiveCwd) &&
    !isCompact;
  const showQuota = !isPersonalAgentSession && prefs.quota && Boolean(selectedHostId);
  const showContext = showDockedTelemetry && !isPersonalAgentSession && prefs.context;

  useEffect(() => {
    if (
      (activePanel === "branch" && !showBranch) ||
      (activePanel === "quota" && !showQuota) ||
      (activePanel === "context" && !showContext) ||
      ((activePanel === "stats" || activePanel === "tokens") && !showDockedTelemetry)
    ) {
      setActivePanel(null);
    }
  }, [activePanel, showBranch, showQuota, showContext, showDockedTelemetry]);

  if (!showBranch && !showDockedTelemetry && !showQuota) {
    return null;
  }

  return (
    <div
      data-slot="composer-footer-bar"
      className="hidden items-center justify-between gap-2 px-1.5 select-none has-[button,svg]:mt-1.5 has-[button,svg]:flex has-[button,svg]:min-h-[24px]"
    >
      {/* Left Cluster: Click-only Git Branch Switcher (omitted in Hero and Personal Agent) */}
      {showBranch && (
        <div className="flex min-w-0 flex-1 items-center gap-1 overflow-hidden">
          <ComposerBranchPill
            hostId={selectedHostId}
            cwd={effectiveCwd}
            branchLabel={branchLabel}
            open={activePanel === "branch"}
            onOpenChange={handleBranchOpenChange}
          />
        </div>
      )}

      {/* Right Cluster: Customizable Telemetry Pills + Read-Only Quota + Context Occupancy Ring */}
      {(showDockedTelemetry || showQuota) && (
        <div className="ml-auto flex shrink-0 items-center gap-1">
          {showDockedTelemetry && (
            <ComposerTelemetryPill
              hostId={selectedHostId}
              agentId={selectedAgentId}
              densityTier={densityTier}
              hideNonTelemetryToggles={isPersonalAgentSession}
              activePanel={activePanel === "stats" || activePanel === "tokens" ? activePanel : null}
              onPanelOpenChange={handlePanelOpenChange}
            />
          )}
          {showQuota && (
            <ComposerQuotaPill
              hostId={selectedHostId}
              agentId={selectedAgentId}
              provider={effectiveProvider}
              model={effectiveModel}
              compact={isCompact}
              open={activePanel === "quota"}
              onOpenChange={handleQuotaOpenChange}
            />
          )}
          {showContext && (
            <ContextOccupancyPill
              variant="footer"
              open={activePanel === "context"}
              onOpenChange={handleContextOpenChange}
            />
          )}
        </div>
      )}
    </div>
  );
});
