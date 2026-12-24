import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { ArrowUpCircle, CloudDownload, Download, KeyRound, Plus, RotateCcw, RotateCw, Trash2, X } from "lucide-react";
import { AccountLoginDialog } from "@/components/accounts/account-login-dialog";
import { HostPersonalRouterSection } from "./host-personal-router-section";
import {
  buildTaskRoutingPresetPolicy,
  buildTaskRoutingResetPolicy,
  buildTaskRoutingRoleModelOverridePolicy,
  buildTaskRoutingTierOverridePolicy,
  countCustomRoleOverrides,
  hasCustomRoutingOverrides,
  resolveRoleExplicitOverride,
} from "./task-routing-model";
import {
  SettingCard,
  SettingDisclosureCard,
  SettingDrawer,
  SettingDrawerFooter,
  SettingErrorBanner,
  SettingGroup,
  SettingPageHeader,
  SettingResourceRow,
  SettingRow,
  SettingSelect,
  SettingSelectField,
  SettingSelectRow,
  SettingTextField,
  SettingTextareaField,
  SettingToggleRow,
  useHostScopedResource,
} from "./settings-primitives";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Input } from "@/components/ui/input";
import { ModelEffortPillPicker } from "@/components/ui/model-effort-pill-picker";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { ProviderIcon } from "@/components/ui/provider-icons";
import { shouldRunWithTtl, useAutoRevalidate } from "@/lib/auto-revalidate";
import { prettifyModelSlug } from "@/lib/model-metadata";
import { useI18n } from "@/lib/i18n";
import {
  PROVIDER_LIST,
  formatProviderLabel,
  orbitIpc,
  type AgentProfile,
  type CliHarnessInstallJob,
  type CliHarnessStatus,
  type CliHarnessUpdateItemResult,
  type EffectiveTaskRouteView,
  type ModelRouteOverride,
  type OrchestrationConfig,
  type ProviderKind,
  type ProviderModelCatalog,
  type ProviderReadinessInfo,
  type TaskRoutingPolicy,
  type TaskRoutingPolicySnapshotView,
  type TaskRoutingPreset,
} from "@/lib/orbit-ipc";
import { cn, splitCommaList } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const EMPTY_PROVIDERS: readonly ProviderKind[] = [];
const EMPTY_PROFILES: readonly AgentProfile[] = [];
const EMPTY_INSTALL_JOBS: readonly CliHarnessInstallJob[] = [];
const EMPTY_READINESS: readonly ProviderReadinessInfo[] = [];
const MODEL_PROBE_TTL_MS = 5 * 60_000;
const lastModelProbeByHost = new Map<string, number>();
const EMPTY_CATALOGS: readonly ProviderModelCatalog[] = [];
const PROVIDER_OPTIONS = PROVIDER_LIST.map((p) => ({ value: p.id, label: p.label }));

function routeToModelOverride(
  route: EffectiveTaskRouteView | undefined | null,
): ModelRouteOverride | null {
  if (!route?.resolved_provider) return null;
  return {
    provider: route.resolved_provider,
    model: route.resolved_model,
    effort: route.effort,
  };
}

function ProfileEditor({
  hostId, profile, initialProvider, close,
}: {
  hostId: string;
  profile: AgentProfile | null;
  initialProvider: ProviderKind;
  close: () => void;
}) {
  const { t } = useI18n();
  const draftMode = useOrbitSelector((s) => s.draftMode);
  const initialMode =
    draftMode === "default" || draftMode === "auto" || draftMode === "accept_edits" || draftMode === "full_access"
      ? draftMode
      : "accept_edits";
  const [draft, setDraft] = useState<AgentProfile>(() => profile ?? {
    profile_id: "",
    name: "",
    provider: initialProvider,
    model: null,
    effort: null,
    fast_mode: false,
    mode: initialMode,
    when_to_use: "",
    system_prompt_append: null,
    mcp_policy: { enabled: true, disabled_tools: [] },
    created_at: "",
    updated_at: "",
  });
  const [open, setOpen] = useState(true);
  const [tools, setTools] = useState(draft.mcp_policy.disabled_tools.join(", "));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");
  const patch = (change: Partial<AgentProfile>) => setDraft((prev) => ({ ...prev, ...change }));

  const providerOptions = PROVIDER_OPTIONS.some((o) => o.value === draft.provider)
    ? PROVIDER_OPTIONS
    : [...PROVIDER_OPTIONS, { value: draft.provider, label: draft.acp_agent_id || draft.provider }];
  const modeOptions = [
    { value: "default", label: t("composer.modeAlwaysAsk") },
    { value: "auto", label: t("composer.modeAuto") },
    { value: "accept_edits", label: t("composer.modeAcceptEdits") },
    { value: "plan", label: t("settings.agentPlan") },
    { value: "full_access", label: t("composer.modeFullAccess") },
  ] as const;

  async function save() {
    if (saving || !draft.name.trim()) return;
    setSaving(true);
    setError("");
    try {
      const now = new Date().toISOString();
      await orbitIpc.upsertProfile(hostId, {
        ...draft,
        name: draft.name.trim(),
        model: draft.model?.trim() || null,
        created_at: draft.created_at || now,
        updated_at: now,
        mcp_policy: { ...draft.mcp_policy, disabled_tools: splitCommaList(tools) },
      });
      setOpen(false);
    } catch (reason) {
      setError(String(reason));
    } finally {
      setSaving(false);
    }
  }

  return (
    <SettingDrawer
      open={open}
      onOpenChange={(next) => { if (!saving) setOpen(next); }}
      onOpenChangeComplete={(visible) => { if (!visible) close(); }}
      title={t(profile ? "settings.agentEditProfile" : "settings.agentNewProfile")}
    >
      <form className="grid gap-4" onSubmit={(e) => { e.preventDefault(); void save(); }}>
        <SettingTextField id="profile-name" label={t("settings.agentName")} autoFocus required value={draft.name} onChange={(name) => patch({ name })} />
        <SettingSelectField
          label={t("im.defaultProvider")}
          align="start"
          value={draft.provider}
          options={providerOptions}
          onChange={(provider) => patch({ provider, acp_agent_id: provider === "acp" ? draft.acp_agent_id : null })}
        />
        <SettingTextField id="profile-model" label={t("settings.agentModel")} value={draft.model ?? ""} onChange={(model) => patch({ model })} />
        <SettingSelectField
          label={t("composer.accessPermissions")}
          align="start"
          value={typeof draft.mode === "string" ? draft.mode : null}
          placeholder={t("settings.agentCustomMode")}
          options={modeOptions}
          onChange={(mode) => patch({ mode })}
        />
        <SettingTextField id="profile-role" label={t("settings.agentWhen")} value={draft.when_to_use} onChange={(when_to_use) => patch({ when_to_use })} />
        <SettingTextareaField id="profile-prompt" label={t("settings.agentPrompt")} value={draft.system_prompt_append ?? ""} onChange={(v) => patch({ system_prompt_append: v || null })} />
        <SettingTextField id="profile-tools" label={t("settings.agentDisabledTools")} value={tools} onChange={setTools} />
        <SettingCard>
          <SettingToggleRow title={t("settings.agentMcpInjector")} checked={draft.mcp_policy.enabled} onChange={(enabled) => patch({ mcp_policy: { ...draft.mcp_policy, enabled } })} />
          <SettingToggleRow title={t("settings.agentFast")} checked={Boolean(draft.fast_mode)} onChange={(fast_mode) => patch({ fast_mode })} />
        </SettingCard>
        <SettingErrorBanner message={error} />
        <SettingDrawerFooter saving={saving} canSubmit={Boolean(draft.name.trim())} submitLabel={t("common.save")} onCancel={() => setOpen(false)} />
      </form>
    </SettingDrawer>
  );
}

