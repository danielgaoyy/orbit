import { hostPathKey } from "./host-path.ts";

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
