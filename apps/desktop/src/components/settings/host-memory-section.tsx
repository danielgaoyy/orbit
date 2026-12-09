import { memo, useCallback, useMemo, useState } from "react";
import { AlertTriangle, Brain, Check, Pencil, Plus, RefreshCw, Search, Trash2 } from "lucide-react";
import {
  HostSectionGuard,
  SettingCard,
  SettingDrawerFooter,
  SettingErrorBanner,
  SettingGroupLabel,
  SettingSectionHeader,
  SettingSelect,
  SettingSelectField,
  SettingTextField,
  SettingTextareaField,
  errorMessage,
  useHostIsOnline,
  useHostScopedResource,
} from "@/components/settings/settings-primitives";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from "@/components/ui/dialog-tabs";
import { Empty, EmptyDescription, EmptyHeader, EmptyMedia, EmptyTitle } from "@/components/ui/empty";
import { FieldGroup } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { type MessageKey, useI18n } from "@/lib/i18n";
import {
  type MemoryCategory,
  type MemoryStatus,
  type ProjectMemoryItem,
  type ProjectMemorySearchHit,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { cn, splitCommaList } from "@/lib/utils";
import { orbitActions } from "@/state/orbit-store";

const ALL_CATEGORIES: readonly MemoryCategory[] = [
  "architecture", "convention", "debugging", "workflow", "decision", "preference",
];
const CATEGORY_KEYS: Record<MemoryCategory, MessageKey> = {
  architecture: "memory.catArchitecture",
  convention: "memory.catConvention",
  debugging: "memory.catDebugging",
  workflow: "memory.catWorkflow",
  decision: "memory.catDecision",
  preference: "memory.catPreference",
};
const STATUS_KEYS: Record<MemoryStatus, MessageKey> = {
  confirmed: "memory.statusConfirmed",
  hypothesis: "memory.statusHypothesis",
  needs_revalidation: "memory.statusNeedsRevalidation",
};

interface MemoryRowEntry {
  item: ProjectMemoryItem;
  score: number | null;
}

const MemoryEditorDialog = memo(function MemoryEditorDialog({
  open, onOpenChange, hostId, activeCwd, editingItem, onSaved,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  hostId: string;
  activeCwd: string;
  editingItem: ProjectMemoryItem | null;
  onSaved: () => Promise<void>;
}) {
  const { t } = useI18n();
  const [draftTitle, setDraftTitle] = useState(editingItem?.title ?? "");
  const [draftContent, setDraftContent] = useState(editingItem?.content ?? "");
  const [draftCategory, setDraftCategory] = useState<MemoryCategory>(editingItem?.category ?? "convention");
  const [draftStatus, setDraftStatus] = useState<MemoryStatus>(editingItem?.status ?? "confirmed");
  const [draftFilePaths, setDraftFilePaths] = useState(editingItem ? editingItem.file_paths.join(", ") : "");
  const [draftTags, setDraftTags] = useState(editingItem ? editingItem.tags.join(", ") : "");
  const [saving, setSaving] = useState(false);

  const categoryOptions = useMemo(() => ALL_CATEGORIES.map((cat) => ({ value: cat, label: t(CATEGORY_KEYS[cat]) })), [t]);
  const statusOptions = useMemo(
    () => (["confirmed", "hypothesis", "needs_revalidation"] as const).map((s) => ({ value: s, label: t(STATUS_KEYS[s]) })),
    [t],
  );

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!activeCwd || !draftTitle.trim() || !draftContent.trim()) return;
    setSaving(true);
    try {
      await orbitIpc.upsertProjectMemory({
        host_id: hostId,
        cwd: activeCwd,
        id: editingItem?.id ?? null,
        title: draftTitle.trim(),
        content: draftContent.trim(),
        category: draftCategory,
        status: draftStatus,
        file_paths: splitCommaList(draftFilePaths),
        tags: splitCommaList(draftTags),
      });
      onOpenChange(false);
      orbitActions.showToast(t("memory.savedToast"));
      await onSaved();
    } catch (err) {
      orbitActions.showToast(errorMessage(err));
    } finally {
      setSaving(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="max-w-[520px]">
        <DialogHeader>
          <DialogTitle>{editingItem ? t("memory.editDialogTitle") : t("memory.createDialogTitle")}</DialogTitle>
          <DialogDescription>{activeCwd}</DialogDescription>
        </DialogHeader>
        <form onSubmit={(e) => void handleSubmit(e)} className="flex flex-col gap-4 pt-1">
          <FieldGroup>
            <SettingTextField id="memory-title" label={t("memory.fieldTitle")} value={draftTitle} placeholder={t("memory.fieldTitlePlaceholder")} required onChange={setDraftTitle} />
            <SettingTextareaField id="memory-content" label={t("memory.fieldContent")} rows={4} value={draftContent} placeholder={t("memory.fieldContentPlaceholder")} required onChange={setDraftContent} />
            <div className="grid grid-cols-2 gap-3">
              <SettingSelectField<MemoryCategory> label={t("memory.fieldCategory")} align="start" value={draftCategory} options={categoryOptions} onChange={setDraftCategory} />
              <SettingSelectField<MemoryStatus> label={t("memory.fieldStatus")} align="start" value={draftStatus} options={statusOptions} onChange={setDraftStatus} />
            </div>
            <SettingTextField id="memory-files" label={t("memory.fieldFiles")} value={draftFilePaths} placeholder="src/auth.rs, docs/spec.md" mono onChange={setDraftFilePaths} />
            <SettingTextField id="memory-tags" label={t("memory.fieldTags")} value={draftTags} placeholder="rust, security" onChange={setDraftTags} />
          </FieldGroup>
          <SettingDrawerFooter saving={saving} canSubmit={Boolean(draftTitle.trim() && draftContent.trim())} submitLabel={t("common.save")} onCancel={() => onOpenChange(false)} />
        </form>
      </DialogContent>
    </Dialog>
  );
});

export const HostMemorySection = memo(function HostMemorySection({
  hostId, cwd: activeCwd,
}: {
  hostId: string;
  cwd: string;
}) {
  const { t } = useI18n();
  const isOnline = useHostIsOnline(hostId);
  const [searchQuery, setSearchQuery] = useState("");
  const [statusFilter, setStatusFilter] = useState<MemoryStatus | "all">("all");
  const [categoryFilter, setCategoryFilter] = useState<MemoryCategory | "all">("all");
  const [confirmingId, setConfirmingId] = useState<string | null>(null);
  const [deleteTarget, setDeleteTarget] = useState<ProjectMemoryItem | null>(null);
  const [editorState, setEditorState] = useState<{ open: boolean; item: ProjectMemoryItem | null; nonce: number }>({
    open: false, item: null, nonce: 0,
  });

  const { data: entries, setData: setEntries, loading, error, reload: loadMemories } =
    useHostScopedResource<MemoryRowEntry[]>({
      scopeKey: JSON.stringify([hostId, activeCwd, statusFilter, categoryFilter, searchQuery]),
      enabled: Boolean(activeCwd),
      initialData: [],
      resetOnScopeChange: !activeCwd,
      debounceMs: searchQuery.trim() ? 180 : 0,
      fetcher: async () => {
        const q = searchQuery.trim();
        if (q) {
          const hits: ProjectMemorySearchHit[] = await orbitIpc.recallProjectMemory(
            hostId, activeCwd, q, { limit: 50, includeUnconfirmed: true },
          );
          return hits
            .filter((h) => (statusFilter === "all" || h.item.status === statusFilter) && (categoryFilter === "all" || h.item.category === categoryFilter))
            .map((h) => ({ item: h.item, score: h.score }));
        }
        const items = await orbitIpc.listProjectMemories(hostId, activeCwd, {
          status: statusFilter === "all" ? null : statusFilter,
          category: categoryFilter === "all" ? null : categoryFilter,
          limit: 100,
        });
        return items.map((item) => ({ item, score: null }));
      },
    });

  const openEditor = useCallback((item: ProjectMemoryItem | null) => {
    setEditorState((prev) => ({ open: true, item, nonce: prev.nonce + 1 }));
  }, []);

  const handleConfirmMemory = useCallback(async (item: ProjectMemoryItem) => {
    if (!activeCwd) return;
    setConfirmingId(item.id);
    try {
      const updated = await orbitIpc.confirmProjectMemory(hostId, activeCwd, item.id);
      setEntries((prev) => prev.map((row) => (row.item.id === updated.id ? { ...row, item: updated } : row)));
      orbitActions.showToast(t("memory.confirmedToast"));
    } catch (err) {
      orbitActions.showToast(errorMessage(err));
    } finally {
      setConfirmingId(null);
    }
  }, [activeCwd, hostId, setEntries, t]);

  const handleDeleteMemory = useCallback(async () => {
    if (!activeCwd || !deleteTarget) return;
    await orbitIpc.deleteProjectMemory(hostId, activeCwd, deleteTarget.id);
    setEntries((prev) => prev.filter((row) => row.item.id !== deleteTarget.id));
    setDeleteTarget(null);
    orbitActions.showToast(t("memory.deletedToast"));
  }, [activeCwd, deleteTarget, hostId, setEntries, t]);

  const revalidationCount = entries.filter((row) => row.item.status === "needs_revalidation").length;

  const renderEmpty = (titleKey: MessageKey, descKey: MessageKey) => (
    <SettingCard>
      <Empty className="border-0 py-8">
        <EmptyHeader>
          <EmptyMedia variant="icon"><Brain /></EmptyMedia>
          <EmptyTitle>{t(titleKey)}</EmptyTitle>
          <EmptyDescription>{t(descKey)}</EmptyDescription>
        </EmptyHeader>
      </Empty>
    </SettingCard>
  );

  return (
    <div data-setting-id="memory.title" className="flex flex-col gap-6">
      <SettingSectionHeader
        subpage
        title={t("memory.title")}
        description={t("memory.subtitle")}
        badge={
          revalidationCount > 0 ? (
            <Badge variant="outline" className="border-signal-warning/40 bg-signal-warning/10 text-signal-warning gap-1 text-[11px]">
              <AlertTriangle className="size-3" />
              {t("memory.revalidationBadge", { count: revalidationCount })}
            </Badge>
          ) : undefined
        }
        action={
          <div className="flex items-center gap-2">
            <Button variant="outline" size="sm" disabled={loading || !isOnline || !activeCwd} onClick={() => void loadMemories()}>
              <RefreshCw data-icon="inline-start" className={loading ? "animate-spin" : undefined} />
              {t("common.refresh")}
            </Button>
            <Button size="sm" disabled={!isOnline || !activeCwd} onClick={() => openEditor(null)}>
              <Plus data-icon="inline-start" />
              {t("memory.addMemory")}
            </Button>
          </div>
        }
      />

      <SettingErrorBanner message={error} className="rounded-[10px] px-4" />

      <SettingCard>
        <div className="flex flex-col gap-3 px-4 py-3">
          <div data-setting-id="memory.searchPlaceholder" className="relative flex-1">
            <Search className="text-ink-faint pointer-events-none absolute top-1/2 left-2.5 size-3.5 -translate-y-1/2" />
            <Input
              value={searchQuery}
              onChange={(e) => setSearchQuery(e.target.value)}
              placeholder={t("memory.searchPlaceholder")}
              disabled={!activeCwd || !isOnline}
              className="pl-8 text-[13px]"
            />
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <SettingSelect<MemoryStatus | "all">
              align="start"
              value={statusFilter}
              onChange={setStatusFilter}
              options={[
                { value: "all", label: t("memory.filterAllStatuses") },
                { value: "needs_revalidation", label: t(STATUS_KEYS.needs_revalidation) },
                { value: "confirmed", label: t(STATUS_KEYS.confirmed) },
                { value: "hypothesis", label: t(STATUS_KEYS.hypothesis) },
              ]}
            />
            <SettingSelect<MemoryCategory | "all">
              align="start"
              value={categoryFilter}
              onChange={setCategoryFilter}
              options={[
                { value: "all", label: t("memory.filterAllCategories") },
                ...ALL_CATEGORIES.map((cat) => ({ value: cat, label: t(CATEGORY_KEYS[cat]) })),
              ]}
            />
          </div>
        </div>
      </SettingCard>

      <div className="flex flex-col gap-3">
        <SettingGroupLabel>{t("memory.listHeading", { count: entries.length })}</SettingGroupLabel>

        {!activeCwd ? (
          renderEmpty("memory.noWorkspaceTitle", "memory.noWorkspaceDesc")
        ) : (
          <HostSectionGuard
            loading={loading && entries.length === 0}
            cardClassName="justify-start"
            empty={entries.length === 0}
            emptyContent={renderEmpty("memory.emptyTitle", "memory.emptyDesc")}
          >
            <div className="flex flex-col gap-3">
              {entries.map(({ item, score }) => {
                const needsRevalidation = item.status === "needs_revalidation";
                const isConfirming = confirmingId === item.id;
                return (
                  <div
                    key={item.id}
                    className={cn(
                      "bg-surface-raised flex flex-col gap-3 rounded-[12px] border px-4 py-3 transition-colors",
                      needsRevalidation ? "border-signal-warning/45 bg-signal-warning/[0.035]" : "border-border-subtle",
                    )}
                  >
                    <div className="flex items-start justify-between gap-3">
                      <div className="flex min-w-0 flex-1 flex-col gap-1">
                        <div className="flex flex-wrap items-center gap-2">
                          <span className="text-ink-primary text-[13px] font-semibold">{item.title}</span>
                          <Badge variant="outline" className="text-[11px]">{t(CATEGORY_KEYS[item.category])}</Badge>
                          <Badge
                            variant="outline"
                            className={cn(
                              "text-[11px]",
                              needsRevalidation
                                ? "border-signal-warning/45 bg-signal-warning/10 text-signal-warning"
                                : item.status === "confirmed"
                                  ? "border-signal-success/35 bg-signal-success/10 text-signal-success"
                                  : "text-ink-muted",
                            )}
                          >
                            {t(STATUS_KEYS[item.status])}
                          </Badge>
                          {score !== null && (
                            <span className="text-ink-faint font-mono text-[11px] tabular-nums">{score.toFixed(2)}</span>
                          )}
                        </div>
                        <p className="text-ink-secondary text-[13px] leading-[1.5] whitespace-pre-wrap">{item.content}</p>
                      </div>

                      <div className="flex shrink-0 items-center gap-2">
                        {item.status !== "confirmed" && (
                          <Button variant={needsRevalidation ? "default" : "outline"} size="xs" disabled={isConfirming || !isOnline} onClick={() => void handleConfirmMemory(item)}>
                            {isConfirming ? <OrbitSpinner size={11} /> : <Check data-icon="inline-start" />}
                            {t("memory.confirmButton")}
                          </Button>
                        )}
                        <Button variant="ghost" size="icon-xs" aria-label={t("common.edit")} disabled={!isOnline} onClick={() => openEditor(item)}>
                          <Pencil className="text-ink-muted" />
                        </Button>
                        <Button variant="ghost" size="icon-xs" aria-label={t("common.delete")} disabled={!isOnline} onClick={() => setDeleteTarget(item)}>
                          <Trash2 className="text-ink-muted hover:text-signal-danger" />
                        </Button>
                      </div>
                    </div>

                    {(item.file_paths.length > 0 || item.tags.length > 0) && (
                      <div className="flex flex-wrap items-center gap-2 pt-1">
                        {item.file_paths.map((fp) => (
                          <Badge key={`fp:${fp}`} variant="secondary" className="font-mono text-[11px]">{fp}</Badge>
                        ))}
                        {item.tags.map((tag) => (
                          <Badge key={`tag:${tag}`} variant="outline" className="text-[11px]">#{tag}</Badge>
                        ))}
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
          </HostSectionGuard>
        )}
      </div>

      {editorState.open && (
        <MemoryEditorDialog
          key={`${editorState.item?.id ?? "new"}:${editorState.nonce}`}
          open={editorState.open}
          onOpenChange={(open) => setEditorState((prev) => (prev.open === open ? prev : { ...prev, open }))}
          hostId={hostId}
          activeCwd={activeCwd}
          editingItem={editorState.item}
          onSaved={async () => { await loadMemories(); }}
        />
      )}

      <ConfirmDialog
        open={Boolean(deleteTarget)}
        onOpenChange={(open) => { if (!open) setDeleteTarget(null); }}
        title={t("memory.deleteConfirmTitle")}
        description={deleteTarget ? t("memory.deleteConfirmDesc", { title: deleteTarget.title }) : ""}
        confirmLabel={t("common.delete")}
        tone="danger"
        defaultAction="cancel"
        onConfirm={handleDeleteMemory}
      />
    </div>
  );
});
