import { memo, useCallback, useMemo, useState } from "react";
import {
  Check,
  ChevronDown,
  Plus,
  RotateCw,
  Settings2,
  UserRound,
} from "lucide-react";
import { AccountLoginDialog } from "@/components/accounts/account-login-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { IconButton } from "@/components/ui/icon-button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import {
  Popover,
  PopoverContent,
  PopoverTrigger,
  SimpleTooltip,
} from "@/components/ui/overlays";
import { Progress } from "@/components/ui/progress";
import { ProviderIcon } from "@/components/ui/provider-icons";
import { Separator } from "@/components/ui/separator";
import { Switch } from "@/components/ui/switch";
import {
  DEFAULT_ACCOUNT_SLOT_ID,
  authStateI18nKey,
  countExtraManagedSlots,
  countSignedInAccounts,
  formatAccountDisplayName,
  formatAccountShortLabel,
  formatResetRemaining,
  getSlotRemainingPercent,
  getSlotResetAt,
  isMultiAccountProvider,
  isSlotExhausted,
  resolveActiveSlotForAgent,
} from "@/lib/accounts";
import { shouldRunWithTtl, useAutoRevalidate } from "@/lib/auto-revalidate";
import { useI18n } from "@/lib/i18n";
import {
  type AccountFailoverPolicy,
  type ProviderAccountSlot,
  type ProviderKind,
  type ProviderQuotaSnapshot,
  formatProviderLabel,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const EMPTY_SLOTS: readonly ProviderAccountSlot[] = [];
const EMPTY_QUOTAS: readonly ProviderQuotaSnapshot[] = [];
const PICKER_QUOTA_TTL_MS = 6_000;
const lastPickerQuotaProbeByHost = new Map<string, number>();

const DEFAULT_POLICY: AccountFailoverPolicy = {
  mode: "manual",
  opt_in_confirmed: false,
  max_burst_retries: 3,
  spare_probe_interval_secs: 900,
};

export interface ComposerAccountPickerProps {
  hostId: string;
  agentId: string | null;
  provider: ProviderKind | null | undefined;
  compact?: boolean;
}

export const ComposerAccountPicker = memo(function ComposerAccountPicker({
  hostId,
  agentId,
  provider,
  compact = false,
}: ComposerAccountPickerProps) {
  const { t } = useI18n();
  const [open, setOpen] = useState(false);
  const [loginOpen, setLoginOpen] = useState(false);
  const [loginSlotId, setLoginSlotId] = useState<string | null>(null);
  const [busySlotId, setBusySlotId] = useState<string | null>(null);
  const [policyBusy, setPolicyBusy] = useState(false);

  const allSlots = useOrbitSelector((s) => s.hostDetails[hostId]?.account_slots ?? EMPTY_SLOTS);
  const quotas = useOrbitSelector((s) => s.hostDetails[hostId]?.quotas ?? EMPTY_QUOTAS);
  const policy = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.account_failover_policy ?? DEFAULT_POLICY,
  );
  const currentAgent = useOrbitSelector((s) =>
    agentId
      ? (s.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId) ?? null)
      : null,
  );
  const activeFailover = useOrbitSelector((s) =>
    agentId
      ? (s.hostDetails[hostId]?.active_failovers?.find((f) => f.agent_id === agentId) ?? null)
      : null,
  );
  const capability = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.account_capabilities?.find((c) => c.provider === provider) ?? null,
  );

  const providerSlots = useMemo(
    () => (provider ? allSlots.filter((sl) => sl.provider === provider) : []),
    [allSlots, provider],
  );

  const activeSlot = useMemo(
    () => resolveActiveSlotForAgent(currentAgent, providerSlots, activeFailover),
    [activeFailover, currentAgent, providerSlots],
  );

  const signedInCount = useMemo(
    () => (provider ? countSignedInAccounts(allSlots, provider) : 0),
    [allSlots, provider],
  );
  const extraCount = useMemo(
    () => (provider ? countExtraManagedSlots(allSlots, provider) : 0),
    [allSlots, provider],
  );
  const atCap = extraCount >= 3 || (capability !== null && !capability.supported);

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

  const revalidatePickerData = useCallback(async () => {
    if (!hostId) return;
    const tasks: Promise<unknown>[] = [orbitIpc.listAccountSlots(hostId).catch(() => null)];
    if (shouldRunWithTtl(lastPickerQuotaProbeByHost, hostId, PICKER_QUOTA_TTL_MS)) {
      tasks.push(orbitIpc.refreshQuotas(hostId).catch(() => null));
    }
    await Promise.all(tasks);
  }, [hostId]);

  useAutoRevalidate({
    scopeKey: hostId,
    enabled: open && Boolean(hostId),
    focusCooldownMs: PICKER_QUOTA_TTL_MS,
    onRevalidate: revalidatePickerData,
  });

  const handleOpenChange = useCallback(
    (next: boolean) => {
      setOpen(next);
      if (next && hostId) {
        void revalidatePickerData();
      }
    },
    [hostId, revalidatePickerData],
  );

  const handleSelectSlot = useCallback(
    async (slot: ProviderAccountSlot) => {
      if (!provider || busySlotId) return;
      if (slot.auth_state === "unauthenticated" || slot.auth_state === "auth_required") {
        setLoginSlotId(slot.slot_id);
        setOpen(false);
        setLoginOpen(true);
        return;
      }

      const displayName = formatAccountDisplayName(slot, t("accounts.defaultLabel"));
      setBusySlotId(slot.slot_id);
      try {
        if (agentId) {
          const isReload =
            slot.slot_id === DEFAULT_ACCOUNT_SLOT_ID &&
            activeSlot?.slot_id === DEFAULT_ACCOUNT_SLOT_ID;
          await orbitIpc.switchConversationAccount(
            hostId,
            agentId,
            slot.slot_id,
            activeFailover?.status === "paused_partial_turn",
          );
          orbitActions.showToast(
            isReload
              ? t("accounts.reloadedToast", { label: displayName })
              : t("accounts.switchedToast", { label: displayName }),
          );
        } else {
          await orbitIpc.setDefaultAccountSlot(hostId, provider, slot.slot_id);
          orbitActions.showToast(t("accounts.switchedToast", { label: displayName }));
        }
        setOpen(false);
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        setBusySlotId(null);
      }
    },
    [activeFailover?.status, activeSlot?.slot_id, agentId, busySlotId, hostId, provider, t],
  );

  const handleToggleAutoSwitch = useCallback(
    async (enabled: boolean) => {
      if (policyBusy || !hostId) return;
      setPolicyBusy(true);
      try {
        await orbitIpc.setAccountFailoverPolicy(hostId, {
          ...policy,
          mode: enabled ? "auto_after_opt_in" : "manual",
          opt_in_confirmed: enabled,
        });
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        setPolicyBusy(false);
      }
    },
    [hostId, policy, policyBusy],
  );

  if (!hostId || !isMultiAccountProvider(provider)) {
    return null;
  }

  const providerLabel = formatProviderLabel(provider);
  const shortLabel = activeSlot
    ? formatAccountShortLabel(activeSlot, t("accounts.defaultLabel"))
    : t("accounts.switchAccount");
  const activeExhausted =
    Boolean(
      activeFailover &&
        activeFailover.status !== "idle" &&
        (!activeFailover.current_slot_id ||
          !activeSlot ||
          activeFailover.current_slot_id === activeSlot.slot_id),
    ) || Boolean(activeSlot && isSlotExhausted(activeSlot, quotas));
  const autoSwitchEnabled =
    policy.mode === "auto_after_opt_in" && Boolean(policy.opt_in_confirmed);

  return (
    <>
      <Popover open={open} onOpenChange={handleOpenChange}>
        <SimpleTooltip
          label={t("accounts.switchTooltip", { provider: providerLabel })}
          side="top"
        >
          <PopoverTrigger
            render={
              <button
                type="button"
                data-slot="composer-account-picker"
                aria-label={t("accounts.pickerTitle", { provider: providerLabel })}
                className={cn(
                  "orbit-press inline-flex h-[28px] max-w-[168px] cursor-pointer items-center gap-1.5 rounded-full px-2 text-[12px] transition-colors duration-150",
                  activeExhausted
                    ? "bg-signal-warning-bg text-signal-warning hover:opacity-90"
                    : "text-ink-secondary hover:bg-surface-recessed hover:text-ink-primary",
                )}
              />
            }
          >
            <UserRound className="size-[13px] shrink-0 stroke-[1.75]" />
            {!compact && <span className="min-w-0 truncate font-medium">{shortLabel}</span>}
            {signedInCount > 1 && (
              <span className="bg-surface-recessed text-ink-muted rounded-full px-1.5 py-[1px] font-mono text-[10px] leading-tight tabular-nums">
                {signedInCount}
              </span>
            )}
            <ChevronDown className="text-ink-faint size-[11px] shrink-0" />
          </PopoverTrigger>
        </SimpleTooltip>

        <PopoverContent
          align="start"
          side="top"
          sideOffset={8}
          className="w-[312px] p-0"
        >
          <div className="flex items-center justify-between gap-2 px-3 py-2.5">
            <div className="flex min-w-0 items-center gap-2">
              <ProviderIcon provider={provider} className="size-[14px] shrink-0" />
              <span className="text-ink-primary truncate text-[13px] font-semibold">
                {t("accounts.pickerTitle", { provider: providerLabel })}
              </span>
              <Badge variant="secondary" className="font-mono text-[10px] tabular-nums">
                {t("accounts.signedInCount", { count: signedInCount })}
              </Badge>
            </div>
          </div>

          <Separator />

          <div className="orbit-native-scroll flex max-h-[260px] flex-col gap-0.5 overflow-y-auto p-1.5">
            {providerSlots.length === 0 ? (
              <div className="text-ink-muted px-2.5 py-3 text-[12px]">
                {t("accounts.noAccountsYet", { provider: providerLabel })}
              </div>
            ) : (
              providerSlots.map((slot) => {
                const isActive = activeSlot?.slot_id === slot.slot_id;
                const displayName = formatAccountDisplayName(slot, t("accounts.defaultLabel"));
                const remaining = getSlotRemainingPercent(slot, quotas);
                const resetAt = getSlotResetAt(slot, quotas);
                const resetLabel = formatResetRemaining(resetAt, resetFormatters);
                const exhausted = isSlotExhausted(slot, quotas);
                const needsAuth =
                  slot.auth_state === "unauthenticated" || slot.auth_state === "auth_required";
                const isBusy = busySlotId === slot.slot_id;

                return (
                  <div
                    key={slot.slot_id}
                    className={cn(
                      "flex items-center gap-1 rounded-lg transition-colors",
                      isActive ? "bg-surface-recessed/80" : "hover:bg-surface-recessed/60",
                    )}
                  >
                    <button
                      type="button"
                      disabled={busySlotId !== null}
                      onClick={() => {
                        const isSystemDefault =
                          slot.is_system_default || slot.slot_id === DEFAULT_ACCOUNT_SLOT_ID;
                        const canReloadDefault =
                          Boolean(agentId) &&
                          isSystemDefault &&
                          Boolean(activeFailover && activeFailover.status !== "idle");
                        if (isActive && !needsAuth && !canReloadDefault) {
                          setOpen(false);
                          return;
                        }
                        void handleSelectSlot(slot);
                      }}
                      className="flex min-w-0 flex-1 cursor-pointer flex-col gap-1 px-2.5 py-2 text-left disabled:opacity-60"
                    >
                      <div className="flex items-center gap-1.5">
                        <span className="flex size-[14px] shrink-0 items-center justify-center">
                          {isBusy ? (
                            <OrbitSpinner size={12} />
                          ) : isActive ? (
                            <Check className="text-ink-primary size-[13px] stroke-[2.2]" />
                          ) : null}
                        </span>
                        <span className="text-ink-primary min-w-0 flex-1 truncate text-[13px] font-medium">
                          {displayName}
                        </span>
                        {(slot.is_system_default || slot.slot_id === DEFAULT_ACCOUNT_SLOT_ID) && (
                          <Badge variant="outline" className="shrink-0 text-[10px]">
                            {t("accounts.systemDefaultBadge")}
                          </Badge>
                        )}
                      </div>

                      <div className="flex items-center gap-2 pl-[20px]">
                        {needsAuth ? (
                          <span className="text-signal-warning text-[11px] font-medium">
                            {t("accounts.signInAction")} →
                          </span>
                        ) : remaining !== null ? (
                          <>
                            <Progress
                              value={Math.max(0, Math.min(100, remaining))}
                              max={100}
                              className="h-[3px] flex-1"
                              indicatorClassName={
                                remaining <= 10
                                  ? "bg-signal-danger"
                                  : remaining <= 25
                                    ? "bg-signal-warning"
                                    : "bg-ink-secondary"
                              }
                            />
                            <span
                              className={cn(
                                "shrink-0 font-mono text-[11px] tabular-nums",
                                remaining <= 10
                                  ? "text-signal-danger font-medium"
                                  : remaining <= 25
                                    ? "text-signal-warning"
                                    : "text-ink-muted",
                              )}
                            >
                              {t("accounts.remainingPct", { pct: remaining })}
                            </span>
                          </>
                        ) : (
                          <span
                            className={cn(
                              "text-[11px]",
                              exhausted ? "text-signal-danger font-medium" : "text-ink-muted",
                            )}
                          >
                            {t(authStateI18nKey(exhausted ? "exhausted" : slot.auth_state))}
                            {exhausted && resetLabel
                              ? ` · ${t("accounts.resetsInShort", { duration: resetLabel })}`
                              : ""}
                          </span>
                        )}
                      </div>
                    </button>

                    {agentId &&
                      isActive &&
                      (slot.is_system_default || slot.slot_id === DEFAULT_ACCOUNT_SLOT_ID) && (
                        <IconButton
                          size="sm"
                          className="mr-1.5 shrink-0"
                          tooltip={t("accounts.reloadCredentialsTooltip")}
                          disabled={busySlotId !== null}
                          onClick={() => void handleSelectSlot(slot)}
                        >
                          <RotateCw className={cn("size-[12.5px]", isBusy && "animate-spin")} />
                        </IconButton>
                      )}
                  </div>
                );
              })
            )}
          </div>

          <Separator />

          <div className="flex flex-col gap-2 p-2.5">
            <div className="flex items-center justify-between gap-2 px-1">
              <span className="text-ink-secondary text-[12px]">
                {t("accounts.autoSwitchShort")}
              </span>
              <Switch
                checked={autoSwitchEnabled}
                disabled={policyBusy}
                onCheckedChange={(checked) => void handleToggleAutoSwitch(Boolean(checked))}
              />
            </div>

            <Button
              type="button"
              size="sm"
              variant="default"
              className="w-full justify-center"
              disabled={atCap}
              onClick={() => {
                setLoginSlotId(null);
                setOpen(false);
                setLoginOpen(true);
              }}
            >
              <Plus data-icon="inline-start" />
              {t(atCap ? "usage.accountCapReached" : "accounts.addNewOneClick")}
            </Button>

            <button
              type="button"
              onClick={() => {
                setOpen(false);
                orbitActions.openSettings(`host:${hostId}:usage`);
              }}
              className="text-ink-muted hover:text-ink-primary flex cursor-pointer items-center justify-center gap-1.5 py-1 text-[11px] transition-colors"
            >
              <Settings2 className="size-[11.5px]" />
              <span>{t("accounts.manageUsage")}</span>
            </button>
          </div>
        </PopoverContent>
      </Popover>

      <AccountLoginDialog
        open={loginOpen}
        onOpenChange={setLoginOpen}
        hostId={hostId}
        provider={provider}
        slotId={loginSlotId}
        autoSwitchAgentId={activeExhausted ? agentId : null}
        resumePartialTurn={activeFailover?.status === "paused_partial_turn"}
      />
    </>
  );
});
