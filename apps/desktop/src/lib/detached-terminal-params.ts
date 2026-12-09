export interface DetachedTerminalParams {
  hostId: string;
  terminalId: string;
  title: string;
  cwd: string;
}

export function parseDetachedTerminalParams(search: string): DetachedTerminalParams | null {
  const params = new URLSearchParams(search);
  if (params.get("detachedTerminal") !== "1") {
    return null;
  }
  const hostId = params.get("hostId")?.trim() ?? "";
  const terminalId = params.get("terminalId")?.trim() ?? "";
  if (!hostId || !terminalId) {
    return null;
  }
  const title = params.get("title")?.trim() || "Orbit Terminal";
  const cwd = params.get("cwd")?.trim() || "";
  return { hostId, terminalId, title, cwd };
}
