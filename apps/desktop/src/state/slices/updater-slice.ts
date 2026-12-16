import { isWindowsDesktop } from "../../lib/platform";
import { t } from "@/lib/i18n";
import { isLocalHostCard } from "@/lib/projects";
import {
  type ReleaseUpdateInfo,
  compareSemver,
  normalizeSemver,
  orbitIpc,
} from "@/lib/orbit-ipc";
import {
  formatWireAndSshFallbackError,
  singleFlightByHost,
  installerStarted,
  pollHostReconnectedVersion,
  verifiedHostVersion,
} from "../host-upgrade-helpers";
import { resolveFleetTargetVersion } from "../store-helpers";
import type { OrbitStoreContext } from "../store-runtime";
import type { HostUpgradeOutcome, OrbitUiState } from "../store-types";

type HostUpgradeEntry = OrbitUiState["hostUpgradeStates"][string];
type FleetUpdateState = OrbitUiState["fleetUpdate"];

const isHostOnline = (h: { connection_state?: string } | undefined) =>
  h?.connection_state === "online_direct" || h?.connection_state === "online_relay";

const errDetail = (err: unknown) =>
  err instanceof Error ? err.message : typeof err === "string" ? err.trim() : "";

const versionSuffix = (ver: string | null | undefined) =>
  ver ? t("store.versionSuffix", { version: ver }) : "";