export function HostAgentsSection({ hostId }: { hostId: string | null }) {
  const { t } = useI18n();
  return (
    <div className="flex flex-col gap-6">
      <SettingPageHeader
        title={t("settings.navAgents")}
        description={t(hostId ? "settings.agentPageDesc" : "settings.hostNeeded")}
      />
      {hostId ? (
        <HostAgentControls key={hostId} hostId={hostId} />
      ) : (
        <>
          <Button className="self-start" size="sm" variant="outline" onClick={() => orbitActions.openSettings("add_host")}>
            {t("settings.connectHost")}
          </Button>
          <HostPersonalRouterSection />
        </>
      )}
    </div>
  );
}

const HostAgentControls = memo(function HostAgentControls({ hostId }: { hostId: string }) {
  const { t } = useI18n();
  const available = useOrbitSelector((s) =>
    s.hostDetails[hostId]?.host.available_providers ??
    s.fleet.hosts.find((card) => card.host_id === hostId)?.available_providers ??
    EMPTY_PROVIDERS,
  );
  const config = useOrbitSelector((s) => s.hostDetails[hostId]?.orchestration_config);
  const awake = useOrbitSelector((s) => s.hostDetails[hostId]?.keep_awake_status);
  const profiles = useOrbitSelector((s) => s.hostDetails[hostId]?.profiles ?? EMPTY_PROFILES);
  const providerCatalogs = useOrbitSelector((s) => s.hostDetails[hostId]?.provider_catalogs);
  const cliInstallJobs = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.cli_install_jobs ?? EMPTY_INSTALL_JOBS,
  );
  const providerReadiness = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.provider_readiness ?? EMPTY_READINESS,
  );
  const hostSupportsInstall = useOrbitSelector((s) => {
    const card = s.hostDetails[hostId]?.host ?? s.fleet.hosts.find((c) => c.host_id === hostId);
    return card?.supports_cli_install !== false;
  });
  const hermesModels = useOrbitSelector((s) =>
    s.hostDetails[hostId]?.acp_agents?.find((item) => item.spec.id === "hermes")?.available_models?.length ?? 0,
  );
  const [showAll, setShowAll] = useState(false);
  const [pendingConfig, setPendingConfig] = useState<OrchestrationConfig | null>(null);
  const updateSeqRef = useRef(0);
  const [editor, setEditor] = useState<AgentProfile | "new" | null>(null);
  const [deleting, setDeleting] = useState<AgentProfile | null>(null);
  const [uninstallingHarness, setUninstallingHarness] = useState<{
    harnessId: string;
    name: string;
  } | null>(null);
  const [loginProvider, setLoginProvider] = useState<ProviderKind | null>(null);
  const [startingInstallIds, setStartingInstallIds] = useState<Record<string, boolean>>({});
  const [routingBusy, setRoutingBusy] = useState(false);
  const [refreshingModels, setRefreshingModels] = useState(false);
  const [updatingAllClis, setUpdatingAllClis] = useState(false);
  const [updatingCliIds, setUpdatingCliIds] = useState<Record<string, boolean>>({});
  const [cliUpdateResults, setCliUpdateResults] = useState<Record<string, CliHarnessUpdateItemResult>>({});
  const [pullingRecommended, setPullingRecommended] = useState(false);
  const [customRecommendedUrl, setCustomRecommendedUrl] = useState("");
  const mountedRef = useRef(true);
  const activeHostRef = useRef(hostId);

  useEffect(() => {
    mountedRef.current = true;
    activeHostRef.current = hostId;
    return () => {
      mountedRef.current = false;
    };
  }, [hostId]);

  const maybeProbeModels = useCallback(() => {
    if (shouldRunWithTtl(lastModelProbeByHost, hostId, MODEL_PROBE_TTL_MS)) {
      void orbitIpc.refreshProviderModels(hostId, true);
    }
  }, [hostId]);

  useEffect(() => {
    maybeProbeModels();
  }, [maybeProbeModels]);

  useAutoRevalidate({
    scopeKey: hostId,
    enabled: true,
    focusCooldownMs: 60_000,
    onRevalidate: maybeProbeModels,
  });

  const { data: cliHarnesses, setData: setCliHarnesses } = useHostScopedResource<CliHarnessStatus[]>({
    scopeKey: hostId,
    initialData: [],
    fetcher: () => orbitIpc.listCliHarnesses(hostId, false).catch(() => []),
  });

  const { data: routingSnap, setData: setRoutingSnap } = useHostScopedResource<TaskRoutingPolicySnapshotView | null>({
    scopeKey: hostId,
    initialData: null,
    fetcher: () => orbitIpc.getTaskRoutingPolicy(hostId).catch(() => null),
  });

  const cliHarnessByProvider = useMemo(() => {
    const map = new Map<ProviderKind, CliHarnessStatus>();
    for (const item of cliHarnesses) {
      if (item.provider) map.set(item.provider, item);
    }
    return map;
  }, [cliHarnesses]);

  const hermes = cliHarnesses.find((item) => item.harness_id === "acp:hermes");
  const hermesInstalled = Boolean(hermes?.installed);
  const installJobByHarness = useMemo(() => {
    const map = new Map<string, CliHarnessInstallJob>();
    for (const j of cliInstallJobs) map.set(j.harness_id, j);
    return map;
  }, [cliInstallJobs]);
  const readinessByProvider = useMemo(() => {
    const map = new Map<ProviderKind, ProviderReadinessInfo>();
    for (const r of providerReadiness) map.set(r.kind, r);
    return map;
  }, [providerReadiness]);
  const prevInstallStagesRef = useRef<Record<string, string>>({});
  useEffect(() => {
    let anyDone = false;
    const prev = prevInstallStagesRef.current;
    for (const j of cliInstallJobs) {
      if (prev[j.harness_id] !== j.stage) {
        const old = prev[j.harness_id];
        prev[j.harness_id] = j.stage;
        if (old && j.stage === "completed") {
          anyDone = true;
          orbitActions.showToast(t("onboarding.cliInstalledToast", { name: j.display_name }));
        } else if (old && j.stage === "failed" && j.error) {
          orbitActions.showToast(t("onboarding.cliInstallFailed", { error: j.error }));
        }
      }
    }
    if (anyDone) {
      void orbitIpc
        .listCliHarnesses(hostId, false)
        .then((next) => {
          if (mountedRef.current && activeHostRef.current === hostId) setCliHarnesses(next);
        })
        .catch(() => null);
      void orbitActions.reloadHostDetail(hostId, true);
    }
  }, [cliInstallJobs, hostId, setCliHarnesses, t]);

  const handleInstallHarness = useCallback(
    async (harnessId: string) => {
      const reqHost = hostId;
      setStartingInstallIds((prev) => ({ ...prev, [harnessId]: true }));
      try {
        await orbitIpc.installCliHarness(reqHost, harnessId, true);
        void orbitActions.reloadHostDetail(reqHost, false);
      } catch (err) {
        if (mountedRef.current && activeHostRef.current === reqHost) {
          orbitActions.showToast(
            t("onboarding.cliInstallFailed", {
              error: err instanceof Error ? err.message : String(err),
            }),
          );
        }
      } finally {
        if (mountedRef.current && activeHostRef.current === reqHost) {
          setStartingInstallIds((prev) => {
            const next = { ...prev };
            delete next[harnessId];
            return next;
          });
        }
      }
    },
    [hostId, t],
  );

  const hasUpdatableCli = useMemo(
    () => cliHarnesses.some((h) => h.installed && h.can_update),
    [cliHarnesses],
  );

  const handleRefreshModelsNow = useCallback(async () => {
    if (refreshingModels) return;
    const reqHost = hostId;
    setRefreshingModels(true);
    try {
      await orbitActions.refreshHostCapabilities(reqHost, true);
      const catalogs = await orbitIpc.refreshProviderModelsNow(reqHost, true);
      if (!mountedRef.current || activeHostRef.current !== reqHost) return;
      const totalModels = catalogs.reduce((acc, c) => acc + c.models.length, 0);
      orbitActions.showToast(
        t("settings.agentModelsRefreshed", {
          models: totalModels,
          providers: catalogs.length,
        }),
      );
      const [nextHarnesses, nextRouting] = await Promise.all([
        orbitIpc.listCliHarnesses(reqHost, false).catch(() => null),
        orbitIpc.getTaskRoutingPolicy(reqHost).catch(() => null),
      ]);
      if (!mountedRef.current || activeHostRef.current !== reqHost) return;
      if (nextHarnesses) setCliHarnesses(nextHarnesses);
      if (nextRouting) setRoutingSnap(nextRouting);
    } catch (err) {
      if (mountedRef.current && activeHostRef.current === reqHost) {
        orbitActions.showToast(String(err));
      }
    } finally {
      if (mountedRef.current && activeHostRef.current === reqHost) {
        setRefreshingModels(false);
      }
    }
  }, [hostId, refreshingModels, setCliHarnesses, setRoutingSnap, t]);

  const handleUpdateHarnesses = useCallback(async (harnessIds: string[]) => {
    const isAll = harnessIds.length === 0;
    const targetIds = isAll
      ? cliHarnesses.filter((h) => h.installed && h.can_update).map((h) => h.harness_id)
      : harnessIds;
    if (targetIds.length === 0) return;
    if (isAll ? updatingAllClis : targetIds.some((id) => updatingCliIds[id])) return;
    const reqHost = hostId;
    if (isAll) setUpdatingAllClis(true);
    setUpdatingCliIds((prev) => {
      const next = { ...prev };
      for (const id of targetIds) next[id] = true;
      return next;
    });
    try {
      let upgradedCount = 0;
      let upToDateCount = 0;
      let failedCount = 0;
      let modelsRefreshed = false;

      if (targetIds.length === 1) {
        const singleId = targetIds[0];
        const report = await orbitIpc.updateCliHarnesses(reqHost, {
          harnessIds: [singleId],
          includeAcp: false,
          refreshModels: true,
        });
        if (!mountedRef.current || activeHostRef.current !== reqHost) return;
        setCliUpdateResults((prev) => {
          const next = { ...prev };
          for (const r of report.results) next[r.harness_id] = r;
          return next;
        });
        upgradedCount = report.upgraded_count;
        upToDateCount = report.up_to_date_count;
        failedCount = report.failed_count;
        modelsRefreshed = report.models_refreshed;
      } else {
        // Dispatch each installed CLI concurrently so every row updates live the instant it
        // finishes (package managers still serialize safely inside orbit-providers).
        let anyNativeSucceeded = false;
        let anyAcpSucceeded = false;
        await Promise.all(
          targetIds.map(async (id) => {
            try {
              const report = await orbitIpc.updateCliHarnesses(reqHost, {
                harnessIds: [id],
                includeAcp: false,
                refreshModels: false,
              });
              if (!mountedRef.current || activeHostRef.current !== reqHost) return;
              setCliUpdateResults((prev) => {
                const next = { ...prev };
                for (const r of report.results) next[r.harness_id] = r;
                return next;
              });
              upgradedCount += report.upgraded_count;
              upToDateCount += report.up_to_date_count;
              failedCount += report.failed_count;
              for (const r of report.results) {
                if (r.status === "upgraded" || r.status === "already_up_to_date") {
                  if (r.provider) anyNativeSucceeded = true;
                  else if (r.acp_agent_id) anyAcpSucceeded = true;
                }
              }
            } catch (err) {
              failedCount += 1;
              if (!mountedRef.current || activeHostRef.current !== reqHost) return;
              setCliUpdateResults((prev) => ({
                ...prev,
                [id]: {
                  harness_id: id,
                  provider: null,
                  acp_agent_id: id.startsWith("acp:") ? id.slice(4) : null,
                  display_name: id,
                  status: "failed",
                  previous_version: null,
                  new_version: null,
                  command_preview: null,
                  summary: null,
                  error: String(err),
                  duration_ms: 0,
                },
              }));
            } finally {
              if (mountedRef.current && activeHostRef.current === reqHost) {
                setUpdatingCliIds((prev) => {
                  const next = { ...prev };
                  delete next[id];
                  return next;
                });
              }
            }
          }),
        );
        if (!mountedRef.current || activeHostRef.current !== reqHost) return;
        if (anyNativeSucceeded || anyAcpSucceeded) {
          await Promise.all([
            anyNativeSucceeded
              ? orbitIpc.refreshProviderModelsNow(reqHost, true).catch(() => null)
              : Promise.resolve(null),
            anyAcpSucceeded
              ? orbitIpc.listAccountSlots(reqHost).catch(() => null)
              : Promise.resolve(null),
          ]);
          modelsRefreshed = true;
        }
      }

      if (!mountedRef.current || activeHostRef.current !== reqHost) return;
      if (failedCount > 0) {
        orbitActions.showToast(
          t("settings.agentCliUpdateSummaryWithFailures", {
            upgraded: upgradedCount,
            upToDate: upToDateCount,
            failed: failedCount,
          }),
        );
      } else if (modelsRefreshed) {
        orbitActions.showToast(
          t("settings.agentCliUpdateAndModelsRefreshed", {
            upgraded: upgradedCount,
            upToDate: upToDateCount,
          }),
        );
      } else {
        orbitActions.showToast(
          t("settings.agentCliUpdateSummary", {
            upgraded: upgradedCount,
            upToDate: upToDateCount,
          }),
        );
      }
      const [nextHarnesses, nextRouting] = await Promise.all([
        orbitIpc.listCliHarnesses(reqHost, false).catch(() => null),
        orbitIpc.getTaskRoutingPolicy(reqHost).catch(() => null),
      ]);
      if (!mountedRef.current || activeHostRef.current !== reqHost) return;
      if (nextHarnesses) setCliHarnesses(nextHarnesses);
      if (nextRouting) setRoutingSnap(nextRouting);
    } catch (err) {
      if (mountedRef.current && activeHostRef.current === reqHost) {
        orbitActions.showToast(String(err));
      }
    } finally {
      if (mountedRef.current && activeHostRef.current === reqHost) {
        if (isAll) setUpdatingAllClis(false);
        setUpdatingCliIds((prev) => {
          const next = { ...prev };
          for (const id of targetIds) delete next[id];
          return next;
        });
      }
    }
  }, [cliHarnesses, hostId, setCliHarnesses, setRoutingSnap, t, updatingAllClis, updatingCliIds]);

  const handlePullRecommendedRouting = useCallback(async (resetCustomOverrides: boolean) => {
    if (pullingRecommended || routingBusy) return;
    const reqHost = hostId;
    setPullingRecommended(true);
    try {
      const nextSnap = await orbitIpc.refreshRecommendedTaskRouting(reqHost, {
        sourceUrl: customRecommendedUrl.trim() || null,
        resetCustomOverrides,
      });
      if (!mountedRef.current || activeHostRef.current !== reqHost) return;
      setRoutingSnap(nextSnap);
      orbitActions.showToast(
        t("settings.taskRoutingPullSuccess", {
          revision: nextSnap.recommended_source?.revision ?? "latest",
        }),
      );
    } catch (err) {
      if (mountedRef.current && activeHostRef.current === reqHost) {
        orbitActions.showToast(String(err));
      }
    } finally {
      if (mountedRef.current && activeHostRef.current === reqHost) {
        setPullingRecommended(false);
      }
    }
  }, [customRecommendedUrl, hostId, pullingRecommended, routingBusy, setRoutingSnap, t]);

  const applyRoutingPolicy = useCallback(async (nextPolicy: TaskRoutingPolicy) => {
    if (routingBusy) return;
    setRoutingBusy(true);
    try { setRoutingSnap(await orbitIpc.updateTaskRoutingPolicy(hostId, nextPolicy)); }
    catch (err) { orbitActions.showToast(String(err)); }
    finally { setRoutingBusy(false); }
  }, [hostId, routingBusy, setRoutingSnap]);

  const installed = PROVIDER_LIST.filter((p) => available.includes(p.id) || cliHarnessByProvider.get(p.id)?.installed);
  const cliRows = [...(showAll || (!installed.length && !hermesInstalled) ? PROVIDER_LIST : installed)];
  if (hermes && (hermesInstalled || showAll || !installed.length)) {
    cliRows.push({ id: "acp", bin: hermes.binary_name, label: "Hermes", shortLabel: "Hermes" });
  }
  const effectiveConfig = pendingConfig ?? config;

  async function update(patch: Partial<OrchestrationConfig>) {
    if (!effectiveConfig) return;
    const nextConfig: OrchestrationConfig = { ...effectiveConfig, ...patch };
    const seq = ++updateSeqRef.current;
    setPendingConfig(nextConfig);
    try { await orbitIpc.updateOrchestrationConfig(hostId, nextConfig); }
    catch (err) { orbitActions.showToast(String(err)); }
    finally { if (updateSeqRef.current === seq) setPendingConfig(null); }
  }

  const idleTimeoutSecs = effectiveConfig?.idle_timeout_secs ?? 1800;
  const idleTimeoutOptions = useMemo(
    () => [...new Set([600, 1200, 1800, 3600, idleTimeoutSecs])]
      .sort((a, b) => a - b)
      .map((value) => ({ value, label: t("settings.agentMinutes", { count: value / 60 }) })),
    [idleTimeoutSecs, t],
  );
  const runtimeDisabled = !effectiveConfig;

  return (
    <div className="flex flex-col gap-6">
      <SettingGroup
        title={t("settings.agentInstalledClis")}
        settingId="settings.agentInstalledClis"
        action={
          <div className="flex flex-wrap items-center gap-1.5">
            <Button
              type="button"
              size="xs"
              variant="outline"
              disabled={refreshingModels || updatingAllClis}
              onClick={() => void handleRefreshModelsNow()}
            >
              {refreshingModels ? (
                <OrbitSpinner size={12} />
              ) : (
                <RotateCw data-icon="inline-start" />
              )}
              {t(refreshingModels ? "settings.agentRefreshingModels" : "settings.agentRefreshModels")}
            </Button>
            {hasUpdatableCli && (
              <Button
                type="button"
                size="xs"
                variant="outline"
                disabled={updatingAllClis || refreshingModels}
                onClick={() => void handleUpdateHarnesses([])}
              >
                {updatingAllClis ? (
                  <OrbitSpinner size={12} />
                ) : (
                  <ArrowUpCircle data-icon="inline-start" />
                )}
                {t(updatingAllClis ? "settings.agentUpdatingClis" : "settings.agentUpdateAllClis")}
              </Button>
            )}
          </div>
        }
      >
        <SettingCard>
          {cliRows.map((provider) => {
            const count = provider.id === "acp" ? hermesModels
              : providerCatalogs?.find((c) => c.provider === provider.id)?.models.length ?? 0;
            const harness = provider.id === "acp" ? hermes : cliHarnessByProvider.get(provider.id);
            const harnessId = harness?.harness_id ?? provider.id;
            const isInstalled =
              provider.id === "acp"
                ? hermesInstalled
                : available.includes(provider.id) || Boolean(harness?.installed);
            const liveReady = provider.id !== "acp" ? readinessByProvider.get(provider.id) : undefined;
            const authStatus = liveReady?.auth_status ?? harness?.auth_status ?? "unknown";
            const installJob = installJobByHarness.get(harnessId);
            const rowInstalling =
              Boolean(startingInstallIds[harnessId]) ||
              Boolean(
                installJob &&
                  installJob.stage !== "completed" &&
                  installJob.stage !== "failed" &&
                  installJob.stage !== "cancelled",
              );
            const rowUpdating = Boolean(updatingCliIds[harnessId]);
            const outcome = cliUpdateResults[harnessId];
            const elapsedTag =
              outcome && outcome.duration_ms > 0
                ? outcome.duration_ms < 1000
                  ? `${outcome.duration_ms}ms`
                  : `${(outcome.duration_ms / 1000).toFixed(1)}s`
                : null;
            const versionTag = harness?.installed_version ? `v${harness.installed_version}` : null;
            const description =
              rowInstalling && installJob?.stage_detail
                ? `${installJob.stage_detail}${typeof installJob.progress_pct === "number" ? ` (${installJob.progress_pct}%)` : ""}`
                : installJob?.stage === "failed" && installJob.error
                  ? installJob.error
                  : outcome?.status === "failed" && outcome.error
                    ? `${provider.bin} · ${outcome.error}`
                    : versionTag
                      ? `${provider.bin} · ${versionTag}${harness?.managed_by_orbit ? ` · ${t("onboarding.managedByOrbit")}` : ""}`
                      : provider.bin;
            const installAction = !isInstalled ? (
              rowInstalling ? (
                <div className="flex items-center gap-1">
                  <Badge variant="secondary" className="gap-1.5 text-[11px] tabular-nums">
                    <OrbitSpinner size={11} />
                    <span>
                      {typeof installJob?.progress_pct === "number"
                        ? `${installJob.progress_pct}%`
                        : t("onboarding.installingCli")}
                    </span>
                  </Badge>
                  {installJob && (
                    <Button
                      type="button"
                      size="xs"
                      variant="ghost"
                      className="size-6 p-0"
                      aria-label={t("common.cancel")}
                      onClick={() =>
                        void orbitIpc.cancelCliHarnessInstall(hostId, installJob.job_id).catch(() => null)
                      }
                    >
                      <X className="size-3.5" />
                    </Button>
                  )}
                </div>
              ) : hostSupportsInstall && harness?.can_install ? (
                <Button
                  type="button"
                  size="xs"
                  variant="outline"
                  onClick={() => void handleInstallHarness(harnessId)}
                >
                  <Download data-icon="inline-start" />
                  {t("onboarding.installCli")}
                </Button>
              ) : null
            ) : null;
            const signInAction =
              isInstalled &&
              provider.id !== "acp" &&
              authStatus === "unauthenticated" &&
              harness?.can_guided_login ? (
                <Button
                  type="button"
                  size="xs"
                  variant="outline"
                  onClick={() => setLoginProvider(provider.id)}
                >
                  <KeyRound data-icon="inline-start" />
                  {t("onboarding.signInCli")}
                </Button>
              ) : null;
            const uninstallAction =
              isInstalled && harness?.managed_by_orbit && harness?.can_uninstall ? (
                <Button
                  type="button"
                  size="xs"
                  variant="ghost"
                  aria-label={t("onboarding.uninstallCli")}
                  title={t("onboarding.uninstallCli")}
                  onClick={() =>
                    setUninstallingHarness({
                      harnessId,
                      name: provider.label,
                    })
                  }
                >
                  <Trash2 className="size-3.5" />
                </Button>
              ) : null;
            const updateAction = isInstalled ? (
              rowUpdating ? (
                <Badge variant="secondary" className="gap-1.5 text-[11px]">
                  <OrbitSpinner size={11} />
                  <span>{t("settings.agentUpdatingClis")}</span>
                </Badge>
              ) : outcome?.status === "upgraded" ? (
                <Badge
                  variant="secondary"
                  title={outcome.summary ?? undefined}
                  className="text-signal-success font-mono text-[11px] tabular-nums"
                >
                  {outcome.new_version
                    ? `→ v${outcome.new_version}`
                    : t("settings.agentCliUpgraded")}
                  {elapsedTag ? ` · ${elapsedTag}` : ""}
                </Badge>
              ) : outcome?.status === "already_up_to_date" ? (
                <Badge
                  variant="outline"
                  title={outcome.summary ?? undefined}
                  className="text-ink-muted font-mono text-[11px] tabular-nums"
                >
                  {t("settings.agentCliUpToDate")}
                  {elapsedTag ? ` · ${elapsedTag}` : ""}
                </Badge>
              ) : outcome?.status === "failed" ? (
                <Button
                  type="button"
                  size="xs"
                  variant="outline"
                  disabled={updatingAllClis || refreshingModels}
                  title={outcome.error ?? undefined}
                  onClick={() => void handleUpdateHarnesses([harnessId])}
                >
                  {t("common.retry")}
                </Button>
              ) : harness?.can_update ? (
                <Button
                  type="button"
                  size="xs"
                  variant="ghost"
                  disabled={updatingAllClis || refreshingModels}
                  title={harness.update_command_preview ?? undefined}
                  onClick={() => void handleUpdateHarnesses([harnessId])}
                >
                  {t("settings.agentUpdateCli")}
                </Button>
              ) : null
            ) : null;
            const hermesAccountsAction =
              provider.id === "acp" && isInstalled ? (
                <Button
                  type="button"
                  size="xs"
                  variant="outline"
                  onClick={() => orbitActions.openSettings(`host:${hostId}:usage`)}
                >
                  <KeyRound data-icon="inline-start" />
                  {t("usage.hermesManageAccounts")}
                </Button>
              ) : null;
            return (
              <SettingResourceRow
                key={provider.id}
                icon={<ProviderIcon provider={provider.id} className="size-4" />}
                title={provider.label}
                description={description}
                status={
                  isInstalled
                    ? count ? t("settings.agentModelCount", { count }) : t("settings.agentInstalled")
                    : t("settings.agentNotInstalled")
                }
                action={
                  hermesAccountsAction || signInAction || updateAction || installAction || uninstallAction ? (
                    <div className="flex items-center gap-1.5">
                      {hermesAccountsAction}
                      {signInAction}
                      {updateAction}
                      {installAction}
                      {uninstallAction}
                    </div>
                  ) : undefined
                }
              />
            );
          })}
          {(installed.length > 0 || hermesInstalled) && installed.length < PROVIDER_LIST.length && (
            <Button variant="ghost" className="w-full" onClick={() => setShowAll((v) => !v)}>
              {t(showAll ? "common.hide" : "settings.agentShowAll")}
            </Button>
          )}
        </SettingCard>
      </SettingGroup>

      <HostPersonalRouterSection hostId={hostId} />

      {routingSnap && (() => {
        const catalogsList = providerCatalogs ?? EMPTY_CATALOGS;
        const orchestratorFallback = routeToModelOverride(
          routingSnap.effective_routes.find((r) => r.role === "architecture"),
        );
        const executorFallback = routeToModelOverride(
          routingSnap.effective_routes.find((r) => r.role === "coding"),
        );
        const showReset = hasCustomRoutingOverrides(routingSnap.policy);
        const customOverrideCount = countCustomRoleOverrides(routingSnap.policy);
        const presetLabel =
          routingSnap.policy.preset === "quality_first"
            ? t("settings.routingPresetQuality")
            : routingSnap.policy.preset === "cost_saver"
              ? t("settings.routingPresetCost")
              : routingSnap.policy.preset === "custom"
                ? t("settings.routingPresetCustom")
                : t("settings.routingPresetAuto");
        const advancedMeta = !routingSnap.policy.enabled
          ? t("settings.taskRoutingOff")
          : customOverrideCount > 0
            ? `${presetLabel} · ${t("settings.taskRoutingOverrideCount", { count: String(customOverrideCount) })}`
            : presetLabel;
        const roleControlsDisabled = !routingSnap.policy.enabled || routingBusy || pullingRecommended;
        const recSource = routingSnap.recommended_source;
        const recSourceLabel = recSource
          ? t(
              recSource.source === "remote"
                ? "settings.taskRoutingRecommendedSourceRemote"
                : "settings.taskRoutingRecommendedSourceBuiltin",
              { revision: recSource.revision },
            )
          : null;

        return (
          <SettingGroup
            title={t("settings.orchestratorTitle")}
            settingId="settings.taskRouting"
            action={
              <div className="flex flex-wrap items-center gap-1.5">
                <Button
                  type="button"
                  size="xs"
                  variant="outline"
                  disabled={routingBusy || pullingRecommended}
                  onClick={() => void handlePullRecommendedRouting(false)}
                >
                  {pullingRecommended ? (
                    <OrbitSpinner size={12} />
                  ) : (
                    <CloudDownload data-icon="inline-start" />
                  )}
                  {t(
                    pullingRecommended
                      ? "settings.taskRoutingPullingRecommended"
                      : "settings.taskRoutingPullRecommended",
                  )}
                </Button>
                {showReset && (
                  <Button
                    type="button"
                    size="xs"
                    variant="outline"
                    disabled={routingBusy || pullingRecommended}
                    onClick={() => void applyRoutingPolicy(buildTaskRoutingResetPolicy(routingSnap.policy))}
                  >
                    <RotateCcw data-icon="inline-start" />
                    {t("settings.taskRoutingReset")}
                  </Button>
                )}
              </div>
            }
          >
            <SettingCard>
              <SettingRow
                settingId="settings.orchestratorModel"
                title={t("settings.orchestratorModel")}
                description={t("settings.orchestratorModelDesc")}
                disabled={roleControlsDisabled}
              >
                <ModelEffortPillPicker
                  value={routingSnap.policy.orchestrator_model ?? null}
                  resolvedFallback={orchestratorFallback}
                  showResolvedInAuto
                  availableProviders={available}
                  providerCatalogs={catalogsList}
                  disabled={roleControlsDisabled}
                  ariaLabel={t("settings.orchestratorModel")}
                  onChange={(selection) =>
                    void applyRoutingPolicy(
                      buildTaskRoutingTierOverridePolicy(routingSnap.policy, "orchestrator", selection),
                    )
                  }
                />
              </SettingRow>
              <SettingRow
                settingId="settings.executorModel"
                title={t("settings.executorModel")}
                description={t("settings.executorModelDesc")}
                disabled={roleControlsDisabled}
              >
                <ModelEffortPillPicker
                  value={routingSnap.policy.executor_model ?? null}
                  resolvedFallback={executorFallback}
                  showResolvedInAuto
                  availableProviders={available}
                  providerCatalogs={catalogsList}
                  disabled={roleControlsDisabled}
                  ariaLabel={t("settings.executorModel")}
                  onChange={(selection) =>
                    void applyRoutingPolicy(
                      buildTaskRoutingTierOverridePolicy(routingSnap.policy, "executor", selection),
                    )
                  }
                />
              </SettingRow>
            </SettingCard>

            <SettingDisclosureCard
              defaultOpen={false}
              settingId="settings.taskRoutingAdvanced"
              title={t("settings.taskRoutingAdvanced")}
              meta={<span className="text-ink-muted text-[11px]">{advancedMeta}</span>}
              contentClassName="divide-border-subtle divide-y"
            >
              <SettingToggleRow
                settingId="settings.taskRouting.enabled"
                title={t("settings.taskRoutingEnabled")}
                description={t("settings.taskRoutingEnabledDesc")}
                checked={routingSnap.policy.enabled}
                disabled={routingBusy}
                onChange={(enabled) => void applyRoutingPolicy({ ...routingSnap.policy, enabled })}
              />
              <SettingSelectRow<TaskRoutingPreset>
                settingId="settings.taskRouting.preset"
                title={t("settings.taskRoutingPreset")}
                description={t("settings.taskRoutingPresetDesc")}
                disabled={roleControlsDisabled}
                value={routingSnap.policy.preset}
                options={[
                  { value: "auto_zero_config", label: t("settings.routingPresetAuto") },
                  { value: "quality_first", label: t("settings.routingPresetQuality") },
                  { value: "cost_saver", label: t("settings.routingPresetCost") },
                  { value: "custom", label: t("settings.routingPresetCustom") },
                ]}
                onChange={(preset) => void applyRoutingPolicy(buildTaskRoutingPresetPolicy(routingSnap.policy, preset))}
              />
              <div className="flex flex-wrap items-center justify-between gap-2 px-4 py-2.5">
                <div className="min-w-0 flex-1">
                  <div className="text-ink-primary text-[13px] font-medium">
                    {t("settings.taskRoutingCustomSourceUrl")}
                  </div>
                  {recSourceLabel && (
                    <div className="text-ink-muted mt-0.5 truncate font-mono text-[11px]">
                      {recSourceLabel}
                    </div>
                  )}
                </div>
                <div className="flex flex-wrap items-center gap-1.5">
                  <Input
                    type="url"
                    value={customRecommendedUrl}
                    onChange={(e) => setCustomRecommendedUrl(e.target.value)}
                    placeholder={t("settings.taskRoutingCustomSourceUrlPlaceholder")}
                    aria-label={t("settings.taskRoutingCustomSourceUrl")}
                    className="h-[28px] w-[220px] font-mono text-[11px]"
                    disabled={routingBusy || pullingRecommended}
                  />
                  {showReset && (
                    <Button
                      type="button"
                      size="xs"
                      variant="outline"
                      disabled={routingBusy || pullingRecommended}
                      onClick={() => void handlePullRecommendedRouting(true)}
                    >
                      {t("settings.taskRoutingResetToRecommended")}
                    </Button>
                  )}
                </div>
              </div>
              {routingSnap.effective_routes.map((route) => {
                const roleOverride = resolveRoleExplicitOverride(routingSnap.policy, route.role);
                return (
                  <div
                    key={route.role}
                    className={cn(
                      "flex flex-wrap items-center justify-between gap-2 px-4 py-2.5 transition-opacity",
                      !routingSnap.policy.enabled && "opacity-55",
                    )}
                  >
                    <div className="min-w-0 flex-1">
                      <div className="flex flex-wrap items-center gap-1.5">
                        <span className="text-ink-primary text-[13px] font-medium">{route.role_label}</span>
                        {route.fan_out_count > 1 && (
                          <Badge variant="secondary" className="font-mono text-[10px] tabular-nums">{route.fan_out_count}×</Badge>
                        )}
                        {route.prefer_distinct_family && (
                          <Badge variant="outline" className="text-[10px]">{t("settings.routingDistinctFamily")}</Badge>
                        )}
                      </div>
                      <div className="text-ink-muted mt-0.5 truncate font-mono text-[11px]">
                        {route.resolved_provider ? formatProviderLabel(route.resolved_provider) : t("settings.routingParentSelf")}
                        {route.resolved_model ? ` · ${route.resolved_model}` : ""}
                        {route.effort ? ` · ${route.effort}` : ""}
                      </div>
                    </div>
                    <ModelEffortPillPicker
                      size="sm"
                      value={roleOverride}
                      resolvedFallback={routeToModelOverride(route)}
                      showResolvedInAuto={false}
                      availableProviders={available}
                      providerCatalogs={catalogsList}
                      disabled={roleControlsDisabled}
                      ariaLabel={route.role_label}
                      onChange={(selection) =>
                        void applyRoutingPolicy(
                          buildTaskRoutingRoleModelOverridePolicy(routingSnap.policy, route, selection),
                        )
                      }
                    />
                  </div>
                );
              })}
            </SettingDisclosureCard>
          </SettingGroup>
        );
      })()}

      <SettingGroup title={t("settings.subTabProvidersRuntime")}>
        <SettingCard>
          <SettingToggleRow
            settingId="settings.agentMcpInjector"
            title={t("settings.agentMcpInjector")}
            description={t("settings.agentMcpDesc")}
            disabled={runtimeDisabled}
            checked={effectiveConfig?.mcp_inject_enabled ?? true}
            onChange={(mcp_inject_enabled) => void update({ mcp_inject_enabled })}
          />
          <SettingToggleRow
            settingId="settings.agentKeepAwake"
            title={t("settings.agentKeepAwake")}
            description={awake?.active ? t("settings.agentAwakeActive", { count: awake.active_agents }) : t("settings.agentAwakeDesc")}
            disabled={runtimeDisabled}
            checked={effectiveConfig?.keep_awake_while_running ?? true}
            onChange={(keep_awake_while_running) => void update({ keep_awake_while_running })}
          />
          <SettingToggleRow
            settingId="settings.agentIdleCleanup"
            title={t("settings.agentIdleCleanup")}
            description={t("settings.agentIdleDesc")}
            disabled={runtimeDisabled}
            checked={effectiveConfig?.idle_cleanup_enabled ?? true}
            onChange={(idle_cleanup_enabled) => void update({ idle_cleanup_enabled })}
            extra={
              <SettingSelect
                size="sm"
                value={idleTimeoutSecs}
                disabled={runtimeDisabled || !effectiveConfig?.idle_cleanup_enabled}
                ariaLabel={t("settings.agentIdleCleanup")}
                options={idleTimeoutOptions}
                onChange={(idle_timeout_secs) => void update({ idle_timeout_secs })}
              />
            }
          />
          <SettingToggleRow
            settingId="settings.agentAutoResume"
            title={t("settings.agentAutoResume")}
            description={t("settings.agentResumeDesc")}
            disabled={runtimeDisabled}
            checked={effectiveConfig?.resume_on_startup ?? false}
            onChange={(resume_on_startup) => void update({ resume_on_startup })}
          />
        </SettingCard>
      </SettingGroup>

      {profiles.length > 0 ? (
        <SettingGroup
          title={t("settings.agentProfiles")}
          settingId="settings.agentProfiles"
          action={
            <Button size="sm" variant="outline" onClick={() => setEditor("new")}>
              <Plus />
              {t("settings.agentNewProfile")}
            </Button>
          }
        >
          <SettingCard>
            {profiles.map((profile) => (
              <SettingResourceRow
                key={profile.profile_id}
                icon={<ProviderIcon provider={profile.provider} className="size-4" />}
                title={profile.name}
                description={profile.when_to_use}
                status={[
                  profile.model ? prettifyModelSlug(profile.model, profile.provider) : null,
                  profile.fast_mode && t("settings.agentFast"),
                ].filter(Boolean).join(" · ")}
                onClick={() => setEditor(profile)}
                action={
                  <Button variant="ghost" size="icon-sm" aria-label={t("settings.agentDeleteProfile", { name: profile.name })} onClick={() => setDeleting(profile)}>
                    <Trash2 />
                  </Button>
                }
              />
            ))}
          </SettingCard>
        </SettingGroup>
      ) : (
        <SettingDisclosureCard
          defaultOpen={false}
          settingId="settings.agentProfiles"
          title={t("settings.agentProfiles")}
          meta={<span className="text-ink-muted text-[11px]">0</span>}
        >
          <div className="flex flex-wrap items-center justify-between gap-2 px-4 py-3">
            <p className="text-ink-secondary text-[13px]">{t("settings.agentNoProfiles")}</p>
            <Button size="sm" variant="outline" onClick={() => setEditor("new")}>
              <Plus />
              {t("settings.agentNewProfile")}
            </Button>
          </div>
        </SettingDisclosureCard>
      )}

      {editor && (
        <ProfileEditor
          profile={editor === "new" ? null : editor}
          initialProvider={installed[0]?.id ?? "claude_code"}
          hostId={hostId}
          close={() => setEditor(null)}
        />
      )}
      <ConfirmDialog
        open={Boolean(deleting)}
        onOpenChange={(open) => { if (!open) setDeleting(null); }}
        title={t("settings.agentDeleteProfile", { name: deleting?.name ?? "" })}
        description={t("settings.agentDeleteProfileDesc")}
        confirmLabel={t("common.delete")}
        tone="danger"
        onConfirm={async () => { if (deleting) await orbitIpc.deleteProfile(hostId, deleting.profile_id); }}
      />
      <ConfirmDialog
        open={Boolean(uninstallingHarness)}
        onOpenChange={(open) => { if (!open) setUninstallingHarness(null); }}
        title={t("onboarding.uninstallCliConfirmTitle", { name: uninstallingHarness?.name ?? "" })}
        description={t("onboarding.uninstallCliConfirmDesc")}
        confirmLabel={t("onboarding.uninstallCli")}
        tone="danger"
        onConfirm={async () => {
          if (!uninstallingHarness) return;
          const target = uninstallingHarness;
          const removed = await orbitIpc.uninstallCliHarness(hostId, target.harnessId);
          if (removed) {
            orbitActions.showToast(t("onboarding.cliUninstalledToast", { name: target.name }));
          }
          const next = await orbitIpc.listCliHarnesses(hostId, false).catch(() => null);
          if (mountedRef.current && activeHostRef.current === hostId && next) {
            setCliHarnesses(next);
          }
          await orbitActions.reloadHostDetail(hostId, true);
        }}
      />
      {loginProvider && (
        <AccountLoginDialog
          open
          hostId={hostId}
          provider={loginProvider}
          onOpenChange={(open) => {
            if (!open) setLoginProvider(null);
          }}
          onCompleted={() => {
            setLoginProvider(null);
            void orbitActions.refreshHostCapabilities(hostId, true);
            void orbitIpc
              .listCliHarnesses(hostId, false)
              .then((next) => {
                if (mountedRef.current && activeHostRef.current === hostId) setCliHarnesses(next);
              })
              .catch(() => null);
          }}
        />
      )}
    </div>
  );
});
