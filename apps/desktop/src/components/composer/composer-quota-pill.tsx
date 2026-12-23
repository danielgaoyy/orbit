import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Check, LogIn, Plus } from "lucide-react";
import { AccountLoginDialog } from "@/components/accounts/account-login-dialog";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { Popover, PopoverContent, PopoverTrigger } from "@/components/ui/overlays";
import { Progress } from "@/components/ui/progress";
import { ProviderIcon } from "@/components/ui/provider-icons";
import {
  DEFAULT_ACCOUNT_SLOT_ID,
  authStateI18nKey,
  countExtraManagedSlots,
  countSignedInAccounts,
  findQuotaSnapshotForSlot,
  formatAccountDisplayName,
  formatAccountShortLabel,
  formatResetRemaining,
  getSlotPrimaryResetAt,
  getSlotRemainingPercent,
  getSlotResetAt,
  getSlotSchedulingRole,
  hasCustomAccountAlias,
  isMultiAccountProvider,
  isSlotExhausted,
  resolveActiveSlotForAgent,
  resolveEffectiveDraftAccount,
  resolveProjectAccountSlotId,
  summarizeProviderAvailability,
} from "@/lib/accounts";
import { shouldRunWithTtl, useAutoRevalidate } from "@/lib/auto-revalidate";
import {
  filterRelevantQuotaWindows,
  isWeeklyQuotaWindow,
  resolveQuotaPillPresentation,
  resolveQuotaSummary,
} from "@/lib/composer-footer-prefs";
import { useI18n } from "@/lib/i18n";
import { scheduleIdleTask } from "@/lib/idle-schedule";
import {
  type AccountSwitchTiming,
  type ProviderAccountSlot,
  type ProviderKind,
  type ProviderMultiAccountCapability,
  type ProviderQuotaSnapshot,
  formatProviderLabel,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { formatQuotaWindowLabel, groupQuotaWindows, resolveQuotaStatus } from "@/lib/usage-quotas";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const EMPTY_SLOTS: readonly ProviderAccountSlot[] = [];
const EMPTY_CAPABILITIES: readonly ProviderMultiAccountCapability[] = [];
const EMPTY_QUOTAS: readonly ProviderQuotaSnapshot[] = [];

const IDLE_PROBE_TTL_MS = 60_000;
const QUOTA_REVALIDATE_TTL_MS = 6_000;
const ONE_CLICK_LOGIN_PROVIDERS = new Set<ProviderKind>(["antigravity", "codex", "claude_code"]);

const lastIdleProbeByHost = new Map<string, number>();
const lastQuotaProbeByHost = new Map<string, number>();

export interface ComposerQuotaPillProps {
  hostId: string;
  agentId: string | null;
  provider: ProviderKind | null | undefined;
  model?: string | null;
  compact?: boolean;
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
}

/**
 * Unified Account + Weekly Quota capsule for `ComposerFooterBar`.
 *
 * - Single account: stays visually identical (`— 剩余 99%`) with click-only cadence breakdown.
 * - Multi-account: calmly shows `<short account> · 剩余 99%` and opens an inline switcher popover
 *   for switching the active conversation account, overriding the account for a new conversation
 *   draft (without mutating global defaults), setting a new default (`new_only`), or adding a new
 *   account via one-click browser sign-in.
 */
export const ComposerQuotaPill = memo(function ComposerQuotaPill({
  hostId,
  agentId,
  provider,
  model = null,
  compact = false,
  open: controlledOpen,
  onOpenChange,
}: ComposerQuotaPillProps) {
  const { t } = useI18n();
  const allSlots = useOrbitSelector((s) => s.hostDetails[hostId]?.account_slots ?? EMPTY_SLOTS);
  const capabilities = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.account_capabilities ?? EMPTY_CAPABILITIES,
  );
  const failoverPolicy = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.account_failover_policy ?? null,
  );
  const quotas = useOrbitSelector((s) => s.hostDetails[hostId]?.quotas ?? EMPTY_QUOTAS);
  const agentPinnedSlotId = useOrbitSelector((s) => {
    if (!agentId) return null;
    const ag = s.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId);
    return ag?.labels?.["orbit.account_slot_id"] ?? null;
  });
  const draftOverrideSlotId = useOrbitSelector((s) => {
    if (agentId || !hostId || !provider) return null;
    return s.draftAccountSlots[`${hostId}::${provider}`] ?? null;
  });
  const selectedWorkspaceCwd = useOrbitSelector((s) => s.selectedWorkspaceCwd);
  const projectAccountSlots = useOrbitSelector((s) => s.projectAccountSlots);
  const activeFailover = useOrbitSelector((s) =>
    agentId
      ? (s.hostDetails[hostId]?.active_failovers?.find((f) => f.agent_id === agentId) ?? null)
      : null,
  );
  const isForegroundRunning = useOrbitSelector((s) => {
    if (!agentId) return false;
    const ag = s.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId);
    return Boolean(ag?.is_foreground_running ?? ag?.is_running);
  });
  const isAwaitingApproval = useOrbitSelector((s) => {
    if (!agentId) return false;
    const ag = s.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId);
    return Boolean(ag?.is_awaiting_permission);
  });
  const isBackgroundWaiting = useOrbitSelector((s) => {
    if (!agentId) return false;
    const ag = s.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId);
    return Boolean(ag?.is_background_waiting);
  });
  const isAgentBusy = isForegroundRunning || isAwaitingApproval || isBackgroundWaiting;
  const [confirmBusySlot, setConfirmBusySlot] = useState<ProviderAccountSlot | null>(null);

  const projectPinnedSlotId = useMemo(() => {
    if (agentId || !hostId || !provider || !selectedWorkspaceCwd) return null;
    const raw = resolveProjectAccountSlotId(
      projectAccountSlots,
      hostId,
      selectedWorkspaceCwd,
      provider,
    );
    if (!raw) return null;
    const pSlots = allSlots.filter((sl) => sl.provider === provider);
    if (pSlots.length === 0) return raw;
    const matched = pSlots.find((sl) => sl.slot_id === raw);
    if (
      !matched ||
      matched.auth_state === "unauthenticated" ||
      matched.auth_state === "auth_required"
    ) {
      return null;
    }
    return raw;
  }, [agentId, hostId, provider, selectedWorkspaceCwd, projectAccountSlots, allSlots]);

  const effectiveDraftOverrideSlotId = useMemo(() => {
    if (!draftOverrideSlotId || !provider) return null;
    const pSlots = allSlots.filter((sl) => sl.provider === provider);
    if (pSlots.length === 0) return draftOverrideSlotId;
    const matched = pSlots.find((sl) => sl.slot_id === draftOverrideSlotId);
    if (
      !matched ||
      matched.auth_state === "unauthenticated" ||
      matched.auth_state === "auth_required"
    ) {
      return null;
    }
    return draftOverrideSlotId;
  }, [draftOverrideSlotId, provider, allSlots]);

  useEffect(() => {
    if (
      !agentId &&
      hostId &&
      provider &&
      draftOverrideSlotId &&
      !effectiveDraftOverrideSlotId &&
      allSlots.length > 0
    ) {
      orbitActions.setDraftAccountSlot(hostId, provider, null);
    }
  }, [agentId, hostId, provider, draftOverrideSlotId, effectiveDraftOverrideSlotId, allSlots.length]);

  const pinnedSlotId = agentId
    ? agentPinnedSlotId
    : (effectiveDraftOverrideSlotId ?? projectPinnedSlotId);

  const [internalOpen, setInternalOpen] = useState(false);
  const [busySlotId, setBusySlotId] = useState<string | null>(null);
  const [loginTarget, setLoginTarget] = useState<{
    hostId: string;
    provider: ProviderKind;
    slotId: string | null;
    autoSwitchAgentId: string | null;
    resumePartialTurn: boolean;
  } | null>(null);

  const scopeKey = `${hostId}::${agentId ?? "draft"}::${provider ?? ""}`;
  const scopeKeyRef = useRef(scopeKey);
  scopeKeyRef.current = scopeKey;
  const switchSeqRef = useRef(0);

  useEffect(() => {
    switchSeqRef.current += 1;
    setBusySlotId(null);
  }, [scopeKey]);

  const open = controlledOpen !== undefined ? controlledOpen : internalOpen;
  const onOpenChangeRef = useRef(onOpenChange);
  onOpenChangeRef.current = onOpenChange;
  const setOpen = useCallback((next: boolean) => {
    if (onOpenChangeRef.current) {
      onOpenChangeRef.current(next);
    } else {
      setInternalOpen(next);
    }
  }, []);

  // Passive initial quota & account-slot fetch when host has zero cached data yet.
  useEffect(() => {
    if (!hostId || !provider || (quotas.length > 0 && allSlots.length > 0)) return;
    return scheduleIdleTask(() => {
      if (allSlots.length === 0) {
        void orbitIpc.listAccountSlots(hostId).catch(() => null);
      }
      if (quotas.length === 0 && shouldRunWithTtl(lastIdleProbeByHost, hostId, IDLE_PROBE_TTL_MS)) {
        void orbitIpc.refreshQuotas(hostId).catch(() => null);
      }
    }, 1500);
  }, [hostId, provider, quotas.length, allSlots.length]);

  const revalidateQuotas = useCallback(async () => {
    if (!hostId) return;
    const tasks: Promise<unknown>[] = [];
    if (allSlots.length === 0) {
      tasks.push(orbitIpc.listAccountSlots(hostId).catch(() => null));
    }
    if (shouldRunWithTtl(lastQuotaProbeByHost, hostId, QUOTA_REVALIDATE_TTL_MS)) {
      tasks.push(orbitIpc.refreshQuotas(hostId).catch(() => null));
    }
    if (tasks.length > 0) {
      await Promise.all(tasks);
    }
  }, [hostId, allSlots.length]);

  const { markFresh } = useAutoRevalidate({
    scopeKey: hostId,
    enabled: Boolean(hostId && provider),
    revalidateOnFocus: true,
    focusCooldownMs: 30_000,
    pollIntervalMs: open ? 60_000 : 0,
    onRevalidate: revalidateQuotas,
  });

  const resetFormatters = useMemo(
    () => ({
      now: () => t("usage.now"),
      mins: (mins: number) => t("usage.durationMins", { mins }),
      hours: (hours: number) => t("usage.durationHours", { hours }),
      hoursMins: (hours: number, mins: number) => t("usage.durationHoursMins", { hours, mins }),
      days: (days: number) => t("usage.durationDays", { days }),
      daysHours: (days: number, hours: number) => t("usage.durationDaysHours", { days, hours }),
    }),
    [t],
  );

  const newSessionStrategy = failoverPolicy?.new_session_strategy ?? "default_slot";
  const slotRoles = failoverPolicy?.slot_roles;
  const isSmartAutoDraft =
    !agentId &&
    !effectiveDraftOverrideSlotId &&
    !projectPinnedSlotId &&
    (newSessionStrategy === "least_used_weekly" || newSessionStrategy === "soonest_reset");

  const {
    providerSlots,
    signedInCount,
    activeSlot,
    resolvedDraft,
    snapshot,
    presentation,
    resetAtIso,
    hasHealthySpare,
  } =
    useMemo(() => {
      if (!provider) {
        return {
          providerSlots: EMPTY_SLOTS,
          signedInCount: 0,
          activeSlot: null,
          resolvedDraft: null,
          snapshot: null,
          presentation: resolveQuotaPillPresentation({
            summary: null,
            isSlotExhausted: false,
            hasFailoverForSlot: false,
          }),
          resetAtIso: null,
          hasHealthySpare: false,
        };
      }
      const pSlots = allSlots.filter((sl) => sl.provider === provider);
      const signedIn = countSignedInAccounts(pSlots, provider);
      const nowMs = Date.now();
      const draftResolution = !agentId
        ? resolveEffectiveDraftAccount({
            draftOverrideSlotId: effectiveDraftOverrideSlotId,
            projectPinnedSlotId,
            slotsForProvider: pSlots,
            quotas,
            newSessionStrategy,
            slotRoles,
            model,
            nowMs,
          })
        : null;
      const slotHint = pinnedSlotId
        ? { provider, labels: { "orbit.account_slot_id": pinnedSlotId } }
        : { provider, labels: undefined };
      const slot =
        draftResolution?.slot ?? resolveActiveSlotForAgent(slotHint, pSlots, activeFailover);
      const snap = slot
        ? findQuotaSnapshotForSlot(slot, quotas)
        : ((pinnedSlotId
            ? findQuotaSnapshotForSlot(
                {
                  provider,
                  slot_id: pinnedSlotId,
                  is_system_default: pinnedSlotId === DEFAULT_ACCOUNT_SLOT_ID,
                },
                quotas,
              )
            : null) ??
          quotas.find(
            (q) =>
              q.provider === provider &&
              (!q.account_slot_id || q.account_slot_id === DEFAULT_ACCOUNT_SLOT_ID),
          ) ??
          quotas.find((q) => q.provider === provider) ??
          null);
      const status = snap ? resolveQuotaStatus(snap) : null;
      const resolvedSummary =
        snap && status === "ready" ? resolveQuotaSummary(snap, { provider, model }) : null;
      const slotPoolExhausted = slot ? isSlotExhausted(slot, quotas, nowMs, { model }) : false;
      const hasFailoverForSlot = Boolean(
        activeFailover &&
          activeFailover.status !== "idle" &&
          (!activeFailover.current_slot_id ||
            !slot ||
            activeFailover.current_slot_id === slot.slot_id),
      );
      const resolvedPresentation = resolveQuotaPillPresentation({
        summary: resolvedSummary,
        isSlotExhausted: slotPoolExhausted,
        hasFailoverForSlot,
      });
      const resetIso = slot
        ? (getSlotPrimaryResetAt(slot, quotas, model, nowMs) ?? getSlotResetAt(slot, quotas))
        : null;
      const avail = summarizeProviderAvailability(pSlots, quotas, slotRoles, model, nowMs);
      const spareReady = avail.readyCount > (slotPoolExhausted ? 0 : 1);
      return {
        providerSlots: pSlots,
        signedInCount: signedIn,
        activeSlot: slot,
        resolvedDraft: draftResolution,
        snapshot: snap,
        presentation: resolvedPresentation,
        resetAtIso: resetIso,
        hasHealthySpare: spareReady,
      };
    }, [
      provider,
      model,
      allSlots,
      agentId,
      effectiveDraftOverrideSlotId,
      projectPinnedSlotId,
      pinnedSlotId,
      quotas,
      activeFailover,
      newSessionStrategy,
      slotRoles,
    ]);

  const windowGroups = useMemo(
    () => (open && snapshot ? groupQuotaWindows(snapshot.provider, snapshot.windows) : []),
    [open, snapshot],
  );
  const activeWeeklyWindowLabels = useMemo(() => {
    if (!open || !snapshot || !provider) return new Set<string>();
    const relevant = filterRelevantQuotaWindows(snapshot.windows, { provider, model });
    const known = relevant.filter((w) => !w.unknown && Number.isFinite(w.used_percent));
    const weekly = known.filter(isWeeklyQuotaWindow);
    const chosen = weekly.length > 0 ? weekly : known;
    return new Set(chosen.map((w) => w.label ?? ""));
  }, [open, snapshot, provider, model]);

  const resetDuration = useMemo(
    () => (open && resetAtIso ? formatResetRemaining(resetAtIso, resetFormatters) : null),
    [open, resetAtIso, resetFormatters],
  );

  const capability = useMemo(
    () => (provider ? (capabilities.find((c) => c.provider === provider) ?? null) : null),
    [capabilities, provider],
  );
  const supportsMultiAccount = Boolean(
    provider &&
      isMultiAccountProvider(provider) &&
      (capability ? capability.supported : ONE_CLICK_LOGIN_PROVIDERS.has(provider)),
  );
  const canOneClickLogin = Boolean(
    provider && supportsMultiAccount && ONE_CLICK_LOGIN_PROVIDERS.has(provider),
  );
  const extraCount = provider ? countExtraManagedSlots(providerSlots, provider) : 0;
  const maxExtraSlots = capability?.max_slots ?? 3;
  const atAccountCap = extraCount >= maxExtraSlots;

  const showAccountLabelOnTrigger = Boolean(
    activeSlot &&
      supportsMultiAccount &&
      (signedInCount >= 2 || Boolean(effectiveDraftOverrideSlotId) || Boolean(projectPinnedSlotId)),
  );
  const showSwitcherSection = Boolean(
    supportsMultiAccount && (providerSlots.length >= 2 || canOneClickLogin),
  );

  const executeSwitch = useCallback(
    async (slot: ProviderAccountSlot, timing: AccountSwitchTiming) => {
      if (!hostId || !agentId || busySlotId) return;
      const displayName = formatAccountDisplayName(slot, t("accounts.defaultLabel"));
      const reqSeq = ++switchSeqRef.current;
      const reqScope = scopeKey;
      const reqHost = hostId;
      setBusySlotId(slot.slot_id);
      try {
        const res = await orbitIpc.switchConversationAccount(
          reqHost,
          agentId,
          slot.slot_id,
          activeFailover?.status === "paused_partial_turn",
          timing,
        );
        if (res?.deferred) {
          orbitActions.showToast(t("accounts.switchDeferredToast", { label: displayName }));
        } else if (res?.transfer_tier === "cancelled_pending") {
          orbitActions.showToast(t("accounts.switchCancelledToast"));
        } else if (res?.transfer_tier === "no_pending_switch") {
          // Turn already settled and switched before Cancel arrived.
        } else if (res?.transfer_tier === "tier2_credential_reload") {
          orbitActions.showToast(t("accounts.reloadedToast", { label: displayName }));
        } else if (res?.transfer_tier === "tier2_tail_handoff") {
          orbitActions.showToast(t("accounts.switchedRestoredToast", { label: displayName }));
        } else {
          orbitActions.showToast(t("accounts.switchedToast", { label: displayName }));
        }
        if (scopeKeyRef.current === reqScope && switchSeqRef.current === reqSeq) {
          setConfirmBusySlot(null);
          setOpen(false);
        }
        lastQuotaProbeByHost.delete(reqHost);
        if (scopeKeyRef.current === reqScope) {
          void revalidateQuotas();
        }
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        if (scopeKeyRef.current === reqScope && switchSeqRef.current === reqSeq) {
          setBusySlotId(null);
        }
      }
    },
    [hostId, agentId, busySlotId, activeFailover?.status, scopeKey, t, setOpen, revalidateQuotas],
  );

  const handleCancelPendingSwitch = useCallback(async () => {
    if (!hostId || !agentId || busySlotId) return;
    setBusySlotId("__cancel_pending__");
    try {
      const res = await orbitIpc.switchConversationAccount(
        hostId,
        agentId,
        null,
        false,
        "cancel_pending",
      );
      if (res?.transfer_tier === "cancelled_pending") {
        orbitActions.showToast(t("accounts.switchCancelledToast"));
      }
    } catch (err) {
      orbitActions.showToast(String(err));
    } finally {
      setBusySlotId(null);
    }
  }, [hostId, agentId, busySlotId, t]);

  const handleSelectSlot = useCallback(
    async (slot: ProviderAccountSlot) => {
      if (!hostId || !provider || busySlotId) return;
      const needsAuth =
        slot.auth_state === "unauthenticated" || slot.auth_state === "auth_required";
      if (needsAuth) {
        setOpen(false);
        setLoginTarget({
          hostId,
          provider,
          slotId: slot.slot_id,
          autoSwitchAgentId: presentation.isZeroExhausted ? agentId : null,
          resumePartialTurn: activeFailover?.status === "paused_partial_turn",
        });
        return;
      }
      const displayName = formatAccountDisplayName(slot, t("accounts.defaultLabel"));
      if (!agentId) {
        const isTargetExhausted = isSlotExhausted(slot, quotas, Date.now(), { model });
        if (projectPinnedSlotId && projectPinnedSlotId === slot.slot_id && !isTargetExhausted) {
          orbitActions.setDraftAccountSlot(hostId, provider, null);
        } else {
          orbitActions.setDraftAccountSlot(hostId, provider, slot.slot_id);
        }
        orbitActions.showToast(t("accounts.draftSelectedToast", { label: displayName }));
        setOpen(false);
        return;
      }
      if (activeSlot?.slot_id === slot.slot_id) {
        setOpen(false);
        return;
      }
      const isQuotaBlocked =
        activeFailover?.status === "offer_available" ||
        activeFailover?.status === "paused_partial_turn" ||
        activeFailover?.status === "all_exhausted";
      if (isAgentBusy && !isQuotaBlocked) {
        setConfirmBusySlot(slot);
        return;
      }
      await executeSwitch(slot, "defer_if_busy");
    },
    [
      hostId,
      provider,
      busySlotId,
      agentId,
      projectPinnedSlotId,
      quotas,
      model,
      presentation.isZeroExhausted,
      activeSlot?.slot_id,
      activeFailover?.status,
      isAgentBusy,
      executeSwitch,
      t,
      setOpen,
    ],
  );

  const handleSetDefaultSlot = useCallback(
    async (slot: ProviderAccountSlot) => {
      if (!hostId || !provider || busySlotId) return;
      const reqSeq = ++switchSeqRef.current;
      const reqScope = scopeKey;
      setBusySlotId(slot.slot_id);
      try {
        await orbitIpc.setDefaultAccountSlot(hostId, provider, slot.slot_id, "new_only");
        if (
          !agentId &&
          effectiveDraftOverrideSlotId === slot.slot_id &&
          newSessionStrategy === "default_slot"
        ) {
          orbitActions.setDraftAccountSlot(hostId, provider, null);
        }
        const displayName = formatAccountDisplayName(slot, t("accounts.defaultLabel"));
        orbitActions.showToast(
          t("accounts.setAsDefaultToast", {
            provider: formatProviderLabel(provider),
            label: displayName,
          }),
        );
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        if (scopeKeyRef.current === reqScope && switchSeqRef.current === reqSeq) {
          setBusySlotId(null);
        }
      }
    },
    [
      hostId,
      provider,
      busySlotId,
      scopeKey,
      agentId,
      effectiveDraftOverrideSlotId,
      failoverPolicy?.new_session_strategy,
      t,
    ],
  );

  const pillVisible = Boolean(hostId && provider && (presentation.visible || showAccountLabelOnTrigger));
  if (!pillVisible && !loginTarget) {
    return null;
  }

  const { effectiveRemaining, creditsRemaining, isZeroExhausted, severity } = presentation;
  const providerLabel = provider ? formatProviderLabel(provider) : "";
  const isDanger = severity === "danger";
  const isWarning = severity === "warning";
  const creditsLabel =
    creditsRemaining !== null
      ? t("usage.credits", {
          count: Number.isInteger(creditsRemaining)
            ? String(creditsRemaining)
            : creditsRemaining.toFixed(1),
        })
      : null;

  const activeShortLabel = activeSlot
    ? formatAccountShortLabel(activeSlot, t("accounts.defaultLabel"))
    : null;
  const activeDisplayName = activeSlot
    ? formatAccountDisplayName(activeSlot, t("accounts.defaultLabel"))
    : null;
  const activeHasCustomAlias = Boolean(activeSlot && hasCustomAccountAlias(activeSlot));

  const ariaLabel =
    effectiveRemaining !== null
      ? t("composer.quotaPillAria", { provider: providerLabel, percent: effectiveRemaining })
      : creditsLabel
        ? t("composer.quotaCreditsAria", { provider: providerLabel, credits: creditsLabel })
        : t("accounts.switchTooltip", { provider: providerLabel });

  return (
    <>
      {pillVisible && provider && (
      <Popover
        open={open}
        onOpenChange={(nextOpen) => {
          setOpen(nextOpen);
          if (nextOpen) {
            markFresh();
            void revalidateQuotas();
          }
        }}
      >
        <PopoverTrigger asChild>
          <button
            type="button"
            data-slot="composer-quota-pill"
            aria-expanded={open}
            aria-label={ariaLabel}
            className={cn(
              "inline-flex h-[24px] shrink-0 cursor-pointer items-center gap-1.5 rounded-[6px] px-1.5 font-mono text-[11px] leading-none tabular-nums transition-colors",
              isZeroExhausted
                ? "bg-signal-warning-bg text-signal-warning hover:opacity-90"
                : isDanger
                  ? cn(
                      "text-signal-danger",
                      open ? "bg-surface-recessed" : "hover:bg-surface-recessed/80",
                    )
                  : isWarning
                    ? cn(
                        "text-signal-warning",
                        open ? "bg-surface-recessed" : "hover:bg-surface-recessed/80",
                      )
                    : open
                      ? "bg-surface-recessed text-ink-primary"
                      : "text-ink-muted hover:text-ink-primary hover:bg-surface-recessed/80",
            )}
          >
            {effectiveRemaining !== null && !compact && (
              <span
                aria-hidden="true"
                className="bg-surface-recessed relative h-[3.5px] w-[18px] shrink-0 overflow-hidden rounded-full"
              >
                <span
                  style={{ width: `${Math.min(100, Math.max(0, effectiveRemaining))}%` }}
                  className={cn(
                    "block h-full rounded-full transition-[width] duration-300 ease-[var(--ease-out-expo)]",
                    isDanger
                      ? "bg-signal-danger"
                      : isWarning
                        ? "bg-signal-warning"
                        : "bg-foreground/50",
                  )}
                />
              </span>
            )}
            {showAccountLabelOnTrigger && activeShortLabel && !compact && (
              <>
                <span className="max-w-[92px] truncate font-sans text-[11px] font-medium">
                  {activeShortLabel}
                </span>
                {(effectiveRemaining !== null || creditsLabel) && (
                  <span aria-hidden="true" className="text-ink-faint">
                    ·
                  </span>
                )}
              </>
            )}
            {effectiveRemaining !== null ? (
              <span className="whitespace-nowrap">
                {compact
                  ? `${effectiveRemaining}%`
                  : t("accounts.remainingPct", { pct: effectiveRemaining })}
              </span>
            ) : creditsLabel ? (
              <span className="whitespace-nowrap">{creditsLabel}</span>
            ) : activeShortLabel ? (
              <span className="max-w-[92px] truncate font-sans text-[11px]">
                {activeShortLabel}
              </span>
            ) : null}
          </button>
        </PopoverTrigger>

        <PopoverContent
          side="top"
          align="end"
          sideOffset={8}
          collisionPadding={12}
          initialFocus={false}
          finalFocus={false}
          aria-label={t("composer.quotaPopoverTitle", { provider: providerLabel })}
          className="w-[316px] rounded-[12px] p-3"
        >
          <div className="flex flex-col gap-2.5">
            {/* Header */}
            <div className="flex min-w-0 items-start justify-between gap-2">
              <div className="flex min-w-0 items-center gap-1.5">
                <ProviderIcon provider={provider} className="size-[13.5px] shrink-0" />
                <div className="min-w-0">
                  <div className="flex min-w-0 items-center gap-1.5">
                    <span className="text-ink-primary truncate text-[13px] font-medium tracking-[-0.01em]">
                      {activeDisplayName && supportsMultiAccount
                        ? activeDisplayName
                        : t("composer.quotaPopoverTitle", { provider: providerLabel })}
                    </span>
                    {effectiveDraftOverrideSlotId && !agentId ? (
                      <span className="bg-surface-recessed text-ink-secondary shrink-0 rounded-[4px] px-1 py-0.5 text-[10px] leading-none font-medium">
                        {t("accounts.draftOverrideBadge")}
                      </span>
                    ) : projectPinnedSlotId && !agentId ? (
                      <span className="bg-surface-recessed text-ink-secondary shrink-0 rounded-[4px] px-1 py-0.5 text-[10px] leading-none font-medium">
                        {t("accounts.projectPinnedBadge")}
                      </span>
                    ) : activeSlot?.is_default && signedInCount >= 2 ? (
                      <span className="bg-surface-recessed text-ink-muted shrink-0 rounded-[4px] px-1 py-0.5 text-[10px] leading-none font-medium">
                        {t("usage.defaultSlotBadge")}
                      </span>
                    ) : null}
                  </div>
                  {activeHasCustomAlias && activeSlot?.account_email && (
                    <div className="text-ink-faint truncate text-[10.5px] leading-tight">
                      {activeSlot.account_email}
                    </div>
                  )}
                </div>
              </div>
              {effectiveRemaining !== null && presentation.isWeekly && (
                <span className="text-ink-faint shrink-0 font-mono text-[10px] leading-[18px] uppercase">
                  {t("accounts.weeklyBadge")}
                </span>
              )}
            </div>

            {/* Window breakdown */}
            {windowGroups.length > 0 ? (
              <div className="border-border-subtle flex flex-col gap-2.5 border-t pt-2">
                {windowGroups.map((groupItem, groupIdx) => (
                  <div
                    key={groupItem.group ?? `__default_${groupIdx}`}
                    className="flex flex-col gap-2"
                  >
                    {groupItem.group && (
                      <span className="text-ink-faint text-[10.5px] font-medium tracking-[0.02em] uppercase">
                        {groupItem.group}
                      </span>
                    )}
                    {groupItem.windows.map((parsed, wIdx) => {
                      const w = parsed.window;
                      const displayLabel = formatQuotaWindowLabel(parsed, t);
                      const isUnknown = Boolean(w.unknown) || !Number.isFinite(w.used_percent);
                      const remainingPct = isUnknown
                        ? null
                        : Math.round(Math.max(0, Math.min(100, 100 - w.used_percent)));
                      const rowDanger = remainingPct !== null && remainingPct <= 10;
                      const rowWarn = remainingPct !== null && !rowDanger && remainingPct <= 25;
                      const isPrimaryFooterWindow = activeWeeklyWindowLabels.has(w.label ?? "");
                      const rowReset = w.resets_at
                        ? formatResetRemaining(w.resets_at, resetFormatters)
                        : null;
                      return (
                        <div key={`${parsed.rawLabel}::${wIdx}`} className="flex flex-col gap-1">
                          <div className="flex items-baseline justify-between gap-2 text-[11px] leading-[16px]">
                            <span
                              className={cn(
                                "min-w-0 truncate",
                                isPrimaryFooterWindow
                                  ? "text-ink-primary font-medium"
                                  : "text-ink-secondary",
                              )}
                            >
                              {displayLabel}
                            </span>
                            <span
                              className={cn(
                                "shrink-0 font-mono font-medium tabular-nums",
                                isUnknown
                                  ? "text-ink-muted"
                                  : rowDanger
                                    ? "text-signal-danger"
                                    : rowWarn
                                      ? "text-signal-warning"
                                      : "text-ink-primary",
                              )}
                            >
                              {remainingPct !== null
                                ? t("accounts.remainingPct", { pct: remainingPct })
                                : "—"}
                            </span>
                          </div>
                          <Progress
                            value={remainingPct ?? 0}
                            max={100}
                            aria-label={`${providerLabel} ${displayLabel}`}
                            className="h-[4px]"
                            indicatorClassName={
                              rowDanger
                                ? "bg-signal-danger"
                                : rowWarn
                                  ? "bg-signal-warning"
                                  : isPrimaryFooterWindow
                                    ? "bg-ink-primary"
                                    : "bg-ink-secondary"
                            }
                          />
                          {rowReset && (
                            <span className="text-ink-faint text-[10.5px] leading-tight">
                              {t("usage.resetsIn", { duration: rowReset })}
                            </span>
                          )}
                        </div>
                      );
                    })}
                  </div>
                ))}
              </div>
            ) : isZeroExhausted ? (
              <div className="border-border-subtle flex items-center justify-between gap-2 border-t pt-2 text-[11px]">
                <span className="text-signal-warning font-medium">
                  {t("accounts.statusExhausted")}
                </span>
                {resetDuration && (
                  <span className="text-ink-faint font-mono text-[10.5px] tabular-nums">
                    {t("usage.resetsIn", { duration: resetDuration })}
                  </span>
                )}
              </div>
            ) : activeSlot && activeSlot.auth_state !== "ready" ? (
              <div className="border-border-subtle text-signal-warning border-t pt-2 text-[11px]">
                {t(authStateI18nKey(activeSlot.auth_state))}
              </div>
            ) : null}

            {/* Credits summary if available */}
            {creditsLabel && (
              <div className="border-border-subtle flex items-baseline justify-between gap-2 border-t pt-2 text-[11px] leading-[16px]">
                <span className="text-ink-muted">{providerLabel}</span>
                <span className="text-ink-primary font-mono font-medium tabular-nums">
                  {creditsLabel}
                </span>
              </div>
            )}

            {/* Inline Account Switcher */}
            {showSwitcherSection && (
              <div className="border-border-subtle flex flex-col gap-1.5 border-t pt-2">
                <div className="flex items-center justify-between gap-2">
                  <span className="text-ink-faint text-[10.5px] font-medium tracking-[0.02em]">
                    {t(agentId ? "accounts.sessionSectionTitle" : "accounts.newChatSectionTitle")}
                  </span>
                  <span className="text-ink-faint font-mono text-[10px] tabular-nums">
                    {t("accounts.signedInCount", { count: signedInCount })}
                  </span>
                </div>

                {isSmartAutoDraft && signedInCount >= 2 && (
                  <div className="text-ink-faint text-[10.5px] leading-snug">
                    {t(
                      newSessionStrategy === "soonest_reset"
                        ? "accounts.autoPickSoonestResetHint"
                        : "accounts.autoPickWeeklyHint",
                    )}
                  </div>
                )}

                {resolvedDraft?.skippedExhaustedPreferred && (
                  <div className="text-signal-warning text-[10.5px] leading-snug">
                    {t("accounts.skippedExhaustedPreferredHint")}
                  </div>
                )}

                {!isZeroExhausted &&
                  effectiveRemaining !== null &&
                  effectiveRemaining <= 10 &&
                  hasHealthySpare && (
                    <div className="text-signal-warning text-[10.5px] leading-snug">
                      {t("accounts.lowQuotaSpareAvailableHint")}
                    </div>
                  )}

                {(() => {
                  const pendingSlot = activeFailover?.pending_switch_slot_id
                    ? (providerSlots.find(
                        (sl) => sl.slot_id === activeFailover.pending_switch_slot_id,
                      ) ?? null)
                    : null;
                  if (!pendingSlot || !agentId) return null;
                  const pendingLabel = formatAccountShortLabel(
                    pendingSlot,
                    t("accounts.defaultLabel"),
                  );
                  return (
                    <div className="border-border-subtle bg-surface-recessed/70 flex flex-col gap-1.5 rounded-[8px] border px-2.5 py-2 text-[11px]">
                      <div className="text-ink-primary font-medium leading-snug">
                        {t("accounts.switchPendingBanner", { label: pendingLabel })}
                      </div>
                      <div className="flex items-center gap-2">
                        <button
                          type="button"
                          disabled={Boolean(busySlotId)}
                          onClick={() => void executeSwitch(pendingSlot, "interrupt_now")}
                          className="text-accent hover:underline cursor-pointer font-medium disabled:opacity-50"
                        >
                          {t("accounts.switchNowAction")}
                        </button>
                        <button
                          type="button"
                          disabled={Boolean(busySlotId)}
                          onClick={() => void handleCancelPendingSwitch()}
                          className="text-ink-muted hover:text-ink-primary cursor-pointer disabled:opacity-50"
                        >
                          {t("accounts.cancelSwitchAction")}
                        </button>
                      </div>
                    </div>
                  );
                })()}

                {confirmBusySlot && agentId && (
                  <div className="border-signal-warning/30 bg-signal-warning-bg flex flex-col gap-2 rounded-[8px] border px-2.5 py-2 text-[11px]">
                    <div className="flex flex-col gap-0.5">
                      <span className="text-ink-primary font-semibold">
                        {t("accounts.busySwitchTitle")}
                      </span>
                      <span className="text-ink-secondary leading-snug">
                        {isAwaitingApproval
                          ? t("accounts.busySwitchBodyApproval")
                          : isBackgroundWaiting
                            ? t("accounts.busySwitchBodyWaiting")
                            : t("accounts.busySwitchBody", {
                                label: formatAccountShortLabel(
                                  confirmBusySlot,
                                  t("accounts.defaultLabel"),
                                ),
                              })}
                      </span>
                    </div>
                    <div className="flex flex-wrap items-center gap-1.5">
                      <button
                        type="button"
                        disabled={Boolean(busySlotId)}
                        onClick={() => void executeSwitch(confirmBusySlot, "defer_if_busy")}
                        className="bg-ink-primary text-surface-elevated cursor-pointer rounded-[6px] px-2 py-1 text-[10.5px] font-medium hover:opacity-90 disabled:opacity-50"
                      >
                        {t("accounts.switchAfterTurnAction")}
                      </button>
                      <button
                        type="button"
                        disabled={Boolean(busySlotId)}
                        onClick={() => void executeSwitch(confirmBusySlot, "interrupt_now")}
                        className="border-signal-danger/40 text-signal-danger cursor-pointer rounded-[6px] border px-2 py-1 text-[10.5px] font-medium hover:opacity-90 disabled:opacity-50"
                      >
                        {t("accounts.stopAndSwitchNowAction")}
                      </button>
                      <button
                        type="button"
                        disabled={Boolean(busySlotId)}
                        onClick={() => setConfirmBusySlot(null)}
                        className="text-ink-muted hover:text-ink-primary ml-auto cursor-pointer px-1 text-[10.5px] disabled:opacity-50"
                      >
                        {t("accounts.cancelSwitchAction")}
                      </button>
                    </div>
                  </div>
                )}

                {providerSlots.length > 0 && (
                  <div className="flex flex-col gap-0.5">
                    {providerSlots.map((slot) => {
                      const isActive = activeSlot?.slot_id === slot.slot_id;
                      const needsAuth =
                        slot.auth_state === "unauthenticated" ||
                        slot.auth_state === "auth_required";
                      const weeklyRem = getSlotRemainingPercent(slot, quotas, {
                        model,
                        preferWeekly: true,
                      });
                      const nowMs = Date.now();
                      const poolExhausted = isSlotExhausted(slot, quotas, nowMs, { model });
                      const rowResetIso =
                        getSlotPrimaryResetAt(slot, quotas, model, nowMs) ??
                        getSlotResetAt(slot, quotas);
                      const rowResetLabel = rowResetIso
                        ? formatResetRemaining(rowResetIso, resetFormatters, nowMs)
                        : null;
                      const slotRole = getSlotSchedulingRole(slot, slotRoles);
                      const rowDanger = weeklyRem !== null && weeklyRem <= 10;
                      const rowWarn = weeklyRem !== null && !rowDanger && weeklyRem <= 25;
                      const slotName = formatAccountDisplayName(slot, t("accounts.defaultLabel"));
                      const hasAlias = hasCustomAccountAlias(slot);
                      const isRowBusy = busySlotId === slot.slot_id;
                      return (
                        <div
                          key={slot.slot_id}
                          className={cn(
                            "group flex items-center gap-1 rounded-[8px] transition-colors",
                            isActive ? "bg-surface-recessed" : "hover:bg-surface-recessed/70",
                          )}
                        >
                          <button
                            type="button"
                            disabled={Boolean(busySlotId)}
                            onClick={() => void handleSelectSlot(slot)}
                            className="flex min-w-0 flex-1 cursor-pointer items-center justify-between gap-2 px-2 py-1.5 text-left disabled:cursor-default disabled:opacity-60"
                          >
                            <div className="flex min-w-0 items-center gap-1.5">
                              <span className="flex size-[13px] shrink-0 items-center justify-center">
                                {isRowBusy ? (
                                  <OrbitSpinner className="size-3" />
                                ) : isActive ? (
                                  <Check className="text-ink-primary size-[12.5px]" />
                                ) : null}
                              </span>
                              <div className="min-w-0">
                                <div className="flex min-w-0 items-center gap-1.5">
                                  <span
                                    className={cn(
                                      "truncate text-[12px] leading-[16px]",
                                      isActive
                                        ? "text-ink-primary font-medium"
                                        : slotRole === "paused"
                                          ? "text-ink-muted"
                                          : "text-ink-secondary",
                                    )}
                                  >
                                    {slotName}
                                  </span>
                                  {slot.is_default && (
                                    <span className="border-border-subtle text-ink-faint shrink-0 rounded-[4px] border px-1 py-0.5 text-[9.5px] leading-none">
                                      {t("usage.defaultSlotBadge")}
                                    </span>
                                  )}
                                  {slotRole === "standby" && (
                                    <span className="border-border-subtle text-ink-faint shrink-0 rounded-[4px] border px-1 py-0.5 text-[9.5px] leading-none">
                                      {t("accounts.roleStandby")}
                                    </span>
                                  )}
                                  {slotRole === "paused" && (
                                    <span className="border-border-subtle text-ink-faint shrink-0 rounded-[4px] border px-1 py-0.5 text-[9.5px] leading-none">
                                      {t("accounts.rolePausedShort")}
                                    </span>
                                  )}
                                </div>
                                {hasAlias && slot.account_email && (
                                  <div className="text-ink-faint truncate text-[10px] leading-tight">
                                    {slot.account_email}
                                  </div>
                                )}
                              </div>
                            </div>

                            <div className="flex shrink-0 items-center gap-1.5">
                              {needsAuth ? (
                                <span className="text-signal-warning inline-flex items-center gap-1 text-[10.5px] font-medium">
                                  <LogIn className="size-3" />
                                  {t("accounts.signInAction")}
                                </span>
                              ) : weeklyRem !== null ? (
                                <span className="inline-flex items-center gap-1">
                                  {poolExhausted && weeklyRem > 0 && (
                                    <span className="text-signal-warning text-[10px] font-medium">
                                      {t("accounts.statusExhausted")}
                                    </span>
                                  )}
                                  <span
                                    className={cn(
                                      "font-mono text-[11px] font-medium tabular-nums",
                                      rowDanger || (poolExhausted && weeklyRem <= 0)
                                        ? "text-signal-danger"
                                        : poolExhausted || rowWarn
                                          ? "text-signal-warning"
                                          : "text-ink-secondary",
                                    )}
                                  >
                                    {weeklyRem}%
                                  </span>
                                  {rowResetLabel && (
                                    <span className="text-ink-faint font-mono text-[10px] tabular-nums">
                                      · {rowResetLabel}
                                    </span>
                                  )}
                                </span>
                              ) : poolExhausted ? (
                                <span className="inline-flex items-center gap-1">
                                  <span className="text-signal-warning text-[10.5px] font-medium">
                                    {t("accounts.statusExhausted")}
                                  </span>
                                  {rowResetLabel && (
                                    <span className="text-ink-faint font-mono text-[10px] tabular-nums">
                                      · {rowResetLabel}
                                    </span>
                                  )}
                                </span>
                              ) : (
                                <span className="text-ink-faint text-[10.5px]">
                                  {t(authStateI18nKey(slot.auth_state))}
                                </span>
                              )}
                            </div>
                          </button>

                          {!slot.is_default && !needsAuth && (
                            <button
                              type="button"
                              disabled={Boolean(busySlotId)}
                              onClick={(e) => {
                                e.stopPropagation();
                                void handleSetDefaultSlot(slot);
                              }}
                              title={t("accounts.setAsDefaultNewOnly")}
                              className="text-ink-faint hover:text-ink-primary hover:bg-surface-elevated mr-1 shrink-0 cursor-pointer rounded-[5px] px-1.5 py-0.5 text-[10px] leading-none opacity-0 transition-opacity group-hover:opacity-100 focus-visible:opacity-100 disabled:pointer-events-none"
                            >
                              {t("accounts.setAsDefaultNewOnly")}
                            </button>
                          )}
                        </div>
                      );
                    })}
                  </div>
                )}

                {/* Footer action */}
                {canOneClickLogin && (
                  <div className="border-border-subtle mt-0.5 flex items-center justify-start border-t pt-2">
                    <button
                      type="button"
                      disabled={atAccountCap || Boolean(busySlotId)}
                      onClick={() => {
                        setOpen(false);
                        setLoginTarget({
                          hostId,
                          provider,
                          slotId: null,
                          autoSwitchAgentId: isZeroExhausted ? agentId : null,
                          resumePartialTurn: activeFailover?.status === "paused_partial_turn",
                        });
                      }}
                      className="text-ink-secondary hover:text-ink-primary hover:bg-surface-recessed inline-flex cursor-pointer items-center gap-1 rounded-[6px] px-1.5 py-1 text-[11px] transition-colors disabled:cursor-not-allowed disabled:opacity-45"
                    >
                      <Plus className="size-3" />
                      <span>
                        {t(atAccountCap ? "usage.accountCapReached" : "accounts.addNewOneClick")}
                      </span>
                    </button>
                  </div>
                )}
              </div>
            )}
          </div>
        </PopoverContent>
      </Popover>
      )}

      {loginTarget && (
        <AccountLoginDialog
          open
          onOpenChange={(nextOpen) => {
            if (!nextOpen) setLoginTarget(null);
          }}
          hostId={loginTarget.hostId}
          provider={loginTarget.provider}
          slotId={loginTarget.slotId}
          autoSwitchAgentId={loginTarget.autoSwitchAgentId}
          resumePartialTurn={loginTarget.resumePartialTurn}
          onCompleted={() => {
            const completedHost = loginTarget.hostId;
            lastQuotaProbeByHost.delete(completedHost);
            void orbitIpc.listAccountSlots(completedHost).catch(() => null);
            void orbitIpc.refreshQuotas(completedHost).catch(() => null);
          }}
        />
      )}
    </>
  );
});
