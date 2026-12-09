import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Check, ChevronRight, Copy, Pencil, Play, Plus, RefreshCw, Trash2, Webhook } from "lucide-react";
import {
  formatProviderLabel,
  type EventTriggerDelivery,
  type EventTriggerRecord,
  type ProviderKind,
  type TriggerDispatchTarget,
  type TriggerSourceKind,
  type UpsertEventTriggerRequest,
} from "@/lib/orbit-ipc";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldGroup, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { SimpleTooltip } from "@/components/ui/overlays";
import {
  SettingSelectField,
  SettingTextField,
  SettingTextareaField,
  ToggleSwitch,
  useCopyFeedback,
  type SettingSelectOption,
} from "@/components/settings/settings-primitives";
import {
  AUTOMATION_CARD_CLASS,
  AUTOMATION_ROW_CLASS,
  AutomationFormDialog,
  AutomationSection,
  InlineDeleteConfirm,
  OpenAgentButton,
  PERMISSION_OPTIONS,
  RowIconAction,
  buildProjectOptions,
  buildProviderOptions,
  shortWorkspaceName,
  toDefaultSimpleMode,
  type ProjectChoice,
  type SimpleSessionMode,
} from "@/components/automations/automation-primitives";
import { useI18n } from "@/lib/i18n";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { cn, formatRelativeTime, splitCommaList } from "@/lib/utils";

interface AgentChoice {
  agent_id: string;
  title: string;
  cwd: string;
}

interface EventTriggersSectionProps {
  hostId: string | null;
  availableProviders: ProviderKind[];
  activeAgents: AgentChoice[];
  hostProjects: ProjectChoice[];
  defaultCwd: string;
  defaultProvider: ProviderKind;
}

const SOURCE_META: Record<
  TriggerSourceKind,
  { label: string; desc: string; badgeClass: string; defaultPrompt: string; defaultFilter: string }
> = {
  github: {
    label: "GitHub",
    desc: "HMAC-SHA256 webhook + PR polling",
    badgeClass: "bg-foreground/8 text-foreground/85 border-border/75",
    defaultPrompt: "Handle GitHub {{event}} on {{repo}} by {{actor}}.\nTitle: {{title}}\nURL: {{url}}\n\n{{body}}",
    defaultFilter: "pull_request.opened, pull_request.synchronize",
  },
  slack: {
    label: "Slack",
    desc: "v0 signature + 5m replay window",
    badgeClass: "bg-violet-500/10 text-violet-600 dark:text-violet-300 border-violet-500/20",
    defaultPrompt: "Respond to Slack {{event}} in {{repo}} from {{actor}}:\n\n{{body}}",
    defaultFilter: "app_mention",
  },
  linear: {
    label: "Linear",
    desc: "Linear-Signature HMAC-SHA256",
    badgeClass: "bg-sky-500/10 text-sky-600 dark:text-sky-300 border-sky-500/20",
    defaultPrompt: "Triage Linear {{event}} ({{repo}}) by {{actor}}.\nTitle: {{title}}\nURL: {{url}}\n\n{{body}}",
    defaultFilter: "Issue.create",
  },
  generic_webhook: {
    label: "Webhook",
    desc: "HMAC-SHA256 or Bearer token",
    badgeClass: "bg-amber-500/10 text-amber-700 dark:text-amber-300 border-amber-500/20",
    defaultPrompt: "Process webhook event `{{event}}`:\nTitle: {{title}}\n\n{{body}}",
    defaultFilter: "",
  },
};

const SOURCE_OPTIONS: SettingSelectOption<TriggerSourceKind>[] = (
  Object.keys(SOURCE_META) as TriggerSourceKind[]
).map((value) => ({ value, label: SOURCE_META[value].label, description: SOURCE_META[value].desc }));

const TARGET_KIND_OPTIONS: SettingSelectOption<"spawn_workspace_agent" | "existing_agent">[] = [
  { value: "spawn_workspace_agent", label: "Spawn workspace agent", description: "Start a fresh session in a project directory" },
  { value: "existing_agent", label: "Existing agent", description: "Queue event prompt into an active session" },
];

function deliveryStatusClass(status: string): string {
  if (status === "dispatched") return "bg-emerald-500/12 text-emerald-600 dark:text-emerald-400";
  if (status === "rejected_signature" || status === "rate_limited" || status === "error") {
    return "bg-rose-500/12 text-rose-600 dark:text-rose-400";
  }
  return "bg-muted/80 text-muted-foreground";
}

