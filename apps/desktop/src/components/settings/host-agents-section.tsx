import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Plus, RefreshCw, RotateCcw, Trash2 } from "lucide-react";
import { HostAcpSection } from "./host-acp-section";
import { HostPersonalRouterSection } from "./host-personal-router-section";
import {
  SettingCard,
  SettingDrawer,
  SettingGroup,
  SettingResourceRow,
  SettingRow,
  SettingPageHeader,
  SettingSelect,
  ToggleSwitch,
} from "./settings-primitives";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { ProviderIcon } from "@/components/ui/provider-icons";
import { useI18n } from "@/lib/i18n";
import {
  PROVIDER_LIST,
  orbitIpc,
  formatProviderLabel,
  type AgentProfile,
  type OrchestrationConfig,
  type ProviderKind,
  type TaskRoutingPolicy,
  type TaskRoutingPolicySnapshotView,
  type TaskRoutingPreset,
} from "@/lib/orbit-ipc";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { cn } from "@/lib/utils";

function ProfileEditor({
  hostId,
  profile,
  initialProvider,
  close,
}: {
  hostId: string;
  profile: AgentProfile | null;
  initialProvider: ProviderKind;
  close: () => void;
}) {
  const { t } = useI18n();
  const draftMode = useOrbitSelector((s) => s.draftMode);
  const initialMode =
    draftMode === "default" ||
    draftMode === "auto" ||
    draftMode === "accept_edits" ||
    draftMode === "full_access"
      ? draftMode
      : "accept_edits";
  const [draft, setDraft] = useState<AgentProfile>(
    () =>
      profile ?? {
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
      },
  );
  const [open, setOpen] = useState(true);
  const [tools, setTools] = useState(draft.mcp_policy.disabled_tools.join(", "));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");
  function patch(change: Partial<AgentProfile>) {
    setDraft((previous) => ({ ...previous, ...change }));
  }
  const providerOptions = PROVIDER_LIST.map((provider) => ({
    value: provider.id,
    label: provider.label,
  }));
  if (!providerOptions.some((option) => option.value === draft.provider))
    providerOptions.push({ value: draft.provider, label: draft.acp_agent_id || draft.provider });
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
        mcp_policy: {
          ...draft.mcp_policy,
          disabled_tools: tools
            .split(",")
            .map((name) => name.trim())
            .filter(Boolean),
        },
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
      onOpenChange={(next) => {
        if (!saving) setOpen(next);
      }}
      onOpenChangeComplete={(visible) => {
        if (!visible) close();
      }}
      title={t(profile ? "settings.agentEditProfile" : "settings.agentNewProfile")}
    >
      <form
        className="grid gap-4"
        onSubmit={(event) => {
          event.preventDefault();
          void save();
        }}
      >
        <Field>
          <FieldLabel htmlFor="profile-name">{t("settings.agentName")}</FieldLabel>
          <Input
            id="profile-name"
            autoFocus
            required
            value={draft.name}
            onChange={(event) => patch({ name: event.target.value })}
          />
        </Field>
        <Field>
          <FieldLabel>{t("im.defaultProvider")}</FieldLabel>
          <SettingSelect
            align="start"
            ariaLabel={t("im.defaultProvider")}
            value={draft.provider}
            options={providerOptions}
            onChange={(provider) =>
              patch({ provider, acp_agent_id: provider === "acp" ? draft.acp_agent_id : null })
            }
          />
        </Field>
        <Field>
          <FieldLabel htmlFor="profile-model">{t("settings.agentModel")}</FieldLabel>
          <Input
            id="profile-model"
            value={draft.model ?? ""}
            onChange={(event) => patch({ model: event.target.value })}
          />
        </Field>
        <Field>
          <FieldLabel>{t("composer.accessPermissions")}</FieldLabel>
          <SettingSelect
            align="start"
            ariaLabel={t("composer.accessPermissions")}
            value={typeof draft.mode === "string" ? draft.mode : null}
            placeholder={t("settings.agentCustomMode")}
            options={modeOptions}
            onChange={(mode) => patch({ mode })}
          />
        </Field>
        <Field>
          <FieldLabel htmlFor="profile-role">{t("settings.agentWhen")}</FieldLabel>
          <Input
            id="profile-role"
            value={draft.when_to_use}
            onChange={(event) => patch({ when_to_use: event.target.value })}
          />
        </Field>
        <Field>
          <FieldLabel htmlFor="profile-prompt">{t("settings.agentPrompt")}</FieldLabel>
          <Textarea
            id="profile-prompt"
            value={draft.system_prompt_append ?? ""}
            onChange={(event) => patch({ system_prompt_append: event.target.value || null })}
          />
        </Field>
        <Field>
          <FieldLabel htmlFor="profile-tools">{t("settings.agentDisabledTools")}</FieldLabel>
          <Input id="profile-tools" value={tools} onChange={(event) => setTools(event.target.value)} />
        </Field>
        <SettingCard>
          <SettingRow title={t("settings.agentMcpInjector")}>
            <ToggleSwitch
              ariaLabel={t("settings.agentMcpInjector")}
              checked={draft.mcp_policy.enabled}
              onChange={(enabled) => patch({ mcp_policy: { ...draft.mcp_policy, enabled } })}
            />
          </SettingRow>
          <SettingRow title={t("settings.agentFast")}>
            <ToggleSwitch
              ariaLabel={t("settings.agentFast")}
              checked={!!draft.fast_mode}
              onChange={(fast_mode) => patch({ fast_mode })}
            />
          </SettingRow>
        </SettingCard>
        {error && (
          <p role="alert" className="text-signal-danger">
            {error}
          </p>
        )}
        <div className="flex justify-end gap-2">
          <Button type="button" variant="outline" disabled={saving} onClick={() => setOpen(false)}>
            {t("common.cancel")}
          </Button>
          <Button type="submit" disabled={saving || !draft.name.trim()}>
            {t("common.save")}
          </Button>
        </div>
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
        <Button
          className="self-start"
          size="sm"
          variant="outline"
          onClick={() => orbitActions.openSettings("add_host")}
        >
          {t("settings.connectHost")}
        </Button>
      )}
      <HostPersonalRouterSection />
    </div>
  );
}

