import { HermesSourceSelect } from "@/components/accounts/hermes-source-select";
import { formatHermesModelDisplay, hermesSource } from "@/components/accounts/hermes-models";
import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Bot, Check, ChevronRight, Copy, ExternalLink, Server } from "lucide-react";
import { getCatalogForProvider } from "@/lib/model-catalog";
import {
  SETTING_INTERACTIVE_ROW_CLASS,
  SettingCard,
  SettingErrorBanner,
  SettingGroup,
  SettingResourceRow,
  SettingRow,
  SettingSelectRow,
  SettingTextField,
  SettingTextareaField,
  SettingToggleRow,
  errorMessage,
  useCopyFeedback,
} from "./settings-primitives";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { useI18n } from "@/lib/i18n";
import {
  isAgentTurnBusy,
  type HermesBridgeBundle,
  type PersonalRouterConfig,
  type PrimaryRouterSelection,
  type ProviderKind,
  type RouterHostCapabilities,
  type RouterPreReviewMode,
  type RouterScope,
  type RouterStatusSnapshot,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { useAutoRevalidate } from "@/lib/auto-revalidate";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const INITIAL_DRAFT: PersonalRouterConfig = {
  enabled: false,
  router_agent_id: null,
  provider: "acp",
  acp_agent_id: "hermes",
  model: null,
  effort: null,
  cwd: null,
  scope: "global_fleet",
  pre_review_mode: "medium_risk_only",
  share_host_hermes_memory: true,
  soul_prompt_override: null,
  external_webhook_url: null,
  has_external_webhook_secret: false,
};

const POLICY_KEYS = ["scope", "pre_review_mode", "share_host_hermes_memory", "soul_prompt_override", "external_webhook_url"] as const;

function formatHermesVersion(raw?: string | null): string {
  const trimmed = (raw ?? "").trim();
  return trimmed ? trimmed.replace(/^(?:hermes\s+agent|hermes)\s+/i, "").trim() || trimmed : "ready";
}

function hasUnsavedPolicyEdits(draft: PersonalRouterConfig, saved?: PersonalRouterConfig | null): boolean {
  if (!saved) return false;
  return POLICY_KEYS.some((k) => (draft[k] ?? null) !== (saved[k] ?? null));
}

function rebaseDraftOntoSnapshot(
  next: PersonalRouterConfig,
  savedBefore: PersonalRouterConfig | null,
  draftBefore: PersonalRouterConfig,
): PersonalRouterConfig {
  if (!savedBefore) return next;
  const keep = <K extends keyof PersonalRouterConfig>(key: K): PersonalRouterConfig[K] =>
    draftBefore[key] === savedBefore[key] ? next[key] : draftBefore[key];
  return {
    ...next,
    scope: keep("scope"),
    pre_review_mode: keep("pre_review_mode"),
    share_host_hermes_memory: keep("share_host_hermes_memory"),
    soul_prompt_override: keep("soul_prompt_override"),
    external_webhook_url: keep("external_webhook_url"),
  };
}

export const HostPersonalRouterSection = memo(function HostPersonalRouterSection({ hostId }: { hostId?: string }) {
  const { t } = useI18n();
  const [status, setStatus] = useState<RouterStatusSnapshot | null>(null);
  const [fleetHosts, setFleetHosts] = useState<RouterHostCapabilities[]>([]);
  const [primarySelection, setPrimarySelection] = useState<PrimaryRouterSelection | null>(null);
  const [loading, setLoading] = useState(true);
  const [discovering, setDiscovering] = useState(true);
  const [saving, setSaving] = useState(false);
  const [activatingHostId, setActivatingHostId] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [bridgeBundle, setBridgeBundle] = useState<HermesBridgeBundle | null>(null);
  const { copiedKey, copy } = useCopyFeedback<string>(1600);
  const [webhookSecretDraft, setWebhookSecretDraft] = useState("");
  const [pendingEngine, setPendingEngine] = useState<string | null>(null);
  const [draft, setDraft] = useState<PersonalRouterConfig>(INITIAL_DRAFT);
  const [source, setSource] = useState<string | null>(null);
  const requestRef = useRef(0);
  const loadedHostRef = useRef<string | null>(null);

  const effectiveHostId =
    primarySelection?.host_id ??
    hostId ??
    fleetHosts.find((h) => h.router_enabled)?.host_id ??
    fleetHosts.find((h) => h.online)?.host_id ??
    fleetHosts[0]?.host_id ??
    null;

  const scanFleetHosts = useCallback(async (options?: { silent?: boolean }) => {
    if (!options?.silent) setDiscovering(true);
    try {
      const [hosts, primary] = await Promise.all([orbitIpc.discoverFleetRouterHosts(), orbitIpc.getPrimaryRouterSelection()]);
      setFleetHosts(hosts);
      setPrimarySelection(primary);
    } catch (err) {
      if (!options?.silent) setError(errorMessage(err));
    } finally {
      if (!options?.silent) setDiscovering(false);
    }
  }, []);

  const loadStatus = useCallback(async (targetHostId: string | null) => {
    const request = ++requestRef.current;
    setBridgeBundle(null); setWebhookSecretDraft(""); setPendingEngine(null);
    if (!targetHostId) { loadedHostRef.current = null; setStatus(null); setLoading(false); return; }
    if (loadedHostRef.current !== targetHostId) { setStatus(null); setLoading(true); }
    try {
      const snap = await orbitIpc.getPersonalRouterStatus(targetHostId);
      if (request !== requestRef.current) return;
      loadedHostRef.current = targetHostId;
      setStatus(snap);
      setDraft(snap.config);
    } catch (err) {
      if (request === requestRef.current) setError(String(err));
    } finally {
      if (request === requestRef.current) setLoading(false);
    }
  }, []);

  useEffect(() => { setError(null); void scanFleetHosts(); }, [scanFleetHosts]);
  useEffect(() => {
    setSource(null);
    setSaving(false);
    void loadStatus(effectiveHostId);
    return () => { requestRef.current++; };
  }, [effectiveHostId, loadStatus]);

  const fleetStatusKey = useOrbitSelector((s) =>
    s.fleet.hosts.map((h) => `${h.host_id}:${h.connection_state}`).join("|"),
  );
  const prevFleetStatusKeyRef = useRef(fleetStatusKey);
  useEffect(() => {
    if (prevFleetStatusKeyRef.current === fleetStatusKey) return;
    prevFleetStatusKeyRef.current = fleetStatusKey;
    void scanFleetHosts({ silent: true });
  }, [fleetStatusKey, scanFleetHosts]);

  useAutoRevalidate({
    scopeKey: effectiveHostId ?? "__fleet__",
    enabled: true,
    focusCooldownMs: 15_000,
    shouldSkip: () => saving || Boolean(activatingHostId),
    onRevalidate: () => scanFleetHosts({ silent: true }),
  });

  const commitPrimarySelection = async (targetHostId: string, agentId: string | null, openAfter = false) => {
    const nextPrimary = await orbitIpc.setPrimaryRouterSelection({
      host_id: targetHostId, agent_id: agentId, updated_at_ms: Date.now(),
    });
    setPrimarySelection(nextPrimary);
    orbitActions.setPrimaryRouterHostId(nextPrimary?.host_id ?? targetHostId);
    if (openAfter && agentId) {
      orbitActions.selectAgent(targetHostId, agentId);
      orbitActions.closeSettings();
    }
  };

  const hostDetail = useOrbitSelector((s) =>
    effectiveHostId ? s.hostDetails[effectiveHostId] : undefined,
  );

  const availableRouterModels = useMemo(() => {
    if (!hostDetail) return [];
    if (draft.provider === "acp") {
      const acpId = draft.acp_agent_id ?? "hermes";
      return hostDetail.acp_agents?.find((a) => a.spec.id === acpId)?.available_models ?? [];
    }
    return getCatalogForProvider(hostDetail.provider_catalogs ?? [], draft.provider).models;
  }, [hostDetail, draft.provider, draft.acp_agent_id]);

  const isHermes = draft.provider === "acp" && (draft.acp_agent_id ?? "hermes") === "hermes"
    && status?.host_capabilities?.hermes_installed && loadedHostRef.current === effectiveHostId;
  const currentRouterModel = status?.router_agent?.model ?? draft.model
    ?? (isHermes ? availableRouterModels.find((model) => model.is_default)?.id : null) ?? "";
  const hermesSpec = hostDetail?.acp_agents?.find((agent) => agent.spec.id === "hermes")?.spec;
  const activeSource = isHermes ? source ?? hermesSource(currentRouterModel) : "";
  const pickingModel = !!activeSource && activeSource !== hermesSource(currentRouterModel);
  const routerAgent = hostDetail?.agents.find((agent) => agent.agent_id === status?.router_agent?.agent_id)
    ?? status?.router_agent;
  const hermesBusy = isHermes && isAgentTurnBusy(routerAgent);

  useEffect(() => {
    if (isHermes && effectiveHostId) void orbitIpc.refreshAcpAgents(effectiveHostId).catch(() => {});
  }, [effectiveHostId, isHermes]);

  const routerModelOptions = useMemo(() => {
    const opts: { value: string; label: string }[] = activeSource || (isHermes && status.router_agent) ? [] : [
      { value: "", label: t("common.default") },
    ];
    const seen = new Set<string>([""]);
    const formatOptLabel = (m: { id: string; label?: string | null }) => {
      if (!isHermes) return m.label || m.id;
      const display = formatHermesModelDisplay(m);
      return !activeSource && display.shortSource
        ? `${display.name} · ${display.shortSource}`
        : display.name;
    };
    if (!pickingModel && currentRouterModel && !availableRouterModels.some((m) => m.id === currentRouterModel)) {
      opts.push({ value: currentRouterModel, label: formatOptLabel({ id: currentRouterModel }) });
      seen.add(currentRouterModel);
    }
    for (const m of availableRouterModels) {
      if (activeSource && hermesSource(m.id) !== activeSource) continue;
      if (!seen.has(m.id)) {
        opts.push({ value: m.id, label: formatOptLabel(m) });
        seen.add(m.id);
      }
    }
    return opts;
  }, [activeSource, availableRouterModels, currentRouterModel, isHermes, pickingModel, status?.router_agent, t]);

  const applyModelSwitch = async (nextModelRaw: string) => {
    if (!effectiveHostId || saving || loadedHostRef.current !== effectiveHostId) return;
    const request = ++requestRef.current;
    const nextModel = nextModelRaw.trim() || null;
    const savedBefore = status?.config ?? null;
    const draftBefore = draft;
    setSaving(true);
    setError(null);
    try {
      const snap = await orbitIpc.configurePersonalRouter(
        effectiveHostId,
        { ...(savedBefore ?? draftBefore), model: nextModel },
        Boolean(status?.router_agent?.agent_id || draftBefore.enabled),
      );
      if (request !== requestRef.current) return;
      setSource(null);
      setStatus(snap);
      setDraft(rebaseDraftOntoSnapshot(snap.config, savedBefore, draftBefore));
    } catch (err) {
      if (request === requestRef.current) setError(errorMessage(err));
    } finally {
      if (request === requestRef.current) setSaving(false);
    }
  };

  const applyEngineSwitch = async (value: string) => {
    if (!effectiveHostId) return;
    const provider: ProviderKind = value.startsWith("acp:") ? "acp" : (value as ProviderKind);
    const acpId = value.startsWith("acp:") ? value.slice(4) : null;
    const savedBefore = status?.config ?? null;
    const draftBefore = draft;
    setSaving(true); setError(null);
    try {
      const snap = await orbitIpc.configurePersonalRouter(effectiveHostId, {
        ...(savedBefore ?? draftBefore), enabled: true, provider, acp_agent_id: acpId, model: null, effort: null,
      }, true);
      loadedHostRef.current = effectiveHostId;
      setSource(null);
      setStatus(snap);
      setDraft(rebaseDraftOntoSnapshot(snap.config, savedBefore, draftBefore));
      if (snap.router_agent?.agent_id) await commitPrimarySelection(effectiveHostId, snap.router_agent.agent_id);
      void scanFleetHosts({ silent: true });
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setSaving(false);
    }
  };

  const handleSave = async (activate: boolean) => {
    if (!effectiveHostId) return;
    setSaving(true); setError(null);
    try {
      const snap = await orbitIpc.configurePersonalRouter(
        effectiveHostId,
        { ...draft, enabled: activate ? true : draft.enabled },
        activate,
        webhookSecretDraft.trim() || undefined,
      );
      loadedHostRef.current = effectiveHostId;
      setStatus(snap);
      setDraft(snap.config);
      setWebhookSecretDraft("");
      if (activate && snap.router_agent?.agent_id) await commitPrimarySelection(effectiveHostId, snap.router_agent.agent_id, true);
      void scanFleetHosts({ silent: true });
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setSaving(false);
    }
  };

  const handleSelectPrimaryHost = async (target: RouterHostCapabilities) => {
    const isPrimary = primarySelection?.host_id === target.host_id;
    if (isPrimary && target.active_router_agent_id) {
      orbitActions.selectAgent(target.host_id, target.active_router_agent_id);
      orbitActions.closeSettings();
      return;
    }
    setActivatingHostId(target.host_id); setError(null);
    try {
      const existingSnap = await orbitIpc.getPersonalRouterStatus(target.host_id);
      const existing = existingSnap.config;
      if (isPrimary && existing.enabled && existingSnap.router_agent?.agent_id) {
        orbitActions.selectAgent(target.host_id, existingSnap.router_agent.agent_id);
        orbitActions.closeSettings();
        return;
      }
      const useFallbackProvider =
        !target.hermes_installed && !existing.enabled && !existing.router_agent_id &&
        existing.provider === "acp" && (existing.acp_agent_id ?? "hermes") === "hermes";
      const snap = await orbitIpc.configurePersonalRouter(target.host_id, {
        ...existing,
        enabled: true,
        router_agent_id: existing.router_agent_id ?? target.active_router_agent_id ?? null,
        provider: useFallbackProvider ? (target.available_providers[0] ?? "claude_code") : existing.provider,
        acp_agent_id: useFallbackProvider ? null : (existing.acp_agent_id ?? null),
      }, true);
      setStatus(snap);
      setDraft(snap.config);
      await commitPrimarySelection(target.host_id, snap.router_agent?.agent_id ?? target.active_router_agent_id ?? null, Boolean(snap.router_agent?.agent_id));
      void scanFleetHosts();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setActivatingHostId(null);
    }
  };

  const engine = draft.provider === "acp" ? `acp:${draft.acp_agent_id ?? "hermes"}` : draft.provider;
  const engines = [
    { value: "acp:hermes", label: "Hermes" },
    { value: "claude_code", label: "Claude Code" },
    { value: "codex", label: "OpenAI Codex" },
    { value: "antigravity", label: "Antigravity (agy)" },
  ];
  if (!engines.some((o) => o.value === engine)) engines.push({ value: engine, label: engine });
  const pending = saving || loading || Boolean(activatingHostId);
  const pendingEngineLabel = engines.find((o) => o.value === pendingEngine)?.label ?? pendingEngine ?? "";

  return (
    <SettingGroup
      title={t("settings.navPersonalRouter")}
      action={
        effectiveHostId && status?.router_agent?.agent_id ? (
          <Button
            size="sm"
            variant="outline"
            disabled={pending}
            onClick={() => {
              if (status.router_agent?.agent_id) {
                orbitActions.selectAgent(effectiveHostId, status.router_agent.agent_id);
                orbitActions.closeSettings();
              }
            }}
          >
            <Bot />
            {t("settings.personalAgentOpenSession")}
          </Button>
        ) : undefined
      }
    >
      <div className="flex flex-col gap-3">
        <p className="text-ink-secondary text-[13px]">{t("settings.personalAgentDesc")}</p>
        <SettingErrorBanner message={error} onRetry={() => void scanFleetHosts()} className="p-3" />
        <SettingCard settingId="settings.personalAgentChooseHost">
          {!fleetHosts.length && (
            <p className="text-ink-muted px-4 py-3 text-[13px]">{t(discovering ? "common.loading" : "settings.personalAgentNoHosts")}</p>
          )}
          {fleetHosts.map((host) => {
            const primary = primarySelection?.host_id === host.host_id;
            const capabilities = [
              t(host.is_local ? "common.local" : "common.remote"),
              host.hermes_installed && `Hermes ${formatHermesVersion(host.hermes_version)}`,
              host.hermes_has_existing_memory && "~/.hermes/memories",
              host.hermes_gateway_running && t("settings.agentGatewayActive"),
              host.recommendation_reason,
            ].filter(Boolean).join(" · ");
            return (
              <SettingResourceRow
                key={host.host_id}
                icon={<Server className={cn("size-[15px]", host.online ? "text-ink-secondary" : "text-ink-faint")} />}
                title={host.host_name}
                description={capabilities}
                status={primary ? t("settings.personalAgentActiveBadge") : t(host.online ? "common.online" : "common.offline")}
                action={
                  <Button size="sm" variant="outline" disabled={!host.online || pending} onClick={() => void handleSelectPrimaryHost(host)}>
                    {t(activatingHostId === host.host_id ? "settings.personalAgentActivating" : primary && host.active_router_agent_id ? "settings.personalAgentOpenAction" : "settings.personalAgentUseAction")}
                  </Button>
                }
              />
            );
          })}
        </SettingCard>

        {effectiveHostId && (
          <>
            <SettingCard>
              <SettingSelectRow
                settingId="settings.personalAgentEngineLabel"
                title={t("settings.personalAgentEngineLabel")}
                description={t("settings.personalAgentEngineHint")}
                disabled={pending || !status}
                value={engine}
                options={engines}
                onChange={(val) => {
                  if (status?.router_agent?.agent_id) setPendingEngine(val);
                  else void applyEngineSwitch(val);
                }}
              />
              {isHermes && (
                <SettingRow settingId="settings.hermesSource" title={t("settings.hermesSource")}
                  description={t("settings.hermesSourceHint")}>
                  <HermesSourceSelect key={effectiveHostId} hostId={effectiveHostId}
                    value={activeSource} onChange={setSource} disabled={pending} models={availableRouterModels}
                    spec={hermesSpec} />
                </SettingRow>
              )}
              {(isHermes || routerModelOptions.length > 1) && (
                <SettingSelectRow
                  settingId="settings.personalAgentModelLabel"
                  title={t("settings.personalAgentModelLabel")}
                  description={t(hermesBusy ? "settings.hermesBusy" : "settings.personalAgentModelHint")}
                  disabled={pending || !status || hermesBusy || !routerModelOptions.length}
                  placeholder={t(routerModelOptions.length ? "settings.hermesChoose" : "settings.hermesPending")}
                  value={pickingModel ? null : currentRouterModel}
                  options={routerModelOptions}
                  onChange={(val) => void applyModelSwitch(val)}
                />
              )}
            </SettingCard>
            <details className="group/router border-border-subtle bg-surface-raised overflow-hidden rounded-xl border">
              <summary
                data-setting-id="settings.personalAgentAdvancedOptions"
                className={cn("flex cursor-pointer list-none items-center justify-between gap-2 px-4 py-3 text-[13px] font-medium [&::-webkit-details-marker]:hidden", SETTING_INTERACTIVE_ROW_CLASS)}
              >
                {t("settings.personalAgentAdvancedOptions")}
                <ChevronRight className="text-ink-muted size-[14px] group-open/router:rotate-90" />
              </summary>
              <fieldset disabled={pending || !status} className="border-border-subtle flex flex-col gap-3 border-t px-4 py-3">
                <SettingSelectRow<RouterScope>
                  title={t("settings.personalAgentScopeLabel")}
                  disabled={pending || !status}
                  value={draft.scope}
                  options={[
                    { value: "global_fleet", label: t("settings.agentFleetScope") },
                    { value: "local_host_only", label: t("settings.agentLocalScope") },
                  ]}
                  onChange={(scope) => setDraft((d) => ({ ...d, scope }))}
                />
                <SettingSelectRow<RouterPreReviewMode>
                  title={t("settings.personalAgentGuardianLabel")}
                  disabled={pending || !status}
                  value={draft.pre_review_mode}
                  options={[
                    { value: "medium_risk_only", label: t("settings.agentReviewMedium") },
                    { value: "assist_only", label: t("settings.agentAssistOnly") },
                    { value: "disabled", label: t("settings.agentReviewDisabled") },
                  ]}
                  onChange={(pre_review_mode) => setDraft((d) => ({ ...d, pre_review_mode }))}
                />
                <SettingToggleRow
                  title={t("settings.personalAgentShareHermesMemory")}
                  disabled={pending || !status}
                  checked={draft.share_host_hermes_memory}
                  onChange={(share_host_hermes_memory) => setDraft((d) => ({ ...d, share_host_hermes_memory }))}
                />
                <SettingTextareaField
                  id="router-discipline"
                  label={t("settings.personalAgentCustomDiscipline")}
                  rows={3}
                  value={draft.soul_prompt_override ?? ""}
                  onChange={(v) => setDraft((d) => ({ ...d, soul_prompt_override: v || null }))}
                />
                <SettingTextField
                  id="router-webhook"
                  label={t("settings.personalAgentWebhookUrl")}
                  type="url"
                  value={draft.external_webhook_url ?? ""}
                  placeholder="http://127.0.0.1:8642/webhooks/orbit"
                  onChange={(v) => setDraft((d) => ({ ...d, external_webhook_url: v || null }))}
                />
                <SettingTextField
                  id="router-secret"
                  label={t("settings.personalAgentWebhookSecret")}
                  type="password"
                  autoComplete="new-password"
                  value={webhookSecretDraft}
                  placeholder={draft.has_external_webhook_secret ? "••••••••" : undefined}
                  onChange={setWebhookSecretDraft}
                />
                <div className="flex flex-wrap gap-2">
                  <Button size="sm" onClick={() => void handleSave(false)}>{t("settings.personalAgentSavePolicy")}</Button>
                  <Button
                    variant="outline"
                    size="sm"
                    onClick={async () => {
                      try { setBridgeBundle(await orbitIpc.exportHermesBridgeConfig(effectiveHostId)); }
                      catch (err) { setError(errorMessage(err)); }
                    }}
                  >
                    <ExternalLink />
                    {t("settings.personalAgentExportBridge")}
                  </Button>
                </div>
                {bridgeBundle && (
                  <div className="bg-surface-recessed flex flex-col gap-3 rounded-lg p-3">
                    <div className="text-[13px] font-medium">{bridgeBundle.host_name} · ~/.hermes/config.yaml</div>
                    {[
                      { key: "mcp", title: "Streamable HTTP MCP", body: bridgeBundle.mcp_yaml_snippet },
                      { key: "toolset", title: "ACP", body: bridgeBundle.acp_toolset_yaml_snippet },
                    ].map((item) => (
                      <div key={item.key}>
                        <div className="flex items-center justify-between text-[11px]">
                          <span>{item.title}</span>
                          <Button size="icon-sm" variant="ghost" aria-label={t("common.copy")} onClick={() => void copy(item.body, item.key)}>
                            {copiedKey === item.key ? <Check /> : <Copy />}
                          </Button>
                        </div>
                        <pre className="orbit-native-scroll overflow-x-auto font-mono text-[11px]">{item.body}</pre>
                      </div>
                    ))}
                  </div>
                )}
              </fieldset>
            </details>
          </>
        )}
      </div>

      <ConfirmDialog
        open={pendingEngine !== null}
        onOpenChange={(open) => { if (!open) setPendingEngine(null); }}
        title={t("settings.personalAgentSwitchConfirmTitle", { engine: pendingEngineLabel })}
        description={t("settings.personalAgentSwitchConfirmBody")}
        detail={hasUnsavedPolicyEdits(draft, status?.config) ? t("settings.personalAgentSwitchConfirmDraftKept") : undefined}
        confirmLabel={t("settings.personalAgentSwitchConfirmAction")}
        tone="danger"
        defaultAction="cancel"
        onConfirm={async () => { if (pendingEngine !== null) await applyEngineSwitch(pendingEngine); }}
      />
    </SettingGroup>
  );
});
