import { normalizeCommandLines, safeSingleCommand } from "@/lib/markdown-helpers";
import { canOfferDestination, isHomeRelative, matchesDestination, resolveTerminalCwd } from "../../lib/terminal-destination.ts";
import { pasteForReview, queueTerminalWrite } from "../../lib/terminal-paste.ts";
import { checkTerminalStreamReady } from "../../lib/xterm-subscription.ts";
import {
  isTauriRuntime,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { t as translateGlobal } from "@/lib/i18n";
import {
  applyOpenSidePanelTab,
} from "../side-panel-scope";
import {
  hasVisibleActiveTerminal,
  pushBoundedTerminalChunk,
} from "../store-helpers";
import type { OrbitStoreContext } from "../store-runtime";
import type {
  OrbitUiState,
  SidePanelOpenSource,
  TerminalSplitDirection,
  TerminalSplitGroup,
} from "../store-types";

const MAX_SPLIT_PANES = 4;
const PENDING_SPLIT_TTL_MS = 15_000;
const PENDING_CMD_TTL_MS = 15_000;

interface PendingTerminalSplit {
  hostId: string;
  sourceTabKey: string;
  direction: TerminalSplitDirection;
  requestedAtMs: number;
}

interface PendingTerminalCommand {
  epoch: number;
  expectedCwd: string;
  known: Set<string>;
  resolve: (success: boolean) => void;
  hostId: string;
  payload: string;
  execute: boolean;
  requestedAtMs: number;
}

function makeEqualRatios(count: number): number[] {
  if (count <= 0) return [];
  const each = 1 / count;
  return Array.from({ length: count }, () => each);
}

function pruneSplitsForClosedTab(
  splits: readonly TerminalSplitGroup[],
  closedKey: string,
): TerminalSplitGroup[] {
  const next: TerminalSplitGroup[] = [];
  for (const group of splits) {
    if (!group.paneKeys.includes(closedKey)) {
      next.push(group);
      continue;
    }
    const remainingKeys = group.paneKeys.filter((k) => k !== closedKey);
    if (remainingKeys.length >= 2) {
      next.push({
        ...group,
        paneKeys: remainingKeys,
        ratios: makeEqualRatios(remainingKeys.length),
      });
    }
  }
  return next;
}

export function terminalOwnerChanged(prev: OrbitUiState, next: OrbitUiState) {
  if (prev.selectedHostId !== next.selectedHostId || prev.activeTerminalTabKey !== next.activeTerminalTabKey ||
      prev.activeSidePanelTabId !== next.activeSidePanelTabId || prev.sidePanelOpen !== next.sidePanelOpen) return true;
  if (prev.terminalTabs === next.terminalTabs) return false;
  const active = (s: OrbitUiState) => s.terminalTabs.find(tab => tab.key === s.activeTerminalTabKey);
  const before = active(prev);
  const after = active(next);
  return before?.terminalId !== after?.terminalId || before?.hostId !== after?.hostId || before?.slot !== after?.slot;
}

export interface TerminalAttachOutcome {
  ok: boolean;
  error?: string;
}

export async function handleIncomingReattachTerminalEvent(
  payload: {
    request_id?: string | null;
    host_id?: string | null;
    terminal_id?: string | null;
    title?: string | null;
    cwd?: string | null;
    slot?: number | null;
  },
  options: {
    isActive: () => boolean;
    reattach: (
      hostId: string,
      terminalId: string,
      cwd: string,
      title: string,
      slot?: number | null,
    ) => Promise<TerminalAttachOutcome>;
    ack: (requestId: string, ok: boolean, error?: string | null) => Promise<void> | void;
  },
): Promise<TerminalAttachOutcome> {
  const requestId = payload.request_id?.trim() ?? "";
  let outcome: TerminalAttachOutcome = { ok: false, error: "Main window rejected terminal reattachment" };
  try {
    if (!options.isActive()) {
      outcome = { ok: false, error: "Main window listener is no longer active" };
    } else if (!payload.host_id || !payload.terminal_id) {
      outcome = { ok: false, error: "Missing host or terminal identifier" };
    } else {
      outcome = await options.reattach(
        payload.host_id,
        payload.terminal_id,
        payload.cwd ?? "",
        payload.title ?? "",
        payload.slot,
      );
    }
  } catch (error) {
    outcome = { ok: false, error: String(error) };
  } finally {
    if (requestId) {
      try {
        await options.ack(
          requestId,
          outcome.ok,
          outcome.ok ? null : (outcome.error ?? "Main window rejected terminal reattachment"),
        );
      } catch {
        // Best-effort acknowledgement delivery.
      }
    }
  }
  return outcome;
}

export function createTerminalSlice(ctx: OrbitStoreContext) {
  const {
    detachedTerminalIds,
    getState,
    notifyToast,
    setState,
    terminalChannels,
  } = ctx;

  let pendingSplit: PendingTerminalSplit | null = null;
  async function deliverCommand(host: string, id: string, cwd: string, text: string, execute: boolean, epoch: number) {
    const matchingTab = () => {
      const snap = getState();
      return snap.terminalTabs.find(tab =>
        tab.key === snap.activeTerminalTabKey && matchesDestination(tab, host, id, cwd));
    };
    const valid = () => {
      const snap = getState();
      return !ctx.isDisposed() && epoch === ctx.getInputScopeEpoch() && snap.selectedHostId === host && Boolean(matchingTab()) &&
        !!snap.hostDetails[host]?.terminals.some(term => term.terminal_id === id &&
          matchesDestination({ hostId: host, terminalId: id, cwd: term.cwd }, host, id, cwd));
    };
    const ensureStreamReady = () => {
      const check = checkTerminalStreamReady(host, id, matchingTab()?.slot);
      if (!check.ok) {
        if (valid()) {
          notifyToast(translateGlobal("terminal.streamUnavailable", { error: check.error }));
        }
        return false;
      }
      return true;
    };
    if (!valid() || !ensureStreamReady()) return false;
    try {
      if (execute) {
        const accepted = await queueTerminalWrite(host, id, async () => {
          if (!valid() || !safeSingleCommand(text) || !ensureStreamReady()) return false;
          await orbitIpc.writeTerminalInput(host, id, text + "\r");
          return true;
        });
        if (!accepted) return false;
      } else if (!await pasteForReview(host, id, text, () => valid() && checkTerminalStreamReady(host, id, matchingTab()?.slot).ok)) {
        if (valid()) {
          const check = checkTerminalStreamReady(host, id, matchingTab()?.slot);
          notifyToast(
            check.ok
              ? translateGlobal("terminal.pasteUnavailable")
              : translateGlobal("terminal.streamUnavailable", { error: check.error }),
          );
        }
        return false;
      }
      if (valid()) notifyToast(translateGlobal(execute ? "terminal.commandSentToast" : "terminal.commandPastedToast"));
      return true;
    } catch (error) {
      if (valid()) notifyToast(translateGlobal("terminal.deliveryFailed", { error: String(error) }));
      return false;
    }
  }

  const pendingCommands = new Map<string, PendingTerminalCommand>();

  const slice = {


    openTerminalTab(opts?: {
      spawnIfEmpty?: boolean;
      source?: SidePanelOpenSource;
      activate?: boolean;
    }): void {
      const tabId = "tab:terminal";
      setState((s) =>
        applyOpenSidePanelTab(
          s,
          { id: tabId, kind: "terminal", title: "Terminal" },
          {
            source: opts?.source,
            activate: opts?.activate,
            terminalFocused: true,
          },
        ),
      );

      const snap = getState();
      const termTab = snap.sidePanelTabs.find((t) => t.id === tabId);
      const targetHostId = termTab?.hostId ?? snap.selectedHostId;
      const targetCwd = termTab?.cwd ?? snap.selectedWorkspaceCwd ?? "~";
      if (opts?.spawnIfEmpty !== false && targetHostId) {
        const hostTabs = snap.terminalTabs.filter((t) => t.hostId === targetHostId);
        if (hostTabs.length === 0) {
          ctx.actions.spawnNewTerminalTab(targetHostId, targetCwd || "~");
        } else if (!hostTabs.some((t) => t.key === snap.activeTerminalTabKey)) {
          setState((s) => ({ ...s, activeTerminalTabKey: hostTabs[0].key }));
        }
      }
    },


    toggleTerminalTab(openOverride?: boolean): void {
      const tabId = "tab:terminal";
      const isCurrentlyActive = getState().sidePanelOpen && getState().activeSidePanelTabId === tabId;
      if (openOverride === false || (openOverride === undefined && isCurrentlyActive)) {
        ctx.actions.toggleSidePanel(false);
        return;
      }
      ctx.actions.openTerminalTab();
    },


    setTerminalFocused(focused: boolean): void {
      if (getState().terminalFocused === focused) return;
      setState((s) => ({ ...s, terminalFocused: focused }));
    },


    spawnNewTerminalTab(hostId: string, cwd: string): void {
      pendingSplit = null;
      void orbitIpc.startTerminal(hostId, cwd, 110, 28);
    },


    splitActiveTerminalPane(direction: TerminalSplitDirection): void {
      const snap = getState();
      const hostId = snap.selectedHostId;
      if (!hostId) return;
      const hostTabs = snap.terminalTabs.filter((t) => t.hostId === hostId);
      const activeTab =
        hostTabs.find((t) => t.key === snap.activeTerminalTabKey) ?? hostTabs[0] ?? null;
      if (!activeTab) {
        ctx.actions.openTerminalTab({ spawnIfEmpty: true });
        return;
      }
      const existingSplit = snap.terminalSplits.find(
        (g) => g.hostId === hostId && g.paneKeys.includes(activeTab.key),
      );
      if (existingSplit && existingSplit.paneKeys.length >= MAX_SPLIT_PANES) {
        notifyToast(translateGlobal("terminal.maxSplitPanes"));
        return;
      }
      pendingSplit = {
        hostId,
        sourceTabKey: activeTab.key,
        direction,
        requestedAtMs: Date.now(),
      };
      ctx.actions.openTerminalTab({ spawnIfEmpty: false });
      void orbitIpc.startTerminal(hostId, activeTab.cwd || snap.selectedWorkspaceCwd || "~", 90, 24);
    },


    setTerminalSplitRatios(splitId: string, ratios: number[]): void {
      setState((s) => {
        const idx = s.terminalSplits.findIndex((g) => g.id === splitId);
        if (idx < 0) return s;
        const target = s.terminalSplits[idx];
        if (ratios.length !== target.paneKeys.length) return s;
        const next = s.terminalSplits.slice();
        next[idx] = { ...target, ratios };
        return { ...s, terminalSplits: next };
      });
    },


    async runCommandInTerminal(
      command: string,
      opts?: { execute?: boolean; hostId?: string; cwd?: string },
    ): Promise<boolean> {
      const payload = normalizeCommandLines(command).trim();
      const snap = getState();
      const hostId = opts?.hostId ?? snap.selectedHostId;
      if (!payload || !hostId || hostId !== snap.selectedHostId) return false;
      const execute = opts?.execute ?? true;
      const epoch = ctx.getInputScopeEpoch();
      if (execute && !safeSingleCommand(command)) return false;
      const cwd = opts?.cwd || snap.selectedWorkspaceCwd || "~";
      const terminalEpoch = ctx.getTerminalInputEpoch();
      const key = snap.activeTerminalTabKey;
      const terminalId = snap.terminalTabs.find(tab => tab.key === key)?.terminalId;
      const home = isHomeRelative(cwd) ? await orbitIpc.resolveHostHomeDir(hostId).catch(() => null) : null;
      const current = getState();
      if (ctx.isDisposed() || ctx.getInputScopeEpoch() !== epoch || current.selectedHostId !== hostId) return false;
      const active = current.terminalTabs.find(tab => tab.key === current.activeTerminalTabKey);
      if (ctx.getTerminalInputEpoch() !== terminalEpoch || current.activeTerminalTabKey !== key ||
          active?.terminalId !== terminalId) return false;
      const expectedCwd = resolveTerminalCwd(cwd, home);
      if (!expectedCwd) {
        notifyToast(translateGlobal("terminal.pasteUnavailable"));
        return false;
      }
      ctx.actions.openTerminalTab({ spawnIfEmpty: false });
      if (active?.terminalId && matchesDestination(active, hostId, active.terminalId, expectedCwd)) {
        return deliverCommand(hostId, active.terminalId, expectedCwd, payload, execute, epoch);
      }

      const requestId = crypto.randomUUID();
      const known = new Set(current.hostDetails[hostId]?.terminals.map(t => t.terminal_id));
      return new Promise<boolean>(resolve => {
        const timer = window.setTimeout(() => {
          if (pendingCommands.delete(requestId)) {
            resolve(false);
            if (ctx.getInputScopeEpoch() === epoch) notifyToast(translateGlobal("terminal.pasteUnavailable"));
          }
        }, PENDING_CMD_TTL_MS);
        pendingCommands.set(requestId, {
          epoch, hostId, expectedCwd, known, payload, execute, requestedAtMs: Date.now(),
          resolve: ok => { window.clearTimeout(timer); resolve(ok); },
        });
        void orbitIpc.startTerminal(hostId, expectedCwd, 110, 28).catch(error => {
          if (!pendingCommands.delete(requestId)) return;
          window.clearTimeout(timer);
          resolve(false);
          if (ctx.getInputScopeEpoch() === epoch) notifyToast(String(error));
        });
      });
    },


    onTerminalTabAttached(hostId: string, tabKey: string, terminalId: string): void {
      const now = Date.now();
      if (
        pendingSplit &&
        pendingSplit.hostId === hostId &&
        now - pendingSplit.requestedAtMs <= PENDING_SPLIT_TTL_MS &&
        pendingSplit.sourceTabKey !== tabKey
      ) {
        const req = pendingSplit;
        pendingSplit = null;
        setState((s) => {
          const sourceStillOpen = s.terminalTabs.some((t) => t.key === req.sourceTabKey);
          const newStillOpen = s.terminalTabs.some((t) => t.key === tabKey);
          if (!sourceStillOpen || !newStillOpen) return s;

          const existingIdx = s.terminalSplits.findIndex(
            (g) => g.hostId === hostId && g.paneKeys.includes(req.sourceTabKey),
          );
          if (existingIdx >= 0) {
            const existing = s.terminalSplits[existingIdx];
            if (existing.paneKeys.includes(tabKey) || existing.paneKeys.length >= MAX_SPLIT_PANES) {
              return s;
            }
            const sourcePos = existing.paneKeys.indexOf(req.sourceTabKey);
            const nextKeys = existing.paneKeys.slice();
            nextKeys.splice(sourcePos + 1, 0, tabKey);
            const nextSplits = s.terminalSplits.slice();
            nextSplits[existingIdx] = {
              ...existing,
              direction: req.direction,
              paneKeys: nextKeys,
              ratios: makeEqualRatios(nextKeys.length),
            };
            return { ...s, terminalSplits: nextSplits, activeTerminalTabKey: tabKey };
          }

          const created: TerminalSplitGroup = {
            id: `split_${now}_${Math.random().toString(36).slice(2, 6)}`,
            hostId,
            direction: req.direction,
            paneKeys: [req.sourceTabKey, tabKey],
            ratios: [0.5, 0.5],
          };
          return {
            ...s,
            terminalSplits: [...s.terminalSplits, created],
            activeTerminalTabKey: tabKey,
          };
        });
      }

      const snap = getState();
      const tab = snap.terminalTabs.find(t => t.key === tabKey && t.terminalId === terminalId);
      if (!tab || !terminalId || tab.hostId !== hostId) return;
      for (const [requestId, cmd] of pendingCommands) {
        if (ctx.getInputScopeEpoch() !== cmd.epoch || snap.selectedHostId !== cmd.hostId || now - cmd.requestedAtMs > PENDING_CMD_TTL_MS) {
          pendingCommands.delete(requestId);
          cmd.resolve(false);
          continue;
        }
        if (snap.activeTerminalTabKey !== tabKey || !canOfferDestination(cmd, tab)) continue;
        // start_terminal returns void. A HostChanged event cannot prove spawn
        // identity, so only explicit user selection may bind this request.
        pendingCommands.delete(requestId);
        const label = translateGlobal("terminal.confirmDestination", {
          host: hostId, id: terminalId, cwd: cmd.expectedCwd,
        });
        if (!window.confirm(label + "\n\n" + cmd.payload)) {
          cmd.resolve(false);
          return;
        }
        window.setTimeout(() => {
          if (Date.now() - cmd.requestedAtMs > PENDING_CMD_TTL_MS) return cmd.resolve(false);
          void deliverCommand(hostId, terminalId, cmd.expectedCwd, cmd.payload, cmd.execute, cmd.epoch).then(cmd.resolve);
        }, 280);
        return;
      }
    },


    async detachTerminalTab(key: string, terminalId: string): Promise<void> {
      const target = getState().terminalTabs.find(tab => tab.key === key && tab.terminalId === terminalId);
      if (!target || ctx.isDisposed() || target.hostId !== getState().selectedHostId) return;
      const epoch = ctx.getInputScopeEpoch();
      let label: string | null;
      try {
        label = await orbitIpc.openDetachedTerminalWindow(target.hostId, terminalId, target.title, target.cwd);
      } catch (error) {
        if (!ctx.isDisposed() && epoch === ctx.getInputScopeEpoch()) {
          notifyToast(translateGlobal("terminal.detachFailed", { error: String(error) }));
        }
        return;
      }
      if (label && !ctx.isDisposed()) await slice.closeTerminalTab(key, false, terminalId);
    },

    async requestTerminalReattach(hostId: string, terminalId: string, title: string, cwd?: string): Promise<string | null> {
      try {
        await orbitIpc.reattachDetachedTerminal(hostId, terminalId, title, cwd);
        return null;
      } catch (error) {
        return translateGlobal("terminal.reattachFailed", { error: String(error) });
      }
    },

    async reattachTerminalFromDetachedWindow(
      hostId: string, terminalId: string, cwd: string, title: string, slot?: number | null,
    ): Promise<TerminalAttachOutcome> {
      if (ctx.isDisposed()) return { ok: false, error: "Main window is unavailable" };
      if (!getState().fleet.hosts.some(host => host.host_id === hostId)) {
        return { ok: false, error: "Host is unavailable in the main window" };
      }
      if (getState().selectedHostId !== hostId) ctx.actions.selectHost(hostId);
      const snap = getState();
      if (ctx.isDisposed() || snap.selectedHostId !== hostId) {
        return { ok: false, error: "Main window host selection changed" };
      }
      const meta = snap.hostDetails[hostId]?.terminals.find(term => term.terminal_id === terminalId);
      ctx.actions.closeSettings();
      return slice.attachExistingTerminal(
        hostId, terminalId, cwd || meta?.cwd || snap.selectedWorkspaceCwd || "~", title || meta?.title || "shell", slot,
      );
    },

    async attachExistingTerminal(
      hostId: string,
      terminalId: string,
      cwd: string,
      title: string,
      preferredSlot?: number | null,
      source: SidePanelOpenSource = "user",
    ): Promise<TerminalAttachOutcome> {
      if (ctx.isDisposed() || getState().selectedHostId !== hostId) {
        return { ok: false, error: "Main window host selection changed" };
      }
      const detachedKey = `${hostId}::${terminalId}`;
      const existing = getState().terminalTabs.find(
        (t) => t.hostId === hostId && t.terminalId === terminalId,
      );
      if (existing) {
        detachedTerminalIds.delete(detachedKey);
        setState((s) => ({ ...s, activeTerminalTabKey: existing.key }));
        ctx.actions.openTerminalTab({ spawnIfEmpty: false, source });
        return { ok: true };
      }

      // Only native allocation knows about pending creations and detached windows.
      const native = isTauriRuntime();
      const epoch = ctx.getInputScopeEpoch();
      const terminalEpoch = ctx.getTerminalInputEpoch();
      const activeKey = getState().activeTerminalTabKey;
      const stillOwned = () => {
        const snap = getState();
        return !ctx.isDisposed() && snap.selectedHostId === hostId &&
          epoch === ctx.getInputScopeEpoch() && terminalEpoch === ctx.getTerminalInputEpoch() &&
          activeKey === snap.activeTerminalTabKey &&
          (!snap.fleetHydrated || snap.fleet.hosts.some(host => host.host_id === hostId));
      };
      let coreSlot: number | null;
      if (native) {
        try {
          coreSlot = await orbitIpc.ensureTerminalSlot(hostId, terminalId);
          if (!coreSlot || !Number.isInteger(coreSlot) || coreSlot < 1 || coreSlot > 255) {
            throw new Error("Invalid terminal slot");
          }
        } catch (error) {
          if (stillOwned()) {
            notifyToast(translateGlobal("terminal.attachFailed", { error: String(error) }));
          }
          return { ok: false, error: String(error) };
        }
      } else {
        coreSlot = preferredSlot && preferredSlot >= 1
          ? preferredSlot
          : await orbitIpc.ensureTerminalSlot(hostId, terminalId).catch(() => null);
      }

      if (!stillOwned()) {
        return { ok: false, error: "Main window host or terminal ownership changed before attachment completed" };
      }
      detachedTerminalIds.delete(detachedKey);
      // Re-check after async IPC in case a concurrent HostChanged event already inserted this tab
      const existingAfterResolve = getState().terminalTabs.find(
        (t) => t.hostId === hostId && t.terminalId === terminalId,
      );
      if (existingAfterResolve) {
        setState((s) => ({ ...s, activeTerminalTabKey: existingAfterResolve.key }));
        ctx.actions.openTerminalTab({ spawnIfEmpty: false, source });
        return { ok: true };
      }

      let slot: number;
      let shouldDispatchLegacyAttach = false;
      if (coreSlot !== null && coreSlot >= 1) {
        slot = coreSlot;
      } else {
        const usedSlots = new Set(
          getState().terminalTabs.filter((t) => t.hostId === hostId).map((t) => t.slot),
        );
        slot = 1;
        while (usedSlots.has(slot) && slot < 240) {
          slot += 1;
        }
        shouldDispatchLegacyAttach = true;
      }

      const tabKey = `${hostId}::slot-${slot}`;
      setState((s) => {
        const withoutDupKey = s.terminalTabs.filter((t) => t.key !== tabKey);
        return {
          ...s,
          terminalTabs: [
            ...withoutDupKey,
            { key: tabKey, hostId, terminalId, slot, cwd, title },
          ],
          activeTerminalTabKey: tabKey,
        };
      });
      ctx.actions.openTerminalTab({ spawnIfEmpty: false, source });
      if (!native && shouldDispatchLegacyAttach) {
        void orbitIpc.attachTerminal(hostId, terminalId, slot);
      }
      return { ok: true };
    },


    async closeTerminalTab(
      tabKey: string,
      killRemoteShim: boolean,
      expectedTerminalId?: string | null,
    ): Promise<boolean> {
      const target = getState().terminalTabs.find((t) => t.key === tabKey);
      if (!target) return false;
      if (expectedTerminalId !== undefined && target.terminalId !== expectedTerminalId) {
        return false;
      }
      if (target.terminalId) {
        const detachedKey = `${target.hostId}::${target.terminalId}`;
        if (killRemoteShim) {
          await orbitIpc.killTerminal(target.hostId, target.terminalId);
          detachedTerminalIds.delete(detachedKey);
          const latest = getState().terminalTabs.find((t) => t.key === tabKey);
          if (!latest || latest.terminalId !== target.terminalId) {
            return false;
          }
        } else {
          detachedTerminalIds.add(detachedKey);
        }
      }
      terminalChannels.delete(`${target.hostId}::${target.slot}`);
      setState((s) => {
        const remaining = s.terminalTabs.filter((t) => t.key !== tabKey);
        const existingGroup = s.terminalSplits.find((g) => g.paneKeys.includes(tabKey));
        const siblingKey = existingGroup?.paneKeys.find((k) => k !== tabKey) ?? null;
        const nextSplits = pruneSplitsForClosedTab(s.terminalSplits, tabKey);
        const nextActive =
          s.activeTerminalTabKey === tabKey
            ? (siblingKey && remaining.some((t) => t.key === siblingKey)
                ? siblingKey
                : remaining.find((t) => t.hostId === s.selectedHostId)?.key ??
                  remaining[0]?.key ??
                  null)
            : s.activeTerminalTabKey;
        const nextTerminalFocused =
          s.terminalFocused &&
          s.activeTerminalTabKey !== tabKey &&
          hasVisibleActiveTerminal({
            sidePanelOpen: s.sidePanelOpen,
            sidePanelTabs: s.sidePanelTabs,
            activeSidePanelTabId: s.activeSidePanelTabId,
            terminalTabs: remaining,
            activeTerminalTabKey: nextActive,
          });
        return {
          ...s,
          terminalTabs: remaining,
          terminalSplits: nextSplits,
          activeTerminalTabKey: nextActive,
          terminalFocused: nextTerminalFocused,
        };
      });
      return true;
    },


    setActiveTerminalTab(tabKey: string): void {
      setState((s) => ({ ...s, activeTerminalTabKey: tabKey }));
    },


    reorderTerminalTabs(hostId: string, fromHostIndex: number, toHostIndex: number): void {
      if (!hostId || fromHostIndex === toHostIndex || fromHostIndex < 0 || toHostIndex < 0) return;
      setState((s) => {
        const hostIndices: number[] = [];
        for (let i = 0; i < s.terminalTabs.length; i += 1) {
          if (s.terminalTabs[i].hostId === hostId) hostIndices.push(i);
        }
        if (
          fromHostIndex >= hostIndices.length ||
          toHostIndex >= hostIndices.length
        ) {
          return s;
        }
        const hostTabs = hostIndices.map((idx) => s.terminalTabs[idx]);
        const [moved] = hostTabs.splice(fromHostIndex, 1);
        hostTabs.splice(toHostIndex, 0, moved);
        const nextTabs = [...s.terminalTabs];
        for (let i = 0; i < hostIndices.length; i += 1) {
          nextTabs[hostIndices[i]] = hostTabs[i];
        }
        return { ...s, terminalTabs: nextTabs };
      });
    },


    subscribeTerminalSlot(
      hostId: string,
      slot: number,
      onBytes: (bytes: Uint8Array) => void,
    ): () => void {
      const chKey = `${hostId}::${slot}`;
      let ch = terminalChannels.get(chKey);
      if (!ch) {
        ch = { chunks: [], subs: new Set() };
        terminalChannels.set(chKey, ch);
      }
      // Replay buffered bytes when mounting
      for (const buffered of ch.chunks) {
        onBytes(buffered);
      }
      ch.subs.add(onBytes);
      return () => {
        ch?.subs.delete(onBytes);
      };
    },


    /**
     * Append a raw binary PTY chunk into the non-reactive tail ring buffer (used by
     * `captureActiveTerminalTail` for `@terminal` composer context) without causing store re-renders.
     * Strictly bounded to 96 chunks AND 128 KiB per terminal slot.
     */
    recordTerminalOutputChunk(hostId: string, slot: number, bytes: Uint8Array): void {
      if (bytes.byteLength === 0) return;
      const chKey = `${hostId}::${slot}`;
      let ch = terminalChannels.get(chKey);
      if (!ch) {
        ch = { chunks: [], subs: new Set(), totalBytes: 0, binaryActiveCount: 0 };
        terminalChannels.set(chKey, ch);
      }
      pushBoundedTerminalChunk(ch, bytes);
    },

    setTerminalBinaryActive(hostId: string, slot: number, active: boolean): void {
      const chKey = `${hostId}::${slot}`;
      let ch = terminalChannels.get(chKey);
      if (!ch) {
        if (!active) return;
        ch = { chunks: [], subs: new Set(), totalBytes: 0, binaryActiveCount: 0 };
        terminalChannels.set(chKey, ch);
      }
      const prev = ch.binaryActiveCount ?? 0;
      ch.binaryActiveCount = active ? prev + 1 : Math.max(0, prev - 1);
    },
  };
  return slice;
}
