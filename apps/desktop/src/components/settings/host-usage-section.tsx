import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Check, ChevronDown, Folder, LogIn, Pencil, Plus, ShieldAlert, Trash2, X } from "lucide-react";
import { AccountLoginDialog } from "@/components/accounts/account-login-dialog";
import { HermesCredentialsSection } from "@/components/accounts/hermes-credentials-card";
import {
  isHermesAccountSlot,
  isStandardHermesSpec,
  resolveHermesLoginMethods,
  type HermesLoginMethod,
} from "@/components/accounts/hermes-models";
import {
  SettingCard,
  SettingGroup,
  SettingPageHeader,
  SettingSelect,
  SettingSelectRow,
  SettingToggleRow,
  useHostScopedResource,
} from "@/components/settings/settings-primitives";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from "@/components/ui/collapsible";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Input } from "@/components/ui/input";
import { shouldRunWithTtl, useAutoRevalidate } from "@/lib/auto-revalidate";
import { prettifyModelSlug } from "@/lib/model-metadata";
import {
  formatQuotaErrorSummary,
  formatQuotaWindowLabel,
  groupQuotaWindows,
  partitionAndSortQuotas,
} from "@/lib/usage-quotas";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { Progress } from "@/components/ui/progress";
import { ProviderIcon } from "@/components/ui/provider-icons";
import { Segmented, type SegmentedOption } from "@/components/ui/segmented";
import {
  DEFAULT_ACCOUNT_SLOT_ID,
  accountSlotRoleKey,
  authStateI18nKey,
  countExtraManagedSlots,
  countSignedInAccounts,
  formatAccountDisplayName,
  formatResetRemaining,
  getSlotPrimaryResetAt,
  getSlotRemainingPercent,
  getSlotSchedulingRole,
  hasCustomAccountAlias,
  isSlotExhausted,
  predictAutoSelectedSlot,
  summarizeProviderAvailability,
} from "@/lib/accounts";
import { t, useI18n } from "@/lib/i18n";
import {
  PROVIDER_LIST,
  type AcpAgentAvailability,
  type AccountIsolationKind,
  type AccountSelectionStrategy,
  type AccountSlotSchedulingRole,
  type AccountSlotsSnapshotView,
  type AgentCardView,
  type ProviderAccountSlot,
  type ProviderKind,
  type ProviderMultiAccountCapability,
  type ProviderQuotaSnapshot,
  type QuotaDepletionForecast,
  type UsageDailyPoint,
  type UsageInsightsSnapshot,
  type UsageModelBreakdown,
  formatProviderLabel,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { basenameOfPath, cn } from "@/lib/utils";
import { getOrbitState, orbitActions, useOrbitSelector } from "@/state/orbit-store";

type RangeDays = 7 | 30;
type RangeDaysKey = "7" | "30";
type BreakdownView = "provider" | "model" | "project";

const EMPTY_QUOTAS: readonly ProviderQuotaSnapshot[] = [];
const EMPTY_AGENTS: readonly AgentCardView[] = [];
const EMPTY_ACP_AGENTS: readonly AcpAgentAvailability[] = [];
const EMPTY_ACCOUNT_SLOTS: readonly ProviderAccountSlot[] = [];
const EMPTY_ACCOUNT_CAPABILITIES: readonly ProviderMultiAccountCapability[] = [];
const DEFAULT_VISIBLE_ROWS = 5;
const QUOTA_PROBE_TTL_MS = 6_000;
const lastQuotaProbeByHost = new Map<string, number>();
const ONE_CLICK_LOGIN_PROVIDERS: { value: ProviderKind; label: string }[] = [
  { value: "antigravity", label: "Antigravity" },
  { value: "codex", label: "Codex" },
  { value: "claude_code", label: "Claude Code" },
];

const toProviderKind = (provider: string): ProviderKind =>
  PROVIDER_LIST.some((p) => p.id === provider) ? (provider as ProviderKind) : "acp";

function formatUsd(amount: number): string {
  if (!Number.isFinite(amount) || amount <= 0) return "$0.00";
  if (amount < 0.01) return `$${amount.toFixed(4)}`;
  return amount < 100
    ? `$${amount.toFixed(2)}`
    : `$${amount.toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
}

function formatCompactTokens(tokens: number): string {
  if (!Number.isFinite(tokens) || tokens <= 0) return "0";
  if (tokens >= 1_000_000_000) return `${(tokens / 1_000_000_000).toFixed(2)}B`;
  if (tokens >= 1_000_000) return `${(tokens / 1_000_000).toFixed(2)}M`;
  return tokens >= 1_000 ? `${(tokens / 1_000).toFixed(1)}k` : String(Math.round(tokens));
}

const formatTurns = (count: number) =>
  t(count === 1 ? "usage.turn" : "usage.turns", { count: count.toLocaleString() });

function formatDurationShort(secs: number): string {
  if (!Number.isFinite(secs) || secs <= 0) return t("usage.now");
  const mins = Math.round(secs / 60);
  if (mins < 60) return t("usage.durationMins", { mins: Math.max(1, mins) });
  const hours = Math.floor(mins / 60);
  const remMins = mins % 60;
  if (hours < 24) return remMins > 0 ? t("usage.durationHoursMins", { hours, mins: remMins }) : t("usage.durationHours", { hours });
  const days = Math.floor(hours / 24);
  const remHours = hours % 24;
  return remHours > 0 ? t("usage.durationDaysHours", { days, hours: remHours }) : t("usage.durationDays", { days });
}

function formatResetTime(resetsAt: string | null): string | null {
  if (!resetsAt) return null;
  const ts = Date.parse(resetsAt);
  if (Number.isNaN(ts)) return resetsAt;
  const diffSecs = Math.round((ts - Date.now()) / 1000);
  return diffSecs <= 0 ? t("usage.resetSoon") : t("usage.resetsIn", { duration: formatDurationShort(diffSecs) });
}

const formatPercent = (ratio: number) =>
  !Number.isFinite(ratio) || ratio <= 0 ? "0%" : ratio * 100 < 1 ? "<1%" : `${Math.round(ratio * 100)}%`;

function SpendSparkline({ daily }: { daily: UsageDailyPoint[] }) {
  if (daily.length === 0) {
    return <div className="text-ink-muted flex h-[40px] items-center text-[11px] @lg:justify-end">{t("usage.noDaily")}</div>;
  }
  const width = 240;
  const height = 40;
  const padY = 4;
  const plotH = height - padY * 2;
  const values = daily.map((d) => Math.max(0, d.cost_usd));
  const maxVal = Math.max(0, ...values);

  if (maxVal <= 0) {
    return (
      <svg viewBox={`0 0 ${width} ${height}`} preserveAspectRatio="none" className="block h-[40px] w-full select-none" role="img" aria-label={t("usage.dailySpend")}>
        <path d={`M 0 ${height - padY} L ${width} ${height - padY}`} fill="none" strokeWidth={1.5} vectorEffect="non-scaling-stroke" className="stroke-border-default" />
      </svg>
    );
  }

  const points = values.map((val, idx) => [
    values.length === 1 ? width / 2 : (idx / (values.length - 1)) * width,
    padY + plotH - (val / maxVal) * plotH,
  ] as const);
  const linePath = points.length === 1
    ? `M 0 ${points[0][1].toFixed(2)} L ${width} ${points[0][1].toFixed(2)}`
    : points.map(([x, y], idx) => `${idx === 0 ? "M" : "L"} ${x.toFixed(2)} ${y.toFixed(2)}`).join(" ");
  const areaPath = points.length === 1
    ? `M 0 ${height} L 0 ${points[0][1].toFixed(2)} L ${width} ${points[0][1].toFixed(2)} L ${width} ${height} Z`
    : `${linePath} L ${width} ${height} L 0 ${height} Z`;

  return (
    <svg viewBox={`0 0 ${width} ${height}`} preserveAspectRatio="none" className="block h-[40px] w-full select-none" role="img" aria-label={t("usage.dailySpend")}>
      <path d={areaPath} className="fill-ink-primary/[0.04]" />
      <path d={linePath} fill="none" strokeWidth={1.5} strokeLinecap="round" strokeLinejoin="round" vectorEffect="non-scaling-stroke" className="stroke-ink-secondary" />
    </svg>
  );
}

interface BreakdownRow {
  id: string;
  label: string;
  provider?: string;
  path?: string;
  cost: number;
  tokens: number;
  turns: number;
}

const usageRow = (model: UsageModelBreakdown, label: string): BreakdownRow => ({
  id: JSON.stringify([model.provider, label]),
  label,
  provider: model.provider,
  cost: model.cost_usd,
  tokens: model.input_tokens + model.output_tokens + model.cache_read_tokens + (model.cache_write_tokens ?? 0),
  turns: model.turns,
});

export function HostUsageSection({ hostId }: { hostId: string }) {
  const { t } = useI18n();
  const quotas = useOrbitSelector((s) => s.hostDetails[hostId]?.quotas ?? EMPTY_QUOTAS);
  const hostAgents = useOrbitSelector((s) => s.hostDetails[hostId]?.agents ?? EMPTY_AGENTS);
  const acpAgents = useOrbitSelector((s) => s.hostDetails[hostId]?.acp_agents ?? EMPTY_ACP_AGENTS);
  const storeAccountSlots = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.account_slots ?? EMPTY_ACCOUNT_SLOTS,
  );
  const storeAccountCapabilities = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.account_capabilities ?? EMPTY_ACCOUNT_CAPABILITIES,
  );
  const hermesAgent = useMemo(
    () => acpAgents.find((a) => a.spec.id === "hermes") ?? null,
    [acpAgents],
  );
  const [rangeDays, setRangeDays] = useState<RangeDays>(7);
  const [breakdownView, setBreakdownView] = useState<BreakdownView>("provider");
  const [breakdownExpanded, setBreakdownExpanded] = useState(false);
  const [newProvider, setNewProvider] = useState<ProviderKind>("antigravity");
  const [newLabel, setNewLabel] = useState("");
  const [newIsolation, setNewIsolation] = useState<AccountIsolationKind>("gcp_adc");
  const [advancedOpen, setAdvancedOpen] = useState(false);
  const [loginDialog, setLoginDialog] = useState<{
    open: boolean;
    provider: ProviderKind;
    slotId: string | null;
  }>({ open: false, provider: "antigravity", slotId: null });
  const [hermesLogin, setHermesLogin] = useState<HermesLoginMethod | null>(null);
  const [slotBusy, setSlotBusy] = useState(false);
  const [renamingSlotKey, setRenamingSlotKey] = useState<string | null>(null);
  const [renameDraft, setRenameDraft] = useState("");
  const [pendingDeleteSlot, setPendingDeleteSlot] = useState<ProviderAccountSlot | null>(null);
  const [loginPrompt, setLoginPrompt] = useState<{ command: string | null; hint: string } | null>(null);
  const [probingQuotas, setProbingQuotas] = useState(false);
  const activeHostRef = useRef(hostId);
  activeHostRef.current = hostId;
  const quotasLenRef = useRef(quotas.length);
  quotasLenRef.current = quotas.length;

  const { data: insights, loading: loadingInsights, error: insightsError, reload: reloadInsights } =
    useHostScopedResource<UsageInsightsSnapshot | null>({
      scopeKey: `${hostId}::${rangeDays}`,
      initialData: null,
      revalidateOnFocus: false,
      fetcher: () => orbitActions.getUsageInsights(hostId, rangeDays),
      formatError: String,
    });

  const { data: slotsView, setData: setSlotsView, reload: reloadSlots } =
    useHostScopedResource<AccountSlotsSnapshotView | null>({
      scopeKey: hostId,
      initialData: null,
      revalidateOnFocus: false,
      fetcher: () => orbitIpc.listAccountSlots(hostId).catch(() => null),
    });

  useEffect(() => {
    setProbingQuotas(false);
    setLoginPrompt(null);
    setRenamingSlotKey(null);
    setRenameDraft("");
    setPendingDeleteSlot(null);
    setHermesLogin(null);
    setLoginDialog((prev) => (prev.open ? { ...prev, open: false } : prev));
  }, [hostId]);

  const revalidateUsageAndQuotas = useCallback(async (opts?: { showProbingWhenEmpty?: boolean }) => {
    const showEmptySpinner = Boolean(opts?.showProbingWhenEmpty && quotasLenRef.current === 0);
    if (showEmptySpinner) setProbingQuotas(true);
    try {
      if (shouldRunWithTtl(lastQuotaProbeByHost, hostId, QUOTA_PROBE_TTL_MS)) {
        try { await orbitIpc.refreshQuotas(hostId); } catch { /* fallback to ledger */ }
      }
      if (activeHostRef.current === hostId) {
        await Promise.all([reloadInsights({ silent: true }), reloadSlots({ silent: true })]);
      }
    } finally {
      if (activeHostRef.current === hostId) setProbingQuotas(false);
    }
  }, [hostId, reloadInsights, reloadSlots]);

  const forceRevalidateQuotas = useCallback(() => {
    lastQuotaProbeByHost.delete(hostId);
    void revalidateUsageAndQuotas({ showProbingWhenEmpty: false });
  }, [hostId, revalidateUsageAndQuotas]);

  useEffect(() => {
    void revalidateUsageAndQuotas({ showProbingWhenEmpty: true });
  }, [hostId, revalidateUsageAndQuotas]);

  useAutoRevalidate({
    scopeKey: `${hostId}::${rangeDays}`,
    enabled: true,
    focusCooldownMs: 6_000,
    onRevalidate: () => revalidateUsageAndQuotas({ showProbingWhenEmpty: false }),
  });

  const quotasSignature = quotas
    .map(
      (q) =>
        `${q.provider}:${q.account_slot_id ?? ""}:${q.account_label ?? ""}:${q.updated_at}:${q.error ?? ""}`,
    )
    .join("|");
  const prevQuotasSigRef = useRef<{ hostId: string; sig: string } | null>(null);

  useEffect(() => {
    const prev = prevQuotasSigRef.current;
    prevQuotasSigRef.current = { hostId, sig: quotasSignature };
    if (prev && prev.hostId === hostId && prev.sig !== quotasSignature) {
      void reloadInsights({ silent: true });
    }
  }, [hostId, quotasSignature, reloadInsights]);

  const runSlotMutation = useCallback(async (op: () => Promise<AccountSlotsSnapshotView | null | void>) => {
    if (slotBusy) return;
    const reqHost = hostId;
    setSlotBusy(true);
    try {
      const next = await op();
      if (next && activeHostRef.current === reqHost) setSlotsView(next);
    } catch (err) {
      orbitActions.showToast(String(err));
    } finally {
      setSlotBusy(false);
    }
  }, [hostId, setSlotsView, slotBusy]);

  const forecastByKey = useMemo(() => {
    const map = new Map<string, QuotaDepletionForecast>();
    for (const f of insights?.forecasts ?? []) {
      const slot = f.account_slot_id ?? "";
      map.set(`${f.provider}::${slot}::${f.window_label}`, f);
      if (slot && !map.has(`${f.provider}::::${f.window_label}`)) map.set(`${f.provider}::::${f.window_label}`, f);
    }
    return map;
  }, [insights]);

  const activeDaysCount = useMemo(() => {
    const active = (insights?.daily ?? []).filter((d) => d.turns > 0 || d.cost_usd > 0).length;
    return Math.max(1, active || rangeDays);
  }, [insights?.daily, rangeDays]);

  const breakdownRows = useMemo<BreakdownRow[]>(() => {
    if (breakdownView === "project") {
      return (insights?.by_project ?? []).map((row) => ({
        id: row.workspace_cwd, label: basenameOfPath(row.workspace_cwd, "~"), path: row.workspace_cwd,
        cost: row.cost_usd, tokens: row.total_tokens, turns: row.turns,
      }));
    }
    const models = insights?.by_model ?? [];
    if (breakdownView === "model") return models.map((m) => usageRow(m, prettifyModelSlug(m.model, m.provider)));
    const providers = new Map<string, BreakdownRow>();
    for (const model of models) {
      const row = usageRow(model, formatProviderLabel(model.provider));
      const prior = providers.get(model.provider);
      if (prior) { prior.cost += row.cost; prior.tokens += row.tokens; prior.turns += row.turns; }
      else providers.set(model.provider, row);
    }
    return [...providers.values()];
  }, [breakdownView, insights?.by_model, insights?.by_project]);

  const { sortedRows, totalCost, totalMetric, peakMetric } = useMemo(() => {
    const costSum = breakdownRows.reduce((sum, r) => sum + r.cost, 0);
    const metricOf = (r: BreakdownRow) => (costSum > 0 ? r.cost : r.tokens);
    const sorted = [...breakdownRows].sort((a, b) => metricOf(b) - metricOf(a));
    return {
      sortedRows: sorted,
      totalCost: costSum,
      totalMetric: costSum || breakdownRows.reduce((sum, r) => sum + r.tokens, 0),
      peakMetric: sorted.length > 0 ? metricOf(sorted[0]) : 0,
    };
  }, [breakdownRows]);

  const visibleRows = useMemo(
    () => (breakdownExpanded ? sortedRows : sortedRows.slice(0, DEFAULT_VISIBLE_ROWS)),
    [breakdownExpanded, sortedRows],
  );
  const formattedBreakdownValues = useMemo(
    () =>
      visibleRows.map((row) =>
        totalCost > 0 ? formatUsd(row.cost) : formatCompactTokens(row.tokens),
      ),
    [visibleRows, totalCost],
  );
  const breakdownValueMinWidthCh = useMemo(
    () => Math.max(7, ...formattedBreakdownValues.map((value) => value.length)),
    [formattedBreakdownValues],
  );
  const rangeOptions: readonly SegmentedOption<RangeDaysKey>[] = [
    { value: "7", label: t("usage.days", { days: 7 }) },
    { value: "30", label: t("usage.days", { days: 30 }) },
  ];
  const breakdownOptions: readonly SegmentedOption<BreakdownView>[] = [
    { value: "provider", label: t("usage.byProvider") },
    { value: "model", label: t("usage.byModel") },
    { value: "project", label: t("usage.byProject") },
  ];
  const { nativeSlots, hermesSlots } = useMemo(() => {
    const all =
      storeAccountSlots.length > 0 ? storeAccountSlots : (slotsView?.slots ?? []);
    return {
      nativeSlots: all.filter((s) => !isHermesAccountSlot(s)),
      hermesSlots: all.filter((s) => isHermesAccountSlot(s)),
    };
  }, [slotsView?.slots, storeAccountSlots]);
  const effectiveCapabilities = useMemo(() => {
    const storeHasAcp = storeAccountCapabilities.some(
      (c) => c.provider === "acp" && (c.login_methods?.length ?? 0) > 0,
    );
    if (storeHasAcp) return storeAccountCapabilities;
    if (slotsView?.capabilities && slotsView.capabilities.length > 0) return slotsView.capabilities;
    return storeAccountCapabilities;
  }, [slotsView?.capabilities, storeAccountCapabilities]);
  const hermesLoginMethods = useMemo(
    () => resolveHermesLoginMethods(effectiveCapabilities),
    [effectiveCapabilities],
  );
  const showHermesAccounts = Boolean(hermesAgent?.installed || hermesSlots.length > 0);
  const allowHermesLogin = isStandardHermesSpec(hermesAgent?.spec);

  const atAccountCap = Boolean(
    (slotsView || storeAccountSlots.length > 0) &&
      countExtraManagedSlots(nativeSlots, newProvider) >= 3,
  );
  const selectedProviderCapability = useMemo(
    () => effectiveCapabilities.find((c) => c.provider === newProvider) ?? null,
    [newProvider, effectiveCapabilities],
  );
  const signedInCountForNewProvider = countSignedInAccounts(nativeSlots, newProvider);
  const oneClickDisabled =
    slotBusy ||
    atAccountCap ||
    (signedInCountForNewProvider >= 1 &&
      selectedProviderCapability !== null &&
      !selectedProviderCapability.supported);

  const insightsEmptyOrLoading = insightsError ? (
    <div className="text-ink-muted flex flex-col items-center gap-2 px-4 py-6 text-center text-[13px]">
      <span>{insightsError}</span>
      <Button type="button" variant="outline" size="xs" onClick={() => void reloadInsights()}>
        {t("common.retry")}
      </Button>
    </div>
  ) : loadingInsights && !insights ? (
    <div className="text-ink-muted flex items-center justify-center gap-2 px-4 py-6 text-[13px]">
      <OrbitSpinner size={14} /><span>{t("common.loading")}</span>
    </div>
  ) : null;

  const { active: activeQuotas, errors: errorQuotas } = useMemo(
    () => partitionAndSortQuotas(quotas),
    [quotas],
  );
  const hasQuotaContent = activeQuotas.length > 0 || errorQuotas.length > 0;
  const showQuotasSection = hasQuotaContent || (probingQuotas && quotas.length === 0);

  return (
    <div className="@container flex min-w-0 flex-col gap-6">
      <SettingPageHeader
        title={t("settings.navUsage")}
        description={t("palette.settingsUsageSub")}
        action={
          <Segmented<RangeDaysKey> size="sm" ariaLabel={t("usage.dailyUsage")} value={String(rangeDays) as RangeDaysKey} options={rangeOptions} onValueChange={(next) => setRangeDays(next === "30" ? 30 : 7)} />
        }
      />

      {showQuotasSection && (
        <SettingGroup settingId="usage.quotas" title={t("usage.quotas")}>
          {!hasQuotaContent ? (
            <SettingCard className="divide-y-0">
              <div className="text-ink-muted flex items-center justify-center gap-2 px-4 py-6 text-[13px]">
                <OrbitSpinner size={14} />
                <span>{t("usage.probing")}</span>
              </div>
            </SettingCard>
          ) : (
            <SettingCard>
              {activeQuotas.map((q) => {
                const windowGroups = groupQuotaWindows(q.provider, q.windows);
                return (
                  <div
                    key={`${q.provider}::${q.account_slot_id ?? "default"}`}
                    className="flex flex-col gap-4 p-4"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <div className="flex min-w-0 items-center gap-2">
                        <ProviderIcon provider={q.provider} className="size-[15px] shrink-0" />
                        <span className="text-ink-primary shrink-0 text-[13px] font-semibold">
                          {formatProviderLabel(q.provider)}
                        </span>
                        {q.account_slot_id && (
                          <Badge variant="outline" className="font-mono text-[10px]">
                            {q.account_slot_id}
                          </Badge>
                        )}
                        {q.account_label && (
                          <span
                            title={q.account_label}
                            className="text-ink-faint min-w-0 truncate text-[11px] leading-[1.35]"
                          >
                            {q.account_label}
                          </span>
                        )}
                      </div>
                      {q.credits_remaining !== null && (
                        <span className="text-ink-secondary shrink-0 font-mono text-[11px] font-medium leading-[1.35] tabular-nums">
                          {t("usage.credits", { count: q.credits_remaining.toFixed(2) })}
                        </span>
                      )}
                    </div>
                    {windowGroups.length > 0 && (
                      <div
                        data-slot={windowGroups.length >= 2 ? "quota-group-grid" : undefined}
                        className={cn(
                          windowGroups.length >= 2
                            ? "grid grid-cols-1 gap-y-4 @lg:grid-cols-2 @lg:gap-x-0 @lg:gap-y-5"
                            : "flex flex-col gap-4",
                        )}
                      >
                        {windowGroups.map((groupItem, groupIdx) => {
                          const singleGroupGrid =
                            windowGroups.length === 1 && groupItem.windows.length >= 2;
                          return (
                            <div
                              key={groupItem.group ?? "__default__"}
                              className={cn(
                                "flex min-w-0 flex-col gap-2",
                                windowGroups.length >= 2
                                  ? cn(
                                      groupIdx > 0 && "border-border-subtle/70 border-t pt-4",
                                      groupIdx < 2 && "@lg:border-t-0 @lg:pt-0",
                                      groupIdx % 2 === 0
                                        ? "@lg:pr-6"
                                        : "@lg:border-border-subtle/70 @lg:border-l @lg:pl-6",
                                    )
                                  : groupIdx > 0 && "border-border-subtle/70 border-t pt-4",
                              )}
                            >
                              {groupItem.group && (
                                <div
                                  data-slot="quota-group-heading"
                                  className="text-ink-muted text-[11px] font-medium leading-[1.35]"
                                >
                                  {groupItem.group}
                                </div>
                              )}
                              <div
                                className={cn(
                                  singleGroupGrid
                                    ? "grid grid-cols-1 gap-3 @lg:grid-cols-2 @lg:gap-x-12 @lg:gap-y-4"
                                    : "flex flex-col gap-3",
                                )}
                              >
                                {groupItem.windows.map((parsed, windowIdx) => {
                                  const w = parsed.window;
                                  const displayLabel = formatQuotaWindowLabel(parsed, t);
                                  const isUnknown =
                                    Boolean(w.unknown) || !Number.isFinite(w.used_percent);
                                  const resetLabel = formatResetTime(w.resets_at);
                                  const forecast =
                                    forecastByKey.get(
                                      `${q.provider}::${q.account_slot_id ?? ""}::${parsed.rawLabel}`,
                                    ) ??
                                    forecastByKey.get(`${q.provider}::::${parsed.rawLabel}`) ??
                                    null;
                                  const depletionLabel =
                                    !isUnknown &&
                                    forecast?.estimated_depletion_secs != null &&
                                    forecast.burn_rate_pct_per_hour > 0.01
                                      ? t("usage.pace", {
                                          duration: formatDurationShort(
                                            forecast.estimated_depletion_secs,
                                          ),
                                        })
                                      : null;
                                  const remainingPct = isUnknown
                                    ? null
                                    : Math.max(0, Math.min(100, 100 - w.used_percent));
                                  const isDanger = remainingPct !== null && remainingPct <= 10;
                                  const isWarning =
                                    remainingPct !== null && !isDanger && remainingPct <= 25;
                                  const progressAriaLabel = groupItem.group
                                    ? `${formatProviderLabel(q.provider)} ${groupItem.group} ${displayLabel}`
                                    : `${formatProviderLabel(q.provider)} ${displayLabel}`;
                                  return (
                                    <div
                                      key={`${parsed.rawLabel}::${windowIdx}`}
                                      data-slot="quota-window-row"
                                      className="flex min-w-0 flex-col gap-1"
                                    >
                                      <div className="flex items-baseline justify-between gap-3">
                                        <span
                                          data-slot="quota-window-label"
                                          className="text-ink-primary min-w-0 flex-1 break-words text-[13px] leading-[1.45]"
                                        >
                                          {displayLabel}
                                        </span>
                                        <span
                                          data-slot="quota-window-value"
                                          className={cn(
                                            "shrink-0 text-right font-mono text-[13px] font-medium leading-[1.45] tabular-nums",
                                            isUnknown
                                              ? "text-ink-muted"
                                              : isDanger
                                                ? "text-signal-danger"
                                                : isWarning
                                                  ? "text-signal-warning"
                                                  : "text-ink-primary",
                                          )}
                                        >
                                          {remainingPct === null
                                            ? "—"
                                            : t("accounts.remainingPct", {
                                                pct: Math.round(remainingPct),
                                              })}
                                        </span>
                                      </div>
                                      <Progress
                                        value={remainingPct ?? 0}
                                        max={100}
                                        aria-label={progressAriaLabel}
                                        className="h-[4px]"
                                        indicatorClassName={
                                          isDanger
                                            ? "bg-signal-danger"
                                            : isWarning
                                              ? "bg-signal-warning"
                                              : "bg-ink-secondary"
                                        }
                                      />
                                      {(resetLabel || depletionLabel) && (
                                        <div className="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-[11px] leading-[1.35] tabular-nums">
                                          {resetLabel && (
                                            <span className="text-ink-muted">{resetLabel}</span>
                                          )}
                                          {resetLabel && depletionLabel && (
                                            <span aria-hidden className="text-ink-faint">
                                              ·
                                            </span>
                                          )}
                                          {depletionLabel && (
                                            <span
                                              className={cn(
                                                "inline-flex items-center gap-1",
                                                forecast?.likely_to_exhaust_before_reset
                                                  ? "text-signal-warning font-medium"
                                                  : "text-ink-muted",
                                              )}
                                            >
                                              {forecast?.likely_to_exhaust_before_reset && (
                                                <span className="bg-signal-warning size-[6px] shrink-0 rounded-full" />
                                              )}
                                              <span>{depletionLabel}</span>
                                            </span>
                                          )}
                                        </div>
                                      )}
                                    </div>
                                  );
                                })}
                              </div>
                            </div>
                          );
                        })}
                      </div>
                    )}
                  </div>
                );
              })}
              {errorQuotas.map((q) => (
                <div
                  key={`err::${q.provider}::${q.account_slot_id ?? "default"}`}
                  className="flex items-center justify-between gap-3 px-4 py-3"
                >
                  <div className="flex min-w-0 flex-1 items-center gap-2.5">
                    <ProviderIcon provider={q.provider} className="size-[15px] shrink-0" />
                    <div className="min-w-0 flex-1">
                      <div className="flex min-w-0 items-center gap-2">
                        <span className="text-ink-primary shrink-0 text-[13px] font-medium">
                          {formatProviderLabel(q.provider)}
                        </span>
                        {q.account_slot_id && (
                          <Badge variant="outline" className="font-mono text-[10px]">
                            {q.account_slot_id}
                          </Badge>
                        )}
                        {q.account_label && (
                          <span
                            title={q.account_label}
                            className="text-ink-faint min-w-0 truncate text-[11px]"
                          >
                            {q.account_label}
                          </span>
                        )}
                      </div>
                      <p
                        title={q.error ?? undefined}
                        className="text-signal-warning mt-0.5 break-words text-[11px] leading-[1.35]"
                      >
                        {formatQuotaErrorSummary(q, t)}
                      </p>
                    </div>
                  </div>
                  <Button
                    type="button"
                    size="xs"
                    variant="outline"
                    onClick={forceRevalidateQuotas}
                  >
                    {t("common.retry")}
                  </Button>
                </div>
              ))}
            </SettingCard>
          )}
        </SettingGroup>
      )}

      {slotsView && (
        <SettingGroup settingId="usage.accounts" title={t("usage.accountsTitle")}>
          <SettingCard>
            <SettingToggleRow
              title={t("usage.autoFailoverTitle")}
              description={t("usage.autoFailoverDesc")}
              checked={slotsView.policy.mode === "auto_after_opt_in" && slotsView.policy.opt_in_confirmed}
              disabled={slotBusy}
              onChange={(enabled) => void runSlotMutation(() => orbitIpc.setAccountFailoverPolicy(hostId, {
                ...slotsView.policy, mode: enabled ? "auto_after_opt_in" : "manual", opt_in_confirmed: enabled,
              }))}
            />
            <SettingSelectRow<AccountSelectionStrategy>
              title={t("usage.newSessionStrategyTitle")}
              description={t(
                (slotsView.policy.new_session_strategy ?? "default_slot") === "soonest_reset"
                  ? "usage.strategySoonestResetDesc"
                  : (slotsView.policy.new_session_strategy ?? "default_slot") === "least_used_weekly"
                    ? "usage.strategyLeastUsedWeeklyDesc"
                    : "usage.strategyDefaultSlotDesc",
              )}
              value={slotsView.policy.new_session_strategy ?? "default_slot"}
              disabled={slotBusy}
              options={[
                { value: "soonest_reset", label: t("usage.strategySoonestReset") },
                { value: "least_used_weekly", label: t("usage.strategyLeastUsedWeekly") },
                { value: "default_slot", label: t("usage.strategyDefaultSlot") },
              ]}
              onChange={(strategy) =>
                void runSlotMutation(() =>
                  orbitIpc.setAccountFailoverPolicy(hostId, {
                    ...slotsView.policy,
                    new_session_strategy: strategy,
                  }),
                )
              }
            />

            {(() => {
              const nowMs = Date.now();
              const resetFmts = {
                now: () => t("usage.now"),
                mins: (mins: number) => t("usage.durationMins", { mins }),
                hours: (hours: number) => t("usage.durationHours", { hours }),
                hoursMins: (hours: number, mins: number) =>
                  t("usage.durationHoursMins", { hours, mins }),
                days: (days: number) => t("usage.durationDays", { days }),
                daysHours: (days: number, hours: number) =>
                  t("usage.durationDaysHours", { days, hours }),
              };
              const providerScopedSlots = nativeSlots.filter((s) => s.provider === newProvider);
              const avail = summarizeProviderAvailability(
                providerScopedSlots,
                quotas,
                slotsView.policy.slot_roles,
                null,
                nowMs,
              );
              const predicted =
                avail.totalSignedIn >= 2
                  ? predictAutoSelectedSlot(
                      providerScopedSlots,
                      quotas,
                      slotsView.policy.new_session_strategy ?? "default_slot",
                      slotsView.policy.slot_roles,
                      null,
                      nowMs,
                    )
                  : null;
              const availResetLabel = avail.earliestExhaustedResetAt
                ? formatResetRemaining(avail.earliestExhaustedResetAt, resetFmts, nowMs)
                : null;
              const predictedRem = predicted
                ? getSlotRemainingPercent(predicted, quotas, { preferWeekly: true })
                : null;
              const predictedResetIso = predicted
                ? getSlotPrimaryResetAt(predicted, quotas, null, nowMs)
                : null;
              const predictedResetLabel = predictedResetIso
                ? formatResetRemaining(predictedResetIso, resetFmts, nowMs)
                : null;
              return (
                <>
                  <div className="flex flex-wrap items-center justify-between gap-2 px-4 py-3">
                    <div className="flex flex-wrap items-center gap-2">
                      <SettingSelect<ProviderKind>
                        align="start"
                        value={newProvider}
                        options={ONE_CLICK_LOGIN_PROVIDERS}
                        onChange={setNewProvider}
                      />
                      {avail.totalSignedIn >= 2 ? (
                        <Badge
                          variant={
                            avail.readyCount === 0
                              ? "warning"
                              : avail.readyCount === avail.totalSignedIn
                                ? "success"
                                : "secondary"
                          }
                          className="font-mono text-[11px] tabular-nums"
                        >
                          {t("accounts.readyRatio", {
                            ready: avail.readyCount,
                            total: avail.totalSignedIn,
                          })}
                          {availResetLabel
                            ? ` · ${t("usage.resetsIn", { duration: availResetLabel })}`
                            : ""}
                        </Badge>
                      ) : (
                        <Badge variant="secondary" className="font-mono text-[11px] tabular-nums">
                          {t("accounts.signedInCount", {
                            count: countSignedInAccounts(nativeSlots, newProvider),
                          })}
                        </Badge>
                      )}
                    </div>
                    <Button
                      type="button"
                      size="sm"
                      variant="default"
                      disabled={oneClickDisabled}
                      onClick={() =>
                        setLoginDialog({ open: true, provider: newProvider, slotId: null })
                      }
                    >
                      <Plus data-icon="inline-start" />
                      {t(atAccountCap ? "usage.accountCapReached" : "accounts.addNewOneClick")}
                    </Button>
                  </div>
                  {predicted && (
                    <div className="text-ink-muted border-border-subtle flex flex-wrap items-center gap-1.5 border-t px-4 py-2 text-[11.5px]">
                      <span>{t("usage.nextSessionPredictionPrefix")}</span>
                      <span className="text-ink-primary font-medium">
                        {formatAccountDisplayName(predicted, t("accounts.defaultLabel"))}
                      </span>
                      {predictedRem !== null && (
                        <span className="font-mono tabular-nums">· {predictedRem}%</span>
                      )}
                      {predictedResetLabel && (
                        <span>· {t("usage.resetsIn", { duration: predictedResetLabel })}</span>
                      )}
                    </div>
                  )}
                </>
              );
            })()}

            {nativeSlots.length === 0 ? (
              <div className="text-ink-muted px-4 py-4 text-[13px]">{t("usage.noAccountSlots")}</div>
            ) : (
              nativeSlots.map((slot) => {
                const slotKey = `${slot.provider}::${slot.slot_id}`;
                const isSystemDefault =
                  Boolean(slot.is_system_default) || slot.slot_id === DEFAULT_ACCOUNT_SLOT_ID;
                const displayName = formatAccountDisplayName(slot, t("accounts.defaultLabel"));
                const hasAlias = hasCustomAccountAlias(slot);
                const remaining = getSlotRemainingPercent(slot, quotas, { preferWeekly: true });
                const exhausted = isSlotExhausted(slot, quotas);
                const slotResetIso = getSlotPrimaryResetAt(slot, quotas, null);
                const slotResetDur = slotResetIso
                  ? formatResetRemaining(slotResetIso, {
                      now: () => t("usage.now"),
                      mins: (mins) => t("usage.durationMins", { mins }),
                      hours: (hours) => t("usage.durationHours", { hours }),
                      hoursMins: (hours, mins) => t("usage.durationHoursMins", { hours, mins }),
                      days: (days) => t("usage.durationDays", { days }),
                      daysHours: (days, hours) => t("usage.durationDaysHours", { days, hours }),
                    })
                  : null;
                const slotRole = getSlotSchedulingRole(slot, slotsView.policy.slot_roles);
                const roleKey = accountSlotRoleKey(slot.provider, slot.slot_id);
                const showRoleSelect =
                  countSignedInAccounts(nativeSlots, slot.provider) >= 2 || slotRole !== "auto";
                const needsAuth =
                  slot.auth_state === "unauthenticated" || slot.auth_state === "auth_required";
                const effectiveState = exhausted ? "exhausted" : slot.auth_state;
                const isEditingName = renamingSlotKey === slotKey;
                const submitRename = () => {
                  const trimmed = renameDraft.trim();
                  if (!trimmed) {
                    setRenamingSlotKey(null);
                    return;
                  }
                  void runSlotMutation(async () => {
                    const updated = await orbitIpc.renameAccountSlot(
                      hostId,
                      slot.provider,
                      slot.slot_id,
                      trimmed,
                    );
                    setRenamingSlotKey(null);
                    orbitActions.showToast(t("accounts.renameSlotToast", { label: trimmed }));
                    return updated;
                  });
                };
                return (
                  <div
                    key={slotKey}
                    className="flex flex-wrap items-center justify-between gap-2 px-4 py-2.5"
                  >
                    <div className="flex min-w-0 flex-1 items-center gap-2">
                      <ProviderIcon provider={slot.provider} className="size-4 shrink-0" />
                      {isEditingName ? (
                        <div className="flex min-w-0 flex-1 items-center gap-1.5">
                          <Input
                            value={renameDraft}
                            maxLength={64}
                            autoFocus
                            onChange={(e) => setRenameDraft(e.target.value)}
                            onKeyDown={(e) => {
                              if (e.key === "Enter") {
                                e.preventDefault();
                                submitRename();
                              } else if (e.key === "Escape") {
                                e.preventDefault();
                                setRenamingSlotKey(null);
                              }
                            }}
                            placeholder={t("accounts.renameSlotPlaceholder")}
                            className="h-[26px] max-w-[220px] text-[12px]"
                          />
                          <Button
                            type="button"
                            size="icon-xs"
                            variant="default"
                            disabled={slotBusy || !renameDraft.trim()}
                            aria-label={t("common.save")}
                            onClick={submitRename}
                          >
                            <Check />
                          </Button>
                          <Button
                            type="button"
                            size="icon-xs"
                            variant="ghost"
                            aria-label={t("common.cancel")}
                            onClick={() => setRenamingSlotKey(null)}
                          >
                            <X />
                          </Button>
                        </div>
                      ) : (
                        <div className="min-w-0">
                          <div className="flex min-w-0 items-center gap-2">
                            <span className="text-ink-primary truncate text-[13px] font-medium">
                              {displayName}
                            </span>
                            {isSystemDefault && (
                              <Badge variant="outline" className="shrink-0 text-[10px]">
                                {t("accounts.systemDefaultBadge")}
                              </Badge>
                            )}
                            {slot.is_default && !isSystemDefault && (
                              <Badge variant="outline" className="shrink-0 text-[10px]">
                                {t("usage.defaultSlotBadge")}
                              </Badge>
                            )}
                            <Badge
                              variant={
                                effectiveState === "ready"
                                  ? "success"
                                  : effectiveState === "exhausted" ||
                                      effectiveState === "auth_required"
                                    ? "warning"
                                    : "secondary"
                              }
                            >
                              {remaining !== null && !needsAuth
                                ? `${t("accounts.remainingPct", { pct: remaining })}${slotResetDur ? ` · ${slotResetDur}` : ""}`
                                : `${t(authStateI18nKey(effectiveState))}${exhausted && slotResetDur ? ` · ${slotResetDur}` : ""}`}
                            </Badge>
                          </div>
                          {hasAlias && slot.account_email && (
                            <div className="text-ink-faint truncate text-[11px] leading-tight">
                              {slot.account_email}
                            </div>
                          )}
                        </div>
                      )}
                    </div>
                    <div className="flex shrink-0 items-center gap-1.5">
                      {showRoleSelect && !isEditingName && (
                        <SettingSelect<AccountSlotSchedulingRole>
                          value={slotRole}
                          disabled={slotBusy}
                          options={[
                            { value: "auto", label: t("accounts.roleAuto") },
                            { value: "standby", label: t("accounts.roleStandby") },
                            { value: "paused", label: t("accounts.rolePaused") },
                          ]}
                          onChange={(nextRole) => {
                            const nextRoles = { ...(slotsView.policy.slot_roles ?? {}) };
                            if (nextRole === "auto") {
                              delete nextRoles[roleKey];
                            } else {
                              nextRoles[roleKey] = nextRole;
                            }
                            void runSlotMutation(() =>
                              orbitIpc.setAccountFailoverPolicy(hostId, {
                                ...slotsView.policy,
                                slot_roles: nextRoles,
                              }),
                            );
                          }}
                        />
                      )}
                      {!isEditingName && (
                        <Button
                          type="button"
                          size="icon-xs"
                          variant="ghost"
                          disabled={slotBusy}
                          title={t("accounts.renameSlotAction")}
                          aria-label={t("accounts.renameSlotAction")}
                          onClick={() => {
                            setRenamingSlotKey(slotKey);
                            setRenameDraft(hasAlias ? slot.label.trim() : displayName);
                          }}
                        >
                          <Pencil />
                        </Button>
                      )}
                      {needsAuth && (
                        <Button
                          type="button"
                          size="xs"
                          variant="default"
                          disabled={slotBusy}
                          onClick={() =>
                            setLoginDialog({
                              open: true,
                              provider: slot.provider,
                              slotId: slot.slot_id,
                            })
                          }
                        >
                          <LogIn data-icon="inline-start" />
                          {t("accounts.signInAction")}
                        </Button>
                      )}
                      {!slot.is_default && !needsAuth && (
                        <Button
                          type="button"
                          size="xs"
                          variant="outline"
                          disabled={slotBusy}
                          title={t("usage.setDefaultTooltip")}
                          onClick={() =>
                            void runSlotMutation(() =>
                              orbitIpc.setDefaultAccountSlot(
                                hostId,
                                slot.provider,
                                slot.slot_id,
                                "blocked_and_idle",
                              ),
                            )
                          }
                        >
                          {t("usage.setDefaultSlot")}
                        </Button>
                      )}
                      {!isSystemDefault && (
                        <Button
                          type="button"
                          size="icon-xs"
                          variant="ghost"
                          disabled={slotBusy}
                          aria-label={t("common.delete")}
                          onClick={() => setPendingDeleteSlot(slot)}
                        >
                          <Trash2 />
                        </Button>
                      )}
                    </div>
                  </div>
                );
              })
            )}

            <Collapsible open={advancedOpen} onOpenChange={setAdvancedOpen}>
              <CollapsibleTrigger
                render={
                  <button
                    type="button"
                    className="text-ink-muted hover:text-ink-primary flex w-full cursor-pointer items-center justify-between px-4 py-2.5 text-[12px] transition-colors"
                  />
                }
              >
                <span>{t("accounts.advancedTitle")}</span>
                <ChevronDown
                  className={cn(
                    "size-3.5 transition-transform duration-150",
                    advancedOpen && "rotate-180",
                  )}
                />
              </CollapsibleTrigger>
              <CollapsibleContent className="flex flex-col gap-2 px-4 pb-3">
                <div className="flex flex-wrap items-center gap-2">
                  <SettingSelect<AccountIsolationKind>
                    align="start"
                    value={newIsolation}
                    options={[
                      { value: "gcp_adc", label: "Antigravity · GCP ADC" },
                      { value: "api_key", label: "Antigravity · GEMINI_API_KEY" },
                    ]}
                    onChange={setNewIsolation}
                  />
                  <Input
                    value={newLabel}
                    onChange={(e) => setNewLabel(e.target.value)}
                    placeholder={t("usage.accountLabelPlaceholder")}
                    className="min-w-[160px] flex-1"
                  />
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    disabled={
                      slotBusy ||
                      countExtraManagedSlots(slotsView.slots, "antigravity") >= 3 ||
                      !newLabel.trim()
                    }
                    onClick={() => {
                      const trimmed = newLabel.trim();
                      if (!trimmed) return;
                      void runSlotMutation(async () => {
                        const created = await orbitIpc.createAccountSlot(
                          hostId,
                          "antigravity",
                          trimmed,
                          newIsolation,
                        );
                        if (created) {
                          setLoginPrompt({
                            command: created.login_command,
                            hint: created.login_hint,
                          });
                          setNewLabel("");
                        }
                        await reloadSlots();
                      });
                    }}
                  >
                    <Plus data-icon="inline-start" />
                    {t("usage.addAccount")}
                  </Button>
                </div>
                {loginPrompt && (
                  <div className="bg-surface-recessed border-border-subtle rounded-lg border px-3 py-2 text-[12px]">
                    <div className="text-ink-secondary">{loginPrompt.hint}</div>
                    {loginPrompt.command && (
                      <code className="text-ink-primary mt-1 block font-mono text-[11px] select-all">
                        {loginPrompt.command}
                      </code>
                    )}
                  </div>
                )}
              </CollapsibleContent>
            </Collapsible>

            {slotsView.capabilities.filter((cap) => !cap.supported).map((cap) => (
              <div
                key={`${cap.provider}-${cap.isolation_kind}`}
                className="bg-surface-recessed/50 flex items-start gap-2.5 px-4 py-3 text-[12px]"
              >
                <ShieldAlert className="text-ink-muted mt-0.5 size-4 shrink-0" />
                <div className="min-w-0 flex-1">
                  <div className="text-ink-primary font-medium">
                    {formatProviderLabel(cap.provider)} · {t("usage.capabilityBoundaryBadge")}
                  </div>
                  {cap.reason && <p className="text-ink-secondary mt-0.5">{cap.reason}</p>}
                  {cap.alternatives.length > 0 && (
                    <ul className="text-ink-muted mt-1 list-disc space-y-0.5 pl-4 text-[11px]">
                      {cap.alternatives.map((alt) => (
                        <li key={alt}>{alt}</li>
                      ))}
                    </ul>
                  )}
                </div>
              </div>
            ))}
          </SettingCard>

          <AccountLoginDialog
            open={loginDialog.open}
            onOpenChange={(next) => setLoginDialog((prev) => ({ ...prev, open: next }))}
            hostId={hostId}
            provider={loginDialog.provider}
            slotId={loginDialog.slotId}
            onCompleted={() => {
              void reloadSlots();
              forceRevalidateQuotas();
            }}
          />

          <ConfirmDialog
            open={Boolean(pendingDeleteSlot)}
            onOpenChange={(next) => {
              if (!next) setPendingDeleteSlot(null);
            }}
            tone="danger"
            title={
              pendingDeleteSlot
                ? t("accounts.deleteConfirmTitle", {
                    label: formatAccountDisplayName(pendingDeleteSlot, t("accounts.defaultLabel")),
                  })
                : ""
            }
            description={t("accounts.deleteConfirmDesc")}
            detail={(() => {
              if (!pendingDeleteSlot) return undefined;
              const affected = hostAgents.filter(
                (a) =>
                  !a.archived_at_rfc3339 &&
                  a.provider === pendingDeleteSlot.provider &&
                  (a.labels?.["orbit.account_slot_id"] === pendingDeleteSlot.slot_id ||
                    (pendingDeleteSlot.is_default && !a.labels?.["orbit.account_slot_id"])),
              ).length;
              return affected > 0
                ? t("accounts.deleteConfirmAffectedSessions", { count: affected })
                : undefined;
            })()}
            confirmLabel={t("common.delete")}
            onConfirm={async () => {
              if (!pendingDeleteSlot) return;
              const target = pendingDeleteSlot;
              const reqHost = hostId;
              setSlotBusy(true);
              try {
                const next = await orbitIpc.deleteAccountSlot(
                  reqHost,
                  target.provider,
                  target.slot_id,
                );
                if (next && activeHostRef.current === reqHost) {
                  setSlotsView(next);
                }
                const draftKey = `${reqHost}::${target.provider}`;
                if (getOrbitState().draftAccountSlots[draftKey] === target.slot_id) {
                  orbitActions.setDraftAccountSlot(reqHost, target.provider, null);
                }
              } finally {
                setSlotBusy(false);
              }
            }}
          />
        </SettingGroup>
      )}

      {showHermesAccounts && (
        <>
          <HermesCredentialsSection
            slots={hermesSlots}
            loginMethods={hermesLoginMethods}
            allowLogin={allowHermesLogin}
            busy={slotBusy}
            onSelectLoginMethod={(method) => setHermesLogin(method)}
            onSetActive={(slotId) =>
              void runSlotMutation(() => orbitIpc.setDefaultAccountSlot(hostId, "acp", slotId))
            }
            onRemove={(slotId) =>
              void runSlotMutation(() => orbitIpc.deleteAccountSlot(hostId, "acp", slotId))
            }
          />
          {hermesLogin && (
            <AccountLoginDialog
              open
              hostId={hostId}
              provider="acp"
              slotId={`hermes:${hermesLogin.id}`}
              isolationKind={hermesLogin.key ? "api_key" : "env_dir"}
              hermesProvider={hermesLogin.name}
              onOpenChange={(open) => {
                if (!open) setHermesLogin(null);
              }}
              onCompleted={() => {
                setHermesLogin(null);
                void reloadSlots();
              }}
            />
          )}
        </>
      )}

      <SettingGroup title={t("usage.spend")}>
        <SettingCard>
          <div className="flex flex-wrap items-center justify-between gap-2 px-4 py-3">
            <Segmented<BreakdownView>
              size="sm"
              ariaLabel={t("usage.spend")}
              value={breakdownView}
              options={breakdownOptions}
              onValueChange={(next) => { setBreakdownView(next); setBreakdownExpanded(false); }}
            />
            <span className="text-ink-faint text-[11px]">{t(totalCost > 0 ? "usage.share" : "usage.tokenShare")}</span>
          </div>
          {insightsEmptyOrLoading ?? (sortedRows.length === 0 ? (
            <p className="text-ink-muted px-4 py-6 text-center text-[13px]">{t("usage.noActivity")}</p>
          ) : (
            visibleRows.map((row, idx) => {
              const rowMetric = totalCost > 0 ? row.cost : row.tokens;
              const barPct = peakMetric > 0 ? (rowMetric / peakMetric) * 100 : 0;
              return (
                <div key={row.id} title={row.path} className="flex items-start gap-3 px-4 py-3">
                  <span className="flex h-[20px] shrink-0 items-center">
                    {row.provider ? <ProviderIcon provider={toProviderKind(row.provider)} className="size-[14px]" /> : <Folder className="text-ink-muted size-[14px]" />}
                  </span>
                  <div className="min-w-0 flex-1">
                    <div className="flex min-w-0 items-center gap-3">
                      <span className="text-ink-primary min-w-0 flex-1 truncate text-[13px] font-medium">{row.label}</span>
                      <div className="bg-surface-recessed h-[4px] w-[72px] shrink-0 overflow-hidden rounded-full @md:w-[104px]">
                        <div className="bg-ink-secondary h-full rounded-full" style={{ width: `${barPct}%` }} />
                      </div>
                      <span
                        data-slot="usage-breakdown-value"
                        style={{ minWidth: `${breakdownValueMinWidthCh}ch` }}
                        className="text-ink-primary shrink-0 whitespace-nowrap text-right font-mono text-[13px] font-medium tabular-nums"
                      >
                        {formattedBreakdownValues[idx]}
                      </span>
                    </div>
                    <div className="text-ink-faint mt-1 flex items-center justify-between gap-2 font-mono text-[11px] tabular-nums">
                      <span className="truncate">{t("usage.turnsAndTokens", { turns: formatTurns(row.turns), tokens: formatCompactTokens(row.tokens) })}</span>
                      <span className="shrink-0">{formatPercent(totalMetric > 0 ? rowMetric / totalMetric : 0)}</span>
                    </div>
                  </div>
                </div>
              );
            })
          ))}
          {sortedRows.length > DEFAULT_VISIBLE_ROWS && (
            <Button variant="ghost" className="w-full rounded-none text-[13px]" aria-expanded={breakdownExpanded} onClick={() => setBreakdownExpanded((v) => !v)}>
              {breakdownExpanded ? t("usage.showLess") : t("usage.showMore", { count: sortedRows.length - DEFAULT_VISIBLE_ROWS })}
            </Button>
          )}
        </SettingCard>
      </SettingGroup>

      <SettingGroup settingId="usage.dailyUsage" title={t("usage.dailyUsage")}>
        <SettingCard className="divide-y-0">
          {insightsEmptyOrLoading ?? (
            <div className="flex flex-col gap-3 p-4 @lg:flex-row @lg:items-center @lg:gap-6">
              <div className="flex shrink-0 flex-col gap-1">
                <span className="text-ink-muted text-[11px] font-medium">{t("usage.spendPeriod", { days: rangeDays })}</span>
                <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1 font-mono tabular-nums">
                  <span className="text-ink-primary text-[17px] leading-none font-semibold tracking-[-0.02em]">
                    {insights ? formatUsd(insights.total_cost_usd) : "—"}
                  </span>
                  {insights && (
                    <span className="text-ink-secondary text-[11px]">
                      {t("usage.perActiveDay", { value: formatUsd(insights.total_cost_usd / activeDaysCount) })}
                    </span>
                  )}
                </div>
              </div>
              <div className="min-w-0 flex-1"><SpendSparkline daily={insights?.daily ?? []} /></div>
            </div>
          )}
        </SettingCard>
      </SettingGroup>

      {!showQuotasSection && (
        <p data-setting-id="usage.quotas" className="text-ink-faint px-1 text-[11px] leading-[1.35]">
          {t("usage.noQuotas")}
        </p>
      )}
    </div>
  );
}
