import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { AlertTriangle, BookOpen, Code2, GitFork, Import, Trash2 } from "lucide-react";
import {
  HostResourceActions,
  NameConflictBanner,
  SettingCard,
  SettingDrawer,
  SettingGroupLabel,
  SettingResourceRow,
  SettingSelect,
  SettingSelectField,
  SettingTextField,
  SettingTextareaField,
  ToggleSwitch,
  useHostIsOnline,
  useHostScopedResource,
  useSerializedMutation,
} from "@/components/settings/settings-primitives";
import { OrchestrationSkills } from "@/components/settings/orchestration-skills";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { FieldGroup } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { ShortcutKbd } from "@/components/ui/kbd";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { Textarea } from "@/components/ui/textarea";
import { isImeKeyEvent } from "@/lib/ime";
import { isAlreadyExistsError, suggestAvailableName } from "@/lib/name-conflict";
import { modSymbol } from "@/lib/keybindings";
import {
  type ManagedSkillRecord,
  type OrchestrationSkillInfo,
  type SkillSource,
  type SkillWriteScope,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { t, useLocale, type MessageKey } from "@/lib/i18n";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

type SkillSourceFilter = "all" | "user" | "project" | "claude" | "codex" | "agy" | "builtin";

const EMPTY_BUNDLES: readonly OrchestrationSkillInfo[] = [];
const EMPTY_SKILLS: readonly ManagedSkillRecord[] = [];
const SLUG_RE = /^[a-z0-9][a-z0-9_-]{0,63}$/;

const SOURCE_FILTERS: readonly SkillSourceFilter[] = [
  "all", "user", "project", "claude", "codex", "agy", "builtin",
];
const SOURCE_LABELS: Record<SkillSourceFilter, MessageKey> = {
  all: "sidebar.filterAll",
  user: "managedSkills.user",
  project: "permissionRules.scopeProject",
  claude: "managedSkills.claude",
  codex: "managedSkills.codex",
  agy: "managedSkills.agy",
  builtin: "managedSkills.builtin",
};
const SOURCE_TO_FILTER: Record<SkillSource, Exclude<SkillSourceFilter, "all">> = {
  orbit_user: "user",
  orbit_project: "project",
  claude_user: "claude",
  claude_project: "claude",
  codex_user: "codex",
  antigravity_user: "agy",
  builtin: "builtin",
};

const matchesSourceFilter = (source: SkillSource, filter: SkillSourceFilter) =>
  filter === "all" || SOURCE_TO_FILTER[source] === filter;

function sourceLabel(source: SkillSource): string {
  if (source === "claude_project") return `Claude · ${t("permissionRules.scopeProject")}`;
  const filter = SOURCE_TO_FILTER[source];
  return filter ? t(SOURCE_LABELS[filter]) : source;
}

const slugifyName = (raw: string) =>
  raw.trim().toLowerCase().replace(/[^a-z0-9_-]+/g, "-").replace(/^[-_]+|[-_]+$/g, "").slice(0, 64);

const skillIdFor = (scope: SkillWriteScope, slug: string) =>
  `${scope === "project" ? "orbit_project" : "orbit_user"}:${slug}`;

const SkillCreateImportDrawer = memo(function SkillCreateImportDrawer({
  mode, onClose, hostId, activeCwd, online, existingSkillIds, onMutated, onOpenExisting,
}: {
  mode: "none" | "create" | "import";
  onClose: () => void;
  hostId: string;
  activeCwd: string | null;
  online: boolean;
  existingSkillIds: readonly string[];
  onMutated: (updated: readonly ManagedSkillRecord[], openId?: string | null) => void;
  onOpenExisting: (skillId: string) => void;
}) {
  useLocale();
  const [newScope, setNewScope] = useState<SkillWriteScope>("user");
  const [newName, setNewName] = useState("");
  const [newSlug, setNewSlug] = useState("");
  const [slugTouched, setSlugTouched] = useState(false);
  const [newDesc, setNewDesc] = useState("");
  const [newBody, setNewBody] = useState("");
  const [importScope, setImportScope] = useState<SkillWriteScope>("user");
  const [importSlugOverride, setImportSlugOverride] = useState("");
  const [importSource, setImportSource] = useState("");
  const [busy, setBusy] = useState(false);
  const [conflict, setConflict] = useState<{
    slug: string; suggestion: string; kind: "create" | "import";
  } | null>(null);
  const [replaceTarget, setReplaceTarget] = useState<string | null>(null);
  const slugInputRef = useRef<HTMLInputElement | null>(null);

  const clearConflict = () => { setConflict(null); setReplaceTarget(null); };
  useEffect(() => { clearConflict(); }, [mode]);

  const isCreate = mode === "create";
  const writeScope = isCreate ? newScope : importScope;
  const canSubmit =
    (writeScope !== "project" || Boolean(activeCwd)) &&
    Boolean((isCreate ? newSlug : importSource).trim());

  const scopeOptions = useMemo(
    () => [
      { value: "user" as const, label: t("managedSkills.user"), description: "~/.orbit/skills" },
      {
        value: "project" as const,
        label: t("permissionRules.scopeProject"),
        disabled: !activeCwd,
        description: activeCwd ? `${activeCwd}/.orbit/skills` : t("managedSkills.needProject"),
      },
    ],
    [activeCwd],
  );

  const takenSlugs = useCallback(
    (scope: SkillWriteScope) => {
      const prefix = scope === "project" ? "orbit_project:" : "orbit_user:";
      return existingSkillIds.filter((id) => id.startsWith(prefix)).map((id) => id.slice(prefix.length));
    },
    [existingSkillIds],
  );

  const handleCreateSkill = async (replace = false) => {
    const slug = newSlug.trim();
    if (!SLUG_RE.test(slug)) return orbitActions.showToast(t("managedSkills.slugError"));
    if (newScope === "project" && !activeCwd) return orbitActions.showToast(t("managedSkills.needProject"));
    const taken = takenSlugs(newScope);
    if (!replace && taken.includes(slug)) {
      setConflict({ slug, suggestion: suggestAvailableName(slug, taken), kind: "create" });
      slugInputRef.current?.focus();
      return;
    }
    setBusy(true);
    try {
      const name = newName.trim() || slug;
      const createdId = skillIdFor(newScope, slug);
      const expectedEtag = replace
        ? (await orbitIpc.readManagedSkill(hostId, createdId, activeCwd)).etag
        : null;
      const updated = await orbitIpc.upsertManagedSkill(hostId, {
        scope: newScope,
        cwd: activeCwd,
        slug,
        name,
        description: newDesc.trim(),
        content: newBody.trim() || `# ${name}\n`,
        enabled: true,
        expectedEtag,
        createOnly: !replace,
      });
      setConflict(null);
      setNewName(""); setNewSlug(""); setSlugTouched(false); setNewDesc(""); setNewBody("");
      onClose();
      onMutated(updated, createdId);
    } catch (err) {
      if (!replace && isAlreadyExistsError(err)) {
        setConflict({ slug, suggestion: suggestAvailableName(slug, taken), kind: "create" });
        slugInputRef.current?.focus();
      } else {
        orbitActions.showToast(String(err));
      }
    } finally {
      setBusy(false);
    }
  };

  const handleImportSkill = async (replaceSlug: string | null = null) => {
    const replace = replaceSlug !== null;
    if (!importSource.trim()) return orbitActions.showToast(t("managedSkills.importSource"));
    if (importScope === "project" && !activeCwd) return orbitActions.showToast(t("managedSkills.needProject"));
    const slugOverride = replaceSlug ?? (importSlugOverride.trim() || null);
    if (slugOverride && !SLUG_RE.test(slugOverride)) return orbitActions.showToast(t("managedSkills.slugError"));
    const taken = takenSlugs(importScope);
    if (!replace && slugOverride && taken.includes(slugOverride)) {
      setConflict({ slug: slugOverride, suggestion: suggestAvailableName(slugOverride, taken), kind: "import" });
      return;
    }
    setBusy(true);
    try {
      const beforeIds = new Set(existingSkillIds);
      const expectedEtag = replaceSlug
        ? (await orbitIpc.readManagedSkill(hostId, skillIdFor(importScope, replaceSlug), activeCwd)).etag
        : null;
      const updated = await orbitIpc.importManagedSkill(hostId, {
        scope: importScope,
        cwd: activeCwd,
        sourceMarkdownOrPath: importSource,
        slugOverride,
        expectedEtag,
        createOnly: !replace,
      });
      setConflict(null); setImportSource(""); setImportSlugOverride("");
      onClose();
      const newlyAdded = updated.find((s) => !beforeIds.has(s.id));
      onMutated(updated, newlyAdded?.id ?? (replaceSlug ? skillIdFor(importScope, replaceSlug) : null));
      if (newlyAdded) orbitActions.showToast(t("managedSkills.imported"));
    } catch (err) {
      const resolved = !replace && isAlreadyExistsError(err)
        ? (/ `([^`]+)`/.exec(String(err))?.[1] ?? /`([^`]+)`/.exec(String(err))?.[1] ?? slugOverride)
        : null;
      if (resolved) {
        setConflict({ slug: resolved, suggestion: suggestAvailableName(resolved, taken), kind: "import" });
      } else {
        orbitActions.showToast(String(err));
      }
    } finally {
      setBusy(false);
    }
  };

  return (
    <SettingDrawer
      open={mode !== "none"}
      onOpenChange={(open) => { if (!open && !busy) onClose(); }}
      title={t(isCreate ? "managedSkills.create" : "managedSkills.import")}
    >
      <form
        className="flex flex-col gap-4"
        onSubmit={(e) => {
          e.preventDefault();
          if (!busy && online && canSubmit) {
            void (isCreate ? handleCreateSkill() : handleImportSkill(null));
          }
        }}
      >
        <FieldGroup>
          <SettingSelectField<SkillWriteScope>
            label={t("managedSkills.scope")}
            value={writeScope}
            disabled={busy}
            options={scopeOptions}
            onChange={(nextScope) => {
              if (isCreate) setNewScope(nextScope);
              else setImportScope(nextScope);
              clearConflict();
            }}
          >
            <span className="text-ink-muted break-all font-mono text-[11px]">
              {writeScope === "user" ? "~/.orbit/skills" : `${activeCwd}/.orbit/skills`}
            </span>
          </SettingSelectField>
          {isCreate ? (
            <>
              <SettingTextField
                id="managed-skill-name"
                label={t("managedSkills.name")}
                value={newName}
                disabled={busy}
                onChange={(name) => {
                  setNewName(name);
                  if (!slugTouched) { setNewSlug(slugifyName(name)); clearConflict(); }
                }}
              />
              <SettingTextField
                id="managed-skill-slug"
                label={t("managedSkills.slug")}
                inputRef={slugInputRef}
                value={newSlug}
                required
                pattern="[a-z0-9][a-z0-9_\-]{0,63}"
                disabled={busy}
                mono
                onChange={(v) => { setSlugTouched(true); setNewSlug(v.toLowerCase()); clearConflict(); }}
              />
              <SettingTextField
                id="managed-skill-description"
                label={t("managedSkills.description")}
                value={newDesc}
                disabled={busy}
                onChange={setNewDesc}
              />
              <SettingTextareaField
                id="managed-skill-body"
                label={t("managedSkills.instructions")}
                rows={8}
                value={newBody}
                disabled={busy}
                mono
                onChange={setNewBody}
              />
            </>
          ) : (
            <>
              <SettingTextareaField
                id="managed-skill-import"
                label={t("managedSkills.importSource")}
                rows={8}
                value={importSource}
                disabled={busy}
                required
                mono
                onChange={(v) => { setImportSource(v); clearConflict(); }}
              />
              <SettingTextField
                id="managed-skill-import-slug"
                label={t("managedSkills.override")}
                inputRef={slugInputRef}
                value={importSlugOverride}
                disabled={busy}
                mono
                onChange={(v) => { setImportSlugOverride(v.toLowerCase()); clearConflict(); }}
              />
            </>
          )}
        </FieldGroup>
        {conflict && (
          <NameConflictBanner
            title={t("managedSkills.conflictTitle")}
            description={t("managedSkills.conflictExists", { slug: conflict.slug })}
            renameLabel={t("managedSkills.conflictRename", { slug: conflict.suggestion })}
            openLabel={t("managedSkills.conflictOpen")}
            replaceLabel={t("managedSkills.conflictReplace")}
            busy={busy}
            onRename={() => {
              if (conflict.kind === "create") { setSlugTouched(true); setNewSlug(conflict.suggestion); }
              else setImportSlugOverride(conflict.suggestion);
              setConflict(null);
              slugInputRef.current?.focus();
            }}
            onOpenExisting={() => {
              const target = skillIdFor(conflict.kind === "create" ? newScope : importScope, conflict.slug);
              setConflict(null);
              onClose();
              onOpenExisting(target);
            }}
            onReplace={() => setReplaceTarget(conflict.slug)}
            replaceOpen={replaceTarget !== null}
            onReplaceOpenChange={(open) => { if (!open) setReplaceTarget(null); }}
            replaceTitle={t("managedSkills.conflictReplaceTitle", { slug: replaceTarget ?? "" })}
            replaceBody={t("managedSkills.conflictReplaceBody", { slug: replaceTarget ?? "" })}
            onConfirmReplace={async () => {
              const slug = replaceTarget;
              const kind = conflict.kind;
              setReplaceTarget(null);
              if (slug) await (kind === "create" ? handleCreateSkill(true) : handleImportSkill(slug));
            }}
          />
        )}
        <Button type="submit" size="sm" disabled={!online || busy || !canSubmit} className="self-end">
          {busy && <OrbitSpinner size={13} />}
          {t(isCreate ? "managedSkills.create" : "managedSkills.import")}
        </Button>
      </form>
    </SettingDrawer>
  );
});

export const HostSkillsSection = memo(function HostSkillsSection({ hostId }: { hostId: string }) {
  const online = useHostIsOnline(hostId);
  const activeCwd = useOrbitSelector((s) => {
    const cwd = s.selectedHostId === hostId ? s.selectedWorkspaceCwd : s.hostDetails[hostId]?.workspaces[0]?.cwd;
    return cwd && cwd !== "~" ? cwd : null;
  });
  const bundles = useOrbitSelector((s) => s.hostDetails[hostId]?.orchestration_skills ?? EMPTY_BUNDLES);
  const storeSkills = useOrbitSelector((s) => s.hostDetails[hostId]?.managed_skills ?? EMPTY_SKILLS);
  return (
    <ManagedSkills
      key={JSON.stringify([hostId, activeCwd])}
      hostId={hostId}
      activeCwd={activeCwd}
      online={online}
      bundles={bundles}
      storeSkills={storeSkills}
    />
  );
});

function ManagedSkills({
  hostId, activeCwd, online, storeSkills, bundles,
}: {
  hostId: string;
  activeCwd: string | null;
  online: boolean;
  storeSkills: readonly ManagedSkillRecord[];
  bundles: readonly OrchestrationSkillInfo[];
}) {
  useLocale();
  const [search, setSearch] = useState("");
  const [sourceFilter, setSourceFilter] = useState<SkillSourceFilter>("all");
  const [activeDrawer, setActiveDrawer] = useState<"none" | "create" | "import">("none");
  const [detailOpen, setDetailOpen] = useState(false);
  const [selectedSkillId, setSelectedSkillId] = useState<string | null>(null);
  const [loadedSkillId, setLoadedSkillId] = useState<string | null>(null);
  const [loadingContent, setLoadingContent] = useState(false);
  const [loadedContent, setLoadedContent] = useState("");
  const [editorContent, setEditorContent] = useState("");
  const [loadedEtag, setLoadedEtag] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const [conflictMessage, setConflictMessage] = useState<string | null>(null);
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null);
  const [discardEdits, setDiscardEdits] = useState(false);
  const [forking, setForking] = useState(false);
  const [forkConflict, setForkConflict] = useState<{
    skill: ManagedSkillRecord; scope: SkillWriteScope; slug: string; suggestion: string;
  } | null>(null);
  const [forkReplaceOpen, setForkReplaceOpen] = useState(false);

  const readSeqRef = useRef(0);
  const toggleMutation = useSerializedMutation();
  const hasLoadedScopedRef = useRef(false);
  const selectedSkillIdRef = useRef<string | null>(null);
  selectedSkillIdRef.current = selectedSkillId;

  const { data: skills, setData: setSkills, loading, reload: refreshSkills } =
    useHostScopedResource<readonly ManagedSkillRecord[]>({
      scopeKey: `${hostId}::${activeCwd ?? ""}`,
      enabled: online,
      initialData: storeSkills,
      resetOnScopeChange: false,
      fetcher: () => orbitIpc.listManagedSkills(hostId, activeCwd),
      onSuccess: () => { hasLoadedScopedRef.current = true; toggleMutation.reset(); },
      onError: (err) => orbitActions.showToast(String(err)),
    });

  useEffect(() => {
    if (!hasLoadedScopedRef.current && storeSkills.length > 0) setSkills(storeSkills);
  }, [storeSkills, setSkills]);

  const resetContentState = useCallback(() => {
    setLoadedSkillId(null);
    setLoadedContent("");
    setEditorContent("");
    setLoadedEtag(null);
    setConflictMessage(null);
    setConfirmDeleteId(null);
  }, []);

  const clearEditorState = useCallback(() => {
    readSeqRef.current += 1;
    setSelectedSkillId(null);
    setLoadingContent(false);
    resetContentState();
  }, [resetContentState]);

  const selectedSkill = useMemo(
    () => skills.find((s) => s.id === selectedSkillId) ?? null,
    [skills, selectedSkillId],
  );

  const loadSkillContent = useCallback(
    async (skillId: string) => {
      const seq = ++readSeqRef.current;
      setLoadingContent(true);
      resetContentState();
      try {
        const res = await orbitIpc.readManagedSkill(hostId, skillId, activeCwd);
        if (readSeqRef.current === seq && selectedSkillIdRef.current === skillId) {
          setLoadedSkillId(res.skill_id);
          setLoadedContent(res.content);
          setEditorContent(res.content);
          setLoadedEtag(res.etag);
        }
      } catch (err) {
        if (readSeqRef.current === seq) orbitActions.showToast(String(err));
      } finally {
        if (readSeqRef.current === seq) setLoadingContent(false);
      }
    },
    [hostId, activeCwd, resetContentState],
  );

  const isDirty = Boolean(
    selectedSkill?.editable && loadedSkillId === selectedSkill.id && !loadingContent && editorContent !== loadedContent,
  );

  const openSkillEditor = useCallback((id: string) => {
    setSelectedSkillId(id);
    selectedSkillIdRef.current = id;
    setDetailOpen(true);
    void loadSkillContent(id);
  }, [loadSkillContent]);

  const handleSaveEditor = useCallback(async () => {
    if (!selectedSkill?.editable || loadedSkillId !== selectedSkill.id || loadingContent || saving) return;
    const targetId = selectedSkill.id;
    const seq = readSeqRef.current;
    const scope: SkillWriteScope = selectedSkill.source === "orbit_project" ? "project" : "user";
    setSaving(true);
    setConflictMessage(null);
    try {
      const updated = await orbitIpc.upsertManagedSkill(hostId, {
        scope,
        cwd: activeCwd,
        slug: selectedSkill.slug,
        name: selectedSkill.name,
        description: selectedSkill.description,
        content: editorContent,
        enabled: selectedSkill.enabled,
        expectedEtag: loadedEtag,
      });
      hasLoadedScopedRef.current = true;
      setSkills(updated);
      const reread = await orbitIpc.readManagedSkill(hostId, targetId, activeCwd);
      if (selectedSkillIdRef.current === targetId && readSeqRef.current === seq) {
        setLoadedSkillId(reread.skill_id);
        setLoadedContent(reread.content);
        setEditorContent(reread.content);
        setLoadedEtag(reread.etag);
      }
    } catch (err) {
      const msg = String(err);
      if (
        selectedSkillIdRef.current === targetId &&
        readSeqRef.current === seq &&
        (msg.toLowerCase().includes("etag") || msg.toLowerCase().includes("conflict"))
      ) {
        setConflictMessage(t("managedSkills.conflict"));
      } else {
        orbitActions.showToast(msg);
      }
    } finally {
      setSaving(false);
    }
  }, [selectedSkill, loadedSkillId, loadingContent, saving, hostId, activeCwd, editorContent, loadedEtag, setSkills]);

  const handleToggleEnabled = useCallback(
    (skill: ManagedSkillRecord, nextEnabled: boolean) => {
      setSkills((prev) => prev.map((item) => (item.id === skill.id ? { ...item, enabled: nextEnabled } : item)));
      toggleMutation.enqueue(async (isLatest) => {
        try {
          const updated = await orbitIpc.toggleManagedSkill(hostId, skill.id, nextEnabled, activeCwd);
          if (isLatest()) { hasLoadedScopedRef.current = true; setSkills(updated); }
        } catch (err) {
          setSkills((prev) => prev.map((item) => (item.id === skill.id ? { ...item, enabled: !nextEnabled } : item)));
          orbitActions.showToast(String(err));
        }
      });
    },
    [hostId, activeCwd, setSkills, toggleMutation],
  );

  const handleForkToOrbit = async (
    skill: ManagedSkillRecord,
    scope: SkillWriteScope,
    mode: { slug?: string; replace?: boolean } = {},
  ) => {
    if (forking) return;
    const slug = mode.slug ?? skill.slug;
    const prefix = scope === "project" ? "orbit_project:" : "orbit_user:";
    const nextId = `${prefix}${slug}`;
    const taken = skills.filter((s) => s.id.startsWith(prefix)).map((s) => s.slug);
    if (!mode.replace && taken.includes(slug)) {
      setForkConflict({ skill, scope, slug, suggestion: suggestAvailableName(slug, taken) });
      return;
    }
    setForking(true);
    try {
      const content = loadedSkillId === skill.id && !loadingContent
        ? loadedContent
        : (await orbitIpc.readManagedSkill(hostId, skill.id, activeCwd)).content;
      const expectedEtag = mode.replace ? (await orbitIpc.readManagedSkill(hostId, nextId, activeCwd)).etag : null;
      const updated = await orbitIpc.upsertManagedSkill(hostId, {
        scope, cwd: activeCwd, slug, name: skill.name, description: skill.description,
        content, enabled: true, expectedEtag, createOnly: !mode.replace,
      });
      setForkConflict(null);
      hasLoadedScopedRef.current = true;
      setSkills(updated);
      openSkillEditor(nextId);
    } catch (err) {
      if (!mode.replace && isAlreadyExistsError(err)) {
        setForkConflict({ skill, scope, slug, suggestion: suggestAvailableName(slug, taken) });
      } else {
        orbitActions.showToast(String(err));
      }
    } finally {
      setForking(false);
    }
  };

  const existingSkillIds = useMemo(() => skills.map((s) => s.id), [skills]);
  const handleCloseCreateImport = useCallback(() => setActiveDrawer("none"), []);
  const handleSkillMutated = useCallback(
    (updated: readonly ManagedSkillRecord[], openId?: string | null) => {
      hasLoadedScopedRef.current = true;
      setSkills(updated);
      if (openId) openSkillEditor(openId);
    },
    [openSkillEditor, setSkills],
  );

  const bundledRecords = useMemo(() => {
    const ids = new Set(bundles.map((bundle) => bundle.id));
    return new Map(
      skills.filter((s) => s.source === "builtin" && ids.has(s.slug)).map((s) => [s.slug, s]),
    );
  }, [skills, bundles]);
  const workflows = useMemo(
    () => skills.filter((s) => s.source !== "builtin" || !bundledRecords.has(s.slug)),
    [skills, bundledRecords],
  );
  const filterCounts = useMemo(() => {
    const counts: Record<SkillSourceFilter, number> = {
      all: workflows.length, user: 0, project: 0, claude: 0, codex: 0, agy: 0, builtin: 0,
    };
    for (const s of workflows) counts[SOURCE_TO_FILTER[s.source]] += 1;
    return counts;
  }, [workflows]);

  const filteredSkills = useMemo(() => {
    const q = search.trim().toLowerCase();
    return workflows.filter((s) =>
      matchesSourceFilter(s.source, sourceFilter) && (
        !q || s.slug.toLowerCase().includes(q) || s.name.toLowerCase().includes(q) ||
        s.description.toLowerCase().includes(q) || s.triggers.some((tr) => tr.toLowerCase().includes(q))
      ),
    );
  }, [workflows, sourceFilter, search]);

  return (
    <>
      <OrchestrationSkills
        hostId={hostId}
        skills={bundles}
        online={online}
        onSynced={() => void refreshSkills()}
        actionsForSkill={(id) => {
          const skill = bundledRecords.get(id);
          if (!skill) return null;
          return (
            <>
              <Button variant="ghost" size="sm" onClick={() => openSkillEditor(skill.id)} aria-label={`${skill.name} · SKILL.md`}>
                SKILL.md
              </Button>
              <ToggleSwitch checked={skill.enabled} ariaLabel={skill.name} disabled={!online} onChange={(next) => handleToggleEnabled(skill, next)} />
            </>
          );
        }}
      />
      <section data-setting-id="managedSkills.title" className="flex flex-col gap-3">
        <SettingGroupLabel
          action={
            <HostResourceActions
              online={online}
              loading={loading}
              refreshStyle="ghost-icon"
              onRefresh={() => void refreshSkills()}
              addLabel={t("managedSkills.create")}
              addSettingId="managedSkills.create"
              onAdd={() => setActiveDrawer("create")}
              extra={
                <Button variant="ghost" size="sm" data-setting-id="managedSkills.import" disabled={!online} onClick={() => setActiveDrawer("import")}>
                  <Import data-icon="inline-start" />
                  {t("managedSkills.import")}
                </Button>
              }
            />
          }
        >
          {t("managedSkills.title")} · {workflows.length}
        </SettingGroupLabel>
        <div className="flex items-center gap-2">
          <Input
            type="search"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            aria-label={t("managedSkills.filter")}
            placeholder={t("managedSkills.filter")}
            className="flex-1 text-[13px]"
          />
          <SettingSelect
            value={sourceFilter}
            onChange={setSourceFilter}
            ariaLabel={t("managedSkills.source")}
            options={SOURCE_FILTERS.filter(
              (id) => id !== "builtin" || filterCounts.builtin > 0 || sourceFilter === id,
            ).map((id) => ({ value: id, label: t(SOURCE_LABELS[id]), badge: String(filterCounts[id]) }))}
          />
        </div>
        <SettingCard>
          {filteredSkills.length === 0 ? (
            <p className="text-ink-muted px-4 py-5 text-center text-[13px]">
              {t(loading && workflows.length === 0 ? "common.loading" : workflows.length > 0 ? "managedSkills.noMatches" : "managedSkills.empty")}
            </p>
          ) : (
            filteredSkills.map((skill) => (
              <SettingResourceRow
                key={skill.id}
                title={skill.name}
                description={skill.description}
                status={<span>{sourceLabel(skill.source)} · <code>/{skill.slug}</code></span>}
                icon={<BookOpen />}
                onClick={() => openSkillEditor(skill.id)}
                action={
                  <ToggleSwitch checked={skill.enabled} ariaLabel={skill.name} disabled={!online} onChange={(next) => handleToggleEnabled(skill, next)} />
                }
              />
            ))
          )}
        </SettingCard>
        <SkillCreateImportDrawer
          mode={activeDrawer}
          onClose={handleCloseCreateImport}
          hostId={hostId}
          activeCwd={activeCwd}
          online={online}
          existingSkillIds={existingSkillIds}
          onMutated={handleSkillMutated}
          onOpenExisting={openSkillEditor}
        />
        <ConfirmDialog
          open={forkConflict !== null && !forkReplaceOpen}
          onOpenChange={(open) => { if (!open) setForkConflict(null); }}
          title={t("managedSkills.conflictTitle")}
          description={t("managedSkills.conflictExists", { slug: forkConflict?.slug ?? "" })}
          detail={
            <Button type="button" size="sm" variant="ghost" className="text-signal-danger -mx-2" onClick={() => setForkReplaceOpen(true)}>
              {t("managedSkills.conflictReplace")}
            </Button>
          }
          confirmLabel={t("managedSkills.conflictRename", { slug: forkConflict?.suggestion ?? "" })}
          secondaryAction={{
            label: t("managedSkills.conflictOpen"),
            variant: "outline",
            onClick: () => {
              const target = forkConflict;
              setForkConflict(null);
              if (target) openSkillEditor(skillIdFor(target.scope, target.slug));
            },
          }}
          onConfirm={async () => {
            const target = forkConflict;
            setForkConflict(null);
            if (target) await handleForkToOrbit(target.skill, target.scope, { slug: target.suggestion });
          }}
        />
        <ConfirmDialog
          open={forkReplaceOpen}
          onOpenChange={(open) => { if (!open) { setForkReplaceOpen(false); setForkConflict(null); } }}
          tone="danger"
          title={t("managedSkills.conflictReplaceTitle", { slug: forkConflict?.slug ?? "" })}
          description={t("managedSkills.conflictReplaceBody", { slug: forkConflict?.slug ?? "" })}
          confirmLabel={t("managedSkills.conflictReplace")}
          onConfirm={async () => {
            const target = forkConflict;
            setForkReplaceOpen(false);
            setForkConflict(null);
            if (target) await handleForkToOrbit(target.skill, target.scope, { replace: true });
          }}
        />
        {selectedSkill && (
          <SettingDrawer
            open={detailOpen}
            onOpenChangeComplete={(visible) => { if (!visible) clearEditorState(); }}
            title={selectedSkill.name}
            description={selectedSkill.description}
            onOpenChange={(open) => {
              if (open || forking || saving) return;
              if (isDirty) setDiscardEdits(true);
              else setDetailOpen(false);
            }}
          >
            <div className="flex flex-col gap-4">
              <div className="text-ink-muted flex flex-col gap-1 text-[11px]">
                <code className="select-text break-all">{selectedSkill.path}</code>
                <span>{sourceLabel(selectedSkill.source)} · {selectedSkill.approx_tokens.toLocaleString()} tokens</span>
                <code>/{selectedSkill.slug} {selectedSkill.argument_hint}</code>
                {selectedSkill.is_command && <span>{t("managedSkills.command")}</span>}
                {(selectedSkill.has_scripts || selectedSkill.has_references) && (
                  <span className="inline-flex items-center gap-2 font-mono">
                    <Code2 className="size-3" />
                    {[selectedSkill.has_scripts && "scripts/", selectedSkill.has_references && "references/"].filter(Boolean).join(" · ")}
                  </span>
                )}
                {selectedSkill.triggers.length > 0 && (
                  <span>{selectedSkill.triggers.map((trigger) => `#${trigger}`).join(" · ")}</span>
                )}
                {selectedSkill.allowed_tools.length > 0 && <code>{selectedSkill.allowed_tools.join(" · ")}</code>}
              </div>
              {conflictMessage && (
                <div role="alert" className="border-border-subtle text-ink-primary flex items-start gap-2 rounded-lg border p-3 text-[13px] leading-[1.45]">
                  <span className="flex h-[1lh] shrink-0 items-center"><AlertTriangle className="size-4 shrink-0" /></span>
                  <span className="min-w-0 flex-1 break-words">{conflictMessage}</span>
                  <Button size="sm" variant="outline" onClick={() => void loadSkillContent(selectedSkill.id)}>
                    {t("sidePanel.editorConflictReload")}
                  </Button>
                </div>
              )}
              {loadingContent ? (
                <OrbitSpinner size={14} />
              ) : loadedSkillId !== selectedSkill.id ? (
                <Button variant="outline" disabled={!online} onClick={() => void loadSkillContent(selectedSkill.id)}>
                  {t("sidePanel.editorConflictReload")}
                </Button>
              ) : selectedSkill.editable ? (
                <>
                  <Textarea
                    rows={14}
                    spellCheck={false}
                    aria-label="SKILL.md"
                    value={editorContent}
                    disabled={saving || !online}
                    onChange={(e) => setEditorContent(e.target.value)}
                    className="font-mono text-[13px]"
                    onKeyDown={(e) => {
                      if (!isImeKeyEvent(e) && !e.altKey && (e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "s") {
                        e.preventDefault();
                        if (isDirty) void handleSaveEditor();
                      }
                    }}
                  />
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <Button variant="ghost" size="icon-sm" disabled={saving || !online} aria-label={t("common.delete")} onClick={() => setConfirmDeleteId(selectedSkill.id)}>
                      <Trash2 />
                    </Button>
                    <div className="flex items-center gap-2">
                      {isDirty && (
                        <Button size="sm" variant="ghost" disabled={saving} onClick={() => setEditorContent(loadedContent)}>
                          {t("review.discard")}
                        </Button>
                      )}
                      <Button size="sm" disabled={!isDirty || saving || !online} onClick={() => void handleSaveEditor()}>
                        {saving && <OrbitSpinner size={13} />}
                        <span>{t("common.save")}</span>
                        <ShortcutKbd keys={`${modSymbol()}S`} size="xs" variant="inverted" />
                      </Button>
                    </div>
                  </div>
                </>
              ) : (
                <>
                  <pre className="border-border-subtle bg-surface-recessed text-ink-secondary overflow-auto rounded-lg border p-3 font-mono text-[13px] whitespace-pre-wrap select-text">
                    {loadedContent}
                  </pre>
                  <div className="flex flex-wrap gap-2">
                    <Button size="sm" variant="outline" disabled={!online || forking} onClick={() => void handleForkToOrbit(selectedSkill, "user")}>
                      <GitFork data-icon="inline-start" />
                      {t("managedSkills.forkUser")}
                    </Button>
                    {activeCwd && (
                      <Button size="sm" variant="outline" disabled={!online || forking} onClick={() => void handleForkToOrbit(selectedSkill, "project")}>
                        {t("managedSkills.forkProject")}
                      </Button>
                    )}
                  </div>
                </>
              )}
            </div>
            <ConfirmDialog
              open={discardEdits}
              onOpenChange={setDiscardEdits}
              tone="danger"
              title={t("review.discardFileConfirmTitle", { name: selectedSkill.name })}
              confirmLabel={t("review.discard")}
              onConfirm={() => { setDiscardEdits(false); setDetailOpen(false); }}
            />
            <ConfirmDialog
              open={confirmDeleteId === selectedSkill.id}
              onOpenChange={(open) => { if (!open) setConfirmDeleteId(null); }}
              tone="danger"
              title={t("managedSkills.delete", { name: selectedSkill.name })}
              confirmLabel={t("common.delete")}
              onConfirm={async () => {
                const updated = await orbitIpc.deleteManagedSkill(hostId, selectedSkill.id, activeCwd);
                hasLoadedScopedRef.current = true;
                setSkills(updated);
                clearEditorState();
              }}
            />
          </SettingDrawer>
        )}
      </section>
    </>
  );
}
