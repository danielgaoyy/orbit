import { memo, useCallback, useEffect, useMemo, useState } from "react";
import {
  ChevronDown,
  ChevronRight,
  Globe,
  Loader2,
  Play,
  ShieldAlert,
  ShieldCheck,
  Terminal,
  Trash2,
} from "lucide-react";
import {
  HostResourceActions,
  HostSectionGuard,
  SettingCard,
  SettingDrawer,
  SettingDrawerFooter,
  SettingErrorBanner,
  SettingGroupLabel,
  SettingResourceRow,
  SettingSelect,
  SettingSelectField,
  SettingTextField,
  SettingTextareaField,
  ToggleSwitch,
  type SettingSelectOption,
  errorMessage,
  formatKeyValueLines,
  parseKeyValueLines,
  useHostIsOnline,
} from "@/components/settings/settings-primitives";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldGroup, FieldLabel } from "@/components/ui/field";
import { IconButton } from "@/components/ui/icon-button";
import { type MessageKey, getLocale, useI18n } from "@/lib/i18n";
import type {
  HookAction,
  HookDecision,
  HookEventKind,
  HookExecutionRecord,
  HookScope,
  LifecycleHookRule,
} from "@/lib/orbit-ipc";
import { cn, formatRelativeTime } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const EMPTY_HOOKS: readonly LifecycleHookRule[] = [];
const EMPTY_EXECUTIONS: readonly HookExecutionRecord[] = [];
const DEFAULT_TIMEOUT_MS = 10_000;
const MAX_TIMEOUT_MS = 30_000;

const HOOK_EVENTS: {
  id: HookEventKind;
  labelKey: MessageKey;
  hintKey: MessageKey;
  matcherPlaceholder: string;
  samplePayload: Record<string, unknown>;
}[] = [
  { id: "session_start", labelKey: "hooks.eventSessionStart", hintKey: "hooks.eventSessionStartHint", matcherPlaceholder: "claude_code|codex", samplePayload: { provider: "codex", target: "codex" } },
  { id: "pre_prompt_submit", labelKey: "hooks.eventPrePromptSubmit", hintKey: "hooks.eventPrePromptSubmitHint", matcherPlaceholder: "claude_code|codex", samplePayload: { provider: "codex", target: "codex", prompt: "Dry-run test prompt" } },
  { id: "pre_tool_use", labelKey: "hooks.eventPreToolUse", hintKey: "hooks.eventPreToolUseHint", matcherPlaceholder: "Bash|shell|file_edit|create_agent", samplePayload: { tool_name: "shell", target: "Bash", tool_input: { command: "cargo test" } } },
  { id: "post_tool_use", labelKey: "hooks.eventPostToolUse", hintKey: "hooks.eventPostToolUseHint", matcherPlaceholder: "Bash|shell|file_edit|create_agent", samplePayload: { tool_name: "shell", target: "Bash", status: "completed", exit_code: 0, output_preview: "ok", modified_files: [] } },
  { id: "post_file_edit", labelKey: "hooks.eventPostFileEdit", hintKey: "hooks.eventPostFileEditHint", matcherPlaceholder: "*.rs|*.ts", samplePayload: { path: "src/lib.rs", target: "src/lib.rs" } },
  { id: "notification", labelKey: "hooks.eventNotification", hintKey: "hooks.eventNotificationHint", matcherPlaceholder: "awaiting_permission|agent_error|turn_completed", samplePayload: { kind: "awaiting_permission", target: "awaiting_permission", agent_title: "Dry-run session", message: "Awaiting tool approval" } },
  { id: "turn_stop", labelKey: "hooks.eventTurnStop", hintKey: "hooks.eventTurnStopHint", matcherPlaceholder: "claude_code|codex", samplePayload: { provider: "claude_code", target: "claude_code" } },
  { id: "session_end", labelKey: "hooks.eventSessionEnd", hintKey: "hooks.eventSessionEndHint", matcherPlaceholder: "claude_code|codex", samplePayload: { provider: "claude_code", target: "claude_code", reason: "archived" } },
];

const DECISION_STYLE: Record<HookDecision, { cls: string; key: MessageKey }> = {
  allow: { cls: "bg-signal-success-bg text-signal-success", key: "approval.allow" },
  block: { cls: "bg-signal-danger-bg text-signal-danger", key: "devTools.block" },
  modify: { cls: "bg-signal-warning-bg text-signal-warning", key: "devTools.modify" },
};