function buildSampleTestEvent(trigger: EventTriggerRecord): {
  eventType: string;
  payload: Record<string, unknown>;
} {
  const firstFilter = trigger.event_filters.find((f) => f.trim() && f.trim() !== "*");
  const cleanFilter = firstFilter?.replace(/\.\*$/, ".opened") ?? null;
  if (trigger.source === "github") {
    const repo = trigger.github_poll?.repo || "owner/repo";
    return {
      eventType: cleanFilter ?? "pull_request.opened",
      payload: {
        action: "opened",
        pull_request: { title: "Sample pull request verification", body: "Triggered via Orbit Event Trigger test.", html_url: `https://github.com/${repo}/pull/1` },
        sender: { login: "orbit-test" },
        repository: { full_name: repo },
      },
    };
  }
  if (trigger.source === "slack") {
    const eventType = cleanFilter ?? "app_mention";
    return {
      eventType,
      payload: { type: "event_callback", event: { type: eventType, user: "U_TEST", channel: "C_ENG", text: "@orbit Please check the latest staging status." } },
    };
  }
  if (trigger.source === "linear") {
    return {
      eventType: cleanFilter ?? "Issue.create",
      payload: {
        type: "Issue",
        action: "create",
        url: "https://linear.app/team/issue/ENG-1",
        actor: { name: "orbit-test" },
        data: { title: "Sample Linear issue", description: "Triggered via Orbit Event Trigger test.", team: { key: "ENG" } },
      },
    };
  }
  const eventType = cleanFilter ?? "webhook.test";
  return {
    eventType,
    payload: { event: eventType, title: "Sample webhook event", body: "Triggered via Orbit Event Trigger test.", actor: "orbit-test" },
  };
}

interface TriggerFormDraft {
  name: string;
  source: TriggerSourceKind;
  eventFiltersText: string;
  secret: string;
  keepExistingSecret: boolean;
  enabled: boolean;
  targetKind: "spawn_workspace_agent" | "existing_agent";
  targetAgentId: string;
  targetCwd: string;
  targetProvider: ProviderKind;
  targetModel: string;
  targetMode: SimpleSessionMode;
  promptTemplate: string;
  pollEnabled: boolean;
  pollRepo: string;
  pollIntervalSecs: string;
  pollWatchPrs: boolean;
  pollWatchIssues: boolean;
  pollWatchCi: boolean;
  githubToken: string;
  keepExistingToken: boolean;
}

function emptyTriggerDraft(
  hostProjects: ProjectChoice[],
  activeAgents: AgentChoice[],
  defaultCwd: string,
  defaultProvider: ProviderKind,
  defaultMode: SimpleSessionMode,
): TriggerFormDraft {
  return {
    name: "",
    source: "github",
    eventFiltersText: SOURCE_META.github.defaultFilter,
    secret: "",
    keepExistingSecret: false,
    enabled: true,
    targetKind: hostProjects.length > 0 ? "spawn_workspace_agent" : "existing_agent",
    targetAgentId: activeAgents[0]?.agent_id ?? "",
    targetCwd: hostProjects[0]?.path ?? (defaultCwd !== "~" ? defaultCwd : ""),
    targetProvider: defaultProvider,
    targetModel: "",
    targetMode: defaultMode,
    promptTemplate: SOURCE_META.github.defaultPrompt,
    pollEnabled: false,
    pollRepo: "",
    pollIntervalSecs: "120",
    pollWatchPrs: true,
    pollWatchIssues: false,
    pollWatchCi: false,
    githubToken: "",
    keepExistingToken: false,
  };
}

