import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { AlertTriangle, BookOpen, Loader2, Pencil, Plus, Trash2 } from "lucide-react";
import {
  HostResourceActions,
  HostSectionGuard,
  SettingCard,
  SettingDrawerFooter,
  SettingErrorBanner,
  SettingGroupLabel,
  SettingSectionHeader,
  SettingSelectField,
  SettingTextField,
  ToggleSwitch,
  type SettingSelectOption,
  errorMessage,
} from "@/components/settings/settings-primitives";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from "@/components/ui/dialog-tabs";
import { Field, FieldLabel } from "@/components/ui/field";
import { Segmented } from "@/components/ui/segmented";
import { Textarea } from "@/components/ui/textarea";
import { t, type MessageKey } from "@/lib/i18n";
import type { PathScopedRule, RuleScope, RuleTriggerMode, UpsertPathRuleParams } from "@/lib/orbit-ipc";
import { cn, estimateTokensApprox } from "@/lib/utils";
import { useAutoRevalidate } from "@/lib/auto-revalidate";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const WARN_TOKEN_BUDGET = 8_000;
const HARD_CAP_TOKENS = 24_000;
const RULE_PATH_REGEX = /^[A-Za-z0-9][A-Za-z0-9_-]{0,63}(?:\/[A-Za-z0-9][A-Za-z0-9_-]{0,63}){0,3}$/;

const TRIGGER_GROUPS: { mode: RuleTriggerMode; label: MessageKey; hint: MessageKey }[] = [
  { mode: "always", label: "context.triggerAlways", hint: "context.triggerAlwaysHint" },
  { mode: "glob_auto_attach", label: "context.triggerGlob", hint: "context.triggerGlobHint" },
  { mode: "agent_decided", label: "context.triggerAgent", hint: "context.triggerAgentHint" },
  { mode: "manual", label: "context.triggerManual", hint: "context.triggerManualHint" },
];

const SCOPE_OPTIONS: SettingSelectOption<RuleScope>[] = [
  { value: "project_orbit", label: ".orbit/rules/*.md" },
  { value: "project_claude", label: ".claude/rules/*.md" },
  { value: "project_cursor", label: ".cursor/rules/*.mdc" },
  { value: "user_global", label: "~/.orbit/rules/*.md" },
];

const SCOPE_BADGE: Partial<Record<RuleScope, string>> = {
  project_orbit: ".orbit",
  project_claude: ".claude",
  project_cursor: ".cursor",
};
const scopeBadgeLabel = (scope: RuleScope) => SCOPE_BADGE[scope] ?? t("context.scopeGlobal");

function parseGlobsInput(raw: string): string[] {
  const out: string[] = [];
  for (const line of raw.split("\n")) {
    let cur = "";
    let braceDepth = 0;
    for (const ch of line) {
      if (ch === "{") { braceDepth += 1; cur += ch; }
      else if (ch === "}") { braceDepth = Math.max(0, braceDepth - 1); cur += ch; }
      else if (ch === "," && braceDepth === 0) { const trimmed = cur.trim(); if (trimmed) out.push(trimmed); cur = ""; }
      else cur += ch;
    }
    const tail = cur.trim();
    if (tail) out.push(tail);
  }
  return Array.from(new Set(out));
}

