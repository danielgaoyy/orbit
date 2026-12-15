import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { AlertTriangle, Check, GitBranch, Loader2, Plus, Search, X } from "lucide-react";
import { Popover, PopoverContent, PopoverTrigger } from "@/components/ui/overlays";
import {
  canOfferCreateBranch,
  filterAndOrderBranches,
  formatWorktreeShortPath,
} from "@/lib/branch-picker";
import { useI18n } from "@/lib/i18n";
import { useImeCompositionGuard } from "@/lib/ime";
import { type GitBranchInfo, type GitBranchListResult, orbitIpc } from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { orbitActions } from "@/state/orbit-store";

export interface ComposerBranchPillProps {
  hostId: string;
  cwd: string;
  branchLabel: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
}

const EMPTY_BRANCHES: readonly GitBranchInfo[] = [];
const CREATE_ITEM_KEY = "__create__";

function branchItemKey(name: string): string {
  return `branch:${name}`;
}

/**
 * Minimalist click-only Git Branch Switcher & Creator popover on `ComposerFooterBar`.
 * Shows only the branch icon + name on the trigger, and a focused search/create input
 * paired with the local branch list inside the popover.
 */
export const ComposerBranchPill = memo(function ComposerBranchPill({
  hostId,
  cwd,
  branchLabel,
  open,
  onOpenChange,
}: ComposerBranchPillProps) {
  const { t } = useI18n();
  const ime = useImeCompositionGuard();
  const scopeKey = `${hostId}::${cwd}`;

  const onOpenChangeRef = useRef(onOpenChange);
  onOpenChangeRef.current = onOpenChange;
  const setOpen = useCallback((next: boolean) => {
    onOpenChangeRef.current(next);
  }, []);

  const [query, setQuery] = useState("");
  const [scopedData, setScopedData] = useState<{
    scopeKey: string;
    data: GitBranchListResult;
  } | null>(null);
  const [loading, setLoading] = useState(false);
  const [switchingBranch, setSwitchingBranch] = useState<string | null>(null);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [listError, setListError] = useState(false);
  const [highlightedKey, setHighlightedKey] = useState<string | null>(null);

  const searchInputRef = useRef<HTMLInputElement | null>(null);
  const itemRefs = useRef<Map<string, HTMLButtonElement | null>>(new Map());
  const fetchSeqRef = useRef(0);
  const checkoutSeqRef = useRef(0);
  const activeScopeRef = useRef(scopeKey);
  activeScopeRef.current = scopeKey;

  const branchData =
    scopedData?.scopeKey === scopeKey &&
    (!branchLabel ||
      scopedData.data.detached_head ||
      !scopedData.data.current_branch ||
      scopedData.data.current_branch === branchLabel)
      ? scopedData.data
      : null;

  const loadBranches = useCallback(async (targetHostId: string, targetCwd: string) => {
    if (!targetHostId || !targetCwd) return;
    const reqSeq = ++fetchSeqRef.current;
    const reqScope = `${targetHostId}::${targetCwd}`;
    setLoading(true);
    setErrorMsg(null);
    setListError(false);
    try {
      const res = await orbitIpc.gitListBranches({ hostId: targetHostId, cwd: targetCwd });
      if (fetchSeqRef.current !== reqSeq) return;
      setScopedData({ scopeKey: reqScope, data: res });
    } catch (err) {
      if (fetchSeqRef.current !== reqSeq) return;
      setListError(true);
      setErrorMsg(err instanceof Error ? err.message : String(err));
    } finally {
      if (fetchSeqRef.current === reqSeq) {
        setLoading(false);
      }
    }
  }, []);

  useEffect(() => {
    if (!open) {
      fetchSeqRef.current += 1;
      checkoutSeqRef.current += 1;
      setSwitchingBranch(null);
      return;
    }
    setQuery("");
    setHighlightedKey(null);
    setErrorMsg(null);
    setListError(false);
    void loadBranches(hostId, cwd);
  }, [open, hostId, cwd, loadBranches]);

  const allBranches = branchData?.branches ?? EMPTY_BRANCHES;
  const filteredBranches = useMemo(
    () => filterAndOrderBranches(allBranches, query),
    [allBranches, query],
  );
  const createEligibility = useMemo(
    () => canOfferCreateBranch(query, allBranches),
    [allBranches, query],
  );

  const selectableKeys = useMemo(() => {
    const keys: string[] = [];
    for (const branch of filteredBranches) {
      if (!branch.checked_out_worktree_path) {
        keys.push(branchItemKey(branch.name));
      }
    }
    if (createEligibility.canCreate) {
      keys.push(CREATE_ITEM_KEY);
    }
    return keys;
  }, [filteredBranches, createEligibility.canCreate]);

  const resolvedHighlightedKey = useMemo(() => {
    if (highlightedKey && selectableKeys.includes(highlightedKey)) {
      return highlightedKey;
    }
    if (query.trim().length > 0 && selectableKeys.length > 0) {
      return selectableKeys[0];
    }
    return null;
  }, [highlightedKey, selectableKeys, query]);

  const scrollRowIntoView = useCallback((key: string) => {
    itemRefs.current.get(key)?.scrollIntoView({ block: "nearest" });
  }, []);

  const handleSelectBranch = useCallback(
    async (branch: GitBranchInfo) => {
      if (switchingBranch !== null || branch.checked_out_worktree_path) return;
      if (branch.is_current && !loading && (!branchLabel || branch.name === branchLabel)) {
        setOpen(false);
        return;
      }
      const reqSeq = ++checkoutSeqRef.current;
      const reqScope = scopeKey;
      setSwitchingBranch(branch.name);
      setErrorMsg(null);
      setListError(false);
      try {
        const res = await orbitIpc.gitCheckoutBranch({
          hostId,
          cwd,
          branch: branch.name,
          create: false,
        });
        if (checkoutSeqRef.current !== reqSeq || activeScopeRef.current !== reqScope) return;
        setScopedData(null);
        setOpen(false);
        orbitActions.showToast(t("composer.branchSwitchedToast", { branch: res.branch }));
      } catch (err) {
        if (checkoutSeqRef.current !== reqSeq || activeScopeRef.current !== reqScope) return;
        setListError(false);
        setErrorMsg(err instanceof Error ? err.message : String(err));
      } finally {
        if (checkoutSeqRef.current === reqSeq && activeScopeRef.current === reqScope) {
          setSwitchingBranch(null);
        }
      }
    },
    [branchLabel, cwd, hostId, loading, scopeKey, setOpen, switchingBranch, t],
  );

  const handleCreateBranch = useCallback(
    async (rawName: string) => {
      if (switchingBranch !== null) return;
      const reqSeq = ++checkoutSeqRef.current;
      const reqScope = scopeKey;
      setSwitchingBranch(rawName);
      setErrorMsg(null);
      setListError(false);
      try {
        const res = await orbitIpc.gitCheckoutBranch({
          hostId,
          cwd,
          branch: rawName,
          create: true,
        });
        if (checkoutSeqRef.current !== reqSeq || activeScopeRef.current !== reqScope) return;
        setScopedData(null);
        setOpen(false);
        orbitActions.showToast(t("composer.branchCreatedToast", { branch: res.branch }));
      } catch (err) {
        if (checkoutSeqRef.current !== reqSeq || activeScopeRef.current !== reqScope) return;
        setListError(false);
        setErrorMsg(err instanceof Error ? err.message : String(err));
      } finally {
        if (checkoutSeqRef.current === reqSeq && activeScopeRef.current === reqScope) {
          setSwitchingBranch(null);
        }
      }
    },
    [cwd, hostId, scopeKey, setOpen, switchingBranch, t],
  );

  const executeKey = useCallback(
    (key: string) => {
      if (key === CREATE_ITEM_KEY && createEligibility.canCreate) {
        void handleCreateBranch(createEligibility.normalizedName);
        return;
      }
      if (key.startsWith("branch:")) {
        const targetName = key.slice("branch:".length);
        const found = filteredBranches.find((b) => b.name === targetName);
        if (found) {
          void handleSelectBranch(found);
        }
      }
    },
    [
      createEligibility.canCreate,
      createEligibility.normalizedName,
      filteredBranches,
      handleCreateBranch,
      handleSelectBranch,
    ],
  );

  const hasQuery = query.trim().length > 0;

  return (
    <Popover open={open} onOpenChange={setOpen}>
      <PopoverTrigger asChild>
        <button
          type="button"
          data-slot="composer-footer-branch"
          aria-expanded={open}
          aria-label={t("composer.branchPillAria", { branch: branchLabel })}
          className={cn(
            "inline-flex h-[24px] max-w-full min-w-0 cursor-pointer items-center gap-1 rounded-[6px] px-1.5 font-mono text-[11px] leading-none transition-colors",
            open
              ? "bg-surface-recessed text-ink-primary"
              : "text-ink-muted hover:text-ink-primary hover:bg-surface-recessed/80",
          )}
        >
          <GitBranch className="size-[11.5px] shrink-0 stroke-[1.75]" />
          <span className="min-w-0 truncate">{branchLabel}</span>
        </button>
      </PopoverTrigger>

      <PopoverContent
        side="top"
        align="start"
        sideOffset={8}
        collisionPadding={12}
        initialFocus={searchInputRef}
        finalFocus={false}
        aria-label={t("composer.branchSectionLocal")}
        className="w-[268px] overflow-hidden rounded-[12px] p-0"
      >
        {/* Top inset search & create input */}
        <div className="border-border-subtle border-b p-1.5">
          <div className="border-border-default bg-surface-base focus-within:border-border-strong flex h-[28px] items-center gap-1.5 rounded-[8px] border px-2 transition-colors">
            <Search className="text-ink-muted size-3.5 shrink-0 stroke-[1.75]" />
            <input
              ref={searchInputRef}
              value={query}
              onChange={(e) => {
                setQuery(e.target.value);
                setHighlightedKey(null);
              }}
              {...ime.compositionProps}
              onKeyDown={(e) => {
                if (ime.shouldIgnoreKeyDown(e)) return;
                if (e.key === "Escape") {
                  e.stopPropagation();
                  setOpen(false);
                  return;
                }
                if (e.key === "ArrowDown" && selectableKeys.length > 0) {
                  e.preventDefault();
                  const curIdx = resolvedHighlightedKey
                    ? selectableKeys.indexOf(resolvedHighlightedKey)
                    : -1;
                  const nextKey = selectableKeys[(curIdx + 1) % selectableKeys.length];
                  setHighlightedKey(nextKey);
                  scrollRowIntoView(nextKey);
                  return;
                }
                if (e.key === "ArrowUp" && selectableKeys.length > 0) {
                  e.preventDefault();
                  const curIdx = resolvedHighlightedKey
                    ? selectableKeys.indexOf(resolvedHighlightedKey)
                    : 0;
                  const nextKey =
                    selectableKeys[(curIdx - 1 + selectableKeys.length) % selectableKeys.length];
                  setHighlightedKey(nextKey);
                  scrollRowIntoView(nextKey);
                  return;
                }
                if (e.key === "Enter" && resolvedHighlightedKey && switchingBranch === null) {
                  e.preventDefault();
                  executeKey(resolvedHighlightedKey);
                }
              }}
              placeholder={t("composer.branchSearchPlaceholder")}
              className="text-ink-primary placeholder:text-ink-faint min-w-0 flex-1 bg-transparent text-[12.5px] outline-none"
            />
            {query.length > 0 && (
              <button
                type="button"
                aria-label={t("sidePanel.clearSearch")}
                onClick={() => {
                  setQuery("");
                  setHighlightedKey(null);
                  searchInputRef.current?.focus();
                }}
                className="text-ink-faint hover:text-ink-primary inline-flex size-4 shrink-0 cursor-pointer items-center justify-center rounded transition-colors"
              >
                <X className="size-3 stroke-[1.8]" />
              </button>
            )}
          </div>
        </div>

        {/* Inline error alert (dirty conflict or list failure only) */}
        {errorMsg && (
          <div className="border-border-subtle bg-signal-danger-bg/55 text-signal-danger flex items-start justify-between gap-2 border-b px-2.5 py-2 text-[11px] leading-[1.45]">
            <div className="flex min-w-0 items-start gap-1.5">
              <span className="flex h-[1lh] shrink-0 items-center">
                <AlertTriangle className="size-3.5 stroke-[1.75]" />
              </span>
              <span className="min-w-0 break-words">{errorMsg}</span>
            </div>
            {listError && (
              <button
                type="button"
                onClick={() => void loadBranches(hostId, cwd)}
                className="border-signal-danger/30 hover:bg-signal-danger-bg shrink-0 cursor-pointer rounded-[5px] border px-1.5 py-0.5 text-[10.5px] font-medium transition-colors"
              >
                {t("composer.branchRetry")}
              </button>
            )}
          </div>
        )}

        {/* Minimalist scrollable local branch list */}
        <div className="max-h-[220px] orbit-native-scroll overflow-y-auto p-1">
          <div className="text-ink-faint flex items-center justify-between gap-2 px-2 py-1 text-[10.5px] font-medium">
            <span>{t("composer.branchSectionLocal")}</span>
            {branchData?.detached_head && (
              <span className="font-mono text-[10px]">{t("composer.branchDetachedHead")}</span>
            )}
          </div>

          {!branchData && loading ? (
            <div className="text-ink-muted flex items-center gap-2 px-2 py-3.5 text-[12px]">
              <Loader2 className="size-3.5 animate-spin stroke-[1.75]" />
              <span>{t("composer.branchLoading")}</span>
            </div>
          ) : (
            <>
              {filteredBranches.map((branch) => {
                const key = branchItemKey(branch.name);
                const lockedByWorktree = Boolean(branch.checked_out_worktree_path);
                const isSwitchingThis = switchingBranch === branch.name;
                const isHighlighted = !lockedByWorktree && resolvedHighlightedKey === key;

                return (
                  <button
                    key={branch.name}
                    ref={(el) => {
                      if (el) {
                        itemRefs.current.set(key, el);
                      } else {
                        itemRefs.current.delete(key);
                      }
                    }}
                    type="button"
                    disabled={lockedByWorktree || switchingBranch !== null}
                    onMouseEnter={() => {
                      if (!lockedByWorktree) setHighlightedKey(key);
                    }}
                    onClick={() => void handleSelectBranch(branch)}
                    title={
                      branch.checked_out_worktree_path
                        ? t("composer.branchInAnotherWorktreeHint", {
                            path: formatWorktreeShortPath(branch.checked_out_worktree_path),
                          })
                        : branch.name
                    }
                    className={cn(
                      "flex min-h-[28px] w-full items-center justify-between gap-2 rounded-[7px] px-2 text-left text-[12px] transition-colors",
                      lockedByWorktree
                        ? "text-ink-faint cursor-not-allowed opacity-60"
                        : isHighlighted
                          ? "bg-surface-recessed text-ink-primary cursor-pointer"
                          : "hover:bg-surface-recessed/75 cursor-pointer",
                    )}
                  >
                    <span className="flex min-w-0 items-center gap-1.5">
                      <span className="flex size-3.5 shrink-0 items-center justify-center">
                        {isSwitchingThis ? (
                          <Loader2 className="text-ink-primary size-3 animate-spin stroke-[1.8]" />
                        ) : branch.is_current ? (
                          <Check className="text-ink-primary size-3.5 stroke-[2]" />
                        ) : null}
                      </span>
                      <span
                        className={cn(
                          "truncate font-mono text-[12px]",
                          branch.is_current
                            ? "text-ink-primary font-medium"
                            : "text-ink-secondary",
                        )}
                      >
                        {branch.name}
                      </span>
                    </span>

                    {branch.checked_out_worktree_path && (
                      <span className="text-ink-faint shrink-0 text-[10.5px]">
                        {t("composer.branchInAnotherWorktree")}
                      </span>
                    )}
                  </button>
                );
              })}

              {filteredBranches.length === 0 && !createEligibility.canCreate && (
                <div className="text-ink-faint px-2 py-3 text-center text-[11.5px]">
                  {hasQuery && createEligibility.invalidReason
                    ? t("composer.branchInvalidNameHint")
                    : t("composer.branchEmptyFiltered")}
                </div>
              )}

              {createEligibility.canCreate && (
                <div
                  className={cn(
                    filteredBranches.length > 0 && "border-border-subtle mt-1 border-t pt-1",
                  )}
                >
                  <button
                    ref={(el) => {
                      if (el) {
                        itemRefs.current.set(CREATE_ITEM_KEY, el);
                      } else {
                        itemRefs.current.delete(CREATE_ITEM_KEY);
                      }
                    }}
                    type="button"
                    disabled={switchingBranch !== null}
                    onMouseEnter={() => setHighlightedKey(CREATE_ITEM_KEY)}
                    onClick={() => void handleCreateBranch(createEligibility.normalizedName)}
                    className={cn(
                      "flex min-h-[28px] w-full cursor-pointer items-center gap-1.5 rounded-[7px] px-2 text-left text-[12px] transition-colors",
                      resolvedHighlightedKey === CREATE_ITEM_KEY
                        ? "bg-surface-recessed text-ink-primary"
                        : "hover:bg-surface-recessed/75 text-ink-secondary",
                    )}
                  >
                    <span className="flex size-3.5 shrink-0 items-center justify-center">
                      {switchingBranch === createEligibility.normalizedName ? (
                        <Loader2 className="text-ink-primary size-3 animate-spin stroke-[1.8]" />
                      ) : (
                        <Plus className="text-ink-primary size-3.5 stroke-[1.9]" />
                      )}
                    </span>
                    <span className="text-ink-primary truncate font-mono text-[12px]">
                      {t("composer.branchCreateAndSwitch", {
                        branch: createEligibility.normalizedName,
                      })}
                    </span>
                  </button>
                </div>
              )}
            </>
          )}
        </div>
      </PopoverContent>
    </Popover>
  );
});