export function createUpdaterSlice(ctx: OrbitStoreContext) {
  const upgrades = singleFlightByHost<HostUpgradeOutcome>();
  const { getState, notifyToast, setState } = ctx;

  const setHostUpgrade = (hostId: string, entry: HostUpgradeEntry | null) =>
    setState((s) => {
      if (entry) {
        return { ...s, hostUpgradeStates: { ...s.hostUpgradeStates, [hostId]: entry } };
      }
      const next = { ...s.hostUpgradeStates };
      delete next[hostId];
      return { ...s, hostUpgradeStates: next };
    });

  const patchFleetUpdate = (patch: Partial<FleetUpdateState>) =>
    setState((s) => ({ ...s, fleetUpdate: { ...s.fleetUpdate, ...patch } }));

  async function performHostUpgrade(hostId: string, opts?: Parameters<typeof ctx.actions.upgradeHostDaemon>[1]): Promise<HostUpgradeOutcome> {
    const host = getState().fleet.hosts.find((h) => h.host_id === hostId);
    if (!host) return { ok: false, error: "Host not found" };

    const isLocal = isLocalHostCard(host);
    const isOnline = isHostOnline(host);
    const supportsWire = (host.daemon_protocol_version ?? 0) >= 4;
    const normApp = normalizeSemver(getState().appVersion);
    const fromVersion = normalizeSemver(host.daemon_version);
    const before = await orbitIpc.getHostDetail(hostId).catch(() => null) ?? getState().hostDetails[hostId];
    const targetVersion =
      normalizeSemver(opts?.targetVersion) ??
      resolveFleetTargetVersion(getState().appVersion, getState().releaseUpdateInfo);

    if (!isLocal && !isOnline && !host.ssh_alias) {
      const reason = t("store.hostOfflineSkipped");
      const now = Date.now();
      setHostUpgrade(hostId, {
        status: "skipped",
        mode: "wire",
        fromVersion,
        toVersion: fromVersion,
        error: reason,
        startedAt: now,
        finishedAt: now,
      });
      return { ok: false, skipped: true, error: reason, version: fromVersion };
    }

    const localNeedsRemoteDownload =
      isLocal &&
      isOnline &&
      supportsWire &&
      Boolean(targetVersion && normApp && compareSemver(targetVersion, normApp) > 0);
    const mode: "local" | "ssh" | "wire" = isLocal
      ? localNeedsRemoteDownload
        ? "wire"
        : "local"
      : isOnline && supportsWire
        ? "wire"
        : host.ssh_alias
          ? "ssh"
          : "wire";

    const startedAt = Date.now();
    setHostUpgrade(hostId, {
      status: "upgrading",
      mode,
      fromVersion,
      toVersion: targetVersion,
      startedAt,
    });

    const waitForReconnectedVersion = async (): Promise<{
      online: boolean;
      version: string | null;
    }> => {
      let refreshOnOnline = true;
      const result = await pollHostReconnectedVersion({
        fromVersion: normalizeSemver(before?.host.daemon_version) ?? fromVersion,
        fromRevision: before?.revision,
        targetVersion,
        compareSemver,
        triggerReconnect: async () => {
          await orbitIpc.connectHost(host.host_id);
          refreshOnOnline = true;
        },
        readHostSnapshot: async () => {
          const detail = await orbitIpc.getHostDetail(hostId);
          if (!detail || detail.host.host_id !== hostId) throw new Error("Missing host snapshot");
          const online = isHostOnline(detail.host);
          if (!online) refreshOnOnline = true;
          if (online && refreshOnOnline) {
            // Refresh fans out to multiple wire requests. Nudge once per
            // connection, then poll the local projection for evidence.
            await orbitIpc.refreshHost(hostId);
            refreshOnOnline = false;
          }
          return {
            online,
            version: normalizeSemver(detail.host.daemon_version),
            revision: detail.revision,
            connectionState: detail.host.connection_state,
          };
        },
        sleep: (ms) => new Promise((r) => window.setTimeout(r, ms)),
      });
      if (!verifiedHostVersion(result, targetVersion, compareSemver)) {
        throw new Error(t("shell.verify", { host: host.display_name, version: targetVersion ?? "Orbit" }));
      }
      return result;
    };

    // Omit explicit remotePort so `orbit daemon up` preserves the remote host's own persisted
    // / live listen port (e.g. multi-user isolated ports like 6870) rather than forcing a
    // potentially stale client-cached port, and `orbit pair` refreshes the live port afterward.
    const runSshUpgrade = () =>
      orbitIpc.upgradeRemoteDaemon(host.host_id, host.ssh_alias!, undefined);

    try {
      let resolvedVer: string | null = targetVersion ?? fromVersion;
      let toastMsg: string;

      if (mode === "local") {
        const res = await orbitIpc.syncLocalDaemon(hostId, Boolean(opts?.force));
        if (res.status === "skipped_dev") {
          setHostUpgrade(hostId, null);
          return { ok: false, skipped: true, version: fromVersion };
        }
        resolvedVer = (await waitForReconnectedVersion()).version;
        toastMsg =
          res.status === "updated"
            ? t("store.localServiceUpdated", { version: versionSuffix(resolvedVer) })
            : t("store.localServiceRestarted");
      } else {
        if (mode === "wire") {
          try {
            await orbitIpc.upgradeHostDaemonOverWire(host.host_id, targetVersion ?? null);
          } catch (wireErr) {
            if (!isLocal && host.ssh_alias) {
              try {
                await runSshUpgrade();
              } catch (sshErr) {
                throw new Error(formatWireAndSshFallbackError(wireErr, sshErr));
              }
            } else {
              throw wireErr;
            }
          }
        } else if (host.ssh_alias) {
          await runSshUpgrade();
        }
        const reconnected = await waitForReconnectedVersion();
        resolvedVer = reconnected.version;
        toastMsg = resolvedVer
          ? t("store.hostUpdatedToVersion", { host: host.display_name, version: resolvedVer })
          : t("store.hostUpdated", { host: host.display_name, version: "" });
      }

      if (!opts?.skipReload) {
        await ctx.actions.reloadFleetAndHosts(false);
      }
      setHostUpgrade(hostId, {
        status: "done",
        mode,
        fromVersion,
        toVersion: resolvedVer,
        startedAt,
        finishedAt: Date.now(),
      });
      if (!opts?.silent) notifyToast(toastMsg);
      return { ok: true, version: resolvedVer };
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      setHostUpgrade(hostId, {
        status: "failed",
        mode,
        fromVersion,
        toVersion: targetVersion,
        error: msg,
        startedAt,
        finishedAt: Date.now(),
      });
      if (!opts?.silent) {
        notifyToast(t("store.hostUpdateFailed", { host: host.display_name, detail: msg }));
      }
      return { ok: false, error: msg, version: fromVersion };
    }
  }

  return {
    async checkFleetUpdates(opts?: { silent?: boolean }): Promise<ReleaseUpdateInfo | null> {
      if (getState().checkingReleaseUpdate) return getState().releaseUpdateInfo;
      setState((s) => ({ ...s, checkingReleaseUpdate: true, releaseCheckError: null }));
      try {
        const [info] = await Promise.all([
          orbitIpc.checkAppUpdate(),
          ctx.actions.reloadFleetAndHosts(false).catch(() => {}),
        ]);
        setState((s) => ({
          ...s,
          releaseUpdateInfo: info,
          checkingReleaseUpdate: false,
          releaseCheckError: null,
        }));
        return info;
      } catch (err) {
        const detail = errDetail(err);
        const errMsg = detail
          ? t("store.checkUpdateFailed", { detail })
          : t("store.checkUpdateFallback");
        setState((s) => ({ ...s, checkingReleaseUpdate: false, releaseCheckError: errMsg }));
        if (!opts?.silent) notifyToast(errMsg);
        return null;
      }
    },

    async installDesktopAppUpdate(explicitRelease?: ReleaseUpdateInfo | null): Promise<boolean> {
      const release = explicitRelease ?? getState().releaseUpdateInfo;
      if (!release) return false;
      patchFleetUpdate({
        phase: "upgrading_desktop",
        targetVersion: normalizeSemver(release.latest_version) ?? getState().fleetUpdate.targetVersion,
        desktopStatus: t("store.downloadingDesktop", { version: release.latest_version }),
        desktopProgress: 0.02,
        desktopError: null,
        pendingDesktopUpdate: false,
        startedAt: getState().fleetUpdate.startedAt ?? Date.now(),
      });
      try {
        await orbitIpc.performAppSelfUpdate(release.tag_name, (ev) => {
          const raw = Number.isFinite(ev.progress) ? ev.progress : 0;
          const normalized = raw > 1 ? Math.min(1, raw / 100) : Math.max(0, raw);
          const pct = Math.round(normalized * 100);
          const label = ev.status
            ? pct > 0 && pct < 100
              ? `${ev.status} (${pct}%)`
              : ev.status
            : t("store.updatingDesktopPct", { percent: pct });
          patchFleetUpdate({
            phase: "upgrading_desktop",
            desktopStatus: isWindowsDesktop() && installerStarted(ev.done, normalized) ? t("shell.updating") : label,
            desktopProgress: normalized,
            desktopError: null,
          });
        });
        return true;
      } catch (err) {
        const detail = errDetail(err);
        const errMsg = detail
          ? t("store.desktopUpdateFailed", { detail })
          : t("store.desktopUpdateFallback");
        patchFleetUpdate({
          phase: "completed",
          desktopStatus: null,
          desktopProgress: null,
          desktopError: errMsg,
          summaryMessage: errMsg,
        });
        notifyToast(errMsg);
        return false;
      }
    },

    upgradeHostDaemon(
      hostId: string,
      opts?: {
        force?: boolean;
        silent?: boolean;
        targetVersion?: string | null;
        skipReload?: boolean;
      },
    ): Promise<HostUpgradeOutcome> {
      const targetVersion = normalizeSemver(opts?.targetVersion) ??
        resolveFleetTargetVersion(getState().appVersion, getState().releaseUpdateInfo);
      return upgrades.run(hostId, () => performHostUpgrade(hostId, { ...opts, targetVersion }), targetVersion);
    },

    async upgradeAllConnectedHosts(opts?: {
      force?: boolean;
      includeDesktopApp?: boolean;
      onlyHostIds?: string[];
    }): Promise<void> {
      const { phase } = getState().fleetUpdate;
      if (phase === "checking" || phase === "upgrading_hosts" || phase === "upgrading_desktop") {
        return;
      }

      // Keep the original promises even if they settle during the fleet refresh.
      const joining = new Map(upgrades.pending);
      const force = Boolean(opts?.force);
      const includeDesktopApp = opts?.includeDesktopApp ?? true;
      const onlyIdSet = opts?.onlyHostIds ? new Set(opts.onlyHostIds) : null;

      patchFleetUpdate({
        phase: "checking",
        targetVersion: resolveFleetTargetVersion(
          getState().appVersion,
          getState().releaseUpdateInfo,
        ),
        desktopStatus: null,
        desktopProgress: null,
        desktopError: null,
        startedAt: Date.now(),
        summaryMessage: t("store.checkingFleetStatus"),
        pendingDesktopUpdate: false,
      });

      let releaseInfo = getState().releaseUpdateInfo;
      if (!releaseInfo || force) {
        const fresh = await ctx.actions.checkFleetUpdates({ silent: true });
        if (fresh) releaseInfo = fresh;
      } else {
        await ctx.actions.reloadFleetAndHosts(false).catch(() => {});
      }

      const targetVersion = resolveFleetTargetVersion(getState().appVersion, releaseInfo);
      const desktopNeedsUpdate = Boolean(includeDesktopApp && releaseInfo?.has_newer_version);

      const allHosts = getState().fleet.hosts;
      const candidateHosts = onlyIdSet
        ? allHosts.filter((h) => onlyIdSet.has(h.host_id))
        : allHosts;

      const hostsToUpgrade: typeof candidateHosts = [];
      let skippedOffline = 0;
      let alreadyUpToDate = 0;

      for (const host of candidateHosts) {
        const isLocal = isLocalHostCard(host);
        const normDaemon = normalizeSemver(host.daemon_version);
        if (joining.has(host.host_id) || upgrades.pending.has(host.host_id)) {
          hostsToUpgrade.push(host);
          continue;
        }
        // Desktop installs its bundled daemon, including for a local-only update.
        if (isLocal && desktopNeedsUpdate) continue;

        const now = Date.now();
        if (!isLocal && !isHostOnline(host) && !host.ssh_alias) {
          skippedOffline += 1;
          setHostUpgrade(host.host_id, {
            status: "skipped",
            mode: "wire",
            fromVersion: normDaemon,
            toVersion: normDaemon,
            error: t("store.hostOfflineSkipped"),
            startedAt: now,
            finishedAt: now,
          });
          continue;
        }

        const needsUpgrade =
          force ||
          !isHostOnline(host) ||
          !verifiedHostVersion({ online: true, version: normDaemon }, targetVersion, compareSemver);

        if (needsUpgrade) {
          hostsToUpgrade.push(host);
        } else {
          alreadyUpToDate += 1;
          setHostUpgrade(host.host_id, {
            status: "done",
            mode: isLocal ? "local" : host.ssh_alias ? "ssh" : "wire",
            fromVersion: normDaemon,
            toVersion: normDaemon,
            startedAt: now,
            finishedAt: now,
          });
        }
      }

      if (hostsToUpgrade.length === 0 && !desktopNeedsUpdate) {
        const versionTag = versionSuffix(targetVersion);
        const msg =
          skippedOffline > 0
            ? t("store.fleetOnlineUpToDateOfflineSkipped", {
                version: versionTag,
                count: skippedOffline,
              })
            : t("store.fleetAllUpToDate", { version: versionTag });
        patchFleetUpdate({
          phase: "completed",
          targetVersion,
          summaryMessage: msg,
          pendingDesktopUpdate: false,
        });
        notifyToast(msg);
        return;
      }

      let succeeded = 0;
      let failed = 0;

      if (hostsToUpgrade.length > 0) {
        patchFleetUpdate({
          phase: "upgrading_hosts",
          targetVersion,
          summaryMessage: t("store.fleetUpgradingHosts", {
            count: hostsToUpgrade.length,
            version: versionSuffix(targetVersion),
          }),
          pendingDesktopUpdate: desktopNeedsUpdate,
        });

        const results = await Promise.allSettled(
          hostsToUpgrade.map((host) =>
            joining.get(host.host_id)?.promise ?? ctx.actions.upgradeHostDaemon(host.host_id, {
              force: true,
              silent: true,
              targetVersion,
              skipReload: true,
            }),
          ),
        );
        for (const [index, r] of results.entries()) {
          if (r.status === "fulfilled" && r.value.skipped && !r.value.ok) skippedOffline += 1;
          else if (r.status === "fulfilled" && r.value.ok && !r.value.skipped &&
            verifiedHostVersion({ online: true, version: r.value.version ?? null }, targetVersion, compareSemver)) succeeded += 1;
          else {
            failed += 1;
            const host = hostsToUpgrade[index];
            const previous = getState().hostUpgradeStates[host.host_id];
            if (previous?.status !== "failed" || previous.toVersion !== targetVersion) {
              setHostUpgrade(host.host_id, {
                status: "failed",
                mode: previous?.mode ?? "wire",
                fromVersion: previous?.fromVersion ?? normalizeSemver(host.daemon_version),
                toVersion: targetVersion,
                startedAt: previous?.startedAt ?? Date.now(),
                finishedAt: Date.now(),
                error: t("shell.verify", { host: host.display_name, version: targetVersion ?? "Orbit" }),
              });
            }
          }
        }
        await ctx.actions.reloadFleetAndHosts(false).catch(() => {});
      }

      if (desktopNeedsUpdate && releaseInfo) {
        if (failed > 0) {
          const pausedMsg = t("store.fleetPausedWithFailures", {
            succeeded,
            failed,
            offline:
              skippedOffline > 0
                ? t("store.fleetPausedOfflineSuffix", { count: skippedOffline })
                : "",
          });
          patchFleetUpdate({
            phase: "paused_with_failures",
            targetVersion,
            summaryMessage: pausedMsg,
            pendingDesktopUpdate: true,
          });
          notifyToast(t("store.fleetPausedToast", { count: failed }));
          return;
        }
        await ctx.actions.installDesktopAppUpdate(releaseInfo);
        return;
      }

      const parts = [
        succeeded > 0 ? t("store.fleetPartSucceeded", { count: succeeded }) : null,
        alreadyUpToDate > 0 ? t("store.fleetPartCurrent", { count: alreadyUpToDate }) : null,
        skippedOffline > 0 ? t("store.fleetPartOffline", { count: skippedOffline }) : null,
        failed > 0 ? t("store.fleetPartFailed", { count: failed }) : null,
      ].filter((p): p is string => p !== null);

      const summary =
        parts.length > 0
          ? t("store.fleetUpdateCompleteParts", {
              parts: parts.join(t("store.fleetPartsSeparator")),
              version: versionSuffix(targetVersion),
            })
          : t("store.fleetUpdateComplete");

      patchFleetUpdate({
        phase: "completed",
        targetVersion,
        summaryMessage: summary,
        pendingDesktopUpdate: false,
      });
      notifyToast(summary);
    },

    async retryFailedFleetHosts(): Promise<void> {
      const failedIds = Object.entries(getState().hostUpgradeStates)
        .filter(([, st]) => st.status === "failed")
        .map(([hostId]) => hostId);
      if (failedIds.length === 0) return;
      await ctx.actions.upgradeAllConnectedHosts({
        force: true,
        includeDesktopApp: getState().fleetUpdate.pendingDesktopUpdate,
        onlyHostIds: failedIds,
      });
    },
  };
}