function RuleEditorModal({
  hostId, cwd, hasProjectCwd, editing, onClose, onSave, onDelete,
}: {
  hostId: string;
  cwd: string;
  hasProjectCwd: boolean;
  editing: PathScopedRule | null;
  onClose: () => void;
  onSave: (params: UpsertPathRuleParams) => Promise<void>;
  onDelete: (rule: PathScopedRule) => Promise<void>;
}) {
  const initial = useMemo(() => ({
    scope: (editing?.scope ?? (hasProjectCwd ? "project_orbit" : "user_global")) as RuleScope,
    name: editing?.name ?? "",
    triggerMode: (editing?.trigger_mode ?? "glob_auto_attach") as RuleTriggerMode,
    globsText: editing ? editing.globs.join(", ") : "",
    description: editing?.description ?? "",
    body: editing?.body ?? "",
    enabled: editing?.enabled ?? true,
  }), [editing, hasProjectCwd]);

  const [draft, setDraft] = useState(initial);
  const [saving, setSaving] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [confirmDiscard, setConfirmDiscard] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const patch = (next: Partial<typeof initial>) => {
    setDraft((prev) => ({ ...prev, ...next }));
    setConfirmDiscard(false);
  };
  const busy = saving || deleting;
  const isDirty = (Object.keys(initial) as (keyof typeof initial)[]).some((k) => draft[k] !== initial[k]);

  const requestClose = useCallback(() => {
    if (busy) return;
    if (isDirty) setConfirmDiscard(true);
    else onClose();
  }, [busy, isDirty, onClose]);

  const approxTokens = useMemo(() => estimateTokensApprox(draft.body), [draft.body]);
  const parsedGlobs = useMemo(
    () => (draft.triggerMode === "glob_auto_attach" ? parseGlobsInput(draft.globsText) : []),
    [draft.triggerMode, draft.globsText],
  );
  const canSubmit = (Boolean(editing) || Boolean(draft.name.trim())) &&
    (draft.triggerMode !== "glob_auto_attach" || parsedGlobs.length > 0);
  const activeHint = TRIGGER_GROUPS.find((g) => g.mode === draft.triggerMode)?.hint;
  const scopeOptions = useMemo(
    () => SCOPE_OPTIONS.map((opt) => ({ ...opt, disabled: !hasProjectCwd && opt.value !== "user_global" })),
    [hasProjectCwd],
  );

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (busy) return;
    const cleanName = draft.name.trim();
    if (!editing && !RULE_PATH_REGEX.test(cleanName)) return setError(t("context.ruleNameError"));
    if (draft.triggerMode === "glob_auto_attach" && parsedGlobs.length === 0) return setError(t("context.ruleGlobError"));

    setError(null);
    setConfirmDiscard(false);
    setSaving(true);
    try {
      await onSave({
        hostId, cwd, scope: draft.scope, name: cleanName, description: draft.description.trim(),
        triggerMode: draft.triggerMode, globs: parsedGlobs, enabled: draft.enabled,
        body: draft.body, expectedEtag: editing?.etag ?? null,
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
    <Dialog
      open
      onOpenChange={(nextOpen) => {
        if (!nextOpen) {
          if (confirmDiscard && !busy) setConfirmDiscard(false);
          else requestClose();
        }
      }}
    >
      <DialogContent closeDisabled={busy} className="flex max-h-[88vh] max-w-[540px] flex-col gap-0 p-0">
        <DialogHeader className="px-5 pt-5 pr-12 pb-4">
          <DialogTitle>{editing ? t("context.editRule", { name: editing.name }) : t("context.newRule")}</DialogTitle>
          {editing && (
            <DialogDescription className="truncate font-mono text-[11px]">{editing.relative_path}</DialogDescription>
          )}
        </DialogHeader>

        <form onSubmit={(e) => void handleSubmit(e)} className="orbit-native-scroll flex min-h-0 flex-1 flex-col gap-3 overflow-y-auto overscroll-contain px-5 pb-5">
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <SettingTextField
              id="rule-name"
              label={t("context.name")}
              value={draft.name}
              disabled={Boolean(editing) || busy}
              placeholder="rust-guidelines"
              mono
              onChange={(name) => patch({ name })}
            />
            <SettingSelectField
              label={t("context.scope")}
              value={draft.scope}
              options={scopeOptions}
              disabled={Boolean(editing) || busy}
              triggerClassName="h-[32px] w-full"
              onChange={(scope) => patch({ scope })}
            />
          </div>

          <Field>
            <div className="flex items-center justify-between">
              <FieldLabel>{t("context.triggerMode")}</FieldLabel>
              <span className="text-ink-muted text-[11px]">{activeHint && t(activeHint)}</span>
            </div>
            <Segmented<RuleTriggerMode>
              value={draft.triggerMode}
              onValueChange={(triggerMode) => patch({ triggerMode })}
              ariaLabel={t("context.triggerMode")}
              disabled={busy}
              fullWidth
              options={TRIGGER_GROUPS.map((g) => ({ value: g.mode, label: t(g.label) }))}
            />
          </Field>

          {draft.triggerMode === "glob_auto_attach" && (
            <SettingTextField
              id="rule-globs"
              label={t("context.globPatterns")}
              value={draft.globsText}
              disabled={busy}
              mono
              placeholder="**/*.rs, !**/tests/**"
              description={t("context.globHint")}
              onChange={(globsText) => patch({ globsText })}
            />
          )}

          <SettingTextField
            id="rule-description"
            label={t("context.ruleDescription")}
            value={draft.description}
            disabled={busy}
            placeholder={draft.triggerMode === "agent_decided" ? t("context.whenToRead") : t("context.optionalSummary")}
            onChange={(description) => patch({ description })}
          />

          <Field>
            <div className="flex items-center justify-between">
              <FieldLabel htmlFor="rule-body">{t("context.ruleBody")}</FieldLabel>
              <span className="text-ink-muted text-[11px] tabular-nums">~{approxTokens.toLocaleString()} tok</span>
            </div>
            <Textarea
              id="rule-body"
              value={draft.body}
              disabled={busy}
              onChange={(e) => patch({ body: e.target.value })}
              rows={8}
              placeholder={t("context.rulePlaceholder")}
              className="min-h-[150px] resize-y font-mono text-[13px] leading-relaxed"
            />
          </Field>

          <Field orientation="horizontal" className="pt-1">
            <FieldLabel className="text-[13px] font-normal">{t("context.enabled")}</FieldLabel>
            <ToggleSwitch checked={draft.enabled} disabled={busy} onChange={(enabled) => patch({ enabled })} ariaLabel={t("context.enabled")} />
          </Field>

          <SettingErrorBanner message={error} />

          {confirmDiscard && (
            <div className="border-signal-warning-border bg-signal-warning-bg flex items-center justify-between gap-2 rounded-[8px] border px-3 py-2 text-[13px]">
              <span className="text-signal-warning">{t("context.discardTitle")}</span>
              <div className="flex items-center gap-2">
                <Button type="button" variant="ghost" size="xs" onClick={() => setConfirmDiscard(false)}>{t("context.keepEditing")}</Button>
                <Button type="button" size="xs" onClick={onClose} className="border-signal-warning-border bg-signal-warning-bg text-signal-warning hover:bg-surface-raised border">
                  {t("review.discard")}
                </Button>
              </div>
            </div>
          )}

          <div className="border-border-subtle mt-1 border-t pt-3">
            <SettingDrawerFooter
              saving={saving}
              busy={busy}
              canSubmit={canSubmit}
              submitLabel={t("permissionRules.saveRule")}
              onCancel={requestClose}
              left={
                <div>
                  {editing && !confirmDelete && (
                    <Button type="button" variant="ghost" size="sm" disabled={busy} onClick={() => setConfirmDelete(true)} className="text-ink-muted hover:text-signal-danger">
                      <Trash2 className="size-[14px]" />
                      {t("common.delete")}
                    </Button>
                  )}
                  {editing && confirmDelete && (
                    <div className="flex items-center gap-2">
                      <Button type="button" variant="destructive" size="sm" disabled={busy} onClick={() => void handleDelete()}>
                        {deleting && <Loader2 className="size-3 animate-spin" />}
                        {t("common.delete")}
                      </Button>
                      <Button type="button" variant="ghost" size="sm" disabled={busy} onClick={() => setConfirmDelete(false)}>
                        {t("common.cancel")}
                      </Button>
                    </div>
                  )}
                </div>
              }
            />
          </div>
        </form>
      </DialogContent>
    </Dialog>
  );
}

export const HostRulesSection = memo(function HostRulesSection({
  hostId, cwd: activeCwd,
}: {
  hostId: string;
  cwd: string;
}) {
  const scopeKey = `${hostId}::${activeCwd}`;
  const snapshot = useOrbitSelector((s) => s.pathRulesByScope[scopeKey] ?? null);
  const snapshotRef = useRef(snapshot);
  snapshotRef.current = snapshot;
  const refreshSeqRef = useRef(0);
  const [loading, setLoading] = useState(() => !snapshot);
  const [togglingIds, setTogglingIds] = useState<Set<string>>(() => new Set());
  const [modalState, setModalState] = useState<{ open: false } | { open: true; editing: PathScopedRule | null }>({ open: false });

  const refresh = useCallback(async (options?: { silent?: boolean }) => {
    const seq = ++refreshSeqRef.current;
    if (!options?.silent) setLoading(true);
    try { await orbitActions.refreshPathRules(hostId, activeCwd); }
    finally { if (refreshSeqRef.current === seq) setLoading(false); }
  }, [hostId, activeCwd]);

  useEffect(() => { void refresh({ silent: Boolean(snapshotRef.current) }); }, [refresh]);

  useAutoRevalidate({
    scopeKey,
    enabled: true,
    focusCooldownMs: 15_000,
    shouldSkip: () => modalState.open,
    onRevalidate: () => refresh({ silent: true }),
  });

  const rules = snapshot?.rules ?? [];
  const totalAlwaysTokens = snapshot?.total_always_tokens ?? 0;
  const budgetWarning = snapshot?.token_budget_warning ?? false;
  const budgetRatio = Math.min(100, Math.round((totalAlwaysTokens / WARN_TOKEN_BUDGET) * 100));
  const groupedRules = useMemo(
    () => TRIGGER_GROUPS.map((group) => ({ ...group, items: rules.filter((r) => r.trigger_mode === group.mode) })).filter((g) => g.items.length > 0),
    [rules],
  );

  const handleToggleRule = async (rule: PathScopedRule, nextEnabled: boolean) => {
    setTogglingIds((prev) => new Set(prev).add(rule.id));
    try {
      await orbitActions.upsertPathRule({
        hostId, cwd: activeCwd, scope: rule.scope, name: rule.name, description: rule.description,
        triggerMode: rule.trigger_mode, globs: rule.globs, enabled: nextEnabled, body: rule.body, expectedEtag: rule.etag,
      });
    } catch (err) {
      orbitActions.showToast(errorMessage(err));
    } finally {
      setTogglingIds((prev) => { const next = new Set(prev); next.delete(rule.id); return next; });
    }
  };

  return (
    <div data-setting-id="settings.subTabRules" className="flex flex-col gap-6">
      <SettingSectionHeader
        subpage
        title={t("context.pathRules")}
        description={t("context.pathRulesDescription")}
        action={
          <HostResourceActions
            addLabel={t("context.newRule")}
            addVariant="default"
            onAdd={() => setModalState({ open: true, editing: null })}
          />
        }
      />

      <SettingCard>
        <div data-setting-id="context.ruleBudget" className="flex flex-col gap-2 px-4 py-3">
          <div className="flex items-center justify-between gap-2 text-[13px]">
            <span className="text-ink-muted flex items-center gap-2">
              {t("context.ruleBudget")}
              {budgetWarning && (
                <span className="bg-signal-warning-bg text-signal-warning inline-flex items-center gap-1 rounded px-2 py-1 text-[11px] font-medium">
                  <AlertTriangle className="size-3" />
                  {t("context.highBudget")}
                </span>
              )}
            </span>
            <span className="text-ink-secondary font-mono text-[11px] tabular-nums">
              {totalAlwaysTokens.toLocaleString()} / {WARN_TOKEN_BUDGET.toLocaleString()} tok{" "}
              <span className="text-ink-muted">({t("context.maxTokens", { count: HARD_CAP_TOKENS.toLocaleString() })})</span>
            </span>
          </div>
          <div className="bg-surface-recessed h-[4px] w-full overflow-hidden rounded-full">
            <div
              style={{ width: `${budgetRatio}%` }}
              className={cn(
                "h-full rounded-full transition-none",
                totalAlwaysTokens > HARD_CAP_TOKENS ? "bg-signal-danger" : budgetWarning ? "bg-signal-warning" : "bg-ink-primary/65",
              )}
            />
          </div>
        </div>
      </SettingCard>

      <HostSectionGuard
        loading={loading && !snapshot}
        empty={groupedRules.length === 0}
        emptyContent={
          <SettingCard>
            <div className="flex flex-col items-center justify-center gap-2 px-6 py-10 text-center">
              <BookOpen className="text-ink-muted size-6 stroke-[1.5]" />
              <div className="text-ink-primary text-[13px] font-medium">{t("context.noRules")}</div>
              <p className="text-ink-muted max-w-[360px] text-[13px] leading-relaxed">{t("context.noRulesHint")}</p>
              <Button type="button" variant="outline" size="sm" className="mt-2" onClick={() => setModalState({ open: true, editing: null })}>
                <Plus data-icon="inline-start" />
                {t("permissionRules.addRule")}
              </Button>
            </div>
          </SettingCard>
        }
      >
        <div className="flex flex-col gap-6">
          {groupedRules.map((group) => (
            <div key={group.mode} className="flex flex-col gap-3">
              <SettingGroupLabel action={<span className="text-ink-muted text-[11px]">{t(group.hint)}</span>}>
                {t(group.label)} ({group.items.length})
              </SettingGroupLabel>
              <SettingCard>
                {group.items.map((rule) => (
                  <div key={rule.id} className={cn("flex items-start justify-between gap-3 px-4 py-3 transition-opacity", !rule.enabled && "opacity-55")}>
                    <div className="flex min-w-0 flex-1 flex-col gap-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="text-ink-primary font-mono text-[13px] font-medium">{rule.name}</span>
                        <span className="bg-surface-recessed text-ink-muted rounded px-2 py-1 text-[11px] font-medium">{scopeBadgeLabel(rule.scope)}</span>
                        <span className="text-ink-muted font-mono text-[11px] tabular-nums">~{rule.approx_tokens.toLocaleString()} tok</span>
                      </div>
                      {rule.description && <p className="text-ink-muted text-[13px] leading-snug">{rule.description}</p>}
                      {rule.globs.length > 0 && (
                        <div className="flex flex-wrap gap-1 pt-1">
                          {rule.globs.map((g) => (
                            <span key={g} className="border-border-subtle bg-surface-base text-ink-muted rounded-[5px] border px-2 py-1 font-mono text-[11px]">{g}</span>
                          ))}
                        </div>
                      )}
                    </div>
                    <div className="flex shrink-0 items-center gap-2 pt-1">
                      <Button
                        type="button"
                        variant="ghost"
                        size="icon-xs"
                        aria-label={t("context.editRule", { name: rule.name })}
                        onClick={() => setModalState({ open: true, editing: rule })}
                      >
                        <Pencil />
                      </Button>
                      <ToggleSwitch
                        checked={rule.enabled}
                        disabled={togglingIds.has(rule.id)}
                        onChange={(next) => void handleToggleRule(rule, next)}
                        ariaLabel={t("context.toggleRule", { name: rule.name })}
                      />
                    </div>
                  </div>
                ))}
              </SettingCard>
            </div>
          ))}
        </div>
      </HostSectionGuard>

      {modalState.open && (
        <RuleEditorModal
          hostId={hostId}
          cwd={activeCwd}
          hasProjectCwd={activeCwd !== "~"}
          editing={modalState.editing}
          onClose={() => setModalState({ open: false })}
          onSave={async (params) => {
            await orbitActions.upsertPathRule(params);
            orbitActions.showToast(t("permissionRules.ruleSavedToast"));
          }}
          onDelete={async (rule) => {
            await orbitActions.deletePathRule({ hostId, cwd: activeCwd, path: rule.path });
            orbitActions.showToast(t("context.deletedRule", { name: rule.name }));
          }}
        />
      )}
    </div>
  );
});
