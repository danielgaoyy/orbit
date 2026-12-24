import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { Check, ChevronDown } from "lucide-react";
import {
  DEFAULT_CUSTOM_THINKING_OPTIONS,
  PROVIDERS,
} from "@/components/composer/composer-constants";
import {
  FlyoutTrailingIndicator,
  HOVER_INTENT_MS,
  computeFlyoutPosition,
  handleFlyoutKeyboard,
} from "@/components/ui/cascading-flyout";
import {
  Popover,
  PopoverContent,
  PopoverTrigger,
  SimpleTooltip,
} from "@/components/ui/overlays";
import { ProviderIcon } from "@/components/ui/provider-icons";
import { ScrollArea } from "@/components/ui/scroll-area";
import { useI18n } from "@/lib/i18n";
import {
  formatCatalogModelLabel,
  formatEffortLabel,
  formatProviderDisplayName,
  getCatalogForProvider,
  isAntigravityOrchestratorModel,
  needsWideModelMenu,
  prettifyModelSlug,
  resolveActiveModelSpec,
  resolveSupportedEffortForModel,
  type BrowsedModelLeaf,
} from "@/lib/model-catalog";
import type {
  ModelRouteOverride,
  ProviderKind,
  ProviderModelCatalog,
  ReasoningEffort,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";

export interface ModelEffortPillPickerProps {
  value: ModelRouteOverride | null;
  resolvedFallback?: ModelRouteOverride | null;
  showResolvedInAuto?: boolean;
  availableProviders: readonly ProviderKind[];
  providerCatalogs: readonly ProviderModelCatalog[];
  excludeOrchestratorMetaModels?: boolean;
  allowAuto?: boolean;
  autoLabel?: string;
  size?: "default" | "sm";
  disabled?: boolean;
  ariaLabel?: string;
  settingId?: string;
  onChange: (next: ModelRouteOverride | null) => void;
}

/**
 * Compact capsule pill selector for choosing a `(provider, model, effort)` pair
 * (or resetting to Automatic) using the same detached provider rail + cascading
 * thinking-level flyout interaction model as `ComposerModelPicker`.
 */
export const ModelEffortPillPicker = memo(function ModelEffortPillPicker({
  value,
  resolvedFallback = null,
  showResolvedInAuto = true,
  availableProviders,
  providerCatalogs,
  excludeOrchestratorMetaModels = true,
  allowAuto = true,
  autoLabel,
  size = "default",
  disabled = false,
  ariaLabel,
  settingId,
  onChange,
}: ModelEffortPillPickerProps) {
  const { t } = useI18n();
  const resolvedAutoLabel = autoLabel ?? t("settings.routingAuto");

  const selectableProviders = useMemo(() => {
    const base = PROVIDERS.filter((p) => p.id !== "acp");
    const installed =
      availableProviders.length > 0
        ? base.filter((p) => availableProviders.includes(p.id))
        : base;
    const list = installed.length > 0 ? [...installed] : base;
    if (value && value.provider !== "acp" && !list.some((p) => p.id === value.provider)) {
      const extra = base.find((p) => p.id === value.provider);
      if (extra) list.push(extra);
    }
    return list;
  }, [availableProviders, value]);

  const initialProvider: ProviderKind = useMemo(() => {
    const preferred = value?.provider ?? resolvedFallback?.provider;
    if (preferred && selectableProviders.some((p) => p.id === preferred)) {
      return preferred;
    }
    return selectableProviders[0]?.id ?? "claude_code";
  }, [value, resolvedFallback, selectableProviders]);

  const [open, setOpen] = useState(false);
  const [browsedProvider, setBrowsedProvider] = useState<ProviderKind>(initialProvider);
  const [hoveredModelKey, setHoveredModelKey] = useState<string | null>(null);
  const [submenuPos, setSubmenuPos] = useState<{ top: number; flipLeft: boolean }>({
    top: 0,
    flipLeft: false,
  });

  const popoverRef = useRef<HTMLDivElement>(null);
  const listRef = useRef<HTMLDivElement>(null);
  const autoButtonRef = useRef<HTMLButtonElement | null>(null);
  const rowRefs = useRef<Map<string, HTMLButtonElement | null>>(new Map());
  const hoveredRowElRef = useRef<HTMLElement | null>(null);
  const thinkingSubmenuRef = useRef<HTMLDivElement>(null);
  const hoverIntentTimerRef = useRef<number | null>(null);

  const clearHoverIntent = useCallback(() => {
    if (hoverIntentTimerRef.current !== null) {
      window.clearTimeout(hoverIntentTimerRef.current);
      hoverIntentTimerRef.current = null;
    }
  }, []);

  useEffect(() => clearHoverIntent, [clearHoverIntent]);

  const scheduleFlyoutRow = useCallback(
    (key: string | null, el: HTMLElement | null, immediate = false) => {
      clearHoverIntent();
      if (immediate) {
        hoveredRowElRef.current = el;
        setHoveredModelKey(key);
        return;
      }
      hoverIntentTimerRef.current = window.setTimeout(() => {
        hoveredRowElRef.current = el;
        setHoveredModelKey(key);
        hoverIntentTimerRef.current = null;
      }, HOVER_INTENT_MS);
    },
    [clearHoverIntent],
  );

  const effectiveBrowsedProvider = useMemo(() => {
    if (selectableProviders.some((p) => p.id === browsedProvider)) {
      return browsedProvider;
    }
    return initialProvider;
  }, [selectableProviders, browsedProvider, initialProvider]);

  const browsedCatalog = useMemo(
    () => getCatalogForProvider(providerCatalogs, effectiveBrowsedProvider),
    [providerCatalogs, effectiveBrowsedProvider],
  );

  const browsedRows: BrowsedModelLeaf[] = useMemo(() => {
    if (!open) return [];
    const filtered = browsedCatalog.models.filter(
      (m) =>
        !(
          excludeOrchestratorMetaModels &&
          effectiveBrowsedProvider === "antigravity" &&
          isAntigravityOrchestratorModel(m.id, m.label)
        ),
    );
    const baseModels =
      filtered.length > 0
        ? filtered
        : [
            {
              id: "default",
              label: t("common.default"),
              description: t("composer.providerDefaultModel"),
              is_default: true,
              default_effort: null,
              thinking_options: [],
              supports_fast_mode: false,
            },
          ];

    const activeOnBrowsed =
      value && value.provider === effectiveBrowsedProvider ? value.model : null;
    const activeSpecOnBrowsed = activeOnBrowsed
      ? resolveActiveModelSpec(browsedCatalog, activeOnBrowsed)
      : null;
    const isCustomActive =
      activeOnBrowsed !== null &&
      activeSpecOnBrowsed === null &&
      !baseModels.some((m) => m.id.toLowerCase() === activeOnBrowsed.toLowerCase());

    return [
      ...(isCustomActive && activeOnBrowsed
        ? [
            {
              key: `custom:${activeOnBrowsed}`,
              id: activeOnBrowsed,
              label: prettifyModelSlug(activeOnBrowsed, effectiveBrowsedProvider),
              desc: activeOnBrowsed,
              defaultEffort: "medium" as ReasoningEffort,
              thinkingOptions: DEFAULT_CUSTOM_THINKING_OPTIONS,
              supportsFastMode: false,
            },
          ]
        : []),
      ...baseModels.map((m) => ({
        key: m.id,
        id: m.id,
        label:
          effectiveBrowsedProvider === "claude_code"
            ? m.label.replace(/^Claude\s+/i, "")
            : m.label,
        desc: m.description,
        defaultEffort: m.default_effort,
        thinkingOptions: m.thinking_options,
        supportsFastMode: false,
      })),
    ];
  }, [open, browsedCatalog, excludeOrchestratorMetaModels, effectiveBrowsedProvider, value, t]);

  const hoveredRow = useMemo(
    () => (hoveredModelKey ? (browsedRows.find((r) => r.key === hoveredModelKey) ?? null) : null),
    [hoveredModelKey, browsedRows],
  );

  // Focus active model row (or Auto on initial open) when opening or switching provider tab.
  useEffect(() => {
    if (!open) return;
    const raf = window.requestAnimationFrame(() => {
      if (
        value === null &&
        allowAuto &&
        effectiveBrowsedProvider === initialProvider &&
        autoButtonRef.current
      ) {
        autoButtonRef.current.focus({ preventScroll: true });
        return;
      }
      const matchKey =
        value && value.provider === effectiveBrowsedProvider && value.model
          ? (browsedRows.find((r) => r.id.toLowerCase() === value.model?.toLowerCase())?.key ??
            null)
          : null;
      const targetKey = matchKey ?? browsedRows[0]?.key;
      if (targetKey) {
        rowRefs.current.get(targetKey)?.focus({ preventScroll: true });
      }
    });
    return () => window.cancelAnimationFrame(raf);
  }, [open, effectiveBrowsedProvider]);

  useLayoutEffect(() => {
    if (!open || !hoveredRow || hoveredRow.thinkingOptions.length === 0) {
      return;
    }
    const popEl = popoverRef.current;
    const rowEl = hoveredRowElRef.current ?? rowRefs.current.get(hoveredRow.key) ?? null;
    const subEl = thinkingSubmenuRef.current;
    if (!popEl || !rowEl || !subEl) return;
    const next = computeFlyoutPosition(popEl, rowEl, subEl, popEl.clientTop, false);
    setSubmenuPos((prev) =>
      prev.top === next.top && prev.flipLeft === next.flipLeft ? prev : next,
    );
  }, [open, hoveredRow]);

  const isExplicit = value !== null;
  const displayTarget = value ?? (showResolvedInAuto ? resolvedFallback : null);

  const { displayModelLabel, displayEffortLabel, tooltipLabel } = useMemo(() => {
    if (!displayTarget) {
      return {
        displayModelLabel: null as string | null,
        displayEffortLabel: null as string | null,
        tooltipLabel: resolvedAutoLabel,
      };
    }
    const cat = getCatalogForProvider(providerCatalogs, displayTarget.provider);
    const spec = resolveActiveModelSpec(cat, displayTarget.model);
    const rawModelLabel = formatCatalogModelLabel(cat, displayTarget.model);
    const modelLabel =
      rawModelLabel === "Default"
        ? t("common.default")
        : rawModelLabel;
    const eff = spec
      ? resolveSupportedEffortForModel(
          spec,
          displayTarget.effort ?? null,
          cat.configured_default_effort,
        )
      : (displayTarget.effort ?? cat.configured_default_effort);
    const effortLabel = eff ? formatEffortLabel(eff, t) : null;
    const summary = [modelLabel, effortLabel].filter(Boolean).join(" ");
    const tip = isExplicit
      ? [formatProviderDisplayName(displayTarget.provider), summary].filter(Boolean).join(" · ")
      : t("settings.modelPickerAutoTooltip", { model: summary });
    return {
      displayModelLabel: modelLabel,
      displayEffortLabel: effortLabel,
      tooltipLabel: tip,
    };
  }, [displayTarget, providerCatalogs, isExplicit, resolvedAutoLabel, t]);

  const activeSpecOnBrowsed = useMemo(() => {
    if (!value || value.provider !== effectiveBrowsedProvider) return null;
    return resolveActiveModelSpec(browsedCatalog, value.model);
  }, [value, effectiveBrowsedProvider, browsedCatalog]);

  const effectiveActiveEffortOnBrowsed = useMemo(() => {
    if (!value || value.provider !== effectiveBrowsedProvider) return null;
    return activeSpecOnBrowsed
      ? resolveSupportedEffortForModel(
          activeSpecOnBrowsed,
          value.effort ?? null,
          browsedCatalog.configured_default_effort,
        )
      : value.effort ?? null;
  }, [value, effectiveBrowsedProvider, activeSpecOnBrowsed, browsedCatalog]);

  const showAgentRail = selectableProviders.length > 1;
  const compactAgentRail = selectableProviders.length > 5;

  const commitModel = useCallback(
    (provider: ProviderKind, modelId: string, effort: ReasoningEffort | null) => {
      onChange({
        provider,
        model: modelId === "default" ? null : modelId,
        effort,
      });
      setOpen(false);
    },
    [onChange],
  );

  const focusFirstButton = useCallback((ref: React.RefObject<HTMLDivElement | null>) => {
    window.requestAnimationFrame(() => {
      ref.current?.querySelector<HTMLButtonElement>("button")?.focus();
    });
  }, []);

  const triggerPillClass = cn(
    "border-border-subtle/80 bg-surface-recessed/75 hover:bg-accent focus-visible:ring-ring/40 inline-flex max-w-[260px] shrink-0 items-center gap-1.5 rounded-full border text-[13px] transition-colors outline-none focus-visible:ring-1",
    size === "sm" ? "h-[28px] px-2.5" : "h-[32px] px-3",
    disabled ? "cursor-not-allowed opacity-55" : "cursor-pointer",
  );

  const triggerInner = displayTarget && displayModelLabel ? (
    <>
      <ProviderIcon
        provider={displayTarget.provider}
        className={cn("size-3.5 shrink-0", !isExplicit && "opacity-85")}
      />
      <span
        className={cn(
          "min-w-0 truncate leading-normal",
          isExplicit ? "text-ink-primary font-medium" : "text-ink-primary/85 font-normal",
        )}
      >
        {displayModelLabel}
      </span>
      {displayEffortLabel && (
        <span className="text-ink-muted shrink-0 leading-normal font-normal">
          {displayEffortLabel}
        </span>
      )}
      <ChevronDown className="text-ink-faint size-3.5 shrink-0 stroke-[1.75]" />
    </>
  ) : (
    <>
      <span className="text-ink-secondary truncate leading-normal font-normal">
        {resolvedAutoLabel}
      </span>
      <ChevronDown className="text-ink-faint size-3.5 shrink-0 stroke-[1.75]" />
    </>
  );

  if (disabled) {
    return (
      <SimpleTooltip label={tooltipLabel} side="top">
        <span className="inline-flex max-w-full shrink-0">
          <button
            type="button"
            disabled
            data-slot="model-effort-pill"
            data-setting-id={settingId}
            aria-label={ariaLabel ?? tooltipLabel}
            className={triggerPillClass}
          >
            {triggerInner}
          </button>
        </span>
      </SimpleTooltip>
    );
  }

  return (
    <Popover
      open={open}
      onOpenChange={(nextOpen) => {
        clearHoverIntent();
        setOpen(nextOpen);
        if (nextOpen) {
          setBrowsedProvider(initialProvider);
          setHoveredModelKey(null);
        }
      }}
    >
      <SimpleTooltip label={tooltipLabel} side="top">
        <PopoverTrigger asChild>
          <button
            type="button"
            data-slot="model-effort-pill"
            data-setting-id={settingId}
            aria-label={ariaLabel ?? tooltipLabel}
            className={triggerPillClass}
          >
            {triggerInner}
          </button>
        </PopoverTrigger>
      </SimpleTooltip>

      <PopoverContent
        side="bottom"
        align="end"
        collisionPadding={12}
        initialFocus={false}
        finalFocus={false}
        surface="none"
        className="w-auto overflow-visible"
      >
        <div className="flex items-start gap-1.5">
          {showAgentRail && (
            <div
              onMouseEnter={() => scheduleFlyoutRow(null, null, true)}
              className="orbit-native-scroll text-popover-foreground floating-surface border-border-default pointer-events-auto flex max-h-[min(360px,calc(var(--available-height,480px)-24px))] flex-col items-center gap-0.5 overflow-y-auto overscroll-contain rounded-[11px] border p-1"
            >
              {selectableProviders.map((p) => {
                const isRailSelected = p.id === effectiveBrowsedProvider;
                return (
                  <SimpleTooltip key={p.id} label={p.label} side="left">
                    <button
                      type="button"
                      aria-label={p.label}
                      onClick={() => {
                        setBrowsedProvider(p.id);
                        scheduleFlyoutRow(null, null, true);
                      }}
                      className={cn(
                        "flex shrink-0 cursor-pointer items-center justify-center rounded-[7px] transition-colors duration-150",
                        compactAgentRail ? "size-[26px]" : "size-[28px]",
                        isRailSelected
                          ? "bg-accent"
                          : "hover:bg-accent/70 opacity-85 hover:opacity-100",
                      )}
                    >
                      <ProviderIcon
                        provider={p.id}
                        className={compactAgentRail ? "size-[14px]" : "size-[15px]"}
                      />
                    </button>
                  </SimpleTooltip>
                );
              })}
            </div>
          )}

          <div
            ref={popoverRef}
            className={cn(
              "text-popover-foreground floating-surface border-border-default pointer-events-auto relative rounded-[11px] border p-1",
              needsWideModelMenu(browsedRows.map((r) => r.label))
                ? "w-[304px]"
                : "w-[226px]",
            )}
          >
            {allowAuto && (
              <>
                <button
                  ref={autoButtonRef}
                  type="button"
                  onMouseEnter={() => scheduleFlyoutRow(null, null, true)}
                  onKeyDown={(e) => {
                    if (e.key === "ArrowDown" && browsedRows.length > 0) {
                      e.preventDefault();
                      rowRefs.current.get(browsedRows[0].key)?.focus();
                    } else if (e.key === "ArrowUp" && browsedRows.length > 0) {
                      e.preventDefault();
                      rowRefs.current.get(browsedRows[browsedRows.length - 1].key)?.focus();
                    }
                  }}
                  onClick={() => {
                    onChange(null);
                    setOpen(false);
                  }}
                  className={cn(
                    "focus-visible:ring-ring/40 flex h-[28px] w-full cursor-pointer items-center justify-between gap-2 rounded-[7px] px-2 text-left text-[13px] transition-colors outline-none focus-visible:ring-1",
                    value === null
                      ? "bg-accent text-ink-primary font-medium"
                      : "text-ink-secondary hover:bg-accent/65 hover:text-ink-primary font-normal",
                  )}
                >
                  <span className="truncate">{resolvedAutoLabel}</span>
                  {value === null && <Check className="text-ink-primary size-3.5 shrink-0 stroke-[1.9]" />}
                </button>
                <div className="bg-border-subtle my-1 h-px" />
              </>
            )}

            <div
              onMouseEnter={() => scheduleFlyoutRow(null, null, true)}
              className="text-ink-muted flex h-[24px] items-center gap-1.5 px-2 text-[11px] font-medium tracking-[0.01em]"
            >
              {!showAgentRail && (
                <ProviderIcon provider={effectiveBrowsedProvider} className="size-3.5 shrink-0" />
              )}
              <span className="truncate">{formatProviderDisplayName(effectiveBrowsedProvider)}</span>
            </div>

            <ScrollArea
              className="-mx-1 -mb-1"
              viewportRef={listRef}
              onViewportScroll={() => scheduleFlyoutRow(null, null, true)}
              viewportClassName="max-h-[min(320px,calc(var(--available-height,480px)-64px))] px-1 pb-1"
            >
              <div className="flex flex-col gap-0.5">
                {browsedRows.map((row, rowIdx) => {
                  const isModelActive =
                    value !== null &&
                    value.provider === effectiveBrowsedProvider &&
                    (activeSpecOnBrowsed?.id ?? value.model ?? "default").toLowerCase() ===
                      row.id.toLowerCase();
                  const isSubOpen = hoveredModelKey === row.key;
                  const hasFlyout = row.thinkingOptions.length > 0;
                  const rowEffort =
                    row.thinkingOptions.length > 0
                      ? isModelActive
                        ? effectiveActiveEffortOnBrowsed
                        : (row.defaultEffort ?? row.thinkingOptions[0]?.effort ?? null)
                      : null;
                  const rowEffortLabel = rowEffort ? formatEffortLabel(rowEffort, t) : null;

                  return (
                    <div
                      key={row.key}
                      className={cn(
                        "group/model flex h-[28px] w-full items-center rounded-[7px] transition-colors",
                        isSubOpen
                          ? "bg-accent"
                          : isModelActive
                            ? "bg-accent/65 hover:bg-accent"
                            : "hover:bg-accent/65",
                      )}
                    >
                      <button
                        ref={(el) => {
                          rowRefs.current.set(row.key, el);
                        }}
                        type="button"
                        title={[row.label, row.desc].filter(Boolean).join(" — ")}
                        onMouseEnter={(e) => {
                          if (hasFlyout) {
                            scheduleFlyoutRow(row.key, e.currentTarget, hoveredModelKey === null);
                          } else {
                            scheduleFlyoutRow(null, null, false);
                          }
                        }}
                        onKeyDown={(e) => {
                          if (e.key === "ArrowDown" || e.key === "ArrowUp") {
                            e.preventDefault();
                            if (e.key === "ArrowUp" && rowIdx === 0 && allowAuto && autoButtonRef.current) {
                              autoButtonRef.current.focus();
                              return;
                            }
                            if (
                              e.key === "ArrowDown" &&
                              rowIdx === browsedRows.length - 1 &&
                              allowAuto &&
                              autoButtonRef.current
                            ) {
                              autoButtonRef.current.focus();
                              return;
                            }
                            const delta = e.key === "ArrowDown" ? 1 : -1;
                            const nextRow =
                              browsedRows[(rowIdx + delta + browsedRows.length) % browsedRows.length];
                            if (nextRow) rowRefs.current.get(nextRow.key)?.focus();
                          } else if (e.key === "ArrowRight" && hasFlyout) {
                            e.preventDefault();
                            scheduleFlyoutRow(row.key, e.currentTarget, true);
                            focusFirstButton(thinkingSubmenuRef);
                          }
                        }}
                        onClick={() =>
                          commitModel(effectiveBrowsedProvider, row.id, rowEffort)
                        }
                        className="focus-visible:ring-ring/40 flex h-full min-w-0 flex-1 cursor-pointer items-center justify-between gap-1.5 overflow-hidden rounded-[7px] pr-0.5 pl-2 text-left outline-none focus-visible:ring-1"
                      >
                        <div className="flex min-w-0 flex-1 items-baseline gap-1.5">
                          <span
                            className={cn(
                              "min-w-0 truncate text-[13px] leading-normal",
                              isModelActive
                                ? "text-ink-primary font-medium"
                                : "text-ink-secondary group-hover/model:text-ink-primary font-normal",
                            )}
                          >
                            {row.label}
                          </span>
                          {rowEffortLabel && (
                            <span className="text-ink-muted shrink-0 text-[11px] leading-normal font-normal">
                              {rowEffortLabel}
                            </span>
                          )}
                        </div>
                      </button>

                      <FlyoutTrailingIndicator
                        hasFlyout={hasFlyout}
                        isActive={isModelActive}
                        isOpen={isSubOpen}
                        ariaLabel={t("composer.thinkingOptionsAria", { model: row.label })}
                        hoverGroupClass={{
                          hideCheck: "group-hover/model:opacity-0",
                          showChevron: "group-hover/model:opacity-100",
                          textHover: "group-hover/model:text-ink-primary",
                        }}
                        onMouseEnter={() =>
                          scheduleFlyoutRow(row.key, rowRefs.current.get(row.key) ?? null, true)
                        }
                        onClick={(e) => {
                          e.stopPropagation();
                          if (isSubOpen) {
                            scheduleFlyoutRow(null, null, true);
                          } else {
                            scheduleFlyoutRow(row.key, rowRefs.current.get(row.key) ?? null, true);
                            focusFirstButton(thinkingSubmenuRef);
                          }
                        }}
                      />
                    </div>
                  );
                })}
              </div>
            </ScrollArea>

            {/* Zero-Footprint Level-2 Thinking Flyout */}
            <div className="pointer-events-none absolute inset-0 overflow-visible">
              {hoveredRow && hoveredRow.thinkingOptions.length > 0 && (
                <div
                  ref={thinkingSubmenuRef}
                  style={{ top: `${submenuPos.top}px` }}
                  onMouseEnter={() => {
                    clearHoverIntent();
                  }}
                  onKeyDown={(e) =>
                    handleFlyoutKeyboard(
                      e,
                      thinkingSubmenuRef.current,
                      "[data-l2-item='true']:not(:disabled)",
                      () => {
                        const keyToFocus = hoveredRow.key;
                        scheduleFlyoutRow(null, null, true);
                        rowRefs.current.get(keyToFocus)?.focus();
                      },
                    )
                  }
                  className={cn(
                    "pointer-events-auto absolute z-50",
                    submenuPos.flipLeft
                      ? showAgentRail
                        ? compactAgentRail
                          ? "right-[calc(100%+40px)] pr-1.5"
                          : "right-[calc(100%+44px)] pr-1.5"
                        : "right-full pr-1.5"
                      : "left-full pl-1.5",
                  )}
                >
                  <div
                    data-side={submenuPos.flipLeft ? "left" : "right"}
                    className="text-popover-foreground floating-surface orbit-inline-flyout-side border-border-default flex w-max min-w-[132px] max-w-[184px] flex-col gap-0.5 rounded-[11px] border p-1"
                  >
                    {hoveredRow.thinkingOptions.map((opt) => {
                      const isRowActive =
                        value !== null &&
                        value.provider === effectiveBrowsedProvider &&
                        (activeSpecOnBrowsed?.id ?? value.model ?? "default").toLowerCase() ===
                          hoveredRow.id.toLowerCase();
                      const isSelected = isRowActive && opt.effort === effectiveActiveEffortOnBrowsed;
                      return (
                        <button
                          key={opt.effort}
                          data-l2-item="true"
                          type="button"
                          onClick={(e) => {
                            e.stopPropagation();
                            commitModel(effectiveBrowsedProvider, hoveredRow.id, opt.effort);
                          }}
                          className={cn(
                            "focus-visible:ring-ring/40 flex h-[28px] w-full cursor-pointer items-center justify-between gap-3 rounded-[7px] px-2 text-left outline-none transition-colors focus-visible:ring-1",
                            isSelected ? "bg-accent text-ink-primary" : "hover:bg-accent/65",
                          )}
                        >
                          <span
                            className={cn(
                              "truncate text-[13px] leading-normal",
                              isSelected
                                ? "text-ink-primary font-medium"
                                : "text-ink-secondary font-normal",
                            )}
                          >
                            {formatEffortLabel(opt.effort, t)}
                          </span>
                          {isSelected && (
                            <Check className="text-ink-primary size-3.5 shrink-0 stroke-[1.9]" />
                          )}
                        </button>
                      );
                    })}
                  </div>
                </div>
              )}
            </div>
          </div>
        </div>
      </PopoverContent>
    </Popover>
  );
});