const eventMeta = (kind: HookEventKind) => HOOK_EVENTS.find((e) => e.id === kind) ?? HOOK_EVENTS[0];
const formatActionPreview = (action: HookAction) =>
  action.type === "command" ? [action.command, ...action.args].join(" ").trim() || "(command)" : `POST ${action.url}`;
const formatTimeoutLabel = (ms: number) => (ms >= 1000 && ms % 1000 === 0 ? `${ms / 1000}s` : `${ms}ms`);
const hasMaskedValues = (raw: string) => raw.includes("••••");

function HookEditorDrawer({
  open, onClosed, hasProjectCwd, editing, onClose, onSave, onDelete,
}: {
  open: boolean;
  onClosed: () => void;
  hasProjectCwd: boolean;
  editing: LifecycleHookRule | null;
  onClose: () => void;
  onSave: (rule: LifecycleHookRule) => Promise<unknown>;
  onDelete: (rule: LifecycleHookRule) => Promise<unknown>;
}) {
  const { t } = useI18n();
  const scope: HookScope = editing?.scope ?? (hasProjectCwd ? "project_orbit" : "user_global");
  const [event, setEvent] = useState<HookEventKind>(() => editing?.event ?? "pre_tool_use");
  const eventOptions: SettingSelectOption<HookEventKind>[] = useMemo(
    () => HOOK_EVENTS.map((ev) => ({ value: ev.id, label: t(ev.labelKey), description: t(ev.hintKey) })),
    [t],
  );
  const [name, setName] = useState(() => editing?.name ?? "");
  const [description, setDescription] = useState(() => editing?.description ?? "");
  const [matcher, setMatcher] = useState(() => editing?.matcher ?? "");
  const [timeoutMs, setTimeoutMs] = useState(() => String(editing?.timeout_ms ?? DEFAULT_TIMEOUT_MS));
  const [enabled, setEnabled] = useState(() => editing?.enabled ?? true);
  const [actionKind, setActionKind] = useState<"command" | "http_webhook">(() => editing?.action.type ?? "command");
  const [command, setCommand] = useState(() => (editing?.action.type === "command" ? editing.action.command : ""));
  const [argsText, setArgsText] = useState(() => (editing?.action.type === "command" ? editing.action.args.join("\n") : ""));
  const [envText, setEnvText] = useState(() => (editing?.action.type === "command" ? formatKeyValueLines(editing.action.env, "=") : ""));
  const [webhookUrl, setWebhookUrl] = useState(() => (editing?.action.type === "http_webhook" ? editing.action.url : ""));
  const [headersText, setHeadersText] = useState(() => (editing?.action.type === "http_webhook" ? formatKeyValueLines(editing.action.headers, ": ") : ""));
  const [saving, setSaving] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const busy = saving || deleting;
  const canSubmit = Boolean(name.trim()) && Boolean((actionKind === "command" ? command : webhookUrl).trim());

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (busy) return;
    const cleanName = name.trim();
    if (!cleanName) return setError(t("devTools.requireName"));
    const parsedTimeout = Number.parseInt(timeoutMs, 10);
    const boundedTimeout = Number.isFinite(parsedTimeout)
      ? Math.min(MAX_TIMEOUT_MS, Math.max(100, parsedTimeout))
      : DEFAULT_TIMEOUT_MS;

    let action: HookAction;
    if (actionKind === "command") {
      const cleanCmd = command.trim();
      if (!cleanCmd) return setError(t("devTools.requireCommand"));
      const parsedEnv = parseKeyValueLines(envText, "=");
      if (parsedEnv.invalidLine) return setError(t("devTools.requireEnvLines"));
      action = {
        type: "command",
        command: cleanCmd,
        args: argsText.split("\n").map((line) => line.trim()).filter(Boolean),
        env: parsedEnv.values,
      };
    } else {
      const cleanUrl = webhookUrl.trim();
      if (!cleanUrl) return setError(t("devTools.requireHttp"));
      const parsedHeaders = parseKeyValueLines(headersText, ":");
      if (parsedHeaders.invalidLine) return setError(t("devTools.requireHeaderLines"));
      action = { type: "http_webhook", url: cleanUrl, headers: parsedHeaders.values };
    }

    setError(null);
    setSaving(true);
    try {
      await onSave({
        id: editing?.id ?? "",
        name: cleanName,
        scope,
        event,
        matcher: matcher.trim() || null,
        action,
        timeout_ms: boundedTimeout,
        enabled,
        trusted: editing?.trusted ?? scope === "user_global",
        description: description.trim() || null,
      });
      onClose();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setSaving(false);
    }
  };

  const handleDelete = async () => {
    if (!editing) return;
    setError(null);
    setDeleting(true);
    try {
      await onDelete(editing);
      onClose();
    } catch (err) {
      setError(errorMessage(err));
      setConfirmDelete(false);
    } finally {
      setDeleting(false);
    }
  };

  return (
    <SettingDrawer
      open={open}
      onOpenChangeComplete={(visible) => { if (!visible) onClosed(); }}
      onOpenChange={(next) => { if (!next && !busy) onClose(); }}
      title={editing ? t("hooks.editHookTitle", { name: editing.name }) : t("hooks.addHookTitle")}
      description={scope === "project_orbit" ? t("devTools.project") : t("devTools.global")}
    >
      <form onSubmit={(e) => void handleSubmit(e)} className="flex flex-col gap-4">
        <SettingTextField id="hook-name" label={t("devTools.name")} value={name} disabled={busy} placeholder="rustfmt" onChange={setName} />

        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <SettingSelectField label={t("devTools.event")} value={event} options={eventOptions} disabled={busy} onChange={setEvent} triggerClassName="h-[32px] w-full" />
          <SettingTextField id="hook-timeout" label={t("devTools.timeout")} type="number" min={100} max={MAX_TIMEOUT_MS} step={1} value={timeoutMs} disabled={busy} mono onChange={setTimeoutMs} />
        </div>

        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <SettingTextField id="hook-matcher" label={t("devTools.matcher")} value={matcher} disabled={busy} mono placeholder={eventMeta(event).matcherPlaceholder} onChange={setMatcher} />
          <SettingTextField id="hook-description" label={t("devTools.summary")} value={description} disabled={busy} onChange={setDescription} />
        </div>

        <FieldGroup className="gap-3">
          <div className="flex items-center justify-between gap-2">
            <FieldLabel>{t("devTools.action")}</FieldLabel>
            <SettingSelect
              ariaLabel={t("devTools.action")}
              value={actionKind}
              options={[
                { value: "command", label: t("devTools.command") },
                { value: "http_webhook", label: "HTTP Webhook" },
              ]}
              onChange={setActionKind}
              disabled={busy}
            />
          </div>

          {actionKind === "command" ? (
            <FieldGroup className="gap-3">
              <SettingTextField id="hook-command" label={t("devTools.executable")} labelClassName="text-[11px]" value={command} disabled={busy} mono placeholder="rustfmt" onChange={setCommand} />
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                <SettingTextareaField id="hook-args" label={t("devTools.argsLines")} labelClassName="text-[11px]" rows={3} value={argsText} disabled={busy} placeholder={"--edition\n2024"} textareaClassName="min-h-[72px] resize-none px-3 py-2 font-mono text-[11px]" onChange={setArgsText} />
                <SettingTextareaField id="hook-env" label={t("devTools.envLines")} labelClassName="text-[11px]" rows={3} value={envText} disabled={busy} placeholder="RUST_LOG=warn" textareaClassName="min-h-[72px] resize-none px-3 py-2 font-mono text-[11px]" onChange={setEnvText} />
              </div>
              <FieldDescription className="text-[11px]">
                {t("hooks.commandStdinHint")}{editing && hasMaskedValues(envText) ? ` ${t("devTools.keepMasked")}` : ""}
              </FieldDescription>
            </FieldGroup>
          ) : (
            <FieldGroup className="gap-3">
              <SettingTextField id="hook-webhook-url" label={t("devTools.endpoint")} labelClassName="text-[11px]" type="url" value={webhookUrl} disabled={busy} mono placeholder="https://hooks.example.com/orbit" onChange={setWebhookUrl} />
              <SettingTextareaField
                id="hook-headers"
                label={t("devTools.headerLines")}
                labelClassName="text-[11px]"
                rows={3}
                value={headersText}
                disabled={busy}
                placeholder="Authorization: Bearer …"
                textareaClassName="min-h-[72px] resize-none px-3 py-2 font-mono text-[11px]"
                description={editing && hasMaskedValues(headersText) ? t("devTools.keepMasked") : undefined}
                onChange={setHeadersText}
              />
            </FieldGroup>
          )}
        </FieldGroup>

        <Field orientation="horizontal" className="pt-1">
          <FieldLabel className="text-ink-primary text-[13px]">{t("devTools.enabled")}</FieldLabel>
          <ToggleSwitch checked={enabled} onChange={setEnabled} disabled={busy} ariaLabel={t("devTools.enabled")} />
        </Field>

        <SettingErrorBanner message={error} />

        <div className="border-border-subtle/70 mt-1 border-t pt-3">
          <SettingDrawerFooter
            saving={saving}
            busy={busy}
            canSubmit={canSubmit}
            submitLabel={editing ? t("common.save") : t("hooks.addHook")}
            onCancel={onClose}
            left={
              <div>
                {editing && !confirmDelete && (
                  <Button type="button" variant="ghost" size="sm" disabled={busy} onClick={() => setConfirmDelete(true)} className="text-ink-muted hover:text-signal-danger">
                    <Trash2 className="h-[13px] w-[13px]" />
                    {t("common.delete")}
                  </Button>
                )}
                {editing && confirmDelete && (
                  <div className="flex items-center gap-2">
                    <Button type="button" variant="destructive" size="xs" disabled={busy} onClick={() => void handleDelete()}>
                      {deleting && <Loader2 className="h-[12px] w-[12px] animate-spin" />}
                      {t("common.delete")}
                    </Button>
                    <Button type="button" variant="ghost" size="xs" disabled={busy} onClick={() => setConfirmDelete(false)}>
                      {t("common.cancel")}
                    </Button>
                  </div>
                )}
              </div>
            }
          />
        </div>
      </form>
    </SettingDrawer>
  );
}