const EMPTY_PROVIDERS: readonly ProviderKind[] = [];
const EMPTY_PROFILES: readonly AgentProfile[] = [];

const HostAgentControls = memo(function HostAgentControls({ hostId }: { hostId: string }) {
  const { t } = useI18n();
  const available = useOrbitSelector(
    (s) =>
      s.hostDetails[hostId]?.host.available_providers ??
      s.fleet.hosts.find((card) => card.host_id === hostId)?.available_providers ??
      EMPTY_PROVIDERS,
  );
  const config = useOrbitSelector((s) => s.hostDetails[hostId]?.orchestration_config);
  const awake = useOrbitSelector((s) => s.hostDetails[hostId]?.keep_awake_status);
  const profiles = useOrbitSelector((s) => s.hostDetails[hostId]?.profiles ?? EMPTY_PROFILES);
  const providerCatalogs = useOrbitSelector((s) => s.hostDetails[hostId]?.provider_catalogs);
  const [showAll, setShowAll] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const [pendingConfig, setPendingConfig] = useState<OrchestrationConfig | null>(null);
  const updateSeqRef = useRef(0);
  const [editor, setEditor] = useState<AgentProfile | "new" | null>(null);
  const [deleting, setDeleting] = useState<AgentProfile | null>(null);
  const [routingSnap, setRoutingSnap] = useState<TaskRoutingPolicySnapshotView | null>(null);
  const [routingBusy, setRoutingBusy] = useState(false);

  const loadRouting = useCallback(async (targetHostId: string) => {
    try {
      const snap = await orbitIpc.getTaskRoutingPolicy(targetHostId);
      setRoutingSnap(snap);
    } catch {
      // Routing controls remain hidden on legacy daemons.
    }
  }, []);

  useEffect(() => {
    setRoutingSnap(null);
    void loadRouting(hostId);
  }, [hostId, loadRouting]);

  const applyRoutingPolicy = useCallback(
    async (nextPolicy: TaskRoutingPolicy) => {
      if (routingBusy) return;
      setRoutingBusy(true);
      try {
        const snap = await orbitIpc.updateTaskRoutingPolicy(hostId, nextPolicy);
        setRoutingSnap(snap);
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        setRoutingBusy(false);
      }
    },
    [hostId, routingBusy],
  );
  const installed = useMemo(
    () => PROVIDER_LIST.filter((provider) => available.includes(provider.id)),
    [available],
  );
  const effectiveConfig = pendingConfig ?? config;

  async function refresh() {
    setRefreshing(true);
    try {
      await orbitIpc.refreshProviderModels(hostId, true);
    } catch (error) {
      orbitActions.showToast(String(error));
    } finally {
      setRefreshing(false);
    }
  }
  async function update(patch: Partial<OrchestrationConfig>) {
    if (!effectiveConfig) return;
    const nextConfig: OrchestrationConfig = { ...effectiveConfig, ...patch };
    const seq = ++updateSeqRef.current;
    setPendingConfig(nextConfig);
    try {
      await orbitIpc.updateOrchestrationConfig(hostId, nextConfig);
    } catch (error) {
      orbitActions.showToast(String(error));
    } finally {
      if (updateSeqRef.current === seq) {
        setPendingConfig(null);
      }
    }
  }
  const idleTimeoutSecs = effectiveConfig?.idle_timeout_secs ?? 1800;
  const idleTimeoutOptions = useMemo(
    () =>
      [...new Set([600, 1200, 1800, 3600, idleTimeoutSecs])]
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
          <Button size="sm" variant="outline" disabled={refreshing} onClick={() => void refresh()}>
            <RefreshCw className={cn(refreshing && "animate-spin")} />
            {t("settings.agentRefreshModels")}
          </Button>
        }
      >
        <SettingCard>
          {(showAll || !installed.length ? PROVIDER_LIST : installed).map((provider) => {
            const count =
              providerCatalogs?.find((catalog) => catalog.provider === provider.id)?.models
                .length ?? 0;
            return (
              <SettingResourceRow
                key={provider.id}
                icon={<ProviderIcon provider={provider.id} className="size-4" />}
                title={provider.label}
                description={provider.bin}
                status={
                  available.includes(provider.id)
                    ? count
                      ? t("settings.agentModelCount", { count })
                      : t("settings.agentInstalled")
                    : t("settings.agentNotInstalled")
                }
              />
            );
          })}
          {installed.length > 0 && installed.length < PROVIDER_LIST.length && (
            <Button variant="ghost" className="w-full" onClick={() => setShowAll((value) => !value)}>
              {t(showAll ? "common.hide" : "settings.agentShowAll")}
            </Button>
          )}
        </SettingCard>
      </SettingGroup>
      <SettingGroup title={t("settings.subTabProvidersRuntime")}>
        <SettingCard>
          <SettingRow
            settingId="settings.agentMcpInjector"
            title={t("settings.agentMcpInjector")}
            description={t("settings.agentMcpDesc")}
          >
            <ToggleSwitch
              ariaLabel={t("settings.agentMcpInjector")}
              disabled={runtimeDisabled}
              checked={effectiveConfig?.mcp_inject_enabled ?? true}
              onChange={(mcp_inject_enabled) => void update({ mcp_inject_enabled })}
            />
          </SettingRow>
          <SettingRow
            settingId="settings.agentKeepAwake"
            title={t("settings.agentKeepAwake")}
            description={
              awake?.active
                ? t("settings.agentAwakeActive", { count: awake.active_agents })
                : t("settings.agentAwakeDesc")
            }
          >
            <ToggleSwitch
              ariaLabel={t("settings.agentKeepAwake")}
              disabled={runtimeDisabled}
              checked={effectiveConfig?.keep_awake_while_running ?? true}
              onChange={(keep_awake_while_running) => void update({ keep_awake_while_running })}
            />
          </SettingRow>
          <SettingRow
            settingId="settings.agentIdleCleanup"
            title={t("settings.agentIdleCleanup")}
            description={t("settings.agentIdleDesc")}
          >
            <div className="flex items-center gap-2">
              <SettingSelect
                size="sm"
                value={idleTimeoutSecs}
                disabled={runtimeDisabled || !effectiveConfig?.idle_cleanup_enabled}
                ariaLabel={t("settings.agentIdleCleanup")}
                options={idleTimeoutOptions}
                onChange={(idle_timeout_secs) => void update({ idle_timeout_secs })}
              />
              <ToggleSwitch
                disabled={runtimeDisabled}
                checked={effectiveConfig?.idle_cleanup_enabled ?? true}
                ariaLabel={t("settings.agentIdleCleanup")}
                onChange={(idle_cleanup_enabled) => void update({ idle_cleanup_enabled })}
              />
            </div>
          </SettingRow>
          <SettingRow
            settingId="settings.agentAutoResume"
            title={t("settings.agentAutoResume")}
            description={t("settings.agentResumeDesc")}
          >
            <ToggleSwitch
              ariaLabel={t("settings.agentAutoResume")}
              disabled={runtimeDisabled}
              checked={effectiveConfig?.resume_on_startup ?? false}
              onChange={(resume_on_startup) => void update({ resume_on_startup })}
            />
          </SettingRow>
        </SettingCard>
      </SettingGroup>
      {routingSnap && (
        <SettingGroup
          title={t("settings.taskRoutingTitle")}
          settingId="settings.taskRouting"
          action={
            <div className="flex items-center gap-2">
              <span className="text-ink-faint font-mono text-[11px] tabular-nums">
                {t("settings.taskRoutingReadiness", {
                  providers: String(routingSnap.ready_provider_count),
                  families: String(routingSnap.distinct_family_count),
                })}
              </span>
              <Button
                type="button"
                size="xs"
                variant="outline"
                disabled={routingBusy}
                onClick={() =>
                  void applyRoutingPolicy({
                    ...routingSnap.policy,
                    enabled: true,
                    preset: "auto_zero_config",
                    role_rules: [],
                  })
                }
              >
                <RotateCcw data-icon="inline-start" />
                {t("settings.taskRoutingReset")}
              </Button>
            </div>
          }
        >
          <SettingCard>
            <SettingRow
              title={t("settings.taskRoutingEnabled")}
              description={t("settings.taskRoutingEnabledDesc")}
              settingId="settings.taskRouting.enabled"
            >
              <ToggleSwitch
                checked={routingSnap.policy.enabled}
                disabled={routingBusy}
                onChange={(enabled) =>
                  void applyRoutingPolicy({
                    ...routingSnap.policy,
                    enabled,
                  })
                }
              />
            </SettingRow>
            <SettingRow
              title={t("settings.taskRoutingPreset")}
              description={t("settings.taskRoutingPresetDesc")}
              settingId="settings.taskRouting.preset"
            >
              <SettingSelect<TaskRoutingPreset>
                value={routingSnap.policy.preset}
                options={[
                  { value: "auto_zero_config", label: t("settings.routingPresetAuto") },
                  { value: "quality_first", label: t("settings.routingPresetQuality") },
                  { value: "cost_saver", label: t("settings.routingPresetCost") },
                  { value: "custom", label: t("settings.routingPresetCustom") },
                ]}
                onChange={(preset) =>
                  void applyRoutingPolicy({
                    ...routingSnap.policy,
                    preset,
                  })
                }
              />
            </SettingRow>
            {routingSnap.effective_routes.map((route) => {
              const matchingRule = routingSnap.policy.role_rules.find(
                (r) => r.role === route.role,
              );
              const overrideValue =
                routingSnap.policy.preset === "custom" &&
                matchingRule &&
                matchingRule.preferred_providers.length === 1
                  ? matchingRule.preferred_providers[0]
                  : "__auto__";
              return (
                <div
                  key={route.role}
                  className="flex flex-wrap items-center justify-between gap-2 px-4 py-2.5"
                >
                  <div className="min-w-0 flex-1">
                    <div className="flex flex-wrap items-center gap-1.5">
                      <span className="text-ink-primary text-[13px] font-medium">
                        {route.role_label}
                      </span>
                      {route.fan_out_count > 1 && (
                        <Badge variant="secondary" className="font-mono text-[10px] tabular-nums">
                          {route.fan_out_count}×
                        </Badge>
                      )}
                      {route.prefer_distinct_family && (
                        <Badge variant="outline" className="text-[10px]">
                          {t("settings.routingDistinctFamily")}
                        </Badge>
                      )}
                    </div>
                    <div className="text-ink-muted mt-0.5 truncate font-mono text-[11px]">
                      {route.resolved_provider
                        ? formatProviderLabel(route.resolved_provider)
                        : t("settings.routingParentSelf")}
                      {route.resolved_model ? ` · ${route.resolved_model}` : ""}
                      {route.effort ? ` · ${route.effort}` : ""}
                    </div>
                  </div>
                  <SettingSelect<string>
                    align="end"
                    value={overrideValue}
                    options={[
                      { value: "__auto__", label: t("settings.routingAuto") },
                      ...PROVIDER_LIST.map((p) => ({ value: p.id, label: p.label })),
                    ]}
                    onChange={(choice) => {
                      const nextRules = [...routingSnap.policy.role_rules];
                      const idx = nextRules.findIndex((r) => r.role === route.role);
                      const preferred = choice === "__auto__" ? [] : [choice as ProviderKind];
                      if (idx >= 0) {
                        nextRules[idx] = {
                          ...nextRules[idx],
                          preferred_providers: preferred,
                        };
                      } else {
                        nextRules.push({
                          role: route.role,
                          enabled: true,
                          preferred_providers: preferred,
                          preferred_models: [],
                          effort: route.effort,
                          mode: route.mode,
                          prefer_distinct_family: route.prefer_distinct_family,
                          fan_out: route.fan_out_count,
                          fallback_to_parent: true,
                        });
                      }
                      void applyRoutingPolicy({
                        ...routingSnap.policy,
                        preset: "custom",
                        role_rules: nextRules,
                      });
                    }}
                  />
                </div>
              );
            })}
          </SettingCard>
        </SettingGroup>
      )}
      <HostAcpSection hostId={hostId} />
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
          {!profiles.length && (
            <p className="px-4 py-3 text-[13px] text-ink-secondary">{t("settings.agentNoProfiles")}</p>
          )}
          {profiles.map((profile) => (
            <SettingResourceRow
              key={profile.profile_id}
              icon={<ProviderIcon provider={profile.provider} className="size-4" />}
              title={profile.name}
              description={profile.when_to_use}
              status={[profile.model, profile.fast_mode && t("settings.agentFast")]
                .filter(Boolean)
                .join(" · ")}
              onClick={() => setEditor(profile)}
              action={
                <Button
                  variant="ghost"
                  size="icon-sm"
                  aria-label={t("settings.agentDeleteProfile", { name: profile.name })}
                  onClick={() => setDeleting(profile)}
                >
                  <Trash2 />
                </Button>
              }
            />
          ))}
        </SettingCard>
      </SettingGroup>
      {editor && (
        <ProfileEditor
          profile={editor === "new" ? null : editor}
          initialProvider={installed[0]?.id ?? "claude_code"}
          hostId={hostId}
          close={() => setEditor(null)}
        />
      )}
      <ConfirmDialog
        open={!!deleting}
        onOpenChange={(open) => {
          if (!open) setDeleting(null);
        }}
        title={t("settings.agentDeleteProfile", { name: deleting?.name ?? "" })}
        description={t("settings.agentDeleteProfileDesc")}
        confirmLabel={t("common.delete")}
        tone="danger"
        onConfirm={async () => {
          if (deleting) await orbitIpc.deleteProfile(hostId, deleting.profile_id);
        }}
      />
    </div>
  );
});
