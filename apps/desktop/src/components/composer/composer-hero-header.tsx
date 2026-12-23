import { memo, useEffect, useMemo, useRef, useState } from "react";
import {
  Check,
  ChevronDown,
  Folder,
  FolderGit2,
  FolderPlus,
  GitBranch,
  Laptop,
  Layers,
  Search,
  Server,
} from "lucide-react";
import { basenameOfCwd } from "@/components/composer/composer-constants";
import { useI18n } from "@/lib/i18n";
import { useImeCompositionGuard } from "@/lib/ime";
import {
  filterAndRankProjects,
  isBareHomeDir,
  isPathProjectQuery,
  matchesProjectDirectory,
  normalizeProjectPath,
} from "@/lib/projects";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
  Popover,
  PopoverContent,
  PopoverTrigger,
  SimpleTooltip,
} from "@/components/ui/overlays";
import { ScrollArea } from "@/components/ui/scroll-area";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { cn } from "@/lib/utils";

interface HeroProjectOption {
  id: string;
  hostId: string;
  hostName: string;
  name: string;
  path: string;
  directories: string[];
  branch: string | null;
  isSidebarProject: boolean;
  sidebarRank: number;
}

function formatCompactParentDir(path: string): string {
  const clean = normalizeProjectPath(path);
  if (/^[A-Za-z]:\/?$/.test(clean)) return clean;
  const idx = Math.max(clean.lastIndexOf("/"), clean.lastIndexOf("\\"));
  if (idx <= 0) return clean;
  const parent = clean.slice(0, idx);
  if (/^[A-Za-z]:$/.test(parent)) return `${parent}/`;
  if (/^[A-Za-z]:[\\/]Users[\\/][^\\/]+/i.test(parent)) {
    return parent.replace(/^[A-Za-z]:[\\/]Users[\\/][^\\/]+/i, "~");
  }
  return parent.replace(/^\/(?:Users|home)\/[^/]+/, "~");
}

/**
 * Isolated Hero Launchpad Header (`[Project ▾] / [Workspace ▾]`, optional `[Host ▾]`, `[Local / Worktree ▾]`).
 * Never subscribes to `composerDrafts`, so typing in the `<textarea>` triggers zero re-renders here.
 */
