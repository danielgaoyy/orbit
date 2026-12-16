import { compareSemver, normalizeSemver } from "@/lib/orbit-ipc";
import { isLocalHostCard } from "@/lib/projects";
import { resolveFleetTargetVersion, useOrbitSelector } from "./orbit-store";

export function useOrbitUpdates() {
  const hosts = useOrbitSelector((s) => s.fleet.hosts);
  const appVersion = useOrbitSelector((s) => s.appVersion);
  const release = useOrbitSelector((s) => s.releaseUpdateInfo);
  const target = resolveFleetTargetVersion(appVersion, release);
  let local = Boolean(release?.has_newer_version);
  let remote = false;
  for (const host of hosts) {
    const version = normalizeSemver(host.daemon_version);
    if (!target || !version || compareSemver(version, target) >= 0) continue;
    if (isLocalHostCard(host)) local = true;
    else if (host.ssh_alias || host.connection_state.startsWith("online_")) remote = true;
  }
  return { hosts, target, local, remote };
}
