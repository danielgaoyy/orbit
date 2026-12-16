import { memo, useEffect } from "react";
import { ArrowUpCircle, ChevronDown, Laptop, Network } from "lucide-react";
import { IconButton } from "@/components/ui/icon-button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import {
  DropdownMenu, DropdownMenuContent, DropdownMenuItem, DropdownMenuTrigger, SimpleTooltip,
} from "@/components/ui/overlays";
import { useAutoRevalidate } from "@/lib/auto-revalidate";
import { useI18n } from "@/lib/i18n";
import { isTauriRuntime } from "@/lib/orbit-ipc";
import { isLocalHostCard } from "@/lib/projects";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { useOrbitUpdates } from "@/state/use-orbit-updates";

const CHECK_INTERVAL = 6 * 60 * 60_000;
const checkRelease = () => orbitActions.checkFleetUpdates({ silent: true });

export const OrbitUpdateButton = memo(function OrbitUpdateButton() {
  const { t } = useI18n();
  const { hosts, local, remote, target } = useOrbitUpdates();
  const ready = useOrbitSelector((s) => s.fleetHydrated && !!s.appVersion && !s.isBrowserOffline);
  const checking = useOrbitSelector((s) => s.checkingReleaseUpdate);
  const phase = useOrbitSelector((s) => s.fleetUpdate.phase);
  const busy = phase === "checking" || phase === "upgrading_hosts" || phase === "upgrading_desktop";
  const enabled = isTauriRuntime() && ready;
  const { markFresh } = useAutoRevalidate({
    scopeKey: "orbit-release",
    enabled,
    pollIntervalMs: CHECK_INTERVAL,
    focusCooldownMs: CHECK_INTERVAL,
    shouldSkip: () => busy || checking,
    onRevalidate: checkRelease,
  });
  useEffect(() => {
    if (!enabled) return;
    markFresh();
    void checkRelease();
  }, [enabled, markFresh]);

  if (!isTauriRuntime() || (!local && !remote && !busy)) return null;
  if (busy) {
    return <IconButton disabled aria-label={t("common.updating")}><OrbitSpinner size={14} /></IconButton>;
  }

  const updateLocal = () => {
    // An empty list deliberately targets Desktop alone on installations without a local daemon.
    void orbitActions.upgradeAllConnectedHosts({
      onlyHostIds: hosts.filter(isLocalHostCard).map((host) => host.host_id),
    });
  };
  const updateAll = () => { void orbitActions.upgradeAllConnectedHosts(); };
  const disabled = !enabled || checking;
  const localLabel = t("settings.updateLocal");
  const allLabel = t("settings.updateAll");
  const version = target ? `Orbit v${target}` : t("sidebar.updateAvailable");
  const icon = <ArrowUpCircle className="size-[16px]" />;
  return (
    <div className="bg-signal-info/10 flex shrink-0 items-center rounded-lg" data-slot="orbit-update">
      {local && (
        <IconButton
          className="text-signal-info"
          tooltip={`${localLabel} · ${version}`}
          aria-label={localLabel}
          disabled={disabled}
          onClick={updateLocal}
        >{icon}</IconButton>
      )}
      {hosts.some((host) => !isLocalHostCard(host)) && (
        <DropdownMenu>
          <SimpleTooltip label={version}>
            <DropdownMenuTrigger asChild>
              <IconButton
                className={local ? "text-signal-info w-[20px]" : "text-signal-info"}
                disabled={disabled}
                aria-label={t("sidebar.updateAvailable")}
              >
                {local ? <ChevronDown /> : icon}
              </IconButton>
            </DropdownMenuTrigger>
          </SimpleTooltip>
          <DropdownMenuContent align="end" sideOffset={6} className="min-w-[180px]">
            <div className="text-ink-muted px-2 py-1 text-[11px]">{version}</div>
            <DropdownMenuItem disabled={!local || disabled} onSelect={updateLocal}>
              <Laptop />{localLabel}
            </DropdownMenuItem>
            <DropdownMenuItem disabled={disabled} onSelect={updateAll}>
              <Network />{allLabel}
            </DropdownMenuItem>
          </DropdownMenuContent>
        </DropdownMenu>
      )}
    </div>
  );
});
