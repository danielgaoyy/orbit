import { useEffect, useMemo, useState } from "react";
import { Plus, Search, Shield, ShieldBan, ShieldCheck, Trash2, X } from "lucide-react";
import {
  SettingCard,
  SettingErrorBanner,
  SettingGroupLabel,
  SettingSelect,
  SettingSelectField,
  SettingTextField,
  type SettingSelectOption,
} from "@/components/settings/settings-primitives";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Empty, EmptyDescription, EmptyHeader, EmptyMedia, EmptyTitle } from "@/components/ui/empty";
import { Field, FieldError, FieldGroup, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { SimpleTooltip } from "@/components/ui/overlays";
import { formatRelativeTimeLabel, useSharedRelativeNow } from "@/components/stage/stage-helpers";
import { type MessageKey, useI18n } from "@/lib/i18n";
import {
  PROVIDER_LIST,
  type PermissionRuleDecision,
  type PermissionRulePatternKind,
  type PermissionRuleRecord,
  type PermissionRuleScopeKind,
  type PermissionRuleToolKind,
  type ProviderKind,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import {
  basenameFromPath,
  countAlwaysAllowRules,
  createHostPermissionRulesSelector,
  createInitialPermissionRuleDraft,
  defaultPatternKindForTool,
  filterPermissionRules,
  formatProviderShortLabel,
  type PermissionRuleDraft,
  type PermissionRuleFilterTab,
} from "./permission-rules-model";

const TOOL_KIND_KEYS: Record<PermissionRuleToolKind, MessageKey> = {
  shell: "permissionRules.toolShell",
  file_write: "permissionRules.toolFileWrite",
  file_read: "permissionRules.toolFileRead",
  mcp_tool: "permissionRules.toolMcpTool",
  network: "permissionRules.toolNetwork",
  any: "permissionRules.toolAny",
};
const PATTERN_KIND_KEYS: Record<PermissionRulePatternKind, MessageKey> = {
  command_prefix: "permissionRules.patternCommandPrefix",
  exact_command: "permissionRules.patternExactCommand",
  path_glob: "permissionRules.patternPathGlob",
  tool_name: "permissionRules.patternToolName",
};
const PATTERN_PLACEHOLDER_KEYS: Record<PermissionRulePatternKind, MessageKey> = {
  command_prefix: "permissionRules.patternPlaceholderCommand",
  exact_command: "permissionRules.patternPlaceholderExact",
  path_glob: "permissionRules.patternPlaceholderGlob",
  tool_name: "permissionRules.patternPlaceholderTool",
};

const EMPTY_HOST_WORKSPACES: readonly { cwd: string; title: string }[] = Object.freeze([]);

function RuleRelativeTime({ isoTimestamp, prefixKey }: { isoTimestamp: string; prefixKey?: "permissionRules.lastMatched" }) {
  const { t, locale } = useI18n();
  const parsedMs = useMemo(() => { const ms = Date.parse(isoTimestamp); return Number.isFinite(ms) ? ms : 0; }, [isoTimestamp]);
  const nowMs = useSharedRelativeNow(parsedMs || Date.now());
  if (!parsedMs) return null;
  const rel = formatRelativeTimeLabel(parsedMs, nowMs, locale);
  return <span>{prefixKey ? t(prefixKey, { time: rel }) : rel}</span>;
}

export function PermissionRulesPanel({
  hostId, isOnline, embedded = false,
}: {
  hostId: string;
  isOnline: boolean;
  embedded?: boolean;
}) {
  const { t } = useI18n();
  const rulesSelector = useMemo(() => createHostPermissionRulesSelector(hostId), [hostId]);
  const rulesSnap = useOrbitSelector(rulesSelector);
  const hostWorkspaces = useOrbitSelector((s) => s.hostDetails[hostId]?.workspaces ?? EMPTY_HOST_WORKSPACES);

  const uniqueWorkspacePaths = useMemo(
    () => Array.from(new Set(hostWorkspaces.map((ws) => ws.cwd.trim()).filter(Boolean))),
    [hostWorkspaces],
  );

  const [query, setQuery] = useState("");
  const [filterTab, setFilterTab] = useState<PermissionRuleFilterTab>("all");
  const [showAddForm, setShowAddForm] = useState(false);
  const [draft, setDraft] = useState<PermissionRuleDraft>(() => createInitialPermissionRuleDraft(uniqueWorkspacePaths[0] ?? ""));
  const [formError, setFormError] = useState<string | null>(null);
  const [revokeTarget, setRevokeTarget] = useState<PermissionRuleRecord | null>(null);
  const [confirmRevokeAllOpen, setConfirmRevokeAllOpen] = useState(false);

  useEffect(() => {
    if (isOnline && hostId) void orbitActions.loadPermissionRules(hostId);
  }, [isOnline, hostId]);

  const filteredRules = useMemo(() => filterPermissionRules(rulesSnap.rules, query, filterTab), [rulesSnap.rules, query, filterTab]);
  const alwaysAllowCount = useMemo(() => countAlwaysAllowRules(rulesSnap.rules), [rulesSnap.rules]);
  const patchDraft = (next: Partial<PermissionRuleDraft>) => setDraft((prev) => ({ ...prev, ...next }));

  const filterOptions: SettingSelectOption<PermissionRuleFilterTab>[] = [
    { value: "all", label: t("permissionRules.filterAll") },
    { value: "always_allow", label: t("permissionRules.filterAlwaysAllow") },
    { value: "manual", label: t("permissionRules.filterManual") },
    { value: "deny", label: t("permissionRules.filterDeny") },
  ];
  const decisionOptions: SettingSelectOption<PermissionRuleDecision>[] = [
    { value: "allow", label: t("permissionRules.decisionAllow") },
    { value: "deny", label: t("permissionRules.decisionDeny") },
  ];
  const scopeOptions: SettingSelectOption<PermissionRuleScopeKind>[] = [
    { value: "project", label: t("permissionRules.scopeProject") },
    { value: "host", label: t("permissionRules.scopeHost") },
  ];
  const toolOptions: SettingSelectOption<PermissionRuleToolKind>[] = (Object.keys(TOOL_KIND_KEYS) as PermissionRuleToolKind[])
    .map((value) => ({ value, label: t(TOOL_KIND_KEYS[value]) }));
  const patternKindOptions: SettingSelectOption<PermissionRulePatternKind>[] = (Object.keys(PATTERN_KIND_KEYS) as PermissionRulePatternKind[])
    .map((value) => ({ value, label: t(PATTERN_KIND_KEYS[value]) }));
  const providerOptions: SettingSelectOption<ProviderKind | "all">[] = [
    { value: "all", label: t("permissionRules.providerAll") },
    ...PROVIDER_LIST.map((p) => ({ value: p.id, label: p.label })),
    { value: "acp", label: "ACP" },
  ];

  const formatMatchCount = (count: number) =>
    count <= 0 ? t("permissionRules.matchCountZero") : count === 1 ? t("permissionRules.matchCountOne") : t("permissionRules.matchCountMany", { count });

  const handleSaveRule = async () => {
    const trimmedPattern = draft.pattern.trim();
    if (!trimmedPattern) return setFormError(t("permissionRules.errorPatternRequired"));
    const trimmedProject = draft.projectCwd.trim();
    if (draft.scopeKind === "project" && !trimmedProject) return setFormError(t("permissionRules.errorProjectPathRequired"));
    setFormError(null);
    const saved = await orbitActions.upsertPermissionRule(hostId, {
      scope_kind: draft.scopeKind,
      project_cwd: draft.scopeKind === "project" ? trimmedProject : null,
      provider: draft.provider === "all" ? null : draft.provider,
      tool_kind: draft.toolKind,
      pattern_kind: draft.patternKind,
      pattern: trimmedPattern,
      decision: draft.decision,
      source: "manual",
      note: draft.note.trim() || null,
    });
    if (saved) {
      setShowAddForm(false);
      setDraft(createInitialPermissionRuleDraft(uniqueWorkspacePaths[0] ?? ""));
      orbitActions.showToast(t("permissionRules.ruleSavedToast"));
    }
  };

  const handleConfirmRevokeAllAlwaysAllow = async () => {
    const targets = rulesSnap.rules.filter((r) => r.source === "always_allow_grant");
    let removed = 0;
    for (const rule of targets) {
      if (await orbitActions.deletePermissionRule(hostId, rule.id)) removed += 1;
    }
    if (removed > 0) orbitActions.showToast(t("permissionRules.rulesRevokedBatchToast", { count: removed }));
  };

  const isLoading = isOnline && (rulesSnap.status === "idle" || rulesSnap.status === "loading") && rulesSnap.rules.length === 0;
  const canSaveRule = Boolean(draft.pattern.trim()) && (draft.scopeKind !== "project" || Boolean(draft.projectCwd.trim()));

  const actionButtons = isOnline ? (
    <div className="flex shrink-0 items-center gap-2">
      {alwaysAllowCount >= 2 && (
        <Button type="button" variant="ghost" size={embedded ? "sm" : "xs"} disabled={rulesSnap.saving} onClick={() => setConfirmRevokeAllOpen(true)} className="text-ink-muted hover:text-signal-danger text-[13px]">
          {t("permissionRules.revokeAllAlwaysAllow", { count: alwaysAllowCount })}
        </Button>
      )}
      <Button
        type="button"
        variant="outline"
        size={embedded ? "sm" : "xs"}
        disabled={rulesSnap.saving}
        onClick={() => {
          if (showAddForm) setShowAddForm(false);
          else {
            setFormError(null);
            setDraft((prev) => ({ ...createInitialPermissionRuleDraft(uniqueWorkspacePaths[0] ?? prev.projectCwd) }));
            setShowAddForm(true);
          }
        }}
        className={embedded ? "text-[13px]" : undefined}
      >
        {showAddForm ? <X className="size-[13px]" /> : <Plus className="size-[13px]" />}
        <span>{showAddForm ? t("common.cancel") : t("permissionRules.addRule")}</span>
      </Button>
    </div>
  ) : null;

  const body = (
    <>
      <div className="flex flex-col gap-3 px-4 py-3">
        <div className="text-ink-secondary text-[13px] leading-[1.45]">{t("permissionRules.sectionSubtitle")}</div>
        <div className="flex flex-wrap items-center gap-2">
          <div className="relative min-w-[200px] flex-1">
            <Search className="text-ink-faint pointer-events-none absolute top-1/2 left-2.5 size-3.5 -translate-y-1/2" />
            <Input type="text" value={query} disabled={!isOnline} onChange={(e) => setQuery(e.target.value)} placeholder={t("permissionRules.searchPlaceholder")} className="h-[30px] pl-8 text-[13px]" />
          </div>
          <SettingSelect value={filterTab} options={filterOptions} disabled={!isOnline} size="sm" onChange={setFilterTab} triggerClassName="w-[144px]" menuClassName="w-[168px]" />
          {embedded && actionButtons}
        </div>
        <SettingErrorBanner message={rulesSnap.error} />
      </div>

      {showAddForm && (
        <div className="bg-surface-recessed/55 px-4 py-3">
          <FieldGroup className="gap-3">
            <div className="grid grid-cols-2 gap-3 sm:grid-cols-3">
              <SettingSelectField label={t("permissionRules.decisionLabel")} value={draft.decision} options={decisionOptions} disabled={rulesSnap.saving} size="sm" align="start" triggerClassName="w-full" onChange={(decision) => patchDraft({ decision })} />
              <SettingSelectField label={t("permissionRules.scopeLabel")} value={draft.scopeKind} options={scopeOptions} disabled={rulesSnap.saving} size="sm" align="start" triggerClassName="w-full" onChange={(scopeKind) => patchDraft({ scopeKind })} />
              <SettingSelectField label={t("permissionRules.providerLabel")} value={draft.provider} options={providerOptions} disabled={rulesSnap.saving} size="sm" align="start" triggerClassName="w-full" onChange={(provider) => patchDraft({ provider })} />
              <SettingSelectField
                label={t("permissionRules.toolLabel")}
                value={draft.toolKind}
                options={toolOptions}
                disabled={rulesSnap.saving}
                size="sm"
                align="start"
                triggerClassName="w-full"
                onChange={(toolKind) => patchDraft({ toolKind, patternKind: defaultPatternKindForTool(toolKind) })}
              />
              <SettingSelectField label={t("permissionRules.patternKindLabel")} value={draft.patternKind} options={patternKindOptions} disabled={rulesSnap.saving} size="sm" align="start" triggerClassName="w-full" onChange={(patternKind) => patchDraft({ patternKind })} />
            </div>

            {draft.scopeKind === "project" && (
              <SettingTextField
                id="orbit-perm-rule-project"
                label={t("permissionRules.projectPathLabel")}
                value={draft.projectCwd}
                disabled={rulesSnap.saving}
                placeholder={t("permissionRules.projectPathPlaceholder")}
                mono
                inputClassName="h-[30px]"
                error={formError && !draft.projectCwd.trim() ? undefined : undefined}
                onChange={(projectCwd) => patchDraft({ projectCwd })}
              >
                {uniqueWorkspacePaths.length > 0 && (
                  <div className="flex flex-wrap items-center gap-1 pt-1">
                    {uniqueWorkspacePaths.slice(0, 5).map((wsPath) => (
                      <button
                        key={wsPath}
                        type="button"
                        onClick={() => patchDraft({ projectCwd: wsPath })}
                        className={cn(
                          "border-border-subtle hover:bg-surface-recessed cursor-pointer rounded-[6px] border px-2 py-1 font-mono text-[11px] transition-colors",
                          draft.projectCwd.trim() === wsPath ? "bg-surface-recessed text-ink-primary font-medium" : "bg-surface-raised text-ink-muted",
                        )}
                      >
                        {basenameFromPath(wsPath)}
                      </button>
                    ))}
                  </div>
                )}
              </SettingTextField>
            )}

            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <Field data-invalid={Boolean(formError && !draft.pattern.trim()) || undefined}>
                <FieldLabel htmlFor="orbit-perm-rule-pattern">{t("permissionRules.patternLabel")}</FieldLabel>
                <Input
                  id="orbit-perm-rule-pattern"
                  type="text"
                  value={draft.pattern}
                  disabled={rulesSnap.saving}
                  aria-invalid={Boolean(formError && !draft.pattern.trim()) || undefined}
                  onChange={(e) => patchDraft({ pattern: e.target.value })}
                  onKeyDown={(e) => { if (e.key === "Enter") { e.preventDefault(); void handleSaveRule(); } }}
                  placeholder={t(PATTERN_PLACEHOLDER_KEYS[draft.patternKind])}
                  className="h-[30px] font-mono text-[13px]"
                />
              </Field>
              <SettingTextField id="orbit-perm-rule-note" label={t("permissionRules.noteLabel")} value={draft.note} disabled={rulesSnap.saving} placeholder={t("permissionRules.notePlaceholder")} inputClassName="h-[30px] text-[13px]" onChange={(note) => patchDraft({ note })} />
            </div>

            {formError && <FieldError>{formError}</FieldError>}

            <div className="flex items-center justify-end gap-2">
              <Button type="button" variant="ghost" size="sm" disabled={rulesSnap.saving} onClick={() => { setShowAddForm(false); setFormError(null); }}>
                {t("common.cancel")}
              </Button>
              <Button type="button" size="sm" disabled={rulesSnap.saving || !canSaveRule} onClick={() => void handleSaveRule()}>
                {rulesSnap.saving && <OrbitSpinner size={12} />}
                <span>{t(rulesSnap.saving ? "permissionRules.savingRule" : "permissionRules.saveRule")}</span>
              </Button>
            </div>
          </FieldGroup>
        </div>
      )}

      {isLoading ? (
        <div className="text-ink-muted flex items-center justify-center gap-2 px-4 py-8 text-[13px]">
          <OrbitSpinner size={14} />
          <span>{t("permissionRules.loading")}</span>
        </div>
      ) : rulesSnap.rules.length === 0 ? (
        <Empty className="py-7">
          <EmptyHeader>
            <EmptyMedia variant="icon"><Shield /></EmptyMedia>
            <EmptyTitle className="text-[13px]">{t("permissionRules.emptyTitle")}</EmptyTitle>
            <EmptyDescription>{t("permissionRules.emptyDescription")}</EmptyDescription>
          </EmptyHeader>
        </Empty>
      ) : filteredRules.length === 0 ? (
        <div className="text-ink-muted px-4 py-6 text-center text-[13px]">{t("permissionRules.noFilterMatches")}</div>
      ) : (
        <div className="orbit-native-scroll divide-border-subtle max-h-[340px] divide-y overflow-y-auto overscroll-contain">
          {filteredRules.map((rule) => {
            const isDeny = rule.decision === "deny";
            const providerLabel = formatProviderShortLabel(rule.provider) ?? t("permissionRules.providerAll");
            const projectName = rule.scope_kind === "project" ? basenameFromPath(rule.project_cwd) : null;
            return (
              <div key={rule.id} className="hover:bg-surface-recessed/35 flex items-start justify-between gap-3 px-4 py-3 transition-colors">
                <div className="flex min-w-0 flex-1 flex-col gap-2">
                  <div className="flex flex-wrap items-center gap-2">
                    <Badge variant={isDeny ? "destructive" : "success"}>
                      {isDeny ? <ShieldBan className="size-3" /> : <ShieldCheck className="size-3" />}
                      <span>{t(isDeny ? "permissionRules.decisionDeny" : "permissionRules.decisionAllow")}</span>
                    </Badge>
                    <code className="text-ink-primary min-w-0 truncate font-mono text-[13px] font-medium">{rule.pattern}</code>
                  </div>
                  <div className="text-ink-muted flex flex-wrap items-center gap-2 text-[11px]">
                    {rule.scope_kind === "project" ? (
                      <SimpleTooltip label={rule.project_cwd ?? ""} side="top">
                        <Badge variant="outline" className="font-mono text-[11px]">
                          {t("permissionRules.scopeProject")}: {projectName || rule.project_cwd}
                        </Badge>
                      </SimpleTooltip>
                    ) : (
                      <Badge variant="outline" className="text-[11px]">{t("permissionRules.scopeHost")}</Badge>
                    )}
                    <Badge variant="secondary" className="text-[11px]">
                      {t(rule.source === "always_allow_grant" ? "permissionRules.sourceAlwaysAllow" : "permissionRules.sourceManual")}
                    </Badge>
                    <span>{t(TOOL_KIND_KEYS[rule.tool_kind])} · {t(PATTERN_KIND_KEYS[rule.pattern_kind])}</span>
                    <span aria-hidden="true">·</span>
                    <span>{providerLabel}</span>
                    <span aria-hidden="true">·</span>
                    <span className="font-mono tabular-nums">{formatMatchCount(rule.match_count)}</span>
                    <span aria-hidden="true">·</span>
                    {rule.last_matched_at
                      ? <RuleRelativeTime isoTimestamp={rule.last_matched_at} prefixKey="permissionRules.lastMatched" />
                      : <RuleRelativeTime isoTimestamp={rule.created_at} />}
                  </div>
                  {rule.note && <div className="text-ink-tertiary truncate text-[11px]">{rule.note}</div>}
                </div>
                <SimpleTooltip label={t("permissionRules.revokeAction")} side="top">
                  <Button
                    type="button"
                    variant="ghost"
                    size="icon-xs"
                    disabled={rulesSnap.saving}
                    aria-label={`${t("permissionRules.revokeAction")} ${rule.pattern}`}
                    onClick={() => setRevokeTarget(rule)}
                    className="text-ink-muted hover:bg-signal-danger-bg hover:text-signal-danger shrink-0"
                  >
                    <Trash2 className="size-3.5" />
                  </Button>
                </SimpleTooltip>
              </div>
            );
          })}
        </div>
      )}
    </>
  );

  const dialogs = (
    <>
      <ConfirmDialog
        open={revokeTarget !== null}
        onOpenChange={(open) => { if (!open) setRevokeTarget(null); }}
        title={t("permissionRules.revokeTitle")}
        description={t("permissionRules.revokeDescription")}
        detail={
          revokeTarget ? (
            <div className="flex flex-col gap-1">
              <div className="text-ink-primary font-mono text-[13px] font-medium break-all">{revokeTarget.pattern}</div>
              <div className="text-ink-muted text-[11px]">
                {revokeTarget.scope_kind === "project" ? `${t("permissionRules.scopeProject")}: ${revokeTarget.project_cwd ?? ""}` : t("permissionRules.scopeHost")}
              </div>
            </div>
          ) : undefined
        }
        confirmLabel={t("permissionRules.revokeAction")}
        tone="danger"
        onConfirm={async () => {
          if (revokeTarget && await orbitActions.deletePermissionRule(hostId, revokeTarget.id)) {
            orbitActions.showToast(t("permissionRules.ruleRevokedToast"));
          }
        }}
      />
      <ConfirmDialog
        open={confirmRevokeAllOpen}
        onOpenChange={setConfirmRevokeAllOpen}
        title={t("permissionRules.revokeAllTitle")}
        description={t("permissionRules.revokeAllDescription", { count: alwaysAllowCount })}
        confirmLabel={t("permissionRules.revokeAction")}
        tone="danger"
        onConfirm={handleConfirmRevokeAllAlwaysAllow}
      />
    </>
  );

  if (embedded) {
    return (<><div className="divide-border-subtle divide-y">{body}</div>{dialogs}</>);
  }

  return (
    <div className="flex flex-col gap-3">
      <SettingGroupLabel action={actionButtons ?? undefined}>
        <span className="inline-flex items-center gap-2">
          <span>{t("permissionRules.sectionTitle")}</span>
          {rulesSnap.rules.length > 0 && <span className="text-ink-faint font-mono tabular-nums">{rulesSnap.rules.length}</span>}
        </span>
      </SettingGroupLabel>
      <SettingCard>{body}</SettingCard>
      {dialogs}
    </div>
  );
}