export const HostHooksSection = memo(function HostHooksSection({
  hostId, workspaceCwd = null,
}: {
  hostId: string;
  workspaceCwd?: string | null;
}) {
  const { t } = useI18n();
  const isOnline = useHostIsOnline(hostId);
  const effectiveCwd = workspaceCwd?.trim() && workspaceCwd.trim() !== "~" ? workspaceCwd.trim() : null;
  const scopeKey = `${hostId}::${effectiveCwd ?? "__global__"}`;
  const entry = useOrbitSelector((s) => s.lifecycleHooksByScope[scopeKey] ?? null);
  const hooks = entry?.hooks ?? EMPTY_HOOKS;
  const recentExecutions = entry?.recentExecutions ?? EMPTY_EXECUTIONS;
  const projectTrusted = entry?.projectHooksTrusted ?? false;
  const isInitialLoading = isOnline && (!entry || entry.status === "idle" || entry.status === "loading");

  const [refreshing, setRefreshing] = useState(false);
  const [editor, setEditor] = useState<{ open: boolean; rule: LifecycleHookRule | null } | null>(null);
  const [togglingId, setTogglingId] = useState<string | null>(null);
  const [testingId, setTestingId] = useState<string | null>(null);
  const [trustBusy, setTrustBusy] = useState(false);
  const [runsExpanded, setRunsExpanded] = useState(false);
  const [actionError, setActionError] = useState<string | null>(null);

  useEffect(() => {
    if (!isOnline) return;
    setActionError(null);
    void orbitActions.loadLifecycleHooks(hostId, effectiveCwd);
  }, [isOnline, hostId, effectiveCwd]);

  const refresh = useCallback(async () => {
    if (!isOnline) return;
    setActionError(null);
    setRefreshing(true);
    try { await orbitActions.loadLifecycleHooks(hostId, effectiveCwd); } finally { setRefreshing(false); }
  }, [isOnline, hostId, effectiveCwd]);

  const projectHooks = useMemo(() => hooks.filter((h) => h.scope === "project_orbit"), [hooks]);
  const hasProjectHooks = Boolean(effectiveCwd) && projectHooks.length > 0;

  const groupedByEvent = useMemo(() => {
    const map = new Map<HookEventKind, LifecycleHookRule[]>();
    for (const h of hooks) {
      if ((h.scope === "project_orbit") !== Boolean(effectiveCwd)) continue;
      const list = map.get(h.event) ?? [];
      list.push(h);
      map.set(h.event, list);
    }
    return HOOK_EVENTS.map((ev) => ({ event: ev, rules: map.get(ev.id) ?? [] })).filter((g) => g.rules.length > 0);
  }, [hooks, effectiveCwd]);

  const runHookOp = async (run: () => Promise<unknown>, onDone: () => void) => {
    setActionError(null);
    try { await run(); } catch (err) { setActionError(errorMessage(err)); } finally { onDone(); }
  };

  const handleToggle = (rule: LifecycleHookRule, next: boolean) => {
    if (togglingId) return;
    setTogglingId(`${rule.scope}:${rule.id}`);
    void runHookOp(() => orbitActions.upsertLifecycleHook(hostId, effectiveCwd, { ...rule, enabled: next }), () => setTogglingId(null));
  };

  const handleTest = (rule: LifecycleHookRule) => {
    if (testingId) return;
    const scopedId = `${rule.scope}:${rule.id}`;
    setTestingId(scopedId);
    void runHookOp(async () => {
      await orbitActions.testLifecycleHook(hostId, effectiveCwd, scopedId, eventMeta(rule.event).samplePayload);
      setRunsExpanded(true);
    }, () => setTestingId(null));
  };

  const handleTrustChange = (trusted: boolean) => {
    if (!effectiveCwd || trustBusy) return;
    setTrustBusy(true);
    void runHookOp(() => orbitActions.setProjectHooksTrust(hostId, effectiveCwd, trusted), () => setTrustBusy(false));
  };

  return (
    <section data-setting-id="hooks.title" className="flex flex-col gap-3">
      <SettingGroupLabel
        action={
          <HostResourceActions
            online={isOnline}
            loading={refreshing || isInitialLoading}
            refreshLabel={t("hooks.refreshAria")}
            onRefresh={() => void refresh()}
            addLabel={t("hooks.addHook")}
            addSettingId="hooks.addHook"
            onAdd={() => setEditor({ open: true, rule: null })}
          />
        }
      >
        {t("hooks.title")}
      </SettingGroupLabel>

      <HostSectionGuard online={isOnline} offlineMessage={t("hooks.offline")}>
        {hasProjectHooks && !projectTrusted && (
          <div className="border-signal-warning-border bg-signal-warning-bg flex items-center justify-between gap-3 rounded-[12px] border px-4 py-3">
            <div className="flex min-w-0 items-start gap-2">
              <ShieldAlert className="text-signal-warning mt-1 h-[15px] w-[15px] shrink-0" />
              <div className="min-w-0">
                <div className="text-ink-primary text-[13px] font-medium">{t("devTools.untrusted")} · .orbit/hooks.json</div>
                <p className="text-ink-muted text-[11px] leading-snug">{t("devTools.trustHint")}</p>
              </div>
            </div>
            <Button type="button" size="xs" disabled={trustBusy} onClick={() => handleTrustChange(true)} className="shrink-0">
              {trustBusy && <Loader2 className="h-[12px] w-[12px] animate-spin" />}
              {t("devTools.trustHooks")}
            </Button>
          </div>
        )}

        {hasProjectHooks && projectTrusted && (
          <div className="border-border-subtle/80 bg-surface-raised/50 flex items-center justify-between gap-3 rounded-[11px] border px-4 py-2">
            <div className="text-ink-muted flex min-w-0 items-center gap-2 text-[13px]">
              <ShieldCheck className="text-signal-success h-[14px] w-[14px] shrink-0" />
              <span className="truncate">{t("devTools.trusted")}</span>
            </div>
            <Button type="button" variant="ghost" size="xs" disabled={trustBusy} onClick={() => handleTrustChange(false)} className="text-ink-muted hover:text-ink-primary shrink-0 text-[11px]">
              {t("permissionRules.revokeAction")}
            </Button>
          </div>
        )}

        <HostSectionGuard
          loading={isInitialLoading && hooks.length === 0}
          loadingLabel={t("hooks.loading")}
          error={actionError ?? (entry?.status === "error" ? entry.error : null)}
          empty={groupedByEvent.length === 0}
          emptyMessage={t("hooks.empty")}
          cardClassName="py-8"
        >
          <div className="flex flex-col gap-6">
            {groupedByEvent.map(({ event, rules }) => (
              <div key={event.id} className="flex flex-col gap-3">
                <SettingGroupLabel>
                  {t(event.labelKey)} <span className="font-normal opacity-70">· {rules.length}</span>
                </SettingGroupLabel>
                <SettingCard>
                  {rules.map((rule) => {
                    const untrusted = rule.scope === "project_orbit" && !rule.trusted;
                    const scopedKey = `${rule.scope}:${rule.id}`;
                    return (
                      <SettingResourceRow
                        key={scopedKey}
                        title={rule.name}
                        icon={rule.action.type === "command" ? <Terminal /> : <Globe />}
                        description={<span className="font-mono">{formatActionPreview(rule.action)}</span>}
                        status={
                          <span className="block max-w-[160px] truncate" title={rule.matcher ?? undefined}>
                            {[rule.matcher, formatTimeoutLabel(rule.timeout_ms), untrusted ? t("devTools.untrusted") : null].filter(Boolean).join(" · ")}
                          </span>
                        }
                        onClick={() => setEditor({ open: true, rule })}
                        action={
                          <div className="flex items-center gap-2">
                            <IconButton tooltip={t("devTools.test")} disabled={untrusted || Boolean(testingId)} onClick={() => handleTest(rule)}>
                              {testingId === scopedKey ? <Loader2 className="animate-spin" /> : <Play />}
                            </IconButton>
                            <ToggleSwitch
                              checked={rule.enabled}
                              disabled={Boolean(togglingId)}
                              ariaLabel={t("devTools.toggle", { name: rule.name })}
                              onChange={(enabled) => handleToggle(rule, enabled)}
                            />
                          </div>
                        }
                      />
                    );
                  })}
                </SettingCard>
              </div>
            ))}
          </div>
        </HostSectionGuard>

        <details
          data-setting-id="devTools.recentRuns"
          className="flex flex-col gap-3 pt-1"
          open={runsExpanded}
          onToggle={(e) => setRunsExpanded(e.currentTarget.open)}
        >
          <summary className="text-ink-muted hover:text-ink-primary flex cursor-pointer items-center gap-2 px-1 text-[13px] font-medium transition-colors">
            {runsExpanded ? <ChevronDown className="size-[14px]" /> : <ChevronRight className="size-[14px]" />}
            <span>{t("devTools.recentRuns")}</span>
            <span className="tabular-nums opacity-70">({recentExecutions.length})</span>
          </summary>
          {runsExpanded && (
            <SettingCard>
              {recentExecutions.length === 0 ? (
                <div className="text-ink-muted px-4 py-5 text-center text-[13px]">{t("devTools.emptyRuns")}</div>
              ) : (
                recentExecutions.slice(0, 30).map((run) => {
                  const preview = run.reason || run.stderr_preview || run.stdout_preview;
                  const style = DECISION_STYLE[run.decision];
                  return (
                    <div key={run.id} className="flex flex-col gap-1 px-4 py-2">
                      <div className="flex items-center justify-between gap-2">
                        <div className="flex min-w-0 items-center gap-2">
                          <span className={cn("shrink-0 rounded px-2 py-1 text-[11px] font-medium", style.cls)}>
                            {t(style.key)}
                          </span>
                          <span className="text-ink-primary truncate text-[13px] font-medium">{run.hook_name}</span>
                          <span className="text-ink-muted shrink-0 text-[11px]">{t(eventMeta(run.event).labelKey)}</span>
                          {run.matched_target && (
                            <span className="text-ink-muted/80 truncate font-mono text-[11px]">({run.matched_target})</span>
                          )}
                        </div>
                        <div className="text-ink-muted flex shrink-0 items-center gap-2 text-[11px] tabular-nums">
                          {run.exit_code != null && <span className="font-mono">exit {run.exit_code}</span>}
                          <span>{run.duration_ms}ms</span>
                          <span className="opacity-70">{formatRelativeTime(run.executed_at_ms, getLocale())}</span>
                        </div>
                      </div>
                      {preview && (
                        <div className="text-ink-muted bg-surface-recessed/45 truncate rounded px-2 py-1 font-mono text-[11px]">
                          {preview}
                        </div>
                      )}
                    </div>
                  );
                })
              )}
            </SettingCard>
          )}
        </details>
      </HostSectionGuard>

      {editor && (
        <HookEditorDrawer
          open={editor.open}
          onClosed={() => setEditor(null)}
          hasProjectCwd={Boolean(effectiveCwd)}
          editing={editor.rule}
          onClose={() => setEditor((state) => state && { ...state, open: false })}
          onSave={(rule) => orbitActions.upsertLifecycleHook(hostId, effectiveCwd, rule)}
          onDelete={(rule) => orbitActions.deleteLifecycleHook(hostId, effectiveCwd, rule.id, rule.scope)}
        />
      )}
    </section>
  );
});
