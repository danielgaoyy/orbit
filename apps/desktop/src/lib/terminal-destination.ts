import { hostPathKey, isAbsoluteHostPath, slashPath } from "./host-path.ts";

export function isHomeRelative(cwd: string) {
  return /^~(?:[\\/]|$)/.test(cwd);
}

export function resolveTerminalCwd(cwd: string, home?: string | null) {
  if (!isHomeRelative(cwd)) return cwd;
  if (!home || home === "/" || !isAbsoluteHostPath(home)) return null;
  const suffix = slashPath(cwd).slice(2);
  return suffix ? slashPath(home).replace(/\/$/, "") + "/" + suffix : home;
}

type Destination = { hostId: string; terminalId: string | null; cwd: string };

export function matchesDestination(tab: Destination, host: string, id: string, cwd: string) {
  return !!id && tab.hostId === host && tab.terminalId === id &&
    !!cwd && hostPathKey(tab.cwd) === hostPathKey(cwd);
}

export function canOfferDestination(
  request: { hostId: string; expectedCwd: string; known: Set<string> },
  tab: Destination,
) {
  return !!tab.terminalId && !request.known.has(tab.terminalId) &&
    matchesDestination(tab, request.hostId, tab.terminalId, request.expectedCwd);
}