export const ComposerHeroHeader = memo(function ComposerHeroHeader() {
  const { t } = useI18n();
  const fleet = useOrbitSelector((s) => s.fleet);
  const sidebarView = useOrbitSelector((s) => s.sidebarView);
  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  const selectedCwd = useOrbitSelector((s) => s.selectedWorkspaceCwd);
  const draftUseWorktree = useOrbitSelector(
    (s) => s.draftUseWorktreeOverride ?? s.draftUseWorktree,
  );
  const draftWorktreeRepoPath = useOrbitSelector((s) => s.draftWorktreeRepoPath);
  const draftWorkspaceId = useOrbitSelector((s) => s.draftWorkspaceId);
  const hiddenProjectKeys = useOrbitSelector((s) => s.hiddenProjectKeys);
  // Narrow host-scoped subscriptions: immune to unrelated remote-host heartbeats & repo cache noise
  const hostDetail = useOrbitSelector((s) =>
    s.selectedHostId ? (s.hostDetails[s.selectedHostId] ?? null) : null,
  );
  const cleanSelectedCwd = normalizeProjectPath(selectedCwd);
  const cachedInspection = useOrbitSelector((s) => {
    if (!s.selectedHostId) return null;
    const norm = normalizeProjectPath(s.selectedWorkspaceCwd);
    return (
      s.gitReposCache[`${s.selectedHostId}::${norm}`] ??
      s.hostDetails[s.selectedHostId]?.git_repos_by_cwd?.[norm] ??
      null
    );
  });

  const [projectPickerOpen, setProjectPickerOpen] = useState(false);
  const [projectQuery, setProjectQuery] = useState("");
  const [highlightedIndex, setHighlightedIndex] = useState<number | null>(null);
  const projectSearchInputRef = useRef<HTMLInputElement | null>(null);
  const projectRowRefs = useRef<Array<HTMLButtonElement | null>>([]);
  const ime = useImeCompositionGuard();

  const heroProjects = useMemo<HeroProjectOption[]>(() => {
    const hostNameById = new Map(fleet.hosts.map((h) => [h.host_id, h.display_name]));
    const sidebarHostProjects = (sidebarView?.projects ?? []).filter(
      (p) => (!selectedHostId || p.host_id === selectedHostId) && !p.is_home_workspace,
    );
    const sidebarRankByPath = new Map<string, number>();
    const sidebarProjByPath = new Map<string, (typeof sidebarHostProjects)[number]>();
    sidebarHostProjects.forEach((p, idx) => {
      const norm = normalizeProjectPath(p.primary_cwd);
      sidebarRankByPath.set(norm, idx);
      sidebarProjByPath.set(norm, p);
      for (const dir of p.directories) {
        const dNorm = normalizeProjectPath(dir);
        if (!sidebarRankByPath.has(dNorm)) {
          sidebarRankByPath.set(dNorm, idx);
          sidebarProjByPath.set(dNorm, p);
        }
      }
    });

    const items: HeroProjectOption[] = [];
    const seenPaths = new Set<string>();

    const pushOption = (opt: HeroProjectOption) => {
      const key = `${opt.hostId}::${normalizeProjectPath(opt.path)}`;
      if (seenPaths.has(key)) return;
      seenPaths.add(key);
      items.push(opt);
    };

    // 1. Active & pinned sidebar projects first (matching exact sidebar order & pure project names)
    sidebarHostProjects.forEach((p, idx) => {
      const clean = normalizeProjectPath(p.primary_cwd);
      const hiddenKey = `${p.host_id}::${clean}`;
      const hasContent =
        p.conversations.length > 0 ||
        (p.workspaces ?? []).some((w) => w.is_curated !== false) ||
        Boolean(p.pinned_project_id);
      if (!hasContent && hiddenProjectKeys[hiddenKey]) return;
      pushOption({
        id: p.id,
        hostId: p.host_id,
        hostName: hostNameById.get(p.host_id) ?? "Host",
        name: p.name || basenameOfCwd(clean),
        path: clean,
        directories: p.directories.length > 0 ? p.directories : [clean],
        branch: p.git_branch ?? null,
        isSidebarProject: true,
        sidebarRank: idx,
      });
    });

    // 2. Additional discovered/launchpad directories on the active host
    for (const lp of sidebarView?.launchpad_projects ?? []) {
      if (selectedHostId && lp.host_id !== selectedHostId) continue;
      const clean = normalizeProjectPath(lp.path);
      if (isBareHomeDir(clean) || clean.replace(/\\/g, "/").includes("/worktrees/")) continue;
      const hiddenKey = `${lp.host_id}::${clean}`;
      const matchedSidebar = sidebarProjByPath.get(clean);
      const hasConvs = Boolean(matchedSidebar && matchedSidebar.conversations.length > 0);
      if (!hasConvs && hiddenProjectKeys[hiddenKey]) continue;

      pushOption({
        id: matchedSidebar?.id ?? lp.id,
        hostId: lp.host_id,
        hostName: hostNameById.get(lp.host_id) ?? "Host",
        name: matchedSidebar?.name || lp.name || basenameOfCwd(clean),
        path: clean,
        directories: matchedSidebar?.directories ?? [clean],
        branch: lp.branch ?? matchedSidebar?.git_branch ?? null,
        isSidebarProject: Boolean(matchedSidebar),
        sidebarRank: sidebarRankByPath.get(clean) ?? Number.MAX_SAFE_INTEGER,
      });
    }

    const cleanSelected = normalizeProjectPath(selectedCwd);
    const hasSelected =
      Boolean(selectedHostId) &&
      items.some(
        (it) =>
          it.hostId === selectedHostId &&
          matchesProjectDirectory(it.directories, cleanSelected),
      );

    if (
      selectedHostId &&
      cleanSelected &&
      !hasSelected &&
      !isBareHomeDir(cleanSelected) &&
      !cleanSelected.includes("/worktrees/")
    ) {
      const branch =
        hostDetail?.workspaces.find(
          (w) => !w.is_worktree && normalizeProjectPath(w.cwd) === cleanSelected,
        )?.git_branch ??
        hostDetail?.discovered_projects.find(
          (p) => normalizeProjectPath(p.path) === cleanSelected,
        )?.git_branch ??
        null;
      items.unshift({
        id: `${selectedHostId}::${cleanSelected}`,
        hostId: selectedHostId,
        hostName: hostNameById.get(selectedHostId) ?? "Host",
        name: basenameOfCwd(cleanSelected),
        path: cleanSelected,
        directories: [cleanSelected],
        branch,
        isSidebarProject: true,
        sidebarRank: -1,
      });
    }

    items.sort((a, b) => {
      if (a.isSidebarProject !== b.isSidebarProject) {
        return a.isSidebarProject ? -1 : 1;
      }
      if (a.sidebarRank !== b.sidebarRank) {
        return a.sidebarRank - b.sidebarRank;
      }
      return a.name.toLowerCase().localeCompare(b.name.toLowerCase());
    });

    return items;
  }, [
    fleet.hosts,
    sidebarView,
    hiddenProjectKeys,
    selectedHostId,
    selectedCwd,
    hostDetail,
  ]);

  const duplicateNames = useMemo(() => {
    const counts = new Map<string, number>();
    for (const proj of heroProjects) {
      const key = proj.name.toLowerCase();
      counts.set(key, (counts.get(key) ?? 0) + 1);
    }
    return new Set(
      Array.from(counts.entries())
        .filter(([, c]) => c > 1)
        .map(([k]) => k),
    );
  }, [heroProjects]);

  const hasProjectQuery = projectQuery.trim().length > 0;
  const isPathQuery = isPathProjectQuery(projectQuery);

  const filteredHeroProjects = useMemo(
    () => filterAndRankProjects(heroProjects, projectQuery),
    [heroProjects, projectQuery],
  );

  const activeProjectsSection = useMemo(
    () => (hasProjectQuery ? [] : filteredHeroProjects.filter((p) => p.isSidebarProject)),
    [filteredHeroProjects, hasProjectQuery],
  );
  const discoveredProjectsSection = useMemo(
    () => (hasProjectQuery ? [] : filteredHeroProjects.filter((p) => !p.isSidebarProject)),
    [filteredHeroProjects, hasProjectQuery],
  );

  useEffect(() => {
    if (!projectPickerOpen) {
      setProjectQuery("");
      setHighlightedIndex(null);
      return;
    }
    if (heroProjects.length >= 6) {
      const raf = window.requestAnimationFrame(() => {
        projectSearchInputRef.current?.focus();
      });
      return () => window.cancelAnimationFrame(raf);
    }
  }, [projectPickerOpen, heroProjects.length]);

  useEffect(() => {
    if (!projectPickerOpen) return;
    if (hasProjectQuery) {
      setHighlightedIndex(filteredHeroProjects.length > 0 ? 0 : null);
    } else {
      setHighlightedIndex(null);
    }
  }, [projectPickerOpen, hasProjectQuery, projectQuery, filteredHeroProjects.length]);

  const scrollProjectRowIntoView = (index: number) => {
    projectRowRefs.current[index]?.scrollIntoView({ block: "nearest" });
  };

  const activeHeroProject = useMemo(() => {
    if (!selectedHostId) return null;
    return (
      heroProjects.find(
        (it) =>
          it.hostId === selectedHostId &&
          matchesProjectDirectory(it.directories, selectedCwd),
      ) ?? null
    );
  }, [heroProjects, selectedHostId, selectedCwd]);

  useEffect(() => {
    if (!selectedHostId || !cleanSelectedCwd || cleanSelectedCwd === "~") return;
    if (cachedInspection) return;
    void orbitActions.inspectGitRepos(
      selectedHostId,
      cleanSelectedCwd,
      activeHeroProject?.directories ?? [],
    );
  }, [selectedHostId, cleanSelectedCwd, cachedInspection, activeHeroProject?.directories]);

  const { isDirectGitRepo, nestedGitRepos } = useMemo(() => {
    const sidebarProj = sidebarView?.projects.find(
      (p) =>
        p.host_id === selectedHostId &&
        matchesProjectDirectory(p.directories, cleanSelectedCwd),
    );
    const lpProj = sidebarView?.launchpad_projects.find(
      (p) => p.host_id === selectedHostId && normalizeProjectPath(p.path) === cleanSelectedCwd,
    );
    const discProj = hostDetail?.discovered_projects.find(
      (p) => normalizeProjectPath(p.path) === cleanSelectedCwd,
    );
    const direct =
      cachedInspection?.is_git_repo ??
      sidebarProj?.is_git_repo ??
      lpProj?.is_git_repo ??
      discProj?.is_git_repo ??
      false;
    const nested =
      cachedInspection?.nested_git_repos ??
      sidebarProj?.nested_git_repos ??
      lpProj?.nested_git_repos ??
      discProj?.nested_git_repos ??
      [];
    return { isDirectGitRepo: direct, nestedGitRepos: nested };
  }, [cachedInspection, sidebarView, selectedHostId, cleanSelectedCwd, hostDetail]);

  const selectedNestedRepo = useMemo(
    () =>
      draftWorktreeRepoPath
        ? nestedGitRepos.find((r) => r.path === draftWorktreeRepoPath) ?? null
        : null,
    [draftWorktreeRepoPath, nestedGitRepos],
  );

  const canUseWorktree = isDirectGitRepo || nestedGitRepos.length > 0;
  const effectiveUsingWorktree =
    draftUseWorktree && (isDirectGitRepo || Boolean(selectedNestedRepo));

  const rootRepoBranch = useMemo(() => {
    if (!isDirectGitRepo) return null;
    if (cachedInspection?.git_branch) return cachedInspection.git_branch;
    if (activeHeroProject?.branch) return activeHeroProject.branch;
    if (!hostDetail) return null;
    const clean = normalizeProjectPath(selectedCwd);
    return (
      hostDetail.workspaces.find((w) => normalizeProjectPath(w.cwd) === clean)?.git_branch ??
      hostDetail.discovered_projects.find((p) => normalizeProjectPath(p.path) === clean)
        ?.git_branch ??
      null
    );
  }, [isDirectGitRepo, cachedInspection, activeHeroProject, hostDetail, selectedCwd]);

  const activeRepoBranch = selectedNestedRepo?.git_branch ?? rootRepoBranch;

  const isQuickChatSelected = isBareHomeDir(selectedCwd);
  const activeProjectLabel = isQuickChatSelected
    ? t("composer.quickChat")
    : activeHeroProject?.name || basenameOfCwd(selectedCwd);
  const curatedWorkspacesForProject = useMemo(() => {
    const sidebarProj = sidebarView?.projects.find(
      (p) =>
        p.host_id === selectedHostId &&
        matchesProjectDirectory(p.directories, cleanSelectedCwd),
    );
    return (sidebarProj?.workspaces ?? []).filter((w) => w.is_curated !== false);
  }, [sidebarView, selectedHostId, cleanSelectedCwd]);
  const selectedDraftWs = useMemo(
    () =>
      draftWorkspaceId
        ? curatedWorkspacesForProject.find((w) => w.workspace_id === draftWorkspaceId) ??
          hostDetail?.workspaces.find((w) => w.workspace_id === draftWorkspaceId) ??
          null
        : null,
    [draftWorkspaceId, curatedWorkspacesForProject, hostDetail],
  );
  const multiHost = fleet.hosts.length > 1;
  const activeHostCard = fleet.hosts.find((h) => h.host_id === selectedHostId) ?? null;
  const activeHostLabel =
    hostDetail?.host.display_name ?? activeHostCard?.display_name ?? "Host";
  const activeHostOnline = Boolean(
    activeHostCard?.connection_state.startsWith("online"),
  );

  const renderProjectRow = (proj: HeroProjectOption, rowIndex: number) => {
    const active =
      proj.hostId === selectedHostId &&
      matchesProjectDirectory(proj.directories, selectedCwd);
    const showParent = duplicateNames.has(proj.name.toLowerCase()) || isPathQuery;
    const isHighlighted = highlightedIndex === rowIndex;
    return (
      <button
        key={proj.id}
        ref={(el) => {
          projectRowRefs.current[rowIndex] = el;
        }}
        type="button"
        title={proj.path}
        onMouseEnter={() => setHighlightedIndex(rowIndex)}
        onClick={() => {
          orbitActions.selectProjectWorkspace(proj.hostId, proj.path);
          setProjectPickerOpen(false);
        }}
        className={cn(
          "flex w-full cursor-pointer items-center justify-between gap-2.5 rounded-[9px] px-2.5 py-1.5 text-left text-[13px] transition-colors outline-none",
          isHighlighted
            ? "bg-accent text-ink-primary"
            : active
              ? "bg-accent/70 text-ink-primary"
              : "text-ink-secondary hover:bg-accent hover:text-ink-primary",
          active && "font-medium",
        )}
      >
        <span className="flex min-w-0 flex-1 items-center gap-2">
          <Folder
            className={cn(
              "size-4 shrink-0 stroke-[1.75]",
              active ? "text-ink-primary" : "text-ink-muted",
            )}
          />
          <span className="flex min-w-0 flex-1 flex-col">
            <span className="truncate leading-tight">{proj.name}</span>
            {showParent && (
              <span className="text-ink-muted truncate text-[11px] leading-tight font-normal">
                {formatCompactParentDir(proj.path)}
              </span>
            )}
          </span>
        </span>
        <span className="flex shrink-0 items-center gap-1.5">
          {proj.branch && (
            <span className="text-ink-faint max-w-20 truncate font-mono text-[11px] font-normal">
              {proj.branch}
            </span>
          )}
          {active && (
            <Check className="text-ink-primary size-3.5 shrink-0 stroke-[2]" />
          )}
        </span>
      </button>
    );
  };

  return (
    <div className="flex flex-wrap items-center justify-between gap-2 px-1 pb-2">
      <div className="flex min-w-0 items-center gap-0.5">
        {/* 1. Clean Project Switcher (Strictly Directories — Never Workspaces!) */}
        <Popover open={projectPickerOpen} onOpenChange={setProjectPickerOpen}>
          <SimpleTooltip label={t("composer.heroProjectTooltip", { path: selectedCwd })} side="top">
            <PopoverTrigger asChild>
              <button
                type="button"
                className="text-ink-secondary hover:text-ink-primary hover:bg-accent inline-flex h-8 cursor-pointer items-center gap-1.5 rounded-full px-2.5 text-[13px] transition-colors"
              >
                <Folder className="size-3.5 shrink-0 stroke-[1.75] opacity-75" />
                <span className="max-w-44 truncate font-medium">{activeProjectLabel}</span>
                <ChevronDown className="text-ink-faint size-3.5 shrink-0 stroke-[1.75]" />
              </button>
            </PopoverTrigger>
          </SimpleTooltip>
          <PopoverContent
            side="bottom"
            align="start"
            sideOffset={6}
            finalFocus={false}
            className="w-[292px] p-1.5 select-none"
          >
            <div className="flex items-center justify-between gap-2 px-2.5 pt-1 pb-1.5">
              <span className="text-ink-muted text-[11px] font-medium">
                {t("composer.heroProjects")}
              </span>
              {multiHost && (
                <span className="text-ink-muted inline-flex max-w-32 items-center gap-1.5 truncate text-[11px]">
                  <span
                    className={cn(
                      "size-1.5 shrink-0 rounded-full",
                      activeHostOnline ? "bg-signal-success" : "bg-ink-faint",
                    )}
                  />
                  <span className="truncate">{activeHostLabel}</span>
                </span>
              )}
            </div>

            {heroProjects.length >= 6 && (
              <div className="px-1 pb-1.5">
                <div className="border-border-default bg-surface-base flex h-[28px] items-center gap-1.5 rounded-lg border px-2">
                  <Search className="text-ink-muted size-3.5 shrink-0" />
                  <input
                    ref={projectSearchInputRef}
                    value={projectQuery}
                    onChange={(e) => setProjectQuery(e.target.value)}
                    {...ime.compositionProps}
                    onKeyDown={(e) => {
                      if (ime.shouldIgnoreKeyDown(e)) return;
                      if (e.key === "Escape") {
                        e.stopPropagation();
                        setProjectPickerOpen(false);
                      } else if (e.key === "ArrowDown" && filteredHeroProjects.length > 0) {
                        e.preventDefault();
                        const next =
                          highlightedIndex === null
                            ? 0
                            : (highlightedIndex + 1) % filteredHeroProjects.length;
                        setHighlightedIndex(next);
                        scrollProjectRowIntoView(next);
                      } else if (e.key === "ArrowUp" && filteredHeroProjects.length > 0) {
                        e.preventDefault();
                        const next =
                          highlightedIndex === null
                            ? filteredHeroProjects.length - 1
                            : (highlightedIndex - 1 + filteredHeroProjects.length) %
                              filteredHeroProjects.length;
                        setHighlightedIndex(next);
                        scrollProjectRowIntoView(next);
                      } else if (e.key === "Enter" && filteredHeroProjects.length > 0) {
                        e.preventDefault();
                        const target =
                          highlightedIndex !== null && highlightedIndex < filteredHeroProjects.length
                            ? filteredHeroProjects[highlightedIndex]
                            : filteredHeroProjects[0];
                        orbitActions.selectProjectWorkspace(target.hostId, target.path);
                        setProjectPickerOpen(false);
                      }
                    }}
                    placeholder={t("composer.heroFilterProjects")}
                    className="text-ink-primary placeholder:text-ink-faint min-w-0 flex-1 bg-transparent text-[13px] outline-none"
                  />
                </div>
              </div>
            )}

            {filteredHeroProjects.length === 0 ? (
              <div className="text-ink-muted px-2.5 py-3 text-center text-[13px]">
                {t("composer.heroNoMatchingProjects")}
              </div>
            ) : (
              <ScrollArea className="-mx-1.5" viewportClassName="max-h-72 px-1.5">
                <div
                  className="flex flex-col gap-0.5"
                  onMouseLeave={() => {
                    if (!hasProjectQuery) setHighlightedIndex(null);
                  }}
                >
                  {hasProjectQuery ? (
                    filteredHeroProjects.map((proj, idx) => renderProjectRow(proj, idx))
                  ) : (
                    <>
                      {activeProjectsSection.map((proj, idx) => renderProjectRow(proj, idx))}

                      {activeProjectsSection.length > 0 && discoveredProjectsSection.length > 0 && (
                        <div className="pt-1.5 pb-0.5">
                          <div className="bg-border-subtle mx-1 mb-1.5 h-px" />
                          <div className="text-ink-muted px-2.5 pb-1 text-[11px] font-medium">
                            {t("composer.heroOtherFolders")}
                          </div>
                        </div>
                      )}

                      {discoveredProjectsSection.map((proj, idx) =>
                        renderProjectRow(proj, activeProjectsSection.length + idx),
                      )}
                    </>
                  )}
                </div>
              </ScrollArea>
            )}

            <div className="bg-border-subtle -mx-1.5 my-1.5 h-px" />
            {selectedHostId && (
              <button
                type="button"
                onClick={() => {
                  orbitActions.selectProjectWorkspace(selectedHostId, "~");
                  setProjectPickerOpen(false);
                }}
                className={cn(
                  "flex w-full cursor-pointer items-center justify-between gap-2 rounded-[9px] px-2.5 py-1.5 text-left text-[13px] transition-colors",
                  isQuickChatSelected
                    ? "bg-accent/70 text-ink-primary font-medium"
                    : "text-ink-secondary hover:bg-accent hover:text-ink-primary",
                )}
              >
                <span className="flex min-w-0 items-center gap-2">
                  <Folder className="text-ink-muted size-4 shrink-0 stroke-[1.75]" />
                  <span className="truncate">{t("composer.quickChat")}</span>
                </span>
                {isQuickChatSelected && <Check className="text-ink-primary size-3.5 shrink-0 stroke-[2]" />}
              </button>
            )}
            <button
              type="button"
              onClick={() => {
                setProjectPickerOpen(false);
                void orbitActions.promptAddProject(selectedHostId ?? undefined);
              }}
              className="text-ink-secondary hover:bg-accent hover:text-ink-primary flex w-full cursor-pointer items-center gap-2 rounded-[9px] px-2.5 py-1.5 text-left text-[13px] transition-colors"
            >
              <FolderPlus className="text-ink-muted size-4 shrink-0 stroke-[1.75]" />
              <span>{t("composer.heroAddProject")}</span>
            </button>
          </PopoverContent>
        </Popover>

        {/* Optional Group Selector — quiet opt-in pill shown only when the project already has Groups */}
        {(curatedWorkspacesForProject.length > 0 || selectedDraftWs) && (
          <>
            <span className="text-ink-faint select-none text-[13px] opacity-40">/</span>
            <DropdownMenu>
              <SimpleTooltip
                label={
                  selectedDraftWs
                    ? t("composer.heroGroupSelectedTooltip", { title: selectedDraftWs.title })
                    : t("composer.heroGroupTooltip")
                }
                side="top"
              >
                <DropdownMenuTrigger asChild>
                  <button
                    type="button"
                    className={cn(
                      "hover:bg-accent inline-flex h-8 cursor-pointer items-center gap-1.5 rounded-full px-2.5 text-[13px] transition-colors",
                      selectedDraftWs
                        ? "text-ink-secondary hover:text-ink-primary font-medium"
                        : "text-ink-muted hover:text-ink-primary",
                    )}
                  >
                    <Layers className="size-3.5 shrink-0 stroke-[1.75] opacity-75" />
                    <span className="max-w-36 truncate">
                      {selectedDraftWs ? selectedDraftWs.title : t("composer.heroGroup")}
                    </span>
                    <ChevronDown className="text-ink-faint size-3.5 shrink-0 stroke-[1.75]" />
                  </button>
                </DropdownMenuTrigger>
              </SimpleTooltip>
              <DropdownMenuContent
                align="start"
                side="bottom"
                finalFocus={false}
                className="min-w-[204px] max-w-[260px]"
              >
                <DropdownMenuGroup>
                  <DropdownMenuLabel>{t("composer.heroGroup")}</DropdownMenuLabel>
                  <DropdownMenuItem
                    onSelect={() => orbitActions.setDraftConfig({ workspaceId: null })}
                  >
                    <span className="text-ink-muted flex min-w-0 items-center gap-2">
                      <span className="truncate">{t("composer.heroGroupNone")}</span>
                    </span>
                    {!selectedDraftWs && <Check className="size-3.5 shrink-0" />}
                  </DropdownMenuItem>
                </DropdownMenuGroup>
                {curatedWorkspacesForProject.length > 0 && <DropdownMenuSeparator />}
                {curatedWorkspacesForProject.length > 0 && (
                  <DropdownMenuGroup>
                    {curatedWorkspacesForProject.map((ws) => {
                      const active = draftWorkspaceId === ws.workspace_id;
                      return (
                        <DropdownMenuItem
                          key={ws.workspace_id}
                          onSelect={() =>
                            orbitActions.setDraftConfig({ workspaceId: ws.workspace_id })
                          }
                        >
                          <span className="flex min-w-0 flex-1 items-center gap-2">
                            <Layers className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                            <span className="truncate">{ws.title}</span>
                          </span>
                          <span className="flex shrink-0 items-center gap-1.5">
                            <span className="text-ink-faint text-[11px] tabular-nums">
                              {ws.peer_count}
                            </span>
                            {active && <Check className="size-3.5 shrink-0" />}
                          </span>
                        </DropdownMenuItem>
                      );
                    })}
                  </DropdownMenuGroup>
                )}
              </DropdownMenuContent>
            </DropdownMenu>
          </>
        )}

        {/* Optional Multi-Host Fleet Target Selector (when >1 host paired) */}
        {multiHost && (
          <DropdownMenu>
            <DropdownMenuTrigger asChild>
              <button
                type="button"
                className="text-ink-muted hover:text-ink-primary hover:bg-accent inline-flex h-8 cursor-pointer items-center gap-1.5 rounded-full px-2.5 text-[13px] transition-colors"
              >
                <Server className="size-3.5 shrink-0 stroke-[1.75] opacity-75" />
                <span className="max-w-36 truncate">{activeHostLabel}</span>
                <ChevronDown className="text-ink-faint size-3.5 shrink-0 stroke-[1.75]" />
              </button>
            </DropdownMenuTrigger>
            <DropdownMenuContent
              align="start"
              side="bottom"
              finalFocus={false}
              className="min-w-[204px] max-w-[260px]"
            >
              <DropdownMenuGroup>
                <DropdownMenuLabel>{t("composer.heroTargetHost")}</DropdownMenuLabel>
                {fleet.hosts.map((h) => {
                  const active = h.host_id === selectedHostId;
                  const online = h.connection_state.startsWith("online");
                  return (
                    <DropdownMenuItem
                      key={h.host_id}
                      onSelect={() => orbitActions.selectHost(h.host_id, { keepDraft: true })}
                    >
                      <span className="flex min-w-0 items-center gap-2">
                        <span
                          className={cn(
                            "size-1.5 shrink-0 rounded-full",
                            online ? "bg-signal-success" : "bg-ink-faint",
                          )}
                        />
                        <span className="truncate">{h.display_name}</span>
                      </span>
                      {active && <Check className="size-3.5 shrink-0" />}
                    </DropdownMenuItem>
                  );
                })}
              </DropdownMenuGroup>
              <DropdownMenuSeparator />
              <DropdownMenuGroup>
                <DropdownMenuItem onSelect={() => orbitActions.openSettings("hosts")}>
                  <span className="text-ink-muted">{t("composer.heroManageHosts")}</span>
                </DropdownMenuItem>
              </DropdownMenuGroup>
            </DropdownMenuContent>
          </DropdownMenu>
        )}
      </div>

      {/* 2. Right: Clean Execution Environment Menu (Hidden when not in a Git repo) */}
      {!canUseWorktree ? null : (
        <DropdownMenu>
          <SimpleTooltip
            label={
              effectiveUsingWorktree
                ? activeRepoBranch
                  ? t("composer.heroWorktreeBranchTooltip", { branch: activeRepoBranch })
                  : t("composer.heroWorktreeDescTooltip")
                : rootRepoBranch
                  ? t("composer.heroLocalBranchTooltip", { branch: rootRepoBranch })
                  : t("composer.heroLocalFolderTooltip")
            }
            side="top"
          >
            <DropdownMenuTrigger asChild>
              <button
                type="button"
                className="text-ink-secondary hover:text-ink-primary hover:bg-accent inline-flex h-8 cursor-pointer items-center gap-1.5 rounded-full px-2.5 text-[13px] transition-colors"
              >
                {effectiveUsingWorktree ? (
                  <GitBranch className="size-3.5 shrink-0 stroke-[1.75] opacity-75" />
                ) : (
                  <Laptop className="size-3.5 shrink-0 stroke-[1.75] opacity-75" />
                )}
                <span>
                  {effectiveUsingWorktree
                    ? selectedNestedRepo && !isDirectGitRepo
                      ? `${t("composer.heroWorktree")} · ${selectedNestedRepo.name}`
                      : t("composer.heroWorktree")
                    : t("composer.heroLocal")}
                </span>
                <ChevronDown className="text-ink-faint size-3.5 shrink-0 stroke-[1.75]" />
              </button>
            </DropdownMenuTrigger>
          </SimpleTooltip>
          <DropdownMenuContent
            side="bottom"
            align="end"
            finalFocus={false}
            className="w-[320px] p-1.5"
          >
            <DropdownMenuGroup>
              <DropdownMenuLabel>{t("composer.heroExecEnv")}</DropdownMenuLabel>

              <DropdownMenuItem
                onSelect={() =>
                  orbitActions.setDraftConfig({
                    useWorktree: false,
                    worktreeBranch: "",
                    worktreeRepoPath: null,
                  })
                }
                className="items-start gap-3 px-2.5 py-2"
              >
                <div className="flex min-w-0 flex-1 items-start gap-2.5">
                  <Laptop
                    className={cn(
                      "mt-0.5 size-4 shrink-0 stroke-[1.75]",
                      !effectiveUsingWorktree ? "text-ink-primary" : "text-ink-muted",
                    )}
                  />
                  <div className="flex min-w-0 flex-col gap-0.5">
                    <span className="text-ink-primary text-[13px] leading-tight font-medium">
                      {t("composer.heroLocal")}
                    </span>
                    {rootRepoBranch ? (
                      <span
                        title={rootRepoBranch}
                        className="text-ink-muted flex min-w-0 items-center gap-1 text-[11px] leading-snug"
                      >
                        <span className="shrink-0">{t("composer.heroEditDirectlyOn")}</span>
                        <span className="text-ink-secondary min-w-0 truncate font-mono text-[11px]">
                          {rootRepoBranch}
                        </span>
                      </span>
                    ) : (
                      <span className="text-ink-muted text-[11px] leading-snug">
                        {t("composer.heroWorkDirectlyInFolder")}
                      </span>
                    )}
                  </div>
                </div>
                {!effectiveUsingWorktree && (
                  <Check className="text-ink-primary mt-0.5 size-3.5 shrink-0" />
                )}
              </DropdownMenuItem>

              {isDirectGitRepo && (
                <DropdownMenuItem
                  onSelect={() =>
                    orbitActions.setDraftConfig({
                      useWorktree: true,
                      worktreeBranch: "",
                      worktreeRepoPath: null,
                    })
                  }
                  className="items-start gap-3 px-2.5 py-2"
                >
                  <div className="flex min-w-0 flex-1 items-start gap-2.5">
                    <GitBranch
                      className={cn(
                        "mt-0.5 size-4 shrink-0 stroke-[1.75]",
                        effectiveUsingWorktree && !selectedNestedRepo
                          ? "text-ink-primary"
                          : "text-ink-muted",
                      )}
                    />
                    <div className="flex min-w-0 flex-col gap-0.5">
                      <span className="text-ink-primary text-[13px] leading-tight font-medium">
                        {t("composer.heroWorktree")}
                      </span>
                      {rootRepoBranch ? (
                        <span
                          title={t("composer.heroWorktreeBranchTooltip", { branch: rootRepoBranch })}
                          className="text-ink-muted flex min-w-0 items-center gap-1 text-[11px] leading-snug"
                        >
                          <span className="shrink-0">{t("composer.heroNewBranchFrom")}</span>
                          <span className="text-ink-secondary min-w-0 truncate font-mono text-[11px]">
                            {rootRepoBranch}
                          </span>
                        </span>
                      ) : (
                        <span className="text-ink-muted text-[11px] leading-snug">
                          {t("composer.heroIsolatedWorktreeDesc")}
                        </span>
                      )}
                    </div>
                  </div>
                  {effectiveUsingWorktree && !selectedNestedRepo && (
                    <Check className="text-ink-primary mt-0.5 size-3.5 shrink-0" />
                  )}
                </DropdownMenuItem>
              )}
            </DropdownMenuGroup>

            {nestedGitRepos.length > 0 && (
              <>
                <DropdownMenuSeparator />
                <DropdownMenuGroup>
                  <DropdownMenuLabel className="text-[11px]">
                    {isDirectGitRepo
                      ? t("composer.heroNestedGitRepos")
                      : t("composer.heroProjectGitRepos")}
                  </DropdownMenuLabel>
                  <ScrollArea className="-mx-1.5" viewportClassName="max-h-48 px-1.5">
                    <div className="flex flex-col gap-0.5">
                      {nestedGitRepos.map((repo) => {
                        const active =
                          effectiveUsingWorktree && draftWorktreeRepoPath === repo.path;
                        return (
                          <DropdownMenuItem
                            key={repo.path}
                            onSelect={() =>
                              orbitActions.setDraftConfig({
                                useWorktree: true,
                                worktreeBranch: "",
                                worktreeRepoPath: repo.path,
                              })
                            }
                            className="items-start gap-2.5 px-2.5 py-1.5"
                          >
                            <FolderGit2
                              className={cn(
                                "mt-0.5 size-4 shrink-0 stroke-[1.75]",
                                active ? "text-ink-primary" : "text-ink-muted",
                              )}
                            />
                            <div className="flex min-w-0 flex-1 flex-col gap-0.5">
                              <span className="text-ink-primary truncate text-[13px] leading-tight font-medium">
                                {repo.relative_path || repo.name}
                              </span>
                              {repo.git_branch && (
                                <span
                                  title={t("composer.heroWorktreeBranchTooltip", {
                                    branch: repo.git_branch,
                                  })}
                                  className="text-ink-muted flex min-w-0 items-center gap-1 text-[11px]"
                                >
                                  <span className="shrink-0">{t("composer.heroNewBranchFrom")}</span>
                                  <span className="text-ink-secondary min-w-0 truncate font-mono">
                                    {repo.git_branch}
                                  </span>
                                </span>
                              )}
                            </div>
                            {active && (
                              <Check className="text-ink-primary mt-0.5 size-3.5 shrink-0" />
                            )}
                          </DropdownMenuItem>
                        );
                      })}
                    </div>
                  </ScrollArea>
                </DropdownMenuGroup>
              </>
            )}
          </DropdownMenuContent>
        </DropdownMenu>
      )}
    </div>
  );
});