export const EventTriggersSection = memo(function EventTriggersSection({
  hostId,
  availableProviders,
  activeAgents,
  hostProjects,
  defaultCwd,
  defaultProvider,
}: EventTriggersSectionProps) {
  const { locale } = useI18n();
  const entry = useOrbitSelector((s) => (hostId ? s.eventTriggersByHost[hostId] : undefined));
  const draftMode = useOrbitSelector((s) => s.draftMode);
  const defaultSimpleMode = toDefaultSimpleMode(draftMode);
  const triggers = entry?.triggers ?? [];
  const recentDeliveries = entry?.recentDeliveries ?? [];
  const baseWebhookUrl = entry?.baseWebhookUrl || "http://127.0.0.1:6868";
  const loading = entry?.status === "loading";

  const hostIdRef = useRef<string | null>(hostId);
  hostIdRef.current = hostId;

  const { copiedKey: copiedId, copy: copyUrlWithFeedback } = useCopyFeedback<string>(1500);
  const [testingId, setTestingId] = useState<string | null>(null);
  const [togglingId, setTogglingId] = useState<string | null>(null);
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null);
  const [deliveriesOpen, setDeliveriesOpen] = useState(false);

  const [dialogOpen, setDialogOpen] = useState(false);
  const [editingTrigger, setEditingTrigger] = useState<EventTriggerRecord | null>(null);
  const [saving, setSaving] = useState(false);
  const [form, setForm] = useState<TriggerFormDraft>(() =>
    emptyTriggerDraft(hostProjects, activeAgents, defaultCwd, defaultProvider, defaultSimpleMode),
  );
  const patchForm = useCallback((patch: Partial<TriggerFormDraft>) => {
    setForm((prev) => ({ ...prev, ...patch }));
  }, []);

  useEffect(() => {
    setDialogOpen(false);
    setEditingTrigger(null);
    setConfirmDeleteId(null);
    setDeliveriesOpen(false);
    setSaving(false);
    if (hostId) void orbitActions.loadEventTriggers(hostId);
  }, [hostId]);

  const providerOptions = useMemo(
    () => buildProviderOptions(availableProviders, form.targetProvider),
    [availableProviders, form.targetProvider],
  );
  const projectOptions = useMemo(
    () => buildProjectOptions(hostProjects, form.targetCwd),
    [hostProjects, form.targetCwd],
  );
  const agentOptions = useMemo<SettingSelectOption<string>[]>(() => {
    const opts: SettingSelectOption<string>[] = activeAgents.map((a) => ({
      value: a.agent_id,
      label: a.title || a.agent_id,
      description: shortWorkspaceName(a.cwd),
    }));
    if (form.targetAgentId && !opts.some((o) => o.value === form.targetAgentId)) {
      opts.unshift({ value: form.targetAgentId, label: form.targetAgentId, description: "Not currently active" });
    }
    return opts;
  }, [activeAgents, form.targetAgentId]);

  const openCreateDialog = useCallback(() => {
    setEditingTrigger(null);
    setForm(emptyTriggerDraft(hostProjects, activeAgents, defaultCwd, defaultProvider, defaultSimpleMode));
    setDialogOpen(true);
  }, [activeAgents, defaultCwd, defaultProvider, defaultSimpleMode, hostProjects]);

  const openEditDialog = useCallback(
    (trigger: EventTriggerRecord) => {
      const base = emptyTriggerDraft(hostProjects, activeAgents, defaultCwd, defaultProvider, defaultSimpleMode);
      const t = trigger.target;
      const gp = trigger.github_poll;
      setEditingTrigger(trigger);
      setForm({
        ...base,
        name: trigger.name,
        source: trigger.source,
        eventFiltersText: trigger.event_filters.join(", "),
        keepExistingSecret: trigger.has_secret,
        enabled: trigger.enabled,
        ...(t.type === "existing_agent"
          ? { targetKind: "existing_agent" as const, targetAgentId: t.agent_id }
          : {
              targetKind: "spawn_workspace_agent" as const,
              targetCwd: t.cwd,
              targetProvider: t.provider,
              targetModel: t.model ?? "",
              targetMode: typeof t.mode === "string" ? t.mode : "accept_edits",
            }),
        promptTemplate: trigger.prompt_template,
        pollEnabled: Boolean(gp),
        pollRepo: gp?.repo ?? "",
        pollIntervalSecs: gp ? String(gp.poll_interval_secs) : "120",
        pollWatchPrs: gp?.watch_prs ?? true,
        pollWatchIssues: gp?.watch_issues ?? false,
        pollWatchCi: gp?.watch_ci_failures ?? false,
        keepExistingToken: Boolean(gp?.has_token),
      });
      setDialogOpen(true);
    },
    [activeAgents, defaultCwd, defaultProvider, defaultSimpleMode, hostProjects],
  );

  const handleSourceChange = useCallback(
    (next: TriggerSourceKind) => {
      setForm((prev) => ({
        ...prev,
        source: next,
        promptTemplate:
          !editingTrigger && prev.promptTemplate.trim() === SOURCE_META[prev.source].defaultPrompt.trim()
            ? SOURCE_META[next].defaultPrompt
            : prev.promptTemplate,
        eventFiltersText:
          !editingTrigger && prev.eventFiltersText.trim() === SOURCE_META[prev.source].defaultFilter.trim()
            ? SOURCE_META[next].defaultFilter
            : prev.eventFiltersText,
      }));
    },
    [editingTrigger],
  );

  const copyWebhookUrl = useCallback(
    async (trigger: EventTriggerRecord) => {
      const fullUrl = `${baseWebhookUrl.replace(/\/+$/, "")}${trigger.webhook_path}`;
      const ok = await copyUrlWithFeedback(fullUrl, trigger.trigger_id);
      orbitActions.showToast(ok ? "Webhook URL copied" : "Failed to copy webhook URL");
    },
    [baseWebhookUrl, copyUrlWithFeedback],
  );

  const handleToggleEnabled = useCallback(
    async (trigger: EventTriggerRecord, nextEnabled: boolean) => {
      if (!hostId || togglingId) return;
      setTogglingId(trigger.trigger_id);
      try {
        await orbitActions.upsertEventTrigger({
          host_id: hostId,
          trigger_id: trigger.trigger_id,
          name: trigger.name,
          source: trigger.source,
          event_filters: trigger.event_filters,
          prompt_template: trigger.prompt_template,
          target: trigger.target,
          secret: null,
          keep_existing_secret: trigger.has_secret,
          github_poll: trigger.github_poll ?? null,
          github_token: null,
          keep_existing_token: Boolean(trigger.github_poll?.has_token),
          enabled: nextEnabled,
        });
      } catch {
        // Error toast already surfaced by orbitActions.upsertEventTrigger
      } finally {
        setTogglingId(null);
      }
    },
    [hostId, togglingId],
  );

  const handleTest = useCallback(
    async (trigger: EventTriggerRecord) => {
      if (!hostId || testingId) return;
      const reqHostId = hostId;
      setTestingId(trigger.trigger_id);
      try {
        const sample = buildSampleTestEvent(trigger);
        await orbitActions.testEventTrigger(reqHostId, trigger.trigger_id, sample.eventType, sample.payload);
        if (hostIdRef.current === reqHostId) setDeliveriesOpen(true);
      } catch {
        // Error toast already surfaced by orbitActions.testEventTrigger
      } finally {
        setTestingId(null);
      }
    },
    [hostId, testingId],
  );

  const handleDelete = useCallback(
    async (triggerId: string) => {
      if (!hostId) return;
      setConfirmDeleteId(null);
      try {
        await orbitActions.deleteEventTrigger(hostId, triggerId);
      } catch {
        // Error toast already surfaced by orbitActions.deleteEventTrigger
      }
    },
    [hostId],
  );

  const handleSubmit = useCallback(async () => {
    if (!hostId || saving) return;
    const cleanName = form.name.trim();
    const cleanPrompt = form.promptTemplate.trim();
    if (!cleanName) return orbitActions.showToast("Enter a trigger name");
    if (!cleanPrompt) return orbitActions.showToast("Enter a prompt template");

    const isGithubPollActive = form.source === "github" && form.pollEnabled;
    if (!isGithubPollActive && !form.secret.trim() && !form.keepExistingSecret) {
      return orbitActions.showToast("Enter a signing secret to authenticate inbound webhooks");
    }

    let target: TriggerDispatchTarget;
    if (form.targetKind === "existing_agent") {
      if (!form.targetAgentId) return orbitActions.showToast("Select a target agent");
      target = { type: "existing_agent", agent_id: form.targetAgentId };
    } else {
      const cleanCwd = form.targetCwd.trim();
      if (!cleanCwd || cleanCwd === "~") return orbitActions.showToast("Select a registered project workspace");
      target = {
        type: "spawn_workspace_agent",
        cwd: cleanCwd,
        provider: form.targetProvider,
        model: form.targetModel.trim() || null,
        mode: form.targetMode,
      };
    }

    let githubPollPayload: UpsertEventTriggerRequest["github_poll"] = null;
    if (isGithubPollActive) {
      const cleanRepo = form.pollRepo.trim();
      if (!cleanRepo || !cleanRepo.includes("/")) {
        return orbitActions.showToast("Enter GitHub repository as owner/repo");
      }
      githubPollPayload = {
        repo: cleanRepo,
        poll_interval_secs: Math.max(30, Math.min(3600, Math.floor(Number(form.pollIntervalSecs) || 120))),
        watch_prs: form.pollWatchPrs,
        watch_issues: form.pollWatchIssues,
        watch_ci_failures: form.pollWatchCi,
        has_token: Boolean(form.githubToken.trim() || form.keepExistingToken),
      };
    }

    const req: UpsertEventTriggerRequest = {
      host_id: hostId,
      trigger_id: editingTrigger?.trigger_id ?? null,
      name: cleanName,
      source: form.source,
      event_filters: splitCommaList(form.eventFiltersText),
      prompt_template: cleanPrompt,
      target,
      secret: form.secret.trim() || null,
      keep_existing_secret: !form.secret.trim() && form.keepExistingSecret,
      github_poll: githubPollPayload,
      github_token: isGithubPollActive && form.githubToken.trim() ? form.githubToken.trim() : null,
      keep_existing_token: isGithubPollActive && !form.githubToken.trim() && form.keepExistingToken,
      enabled: form.enabled,
    };

    setSaving(true);
    try {
      await orbitActions.upsertEventTrigger(req);
      orbitActions.showToast(editingTrigger ? "Trigger updated" : "Trigger created");
      setDialogOpen(false);
    } catch {
      // Error toast already surfaced by orbitActions.upsertEventTrigger
    } finally {
      setSaving(false);
    }
  }, [editingTrigger, form, hostId, saving]);

  const activeTriggerCount = useMemo(() => triggers.filter((t) => t.enabled).length, [triggers]);

  return (
    <div className="flex flex-col gap-2">
      <AutomationSection
        title="Event Triggers"
        count={triggers.length > 0 ? `${activeTriggerCount}/${triggers.length} active` : undefined}
        empty={triggers.length === 0}
        emptyMessage="No external event triggers yet. Connect GitHub, Slack, Linear, or generic webhooks to dispatch agents automatically."
        actions={
          <div className="flex items-center gap-1.5">
            {hostId && (
              <RowIconAction
                label="Refresh triggers"
                disabled={loading}
                onClick={() => void orbitActions.loadEventTriggers(hostId)}
              >
                <RefreshCw className={cn("size-3.5 stroke-[1.75]", loading && "animate-spin")} />
              </RowIconAction>
            )}
            <button
              type="button"
              disabled={!hostId}
              onClick={openCreateDialog}
              className="border-border/80 bg-elevated/50 hover:bg-accent text-foreground/85 inline-flex h-[26px] cursor-pointer items-center gap-1 rounded-[7px] border px-2 text-[11.5px] font-medium transition-colors disabled:cursor-not-allowed disabled:opacity-40"
            >
              <Plus className="size-3 stroke-[2]" />
              <span>New Trigger</span>
            </button>
          </div>
        }
      >
        <div className={AUTOMATION_CARD_CLASS}>
          {triggers.map((trigger) => {
            const fullUrl = `${baseWebhookUrl.replace(/\/+$/, "")}${trigger.webhook_path}`;
            const isConfirming = confirmDeleteId === trigger.trigger_id;
            const isTesting = testingId === trigger.trigger_id;
            const isCopied = copiedId === trigger.trigger_id;
            const target = trigger.target;
            const targetDesc =
              target.type === "existing_agent"
                ? activeAgents.find((a) => a.agent_id === target.agent_id)?.title ?? target.agent_id
                : `${shortWorkspaceName(target.cwd)} · ${formatProviderLabel(target.provider)}`;

            return (
              <div key={trigger.trigger_id} className={AUTOMATION_ROW_CLASS}>
                <div className="flex min-w-0 items-start gap-2.5">
                  <Webhook
                    className={cn(
                      "mt-0.5 size-3.5 shrink-0 stroke-[1.75]",
                      trigger.enabled ? "text-foreground/75" : "text-muted-foreground/45",
                    )}
                  />
                  <div className="flex min-w-0 flex-col gap-0.5">
                    <div className="flex flex-wrap items-center gap-1.5">
                      <span
                        className={cn(
                          "max-w-[220px] truncate text-[13px] font-medium",
                          trigger.enabled ? "text-foreground" : "text-muted-foreground",
                        )}
                      >
                        {trigger.name}
                      </span>
                      <span
                        className={cn(
                          "shrink-0 rounded-md border px-1.5 py-0.5 text-[10.5px] font-medium",
                          SOURCE_META[trigger.source].badgeClass,
                        )}
                      >
                        {SOURCE_META[trigger.source].label}
                      </span>
                      {trigger.github_poll && (
                        <span
                          title={`Poll · ${trigger.github_poll.repo}`}
                          className="border-border/75 bg-muted/60 text-muted-foreground max-w-[220px] shrink-0 truncate rounded-md border px-1.5 py-0.5 font-mono text-[10.5px]"
                        >
                          Poll · {trigger.github_poll.repo}
                        </span>
                      )}
                      <span className="text-muted-foreground/70 tabular-nums shrink-0 text-[11px]">
                        {trigger.trigger_count} {trigger.trigger_count === 1 ? "delivery" : "deliveries"}
                      </span>
                    </div>

                    <div className="text-muted-foreground/80 flex flex-wrap items-center gap-1.5 text-[11.5px]">
                      <button
                        type="button"
                        onClick={() => void copyWebhookUrl(trigger)}
                        title={`Copy ${fullUrl}`}
                        className="hover:text-foreground inline-flex max-w-[280px] cursor-pointer items-center gap-1 truncate font-mono text-[11px] transition-colors"
                      >
                        <span className="truncate">{fullUrl}</span>
                        {isCopied ? <Check className="size-3 shrink-0 text-emerald-500" /> : <Copy className="size-3 shrink-0 opacity-60" />}
                      </button>
                      <span>·</span>
                      <span className="max-w-[200px] truncate">{targetDesc}</span>
                      <span>·</span>
                      {trigger.has_secret ? (
                        <span className="font-mono text-[10.5px] opacity-75">
                          HMAC {trigger.masked_secret ?? "••••"}
                        </span>
                      ) : (
                        <span className="text-[10.5px] text-amber-600 dark:text-amber-400">
                          No secret (polling only)
                        </span>
                      )}
                    </div>
                  </div>
                </div>

                {hostId && (
                  <div className="flex shrink-0 items-center gap-1.5">
                    {isConfirming ? (
                      <InlineDeleteConfirm
                        onConfirm={() => void handleDelete(trigger.trigger_id)}
                        onCancel={() => setConfirmDeleteId(null)}
                      />
                    ) : (
                      <>
                        <SimpleTooltip label="Send sample test event">
                          <button
                            type="button"
                            disabled={isTesting}
                            onClick={() => void handleTest(trigger)}
                            className="text-muted-foreground hover:text-foreground hover:bg-accent inline-flex h-[26px] cursor-pointer items-center gap-1 rounded-md px-2 text-[11.5px] font-medium transition-colors disabled:opacity-40"
                          >
                            <Play className="size-3 fill-current" />
                            <span>{isTesting ? "Testing…" : "Test"}</span>
                          </button>
                        </SimpleTooltip>
                        <ToggleSwitch
                          checked={trigger.enabled}
                          disabled={togglingId === trigger.trigger_id}
                          onChange={(next) => void handleToggleEnabled(trigger, next)}
                          ariaLabel={`Toggle ${trigger.name}`}
                        />
                        <RowIconAction label="Edit trigger" onClick={() => openEditDialog(trigger)}>
                          <Pencil className="size-3.5 stroke-[1.75]" />
                        </RowIconAction>
                        <RowIconAction label="Delete" danger onClick={() => setConfirmDeleteId(trigger.trigger_id)}>
                          <Trash2 className="size-3.5 stroke-[1.75]" />
                        </RowIconAction>
                      </>
                    )}
                  </div>
                )}
              </div>
            );
          })}
        </div>
      </AutomationSection>

      {/* Collapsible Recent Deliveries Log */}
      {recentDeliveries.length > 0 && (
        <div className="pt-0.5">
          <button
            type="button"
            onClick={() => setDeliveriesOpen((v) => !v)}
            className="text-muted-foreground/80 hover:text-foreground inline-flex cursor-pointer items-center gap-1 px-0.5 text-[11.5px] font-medium transition-colors"
          >
            <ChevronRight className={cn("size-3.5 transition-transform duration-150", deliveriesOpen && "rotate-90")} />
            <span>Recent Deliveries</span>
            <span className="text-muted-foreground/60 tabular-nums">({recentDeliveries.length})</span>
          </button>

          {deliveriesOpen && (
            <div className="border-border/75 bg-elevated/25 divide-border/65 mt-1.5 divide-y overflow-hidden rounded-xl border">
              {recentDeliveries.slice(0, 20).map((d: EventTriggerDelivery) => (
                <div key={d.delivery_id} className="flex items-center justify-between gap-3 px-3.5 py-2 text-[11.5px]">
                  <div className="flex min-w-0 items-center gap-2">
                    <span className={cn("shrink-0 rounded-md px-1.5 py-0.5 font-mono text-[10.5px] font-medium", deliveryStatusClass(d.status))}>
                      {d.status}
                    </span>
                    <span className="text-muted-foreground/80 shrink-0">{SOURCE_META[d.source].label}</span>
                    <span className="text-foreground/90 shrink-0 font-mono text-[11px]">{d.event_type}</span>
                    <span className="text-muted-foreground truncate">{d.summary}</span>
                  </div>
                  <div className="flex shrink-0 items-center gap-2">
                    <span className="text-muted-foreground/65 tabular-nums text-[11px]">
                      {formatRelativeTime(d.received_at_ms, locale)}
                    </span>
                    {hostId && d.dispatched_agent_id && (
                      <OpenAgentButton hostId={hostId} agentId={d.dispatched_agent_id} compact />
                    )}
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>
      )}

      {/* Create / Edit Trigger Dialog */}
      <AutomationFormDialog
        open={dialogOpen}
        onOpenChange={setDialogOpen}
        title={editingTrigger ? "Edit event trigger" : "New event trigger"}
        description="Dispatch an agent from verified webhooks or GitHub PR polling."
        maxWidthClass="max-w-[500px]"
        scrollable
        saving={saving}
        submitLabel={saving ? "Saving…" : editingTrigger ? "Save changes" : "Create trigger"}
        onSubmit={() => void handleSubmit()}
      >
        <FieldGroup>
          <div className="grid grid-cols-2 gap-3">
            <SettingTextField
              id="trigger-name"
              label="Name"
              value={form.name}
              onChange={(name) => patchForm({ name })}
              placeholder="PR Auto-Review"
              inputClassName="h-[34px] px-3"
            />
            <SettingSelectField
              label="Source"
              value={form.source}
              onChange={handleSourceChange}
              options={SOURCE_OPTIONS}
            />
          </div>

          <SettingTextField
            id="trigger-event-filters"
            label={<>Event filters <span className="font-normal opacity-70">(comma-separated, blank = all)</span></>}
            value={form.eventFiltersText}
            onChange={(eventFiltersText) => patchForm({ eventFiltersText })}
            placeholder="pull_request.opened, issues.*"
            mono
            inputClassName="h-[34px] px-3"
          />

          <Field>
            <div className="flex items-center justify-between gap-2">
              <FieldLabel htmlFor="trigger-secret">
                Signing secret{" "}
                <span className="font-normal opacity-70">
                  {form.keepExistingSecret
                    ? "(stored · leave blank to keep ••••)"
                    : form.source === "github" && form.pollEnabled
                      ? "(required for inbound webhooks)"
                      : "(required · HMAC-SHA256 / Bearer)"}
                </span>
              </FieldLabel>
              {editingTrigger?.has_secret && form.keepExistingSecret && !form.secret.trim() && (
                <button
                  type="button"
                  onClick={() => patchForm({ keepExistingSecret: false })}
                  className="text-muted-foreground hover:text-rose-500 cursor-pointer text-[11px] font-medium transition-colors"
                >
                  Clear
                </button>
              )}
            </div>
            <Input
              id="trigger-secret"
              type="password"
              value={form.secret}
              onChange={(e) => {
                const secret = e.target.value;
                patchForm({
                  secret,
                  keepExistingSecret: secret.trim() ? false : Boolean(editingTrigger?.has_secret),
                });
              }}
              placeholder={form.keepExistingSecret ? "••••" : "whsec_..."}
              className="h-[34px] px-3 font-mono text-[12px]"
            />
          </Field>

          {form.source === "github" && (
            <div className="border-border/75 bg-elevated/35 flex flex-col gap-3 rounded-xl border p-3">
              <div className="flex items-center justify-between gap-2">
                <div>
                  <div className="text-foreground text-[12px] font-medium">GitHub PR polling fallback</div>
                  <div className="text-muted-foreground text-[11px]">
                    Poll GitHub REST API with ETag when webhooks cannot reach this host.
                  </div>
                </div>
                <ToggleSwitch
                  checked={form.pollEnabled}
                  onChange={(pollEnabled) => patchForm({ pollEnabled })}
                  ariaLabel="Enable GitHub polling fallback"
                />
              </div>

              {form.pollEnabled && (
                <FieldGroup className="gap-2.5 pt-1">
                  <div className="grid grid-cols-[1fr_110px] gap-2.5">
                    <SettingTextField
                      id="trigger-poll-repo"
                      label="Repository"
                      value={form.pollRepo}
                      onChange={(pollRepo) => patchForm({ pollRepo })}
                      placeholder="owner/repo"
                      mono
                    />
                    <SettingTextField
                      id="trigger-poll-interval"
                      label="Interval (s)"
                      type="number"
                      value={form.pollIntervalSecs}
                      onChange={(pollIntervalSecs) => patchForm({ pollIntervalSecs })}
                      mono
                    />
                  </div>

                  <div className="flex flex-wrap items-center gap-3.5 text-[11.5px]">
                    {(
                      [
                        { key: "pollWatchPrs", label: "Pull requests" },
                        { key: "pollWatchIssues", label: "Issues" },
                        { key: "pollWatchCi", label: "CI failures" },
                      ] as const
                    ).map((item) => (
                      <label key={item.key} className="inline-flex cursor-pointer items-center gap-1.5 select-none">
                        <Checkbox
                          size="sm"
                          checked={form[item.key]}
                          onCheckedChange={(checked) => patchForm({ [item.key]: checked })}
                        />
                        <span>{item.label}</span>
                      </label>
                    ))}
                  </div>

                  <Field>
                    <div className="flex items-center justify-between gap-2">
                      <FieldLabel htmlFor="trigger-github-token" className="text-[11.5px]">
                        GitHub token{" "}
                        <span className="font-normal opacity-70">
                          {form.keepExistingToken ? "(stored · leave blank to keep)" : "(optional · required for private repos)"}
                        </span>
                      </FieldLabel>
                      {editingTrigger?.github_poll?.has_token && form.keepExistingToken && !form.githubToken.trim() && (
                        <button
                          type="button"
                          onClick={() => patchForm({ keepExistingToken: false })}
                          className="text-muted-foreground hover:text-rose-500 cursor-pointer text-[11px] font-medium transition-colors"
                        >
                          Clear
                        </button>
                      )}
                    </div>
                    <Input
                      id="trigger-github-token"
                      type="password"
                      value={form.githubToken}
                      onChange={(e) => {
                        const githubToken = e.target.value;
                        patchForm({
                          githubToken,
                          keepExistingToken: githubToken.trim() ? false : Boolean(editingTrigger?.github_poll?.has_token),
                        });
                      }}
                      placeholder={form.keepExistingToken ? "••••" : "ghp_..."}
                      className="font-mono text-[12px]"
                    />
                  </Field>
                </FieldGroup>
              )}
            </div>
          )}

          <SettingSelectField
            label="Dispatch target"
            value={form.targetKind}
            onChange={(targetKind) => patchForm({ targetKind })}
            options={TARGET_KIND_OPTIONS}
          />

          {form.targetKind === "existing_agent" ? (
            <SettingSelectField
              label="Target agent"
              value={form.targetAgentId}
              onChange={(targetAgentId) => patchForm({ targetAgentId })}
              options={agentOptions}
              placeholder="Select active agent"
            />
          ) : (
            <FieldGroup className="gap-3">
              <SettingSelectField
                label="Project workspace"
                value={form.targetCwd}
                onChange={(targetCwd) => patchForm({ targetCwd })}
                options={projectOptions}
                placeholder="Select workspace"
              />
              <div className="grid grid-cols-2 gap-3">
                <SettingSelectField
                  label="Provider"
                  value={form.targetProvider}
                  onChange={(targetProvider) => patchForm({ targetProvider })}
                  options={providerOptions}
                />
                <SettingSelectField
                  label="Permissions"
                  value={form.targetMode}
                  onChange={(targetMode) => patchForm({ targetMode })}
                  options={PERMISSION_OPTIONS}
                />
              </div>
              <SettingTextField
                id="trigger-target-model"
                label={<>Model <span className="font-normal opacity-70">(optional)</span></>}
                value={form.targetModel}
                onChange={(targetModel) => patchForm({ targetModel })}
                placeholder="Provider default"
                mono
                inputClassName="h-[34px] px-3"
              />
            </FieldGroup>
          )}

          <SettingTextareaField
            id="trigger-prompt-template"
            label="Prompt template"
            rows={4}
            value={form.promptTemplate}
            onChange={(promptTemplate) => patchForm({ promptTemplate })}
            mono
            description="Variables: {{source}} {{event}} {{title}} {{body}} {{url}} {{actor}} {{repo}}"
          />

          <Field orientation="horizontal" className="pt-0.5">
            <FieldLabel>Enabled</FieldLabel>
            <ToggleSwitch
              checked={form.enabled}
              onChange={(enabled) => patchForm({ enabled })}
              ariaLabel="Trigger enabled"
            />
          </Field>
        </FieldGroup>
      </AutomationFormDialog>
    </div>
  );
});
