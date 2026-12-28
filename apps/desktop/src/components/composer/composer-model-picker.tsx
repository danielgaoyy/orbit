import { AccountLoginDialog } from "@/components/accounts/account-login-dialog";
import { HermesAccountsInlinePanel } from "@/components/accounts/hermes-credentials-card";
import {
  formatHermesModelDisplay,
  hermesSource,
  hermesSources,
  isHermesAccountSlot,
  isStandardHermesSpec,
  resolveHermesLoginMethods,
  type HermesLoginMethod,
} from "@/components/accounts/hermes-models";
import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { Check, ChevronDown, ChevronLeft, KeyRound, RotateCw, Sparkles, Zap } from "lucide-react";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import {
  DEFAULT_CUSTOM_THINKING_OPTIONS,
  PROVIDERS,
  modeLabel,
} from "@/components/composer/composer-constants";
import {
  FlyoutTrailingIndicator,
  HOVER_INTENT_MS,
  computeFlyoutPosition,
  handleFlyoutKeyboard,
} from "@/components/ui/cascading-flyout";
import {
  formatCatalogModelLabel,
  formatEffortLabel,
  getCatalogForProvider,
  groupAntigravityOrchestratorModels,
  modelSupportsFastMode,
  needsWideModelMenu,
  prettifyModelSlug,
  resolveActiveModelSpec,
  resolveSupportedEffortForModel,
  stripAgyEffortSuffix,
  unwrapModelSlugTuple,
  type BrowsedModelEntry,
  type BrowsedModelLeaf,
} from "@/lib/model-catalog";
import {
  type AcpAgentAvailability,
  type AgentProfile,
  type ProviderAccountSlot,
  type ProviderKind,
  type ProviderModelCatalog,
  type ProviderMultiAccountCapability,
  type ProviderReadinessInfo,
  type ReasoningEffort,
  isAgentTurnBusy,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { ProviderIcon } from "@/components/ui/provider-icons";
import { ScrollArea } from "@/components/ui/scroll-area";
import {
  Popover,
  PopoverContent,
  PopoverTrigger,
  SimpleTooltip,
} from "@/components/ui/overlays";
import { OPEN_COMPOSER_MODEL_PICKER_EVENT } from "@/lib/slash-dialog-events";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { useI18n } from "@/lib/i18n";
import { cn } from "@/lib/utils";

const EMPTY_PROVIDERS: readonly ProviderKind[] = [];
const EMPTY_CATALOGS: readonly ProviderModelCatalog[] = [];
const EMPTY_PROFILES: readonly AgentProfile[] = [];
const EMPTY_ACP_AGENTS: readonly AcpAgentAvailability[] = [];
const EMPTY_ACCOUNT_SLOTS: readonly ProviderAccountSlot[] = [];
const EMPTY_ACCOUNT_CAPABILITIES: readonly ProviderMultiAccountCapability[] = [];
const EMPTY_READINESS: readonly ProviderReadinessInfo[] = [];

/**
 * Isolated Agent + Model + Thinking Mode Selector (`[ProviderIcon Model Effort ⚡ ▾]`).
 * - Never subscribes to `composerDrafts`, and packs active-agent config into 1 primitive selector
 *   so keystrokes and unrelated background heartbeats trigger zero re-renders.
 * - Auto-focuses active model row on open, supports hover-intent (`90ms`), full keyboard navigation
 *   (`ArrowUp`/`ArrowDown`/`ArrowRight`/`ArrowLeft`/`Esc`), localized effort descriptions,
 *   context window hints, and manual model catalog refresh.
 */
export const ComposerModelPicker = memo(function ComposerModelPicker({
  disabled = false,
  disabledTitle,
}: {
  disabled?: boolean;
  disabledTitle?: string;
} = {}) {
  const { t } = useI18n();
  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  const selectedAgentId = useOrbitSelector((s) => s.selectedAgentId);
  const isDraft = useOrbitSelector((s) => s.isDraftNewSession);
  const draftProvider = useOrbitSelector((s) => s.draftProvider);
  const draftAcpAgentId = useOrbitSelector((s) => s.draftAcpAgentId);
  const draftModels = useOrbitSelector((s) => s.draftModels);
  const draftEffort = useOrbitSelector((s) => s.draftEffort);
  const draftFastMode = useOrbitSelector((s) => s.draftFastMode);
  const draftProfileId = useOrbitSelector((s) => s.draftProfileId);

  const profiles = useOrbitSelector((s) =>
    s.selectedHostId
      ? (s.hostDetails[s.selectedHostId]?.profiles ?? EMPTY_PROFILES)
      : EMPTY_PROFILES,
  );
  const hostAcpAgents = useOrbitSelector((s) =>
    s.selectedHostId
      ? (s.hostDetails[s.selectedHostId]?.acp_agents ?? EMPTY_ACP_AGENTS)
      : EMPTY_ACP_AGENTS,
  );
  const availableProviders = useOrbitSelector((s) =>
    s.selectedHostId
      ? (s.hostDetails[s.selectedHostId]?.host.available_providers ?? EMPTY_PROVIDERS)
      : EMPTY_PROVIDERS,
  );
  const providerCatalogs = useOrbitSelector((s) =>
    s.selectedHostId
      ? (s.hostDetails[s.selectedHostId]?.provider_catalogs ?? EMPTY_CATALOGS)
      : EMPTY_CATALOGS,
  );
  const hostAccountSlots = useOrbitSelector((s) =>
    s.selectedHostId
      ? (s.hostDetails[s.selectedHostId]?.account_slots ?? EMPTY_ACCOUNT_SLOTS)
      : EMPTY_ACCOUNT_SLOTS,
  );
  const hostAccountCapabilities = useOrbitSelector((s) =>
    s.selectedHostId
      ? (s.hostDetails[s.selectedHostId]?.account_capabilities ?? EMPTY_ACCOUNT_CAPABILITIES)
      : EMPTY_ACCOUNT_CAPABILITIES,
  );
  const hostProviderReadiness = useOrbitSelector((s) =>
    s.selectedHostId
      ? (s.hostDetails[s.selectedHostId]?.provider_readiness ?? EMPTY_READINESS)
      : EMPTY_READINESS,
  );

  // Single primitive-serialized selector replaces repeated `.agents.find(...)` scans
  const activeAgentConfigKey = useOrbitSelector((s): string => {
    if (s.isDraftNewSession || !s.selectedHostId || !s.selectedAgentId) return "";
    const ag = s.hostDetails[s.selectedHostId]?.agents.find(
      (a) => a.agent_id === s.selectedAgentId,
    );
    if (!ag) return "";
    const hermesBusy = ag.acp_agent_id === "hermes" && isAgentTurnBusy(ag);
    return `${ag.provider}\0${ag.acp_agent_id ?? ""}\0${ag.model ?? ""}\0${ag.effort ?? ""}\0${ag.fast_mode ? "1" : "0"}\0${hermesBusy ? "1" : "0"}`;
  });

  const {
    activeAgentProvider,
    activeAgentAcpId,
    activeAgentModel,
    activeAgentEffort,
    activeAgentFastMode,
    hermesBusy,
  } = useMemo(() => {
    if (!activeAgentConfigKey) {
      return {
        activeAgentProvider: null as ProviderKind | null,
        activeAgentAcpId: null as string | null,
        activeAgentModel: null as string | null,
        activeAgentEffort: null as ReasoningEffort | null,
        activeAgentFastMode: false,
        hermesBusy: false,
      };
    }
    const [prov, acpId, model, effort, fast, busy] = activeAgentConfigKey.split("\0");
    return {
      activeAgentProvider: (prov || null) as ProviderKind | null,
      activeAgentAcpId: acpId || null,
      activeAgentModel: model || null,
      activeAgentEffort: (effort || null) as ReasoningEffort | null,
      activeAgentFastMode: fast === "1",
      hermesBusy: busy === "1",
    };
  }, [activeAgentConfigKey]);

  const modelPopoverRef = useRef<HTMLDivElement | null>(null);
  const modelListRef = useRef<HTMLDivElement | null>(null);
  const rowRefs = useRef<Map<string, HTMLButtonElement | null>>(new Map());
  const hoveredRowElRef = useRef<HTMLButtonElement | null>(null);
  const thinkingSubmenuRef = useRef<HTMLDivElement | null>(null);
  const subRowRefs = useRef<Map<string, HTMLButtonElement | null>>(new Map());
  const hoveredSubElRef = useRef<HTMLButtonElement | null>(null);
  const level3SubmenuRef = useRef<HTMLDivElement | null>(null);
  const hoverIntentTimerRef = useRef<number | null>(null);
  const subHoverIntentTimerRef = useRef<number | null>(null);

  const [modelPopoverOpen, setModelPopoverOpen] = useState(false);

  useEffect(() => {
    if (disabled) return;
    const onOpenPicker = () => setModelPopoverOpen(true);
    window.addEventListener(OPEN_COMPOSER_MODEL_PICKER_EVENT, onOpenPicker);
    return () => window.removeEventListener(OPEN_COMPOSER_MODEL_PICKER_EVENT, onOpenPicker);
  }, [disabled]);
  const [refreshingModels, setRefreshingModels] = useState(false);
  const [hermesFilter, setHermesFilter] = useState("");
  const [acpModelQuery, setAcpModelQuery] = useState("");
  const [hermesAccountsOpen, setHermesAccountsOpen] = useState(false);
  const [fetchedHermesSlots, setFetchedHermesSlots] = useState<ProviderAccountSlot[] | null>(null);
  const [fetchedAccountCaps, setFetchedAccountCaps] = useState<
    ProviderMultiAccountCapability[] | null
  >(null);
  const [hermesSlotBusy, setHermesSlotBusy] = useState(false);
  const [hermesLogin, setHermesLogin] = useState<HermesLoginMethod | null>(null);
  const [nativeLoginProvider, setNativeLoginProvider] = useState<ProviderKind | null>(null);
  const [browsedProvider, setBrowsedProvider] = useState<ProviderKind>("codex");
  const [hoveredModelKey, setHoveredModelKey] = useState<string | null>(null);
  const [hoveredSubKey, setHoveredSubKey] = useState<string | null>(null);
  const [submenuPos, setSubmenuPos] = useState<{ top: number; flipLeft: boolean }>({
    top: -1,
    flipLeft: false,
  });
  const [level3Pos, setLevel3Pos] = useState<{ top: number; flipLeft: boolean }>({
    top: 0,
    flipLeft: false,
  });

  const clearHoverIntent = useCallback(() => {
    if (hoverIntentTimerRef.current !== null) {
      window.clearTimeout(hoverIntentTimerRef.current);
      hoverIntentTimerRef.current = null;
    }
    if (subHoverIntentTimerRef.current !== null) {
      window.clearTimeout(subHoverIntentTimerRef.current);
      subHoverIntentTimerRef.current = null;
    }
  }, []);

  useEffect(() => clearHoverIntent, [clearHoverIntent]);

  const scheduleFlyoutRow = useCallback(
    (rowKey: string | null, rowEl: HTMLButtonElement | null, immediate = false) => {
      clearHoverIntent();
      if (immediate) {
        hoveredRowElRef.current = rowEl;
        setHoveredModelKey(rowKey);
        setHoveredSubKey(null);
        hoveredSubElRef.current = null;
        return;
      }
      hoverIntentTimerRef.current = window.setTimeout(() => {
        hoverIntentTimerRef.current = null;
        hoveredRowElRef.current = rowEl;
        setHoveredModelKey(rowKey);
        setHoveredSubKey(null);
        hoveredSubElRef.current = null;
      }, HOVER_INTENT_MS);
    },
    [clearHoverIntent],
  );

  const scheduleLevel3Row = useCallback(
    (subKey: string | null, subEl: HTMLButtonElement | null, immediate = false) => {
      if (subHoverIntentTimerRef.current !== null) {
        window.clearTimeout(subHoverIntentTimerRef.current);
        subHoverIntentTimerRef.current = null;
      }
      if (immediate) {
        hoveredSubElRef.current = subEl;
        setHoveredSubKey(subKey);
        return;
      }
      subHoverIntentTimerRef.current = window.setTimeout(() => {
        subHoverIntentTimerRef.current = null;
        hoveredSubElRef.current = subEl;
        setHoveredSubKey(subKey);
      }, HOVER_INTENT_MS);
    },
    [],
  );

  const detectedProviders = useMemo(
    () => PROVIDERS.filter((p) => availableProviders.includes(p.id)),
    [availableProviders],
  );
  const installedAcpAgents = useMemo(
    () => hostAcpAgents.filter((a) => a.installed && a.spec.enabled),
    [hostAcpAgents],
  );
  const hasInstalledAcp = installedAcpAgents.length > 0;

  const resolvedDraftProvider: ProviderKind =
    draftProvider === "acp" && hasInstalledAcp
      ? "acp"
      : detectedProviders.length > 0 && !detectedProviders.some((p) => p.id === draftProvider)
        ? detectedProviders[0].id
        : detectedProviders.length === 0 && hasInstalledAcp
          ? "acp"
          : draftProvider;

  const canSwitchAgentEngine = isDraft || activeAgentProvider === null;
  const activeProvider: ProviderKind =
    !canSwitchAgentEngine && activeAgentProvider ? activeAgentProvider : resolvedDraftProvider;
  const effectiveAcpAgentId: string | null =
    activeProvider === "acp"
      ? !canSwitchAgentEngine
        ? activeAgentAcpId
        : (draftAcpAgentId && installedAcpAgents.some((a) => a.spec.id === draftAcpAgentId)
            ? draftAcpAgentId
            : (installedAcpAgents[0]?.spec.id ?? draftAcpAgentId))
      : null;
  const activeAcpAvailability = useMemo(
    () =>
      effectiveAcpAgentId
        ? (hostAcpAgents.find((a) => a.spec.id === effectiveAcpAgentId) ?? null)
        : null,
    [hostAcpAgents, effectiveAcpAgentId],
  );
  const activeAcpSpec = activeAcpAvailability?.spec ?? null;
  const activeAcpModels = useMemo(
    () => activeAcpAvailability?.available_models ?? [],
    [activeAcpAvailability],
  );

  const browsedAcpAgentId: string | null = !canSwitchAgentEngine
    ? activeAgentAcpId
    : draftAcpAgentId && installedAcpAgents.some((a) => a.spec.id === draftAcpAgentId)
      ? draftAcpAgentId
      : (installedAcpAgents[0]?.spec.id ?? draftAcpAgentId ?? null);
  const browsedAcpAvailability = useMemo(
    () =>
      browsedAcpAgentId
        ? (hostAcpAgents.find((a) => a.spec.id === browsedAcpAgentId) ?? null)
        : null,
    [hostAcpAgents, browsedAcpAgentId],
  );
  const browsedAcpSpec = browsedAcpAvailability?.spec ?? null;
  const browsedAcpModels = useMemo(
    () => browsedAcpAvailability?.available_models ?? [],
    [browsedAcpAvailability],
  );
  const isBrowsedHermes = browsedAcpAgentId === "hermes";
  const allowHermesLogin = isBrowsedHermes && isStandardHermesSpec(browsedAcpSpec);
  // Subscribe reactively to hostDetails.account_slots & account_capabilities so background
  // AccountSlotsUpdated broadcasts immediately hydrate credentials and dynamic login methods.
  const storeHermesSlots = useMemo(
    () => hostAccountSlots.filter((s) => isHermesAccountSlot(s)),
    [hostAccountSlots],
  );
  const hermesSlots = useMemo(
    () => (storeHermesSlots.length > 0 ? storeHermesSlots : (fetchedHermesSlots ?? [])),
    [storeHermesSlots, fetchedHermesSlots],
  );
  const hermesLoginMethods = useMemo(() => {
    const storeHasAcp = hostAccountCapabilities.some(
      (c) => c.provider === "acp" && (c.login_methods?.length ?? 0) > 0,
    );
    const caps = storeHasAcp
      ? hostAccountCapabilities
      : (fetchedAccountCaps ?? hostAccountCapabilities);
    return resolveHermesLoginMethods(caps);
  }, [hostAccountCapabilities, fetchedAccountCaps]);
  const hermesSourceList = useMemo(
    () => (isBrowsedHermes ? hermesSources(browsedAcpModels, hermesLoginMethods) : []),
    [isBrowsedHermes, browsedAcpModels, hermesLoginMethods],
  );
  const sourceFilter = isBrowsedHermes ? hermesFilter : "";
  useEffect(() => {
    setHermesFilter("");
    setHermesAccountsOpen(false);
    setFetchedHermesSlots(null);
    setFetchedAccountCaps(null);
  }, [selectedHostId, selectedAgentId, browsedAcpAgentId]);

  const refreshHermesSlots = useCallback(async () => {
    if (!selectedHostId) {
      setFetchedHermesSlots(null);
      setFetchedAccountCaps(null);
      return;
    }
    try {
      const snap = await orbitIpc.listAccountSlots(selectedHostId);
      if (snap) {
        setFetchedHermesSlots(snap.slots.filter((s) => isHermesAccountSlot(s)));
        setFetchedAccountCaps(snap.capabilities);
      }
    } catch {
      // Non-fatal: Hermes models remain usable even if slot probe fails
    }
  }, [selectedHostId]);

  const filteredAcpModels = useMemo(() => {
    const q = acpModelQuery.trim().toLowerCase();
    const candidates = sourceFilter
      ? browsedAcpModels.filter((m) => hermesSource(m.id) === sourceFilter)
      : browsedAcpModels;
    if (!q) return candidates;
    return candidates.filter((m) => {
      const display = formatHermesModelDisplay(m, hermesLoginMethods);
      return (
        m.id.toLowerCase().includes(q) ||
        m.label.toLowerCase().includes(q) ||
        display.name.toLowerCase().includes(q) ||
        display.sourceLabel.toLowerCase().includes(q) ||
        (m.description ?? "").toLowerCase().includes(q)
      );
    });
  }, [browsedAcpModels, acpModelQuery, sourceFilter, hermesLoginMethods]);

  const catalogsArray = providerCatalogs as ProviderModelCatalog[];
  const activeCatalog = useMemo(
    () => getCatalogForProvider(catalogsArray, activeProvider),
    [catalogsArray, activeProvider],
  );
  const rawActiveModel: string | null = !canSwitchAgentEngine
    ? activeAgentModel
    : (draftModels[activeProvider] ?? null);
  const activeModelSpec = useMemo(
    () => resolveActiveModelSpec(activeCatalog, rawActiveModel),
    [activeCatalog, rawActiveModel],
  );

  const inferredAgyEffort =
    activeProvider === "antigravity" && rawActiveModel
      ? stripAgyEffortSuffix(rawActiveModel).inferredEffort
      : null;
  const rawDesiredEffort: ReasoningEffort | null = !canSwitchAgentEngine
    ? (activeAgentEffort ?? inferredAgyEffort)
    : draftEffort;
  const effectiveActiveEffort: ReasoningEffort | null =
    activeProvider === "acp"
      ? null
      : resolveSupportedEffortForModel(
          activeModelSpec,
          rawDesiredEffort,
          activeCatalog.configured_default_effort,
        );

  const handleSelectModelAndEffort = useCallback(
    (
      provider: ProviderKind,
      model: string | null,
      effort: ReasoningEffort | null,
      fastMode?: boolean,
    ) => {
      if (canSwitchAgentEngine) {
        orbitActions.setDraftConfig({
          provider,
          model,
          ...(effort ? { effort } : {}),
          ...(fastMode !== undefined ? { fastMode } : {}),
        });
        return;
      }
      if (selectedAgentId && selectedHostId && activeAgentProvider) {
        orbitActions.setDraftConfig(
          {
            provider: activeAgentProvider,
            model,
            ...(effort ? { effort } : {}),
            ...(fastMode !== undefined ? { fastMode } : {}),
          },
          { syncLiveDraft: false },
        );
        const fastModeChange =
          fastMode !== undefined && fastMode !== activeAgentFastMode ? fastMode : undefined;
        void orbitIpc
          .setAgentConfig(selectedHostId, selectedAgentId, model, effort, fastModeChange)
          .catch((err) => {
            orbitActions.showToast(t("composer.modelConfigFailed", { error: String(err) }));
          });
      }
    },
    [
      canSwitchAgentEngine,
      selectedAgentId,
      selectedHostId,
      activeAgentProvider,
      activeAgentFastMode,
      t,
    ],
  );

  const rawBrowsedProvider: ProviderKind = canSwitchAgentEngine
    ? modelPopoverOpen
      ? browsedProvider
      : activeProvider
    : activeProvider;
  const effectiveBrowsedProvider: ProviderKind =
    canSwitchAgentEngine && rawBrowsedProvider === "acp" && hasInstalledAcp
      ? "acp"
      : canSwitchAgentEngine &&
          detectedProviders.length > 0 &&
          !detectedProviders.some((p) => p.id === rawBrowsedProvider)
        ? detectedProviders[0].id
        : rawBrowsedProvider;

  const browsedCatalog = useMemo(
    () => getCatalogForProvider(catalogsArray, effectiveBrowsedProvider),
    [catalogsArray, effectiveBrowsedProvider],
  );
  const resolvedSelectedModelIdOnActive = activeModelSpec?.id ?? rawActiveModel;
  const isCustomModelActiveOnBrowsed =
    effectiveBrowsedProvider === activeProvider &&
    rawActiveModel !== null &&
    activeModelSpec === null;

  const browsedRows: BrowsedModelEntry[] = useMemo(() => {
    if (!modelPopoverOpen) return [];
    const baseModels =
      browsedCatalog.models.length > 0
        ? browsedCatalog.models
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
    const leaves: BrowsedModelLeaf[] = [
      ...(isCustomModelActiveOnBrowsed && rawActiveModel
        ? [
            {
              key: `custom:${rawActiveModel}`,
              id: rawActiveModel,
              label: prettifyModelSlug(rawActiveModel, effectiveBrowsedProvider),
              desc: unwrapModelSlugTuple(rawActiveModel),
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
        supportsFastMode: modelSupportsFastMode(effectiveBrowsedProvider, m),
      })),
    ];
    return groupAntigravityOrchestratorModels(effectiveBrowsedProvider, leaves);
  }, [
    modelPopoverOpen,
    isCustomModelActiveOnBrowsed,
    rawActiveModel,
    effectiveBrowsedProvider,
    browsedCatalog,
    t,
  ]);

  const hoveredRow = useMemo(
    () =>
      hoveredModelKey ? (browsedRows.find((r) => r.key === hoveredModelKey) ?? null) : null,
    [hoveredModelKey, browsedRows],
  );

  const hoveredSubModel = useMemo(
    () =>
      hoveredRow?.kind === "group" && hoveredSubKey
        ? (hoveredRow.children.find((c) => c.key === hoveredSubKey) ?? null)
        : null,
    [hoveredRow, hoveredSubKey],
  );

  // Auto-focus active model row (or its parent group, or first row) when opening Popover so arrow keys work immediately
  useEffect(() => {
    if (!modelPopoverOpen || effectiveBrowsedProvider === "acp" || browsedRows.length === 0) {
      return;
    }
    const raf = window.requestAnimationFrame(() => {
      const loweredActive = resolvedSelectedModelIdOnActive?.toLowerCase();
      const activeRow =
        effectiveBrowsedProvider === activeProvider && loweredActive
          ? browsedRows.find((r) =>
              r.kind === "group"
                ? r.children.some((c) => c.id.toLowerCase() === loweredActive)
                : r.id.toLowerCase() === loweredActive,
            )
          : null;
      const targetKey = activeRow?.key ?? browsedRows[0]?.key;
      if (targetKey) {
        rowRefs.current.get(targetKey)?.focus({ preventScroll: true });
      }
    });
    return () => window.cancelAnimationFrame(raf);
    // Focus only when opening or switching browsed provider tab
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [modelPopoverOpen, effectiveBrowsedProvider]);

  useLayoutEffect(() => {
    if (
      !modelPopoverOpen ||
      !hoveredRow ||
      (hoveredRow.kind === "model" &&
        hoveredRow.thinkingOptions.length === 0 &&
        !hoveredRow.supportsFastMode)
    ) {
      return;
    }
    const popEl = modelPopoverRef.current;
    const rowEl = hoveredRowElRef.current ?? rowRefs.current.get(hoveredRow.key) ?? null;
    const subEl = thinkingSubmenuRef.current;
    if (!popEl || !rowEl || !subEl) return;
    const next = computeFlyoutPosition(popEl, rowEl, subEl, popEl.clientTop, false);
    setSubmenuPos((prev) => (prev.top === next.top && prev.flipLeft === next.flipLeft ? prev : next));
  }, [modelPopoverOpen, hoveredRow]);

  useLayoutEffect(() => {
    if (
      !modelPopoverOpen ||
      !hoveredSubModel ||
      (hoveredSubModel.thinkingOptions.length === 0 && !hoveredSubModel.supportsFastMode)
    ) {
      return;
    }
    const subContainer = thinkingSubmenuRef.current;
    const subRowEl = hoveredSubElRef.current ?? subRowRefs.current.get(hoveredSubModel.key) ?? null;
    const l3El = level3SubmenuRef.current;
    if (!subContainer || !subRowEl || !l3El) return;
    const next = computeFlyoutPosition(subContainer, subRowEl, l3El, 0, submenuPos.flipLeft);
    setLevel3Pos((prev) => (prev.top === next.top && prev.flipLeft === next.flipLeft ? prev : next));
  }, [modelPopoverOpen, hoveredSubModel, submenuPos.flipLeft]);

  const activeDraftProfile = useMemo(
    () =>
      canSwitchAgentEngine && draftProfileId
        ? (profiles.find((p) => p.profile_id === draftProfileId) ?? null)
        : null,
    [canSwitchAgentEngine, draftProfileId, profiles],
  );

  const acpRailLabel = useMemo(() => {
    if (installedAcpAgents.some((a) => a.spec.id === "hermes")) return "Hermes";
    if (installedAcpAgents.length === 1) return installedAcpAgents[0].spec.name;
    return t("composer.acpAgentFallback");
  }, [installedAcpAgents, t]);

  const browsedAcpHeaderLabel = useMemo(() => {
    if (isBrowsedHermes) return "Hermes";
    return browsedAcpSpec?.name ?? browsedAcpAgentId ?? t("composer.acpAgentFallback");
  }, [isBrowsedHermes, browsedAcpSpec?.name, browsedAcpAgentId, t]);

  const activeHermesCredential = useMemo(() => {
    if (hermesSlots.length === 0) return null;
    if (sourceFilter) {
      const prefix = `hermes:${sourceFilter}:`;
      const matching = hermesSlots.filter((s) => s.slot_id.startsWith(prefix));
      if (matching.length > 0) {
        return matching.find((s) => s.is_default) ?? matching[0];
      }
    }
    return hermesSlots.find((s) => s.is_default) ?? hermesSlots[0];
  }, [hermesSlots, sourceFilter]);

  useEffect(() => {
    if (modelPopoverOpen && effectiveBrowsedProvider === "acp" && isBrowsedHermes) {
      void refreshHermesSlots();
    }
  }, [modelPopoverOpen, effectiveBrowsedProvider, isBrowsedHermes, refreshHermesSlots]);

  const handleHermesSlotMutation = useCallback(
    async (
      op: () => Promise<{
        slots: ProviderAccountSlot[];
        capabilities?: ProviderMultiAccountCapability[];
      } | null>,
    ) => {
      if (hermesSlotBusy) return;
      setHermesSlotBusy(true);
      try {
        const next = await op();
        if (next) {
          setFetchedHermesSlots(next.slots.filter((s) => isHermesAccountSlot(s)));
          if (next.capabilities) setFetchedAccountCaps(next.capabilities);
        } else {
          await refreshHermesSlots();
        }
      } catch (err) {
        orbitActions.showToast(String(err));
      } finally {
        setHermesSlotBusy(false);
      }
    },
    [hermesSlotBusy, refreshHermesSlots],
  );

  const railProviderCount = detectedProviders.length + (hasInstalledAcp ? 1 : 0);
  const showAgentRail = canSwitchAgentEngine && railProviderCount > 1;
  const compactAgentRail = railProviderCount > 5;
  const rawFormattedModelLabel = formatCatalogModelLabel(activeCatalog, rawActiveModel);
  const formattedAcpModelLabel = useMemo(() => {
    if (activeProvider !== "acp" || !rawActiveModel) return null;
    const matched = activeAcpModels.find(
      (m) => m.id.toLowerCase() === rawActiveModel.toLowerCase(),
    );
    return formatHermesModelDisplay({ id: rawActiveModel, label: matched?.label }).name;
  }, [activeProvider, activeAcpModels, rawActiveModel]);
  const activeTriggerLabel = activeDraftProfile
    ? activeDraftProfile.name
    : activeProvider === "acp"
      ? (formattedAcpModelLabel ??
          (effectiveAcpAgentId === "hermes" ? "Hermes" : activeAcpSpec?.name) ??
          effectiveAcpAgentId ??
          t("composer.acpAgentFallback"))
      : rawFormattedModelLabel === "Default"
        ? t("common.default")
        : rawFormattedModelLabel;

  const isFastActive = Boolean(
    modelSupportsFastMode(activeProvider, activeModelSpec) &&
      (!canSwitchAgentEngine ? activeAgentFastMode : draftFastMode),
  );
  const activeEffortLabel =
    !activeDraftProfile && effectiveActiveEffort
      ? formatEffortLabel(effectiveActiveEffort, t)
      : null;

  const triggerTooltipLabel = isFastActive
    ? t("composer.fastModeTooltip", {
        label: `${activeTriggerLabel}${activeEffortLabel ? ` ${activeEffortLabel}` : ""}`,
      })
    : activeEffortLabel
      ? `${activeTriggerLabel} ${activeEffortLabel}`
      : activeTriggerLabel;

  const focusFirstButton = useCallback((ref: React.RefObject<HTMLDivElement | null>) => {
    window.requestAnimationFrame(() => {
      ref.current?.querySelector<HTMLButtonElement>("button")?.focus();
    });
  }, []);
  const isModelLeafActive = (modelId: string) =>
    effectiveBrowsedProvider === activeProvider &&
    resolvedSelectedModelIdOnActive?.toLowerCase() === modelId.toLowerCase();
  const resolveLeafEffort = (leaf: BrowsedModelLeaf | null, isActive: boolean): ReasoningEffort | null =>
    leaf && leaf.thinkingOptions.length > 0
      ? isActive
        ? effectiveActiveEffort
        : (leaf.defaultEffort ?? leaf.thinkingOptions[0]?.effort ?? null)
      : null;

  const renderThinkingOptionButtons = (target: BrowsedModelLeaf, markL2Item = false) =>
    target.thinkingOptions.map((opt) => {
      const isSelected = isModelLeafActive(target.id) && opt.effort === effectiveActiveEffort;
      return (
        <button
          key={opt.effort}
          data-l2-item={markL2Item ? "true" : undefined}
          type="button"
          onClick={(e) => {
            e.stopPropagation();
            handleSelectModelAndEffort(
              effectiveBrowsedProvider,
              target.id,
              opt.effort,
              target.supportsFastMode ? undefined : false,
            );
            setModelPopoverOpen(false);
          }}
          className={cn(
            "focus-visible:ring-ring/40 flex h-[28px] w-full cursor-pointer items-center justify-between gap-3 rounded-[7px] px-2 text-left outline-none transition-colors focus-visible:ring-1",
            isSelected ? "bg-accent text-ink-primary" : "hover:bg-accent/65",
          )}
        >
          <span
            className={cn(
              "truncate text-[13px] leading-normal",
              isSelected ? "text-ink-primary font-medium" : "text-ink-secondary font-normal",
            )}
          >
            {formatEffortLabel(opt.effort, t)}
          </span>
          {isSelected && <Check className="text-ink-primary size-3.5 shrink-0 stroke-[1.9]" />}
        </button>
      );
    });

  const triggerContent = (
    <>
      <ProviderIcon provider={activeProvider} className="size-4 shrink-0" />
      <span className="text-ink-primary min-w-0 truncate font-normal opacity-90">
        {activeTriggerLabel}
      </span>
      {activeEffortLabel && (
        <span className="text-ink-muted shrink-0 text-[13px] font-normal">
          {activeEffortLabel}
        </span>
      )}
      {isFastActive && (
        <Zap className="text-signal-info size-3 shrink-0 stroke-[2.1]" aria-hidden="true" />
      )}
      <ChevronDown className="text-ink-faint size-3.5 shrink-0 stroke-[1.75]" />
    </>
  );

  if (disabled) {
    return (
      <SimpleTooltip label={disabledTitle ?? triggerTooltipLabel} side="top">
        <span className="inline-flex max-w-76 shrink-0">
          <button
            type="button"
            disabled
            data-composer-model-trigger="true"
            className="inline-flex h-8.5 max-w-76 cursor-not-allowed items-center gap-1.5 rounded-full px-2.5 text-[13px] opacity-65"
          >
            {triggerContent}
          </button>
        </span>
      </SimpleTooltip>
    );
  }

  return (
    <>
    <Popover
      open={modelPopoverOpen}
      onOpenChange={(open) => {
        clearHoverIntent();
        setModelPopoverOpen(open);
        if (open) {
          setBrowsedProvider(activeProvider);
          setHermesAccountsOpen(false);
          setHoveredModelKey(null);
          setHoveredSubKey(null);
          if (selectedHostId) {
            void orbitActions.refreshHostCapabilities(selectedHostId, false);
          }
        }
      }}
    >
      <SimpleTooltip label={triggerTooltipLabel} side="top">
        <PopoverTrigger asChild>
          <button
            type="button"
            data-composer-model-trigger="true"
            className="hover:text-ink-primary hover:bg-accent inline-flex h-8.5 max-w-76 cursor-pointer items-center gap-1.5 rounded-full px-2.5 text-[13px] transition-colors"
          >
            {triggerContent}
          </button>
        </PopoverTrigger>
      </SimpleTooltip>

      <PopoverContent
        side="top"
        align="start"
        collisionPadding={12}
        initialFocus={false}
        finalFocus={false}
        surface="none"
        className="w-auto overflow-visible"
      >
        <div className="flex items-start gap-1.5">
          {/* Detached Top-Aligned Left Agent Icon Capsule — wraps installed providers tightly */}
          {showAgentRail && (
            <div
              onMouseEnter={() => scheduleFlyoutRow(null, null, true)}
              className={cn(
                "orbit-native-scroll text-popover-foreground floating-surface border-border-default pointer-events-auto flex max-h-[min(420px,calc(var(--available-height,540px)-8px))] flex-col items-center gap-0.5 overflow-y-auto overscroll-contain rounded-[11px] border p-1",
              )}
            >
              {detectedProviders.map((p) => {
                const isRailSelected = p.id === effectiveBrowsedProvider;
                return (
                  <SimpleTooltip key={p.id} label={p.label} side="left">
                    <button
                      type="button"
                      aria-label={p.label}
                      onClick={() => {
                        setBrowsedProvider(p.id);
                        scheduleFlyoutRow(null, null, true);
                        orbitActions.setDraftConfig({
                          provider: p.id,
                          ...(p.id === "antigravity" ? { fastMode: false } : {}),
                        });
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
              {hasInstalledAcp && (
                <>
                  {detectedProviders.length > 0 && (
                    <div className="bg-border-subtle my-0.5 h-px w-4 shrink-0" />
                  )}
                  <SimpleTooltip label={acpRailLabel} side="left">
                    <button
                      type="button"
                      aria-label={acpRailLabel}
                      onClick={() => {
                        setBrowsedProvider("acp");
                        setHermesAccountsOpen(false);
                        scheduleFlyoutRow(null, null, true);
                        const fallbackId =
                          draftAcpAgentId &&
                          installedAcpAgents.some((a) => a.spec.id === draftAcpAgentId)
                            ? draftAcpAgentId
                            : (installedAcpAgents[0]?.spec.id ?? null);
                        orbitActions.setDraftConfig({
                          provider: "acp",
                          acpAgentId: fallbackId,
                          fastMode: false,
                        });
                      }}
                      className={cn(
                        "flex shrink-0 cursor-pointer items-center justify-center rounded-[7px] transition-colors duration-150",
                        compactAgentRail ? "size-[26px]" : "size-[28px]",
                        effectiveBrowsedProvider === "acp"
                          ? "bg-accent"
                          : "hover:bg-accent/70 opacity-85 hover:opacity-100",
                      )}
                    >
                      <ProviderIcon provider="acp" className="size-[15px]" />
                    </button>
                  </SimpleTooltip>
                </>
              )}
            </div>
          )}

          {/* Compact Model Menu Card — shadcn-scale density, expands to 304px for ACP or long model names */}
          <div
            ref={modelPopoverRef}
            className={cn(
              "text-popover-foreground floating-surface border-border-default pointer-events-auto relative rounded-[11px] border p-1",
              effectiveBrowsedProvider === "acp" ||
                needsWideModelMenu(browsedRows.map((r) => r.label))
                ? "w-[304px]"
                : "w-[226px]",
            )}
          >
            <div
              onMouseEnter={() => scheduleFlyoutRow(null, null, true)}
              className="text-ink-muted flex h-[26px] items-center justify-between gap-1.5 px-2 text-[11px] font-medium tracking-[0.01em]"
            >
              {effectiveBrowsedProvider === "acp" && isBrowsedHermes && hermesAccountsOpen ? (
                <button
                  type="button"
                  onClick={() => setHermesAccountsOpen(false)}
                  className="text-ink-primary hover:bg-accent -ml-1 flex h-[22px] cursor-pointer items-center gap-1 rounded-[6px] px-1.5 text-[11.5px] font-medium transition-colors"
                >
                  <ChevronLeft className="size-3.5" />
                  <span>{t("composer.hermesBackToModels")}</span>
                </button>
              ) : (
                <span className="flex min-w-0 items-center gap-1.5">
                  {!showAgentRail && (
                    <ProviderIcon provider={effectiveBrowsedProvider} className="size-3.5 shrink-0" />
                  )}
                  <span className="text-ink-secondary truncate font-medium">
                    {effectiveBrowsedProvider === "acp"
                      ? browsedAcpHeaderLabel
                      : (PROVIDERS.find((p) => p.id === effectiveBrowsedProvider)?.label ??
                        effectiveBrowsedProvider)}
                  </span>
                </span>
              )}
              <div className="flex shrink-0 items-center gap-1">
                {effectiveBrowsedProvider === "acp" && isBrowsedHermes && selectedHostId && !hermesAccountsOpen && (
                  <button
                    type="button"
                    data-hermes-accounts-toggle="true"
                    aria-label={t("composer.hermesAccountsAction")}
                    onClick={() => setHermesAccountsOpen(true)}
                    className="text-ink-secondary hover:text-ink-primary hover:bg-accent border-border-subtle flex h-[22px] max-w-[148px] cursor-pointer items-center gap-1 rounded-[6px] border px-1.5 text-[11px] font-medium transition-colors"
                  >
                    <KeyRound className="text-ink-muted size-3 shrink-0" />
                    <span className="truncate">
                      {activeHermesCredential ? activeHermesCredential.label : t("composer.hermesAccountsAction")}
                    </span>
                  </button>
                )}
                {effectiveBrowsedProvider !== "acp" &&
                  selectedHostId &&
                  hostProviderReadiness.some(
                    (r) =>
                      r.kind === effectiveBrowsedProvider &&
                      r.installed &&
                      r.auth_status === "unauthenticated",
                  ) &&
                  (effectiveBrowsedProvider === "claude_code" ||
                    effectiveBrowsedProvider === "codex" ||
                    effectiveBrowsedProvider === "antigravity") && (
                    <button
                      type="button"
                      onClick={(e) => {
                        e.stopPropagation();
                        setModelPopoverOpen(false);
                        setNativeLoginProvider(effectiveBrowsedProvider);
                      }}
                      className="text-signal-warning hover:bg-accent border-border-subtle flex h-[20px] cursor-pointer items-center gap-1 rounded-[5px] border px-1.5 text-[10.5px] font-medium transition-colors"
                    >
                      <KeyRound className="size-2.5 shrink-0" />
                      <span>{t("onboarding.signInCli")}</span>
                    </button>
                  )}
                {selectedHostId && (
                  <SimpleTooltip label={t("composer.refreshModels")} side="top">
                    <button
                      type="button"
                      disabled={refreshingModels}
                      aria-label={t("composer.refreshModels")}
                      onClick={async (e) => {
                        e.stopPropagation();
                        if (refreshingModels || !selectedHostId) return;
                        setRefreshingModels(true);
                        try {
                          await orbitActions.refreshHostCapabilities(selectedHostId, true);
                          const catalogs = await orbitIpc.refreshProviderModelsNow(selectedHostId, true);
                          if (effectiveBrowsedProvider === "acp" && isBrowsedHermes) {
                            await Promise.all([
                              orbitIpc.refreshAcpAgents(selectedHostId).catch(() => {}),
                              refreshHermesSlots(),
                            ]);
                          }
                          const totalModels = catalogs.reduce((acc, c) => acc + c.models.length, 0);
                          orbitActions.showToast(
                            t("settings.agentModelsRefreshed", {
                              models: totalModels,
                              providers: catalogs.length,
                            }),
                          );
                        } catch (err) {
                          orbitActions.showToast(String(err));
                        } finally {
                          setRefreshingModels(false);
                        }
                      }}
                      className="text-ink-muted hover:text-ink-primary hover:bg-accent flex size-[20px] shrink-0 cursor-pointer items-center justify-center rounded-[5px] transition-colors disabled:opacity-50"
                    >
                      {refreshingModels ? (
                        <OrbitSpinner size={11} />
                      ) : (
                        <RotateCw className="size-[11px]" />
                      )}
                    </button>
                  </SimpleTooltip>
                )}
              </div>
            </div>

            <ScrollArea
              className="-mx-1 -mb-1"
              viewportRef={modelListRef}
              onViewportScroll={() => scheduleFlyoutRow(null, null, true)}
              viewportClassName="max-h-[min(400px,calc(var(--available-height,540px)-40px))] px-1 pb-1"
            >
              {canSwitchAgentEngine && profiles.length > 0 && effectiveBrowsedProvider !== "acp" && (
                <div className="border-border-subtle mb-1 flex flex-col gap-0.5 border-b pb-1">
                  <div className="text-ink-muted flex items-center gap-1 px-2 py-0.5 text-[11px] font-medium uppercase">
                    <Sparkles className="size-3" />
                    <span>{t("composer.profiles")}</span>
                  </div>
                  {profiles.map((prof) => {
                    const isActiveProf = draftProfileId === prof.profile_id;
                    const profMeta = [
                      prof.model ? prettifyModelSlug(prof.model, prof.provider) : null,
                      modeLabel(prof.mode, t),
                    ]
                      .filter(Boolean)
                      .join(" · ");
                    return (
                      <button
                        key={prof.profile_id}
                        type="button"
                        title={[prof.name, profMeta].filter(Boolean).join(" — ")}
                        onMouseEnter={() => scheduleFlyoutRow(null, null, true)}
                        onClick={() => {
                          orbitActions.setDraftConfig({
                            provider: prof.provider,
                            acpAgentId: prof.acp_agent_id ?? null,
                            model: prof.model,
                            ...(prof.effort ? { effort: prof.effort } : {}),
                            fastMode: Boolean(prof.fast_mode),
                            mode: prof.mode,
                            profileId: prof.profile_id,
                          });
                          setModelPopoverOpen(false);
                        }}
                        className={cn(
                          "flex w-full cursor-pointer items-center justify-between gap-2 overflow-hidden rounded-[7px] px-2 py-1 text-left transition-colors",
                          isActiveProf
                            ? "bg-accent text-ink-primary"
                            : "text-ink-secondary hover:bg-accent/70 hover:text-ink-primary",
                        )}
                      >
                        <span className="flex min-w-0 items-center gap-2">
                          <ProviderIcon provider={prof.provider} className="size-3.5 shrink-0" />
                          <span className="flex min-w-0 flex-col">
                            <span
                              className={cn(
                                "truncate text-[13px] leading-tight",
                                isActiveProf ? "font-medium" : "font-normal",
                              )}
                            >
                              {prof.name}
                            </span>
                            {profMeta && (
                              <span className="text-ink-faint truncate text-[11px] leading-tight">
                                {profMeta}
                              </span>
                            )}
                          </span>
                        </span>
                        {isActiveProf && <Check className="size-3.5 shrink-0 opacity-75" />}
                      </button>
                    );
                  })}
                </div>
              )}

              {effectiveBrowsedProvider === "acp" ? (
                <div className="flex flex-col gap-1">
                  {canSwitchAgentEngine && installedAcpAgents.length > 1 && !hermesAccountsOpen && (
                    <div className="border-border-subtle flex flex-wrap gap-1 border-b px-1 pb-1.5">
                      {installedAcpAgents.map((item) => {
                        const isSelectedAcp = browsedAcpAgentId === item.spec.id;
                        return (
                          <button
                            key={item.spec.id}
                            type="button"
                            onClick={() => {
                              orbitActions.setDraftConfig({
                                provider: "acp",
                                acpAgentId: item.spec.id,
                                model: null,
                                fastMode: false,
                              });
                            }}
                            className={cn(
                              "h-[24px] cursor-pointer rounded-full px-2 text-[11.5px] transition-colors",
                              isSelectedAcp
                                ? "bg-accent text-ink-primary font-medium"
                                : "text-ink-muted hover:bg-accent/65 hover:text-ink-primary",
                            )}
                          >
                            {item.spec.id === "hermes" ? "Hermes" : item.spec.name}
                          </button>
                        );
                      })}
                    </div>
                  )}

                  {isBrowsedHermes && hermesAccountsOpen && selectedHostId ? (
                    <HermesAccountsInlinePanel
                      slots={hermesSlots}
                      loginMethods={hermesLoginMethods}
                      allowLogin={allowHermesLogin}
                      busy={hermesSlotBusy}
                      onSelectLoginMethod={(method) => {
                        setModelPopoverOpen(false);
                        setHermesAccountsOpen(false);
                        setHermesLogin(method);
                      }}
                      onSetActive={(slotId) =>
                        void handleHermesSlotMutation(() =>
                          orbitIpc.setDefaultAccountSlot(selectedHostId, "acp", slotId),
                        )
                      }
                      onRemove={(slotId) =>
                        void handleHermesSlotMutation(() =>
                          orbitIpc.deleteAccountSlot(selectedHostId, "acp", slotId),
                        )
                      }
                      onManageInSettings={() => {
                        setModelPopoverOpen(false);
                        setHermesAccountsOpen(false);
                        orbitActions.openSettings(`host:${selectedHostId}:usage`);
                      }}
                    />
                  ) : (
                    <div className="flex flex-col gap-1">
                      {isBrowsedHermes && (hermesSourceList.length > 1 || Boolean(sourceFilter)) && (
                        <div
                          className="flex flex-wrap items-center gap-1 px-1 pt-0.5"
                          role="group"
                          aria-label={t("settings.hermesSource")}
                        >
                          <button
                            type="button"
                            data-hermes-source-pill=""
                            onClick={() => {
                              setHermesFilter("");
                              setAcpModelQuery("");
                            }}
                            className={cn(
                              "h-[22px] cursor-pointer rounded-full px-2 text-[11px] transition-colors",
                              !sourceFilter
                                ? "bg-accent text-ink-primary font-medium"
                                : "text-ink-muted hover:bg-accent/65 hover:text-ink-primary",
                            )}
                          >
                            {t("composer.hermesAllProviders")}
                          </button>
                          {hermesSourceList.map((src) => {
                            const active = sourceFilter === src.value;
                            return (
                              <button
                                key={src.value}
                                type="button"
                                data-hermes-source-pill={src.value}
                                title={src.label}
                                onClick={() => {
                                  setHermesFilter(src.value);
                                  setAcpModelQuery("");
                                }}
                                className={cn(
                                  "h-[22px] max-w-[116px] cursor-pointer truncate rounded-full px-2 text-[11px] transition-colors",
                                  active
                                    ? "bg-accent text-ink-primary font-medium"
                                    : "text-ink-muted hover:bg-accent/65 hover:text-ink-primary",
                                )}
                              >
                                {src.shortLabel}
                              </button>
                            );
                          })}
                        </div>
                      )}
                      {hermesBusy && (
                        <span className="text-ink-muted px-2 text-[11px]">{t("settings.hermesBusy")}</span>
                      )}
                      {(browsedAcpModels.length > 6 || acpModelQuery.length > 0) && (
                        <div className="px-1">
                          <input
                            type="text"
                            value={acpModelQuery}
                            onChange={(e) => setAcpModelQuery(e.target.value)}
                            placeholder={t("composer.searchModels")}
                            className="bg-surface-recessed border-border-subtle text-ink-primary placeholder:text-ink-faint focus:border-border-strong h-[28px] w-full rounded-[7px] border px-2 text-[12px] outline-none"
                          />
                        </div>
                      )}
                      {browsedAcpModels.length > 0 ? (
                        <ScrollArea
                          className="max-h-[280px]"
                          viewportClassName="max-h-[280px] flex flex-col gap-0.5 pr-1"
                        >
                          {filteredAcpModels.length === 0 ? (
                            <div className="text-ink-muted px-2 py-2.5 text-center text-[12px]">
                              {t("composer.noMatchingModels")}
                            </div>
                          ) : (
                            filteredAcpModels.map((spec) => {
                              const display = isBrowsedHermes
                                ? formatHermesModelDisplay(spec, hermesLoginMethods)
                                : { name: spec.label || spec.id, source: "", sourceLabel: "", shortSource: "" };
                              const isSelectedModel =
                                activeProvider === "acp" &&
                                effectiveAcpAgentId === browsedAcpAgentId &&
                                rawActiveModel?.toLowerCase() === spec.id.toLowerCase();
                              return (
                                <button
                                  key={spec.id}
                                  type="button"
                                  disabled={hermesBusy}
                                  data-hermes-model-id={spec.id}
                                  title={`${display.name} (${spec.id})`}
                                  onClick={() => {
                                    if (canSwitchAgentEngine) {
                                      orbitActions.setDraftConfig({
                                        provider: "acp",
                                        acpAgentId: browsedAcpAgentId,
                                        model: spec.id,
                                        fastMode: false,
                                      });
                                    } else {
                                      handleSelectModelAndEffort("acp", spec.id, null);
                                    }
                                    setAcpModelQuery("");
                                    setModelPopoverOpen(false);
                                  }}
                                  className={cn(
                                    "flex h-[28px] w-full cursor-pointer items-center justify-between gap-2 overflow-hidden rounded-[7px] px-2 text-left transition-colors disabled:cursor-not-allowed disabled:opacity-50",
                                    isSelectedModel
                                      ? "bg-accent text-ink-primary"
                                      : "hover:bg-accent/65",
                                  )}
                                >
                                  <span
                                    className={cn(
                                      "min-w-0 flex-1 truncate text-[13px]",
                                      isSelectedModel
                                        ? "text-ink-primary font-medium"
                                        : "text-ink-secondary font-normal",
                                    )}
                                  >
                                    {display.name}
                                  </span>
                                  {isBrowsedHermes && !sourceFilter && display.shortSource && (
                                    <span className="text-ink-faint shrink-0 text-[11px]">
                                      {display.shortSource}
                                    </span>
                                  )}
                                  {isSelectedModel && (
                                    <Check className="text-ink-primary size-3.5 shrink-0 stroke-[1.9]" />
                                  )}
                                </button>
                              );
                            })
                          )}
                          {(() => {
                            const trimmed = acpModelQuery.trim();
                            if (
                              !trimmed ||
                              browsedAcpModels.some((m) => m.id.toLowerCase() === trimmed.toLowerCase())
                            ) {
                              return null;
                            }
                            return (
                              <button
                                type="button"
                                disabled={hermesBusy}
                                onClick={() => {
                                  if (canSwitchAgentEngine) {
                                    orbitActions.setDraftConfig({
                                      provider: "acp",
                                      acpAgentId: browsedAcpAgentId,
                                      model: trimmed,
                                      fastMode: false,
                                    });
                                  } else {
                                    handleSelectModelAndEffort("acp", trimmed, null);
                                  }
                                  setAcpModelQuery("");
                                  setModelPopoverOpen(false);
                                }}
                                className="text-ink-secondary hover:bg-accent/65 hover:text-ink-primary mt-0.5 flex h-[28px] w-full cursor-pointer items-center rounded-[7px] px-2 text-left text-[12px] transition-colors disabled:opacity-50"
                              >
                                <span className="truncate">
                                  {t("composer.hermesUseCustomModel", { model: trimmed })}
                                </span>
                              </button>
                            );
                          })()}
                        </ScrollArea>
                      ) : (
                        <div className="text-ink-muted px-2 py-2 text-[12px] leading-[1.45]">
                          {t("composer.acpModelsPending")}
                        </div>
                      )}
                    </div>
                  )}
                </div>
              ) : (
                <div className="flex flex-col gap-0.5">
                  {browsedRows.map((row, rowIdx) => {
                    const loweredActive = resolvedSelectedModelIdOnActive?.toLowerCase();
                    const activeGroupChild =
                      row.kind === "group" && effectiveBrowsedProvider === activeProvider && loweredActive
                        ? (row.children.find((c) => c.id.toLowerCase() === loweredActive) ?? null)
                        : null;
                    const isModelActive =
                      row.kind === "group"
                        ? activeGroupChild !== null
                        : effectiveBrowsedProvider === activeProvider &&
                          loweredActive === row.id.toLowerCase();
                    const isSubOpen = hoveredModelKey === row.key;
                    const hasFlyout =
                      row.kind === "group"
                        ? row.children.length > 0
                        : row.thinkingOptions.length > 0 || row.supportsFastMode;

                    const primaryTargetLeaf: BrowsedModelLeaf | null =
                      row.kind === "group" ? (activeGroupChild ?? row.children[0] ?? null) : row;
                    const rowEffort = resolveLeafEffort(primaryTargetLeaf, isModelActive);
                    const rowSecondary =
                      row.kind === "group"
                        ? [
                            primaryTargetLeaf?.label ?? null,
                            rowEffort ? formatEffortLabel(rowEffort, t) : null,
                          ]
                            .filter(Boolean)
                            .join(" · ")
                        : [
                            rowEffort ? formatEffortLabel(rowEffort, t) : null,
                            isModelActive && isFastActive ? t("composer.fast") : null,
                          ]
                            .filter(Boolean)
                            .join(" · ");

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
                          title={
                            row.kind === "model"
                              ? [row.label, row.desc].filter(Boolean).join(" — ")
                              : [row.label, rowSecondary].filter(Boolean).join(" — ")
                          }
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
                              const delta = e.key === "ArrowDown" ? 1 : -1;
                              const nextRow = browsedRows[(rowIdx + delta + browsedRows.length) % browsedRows.length];
                              if (nextRow) rowRefs.current.get(nextRow.key)?.focus();
                            } else if (e.key === "ArrowRight" && hasFlyout) {
                              e.preventDefault();
                              scheduleFlyoutRow(row.key, e.currentTarget, true);
                              focusFirstButton(thinkingSubmenuRef);
                            }
                          }}
                          onClick={() => {
                            if (!primaryTargetLeaf) return;
                            handleSelectModelAndEffort(
                              effectiveBrowsedProvider,
                              primaryTargetLeaf.id,
                              rowEffort,
                              primaryTargetLeaf.supportsFastMode ? undefined : false,
                            );
                            setModelPopoverOpen(false);
                          }}
                          className="focus-visible:ring-ring/40 flex h-full min-w-0 flex-1 cursor-pointer items-center justify-between gap-1.5 overflow-hidden rounded-[7px] pr-0.5 pl-2 text-left outline-none focus-visible:ring-1"
                        >
                          <div className="flex min-w-0 flex-1 items-baseline gap-1.5">
                            <span
                              className={cn(
                                "text-[13px] leading-normal",
                                row.kind === "model"
                                  ? "min-w-0 truncate"
                                  : "min-w-0 max-w-[60%] shrink-0 truncate",
                                isModelActive
                                  ? "text-ink-primary font-medium"
                                  : "text-ink-secondary group-hover/model:text-ink-primary font-normal",
                              )}
                            >
                              {row.label}
                            </span>
                            {rowSecondary && (
                              <span
                                className={cn(
                                  "text-ink-muted text-[11px] leading-normal font-normal",
                                  row.kind === "model" ? "shrink-0" : "min-w-0 truncate",
                                )}
                              >
                                {rowSecondary}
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
              )}
            </ScrollArea>

            {/* Zero-Footprint Overlay Anchor for Compact Level-2 (Sub-Models or Thinking/Fast) & Level-3 Flyouts */}
            <div className="pointer-events-none absolute inset-0 overflow-visible">
              {hoveredRow &&
                (hoveredRow.kind === "group"
                  ? hoveredRow.children.length > 0
                  : hoveredRow.thinkingOptions.length > 0 || hoveredRow.supportsFastMode) && (
                  <div
                    ref={thinkingSubmenuRef}
                    style={{ top: `${submenuPos.top}px` }}
                    onMouseEnter={() => {
                      if (hoverIntentTimerRef.current !== null) {
                        window.clearTimeout(hoverIntentTimerRef.current);
                        hoverIntentTimerRef.current = null;
                      }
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
                    {hoveredRow.kind === "group" ? (
                      <div
                        data-side={submenuPos.flipLeft ? "left" : "right"}
                        className="text-popover-foreground floating-surface orbit-inline-flyout-side border-border-default relative flex w-[188px] flex-col gap-0.5 rounded-[11px] border p-1"
                      >
                        {hoveredRow.children.map((child) => {
                          const isChildActive = isModelLeafActive(child.id);
                          const isL3Open = hoveredSubKey === child.key;
                          const childHasFlyout =
                            child.thinkingOptions.length > 0 || child.supportsFastMode;
                          const childEffort = resolveLeafEffort(child, isChildActive);
                          const childEffortLabel = childEffort
                            ? formatEffortLabel(childEffort, t)
                            : null;

                          return (
                            <div
                              key={child.key}
                              className={cn(
                                "group/submodel flex h-[28px] w-full items-center rounded-[7px] transition-colors",
                                isL3Open
                                  ? "bg-accent"
                                  : isChildActive
                                    ? "bg-accent/65 hover:bg-accent"
                                    : "hover:bg-accent/65",
                              )}
                            >
                                <button
                                  ref={(el) => {
                                    subRowRefs.current.set(child.key, el);
                                  }}
                                  data-l2-item="true"
                                  type="button"
                                  title={[child.label, child.desc].filter(Boolean).join(" — ")}
                                  onMouseEnter={(e) => {
                                    if (childHasFlyout) {
                                      scheduleLevel3Row(
                                        child.key,
                                        e.currentTarget,
                                        hoveredSubKey === null,
                                      );
                                    } else {
                                      scheduleLevel3Row(null, null, false);
                                    }
                                  }}
                                  onKeyDown={(e) => {
                                    if (e.key === "ArrowRight" && childHasFlyout) {
                                      e.preventDefault();
                                      e.stopPropagation();
                                      scheduleLevel3Row(child.key, e.currentTarget, true);
                                      focusFirstButton(level3SubmenuRef);
                                    }
                                  }}
                                  onClick={(e) => {
                                    e.stopPropagation();
                                    handleSelectModelAndEffort(
                                      effectiveBrowsedProvider,
                                      child.id,
                                      childEffort,
                                      child.supportsFastMode ? undefined : false,
                                    );
                                    setModelPopoverOpen(false);
                                  }}
                                  className="focus-visible:ring-ring/40 flex h-full min-w-0 flex-1 cursor-pointer items-center justify-between gap-1.5 overflow-hidden rounded-[7px] pr-0.5 pl-2 text-left outline-none focus-visible:ring-1"
                                >
                                  <div className="flex min-w-0 flex-1 items-baseline gap-1.5">
                                    <span
                                      className={cn(
                                        "min-w-0 truncate text-[13px] leading-normal",
                                        isChildActive
                                          ? "text-ink-primary font-medium"
                                          : "text-ink-secondary group-hover/submodel:text-ink-primary font-normal",
                                      )}
                                    >
                                      {child.label}
                                    </span>
                                    {childEffortLabel && (
                                      <span className="text-ink-muted shrink-0 text-[11px] leading-normal font-normal">
                                        {childEffortLabel}
                                      </span>
                                    )}
                                  </div>
                                </button>

                              <FlyoutTrailingIndicator
                                hasFlyout={childHasFlyout}
                                isActive={isChildActive}
                                isOpen={isL3Open}
                                ariaLabel={t("composer.thinkingOptionsAria", { model: child.label })}
                                hoverGroupClass={{
                                  hideCheck: "group-hover/submodel:opacity-0",
                                  showChevron: "group-hover/submodel:opacity-100",
                                  textHover: "group-hover/submodel:text-ink-primary",
                                }}
                                onMouseEnter={() =>
                                  scheduleLevel3Row(child.key, subRowRefs.current.get(child.key) ?? null, true)
                                }
                                onClick={(e) => {
                                  e.stopPropagation();
                                  if (isL3Open) {
                                    scheduleLevel3Row(null, null, true);
                                  } else {
                                    scheduleLevel3Row(child.key, subRowRefs.current.get(child.key) ?? null, true);
                                    focusFirstButton(level3SubmenuRef);
                                  }
                                }}
                              />
                            </div>
                          );
                        })}

                        {/* Level-3 Thinking Flyout for Orchestrator sub-models when advertised */}
                        {hoveredSubModel &&
                          (hoveredSubModel.thinkingOptions.length > 0 ||
                            hoveredSubModel.supportsFastMode) && (
                            <div
                              ref={level3SubmenuRef}
                              style={{ top: `${level3Pos.top}px` }}
                              onMouseEnter={() => {
                                if (subHoverIntentTimerRef.current !== null) {
                                  window.clearTimeout(subHoverIntentTimerRef.current);
                                  subHoverIntentTimerRef.current = null;
                                }
                              }}
                              onKeyDown={(e) =>
                                handleFlyoutKeyboard(
                                  e,
                                  level3SubmenuRef.current,
                                  "button:not(:disabled)",
                                  () => {
                                    const keyToFocus = hoveredSubModel.key;
                                    scheduleLevel3Row(null, null, true);
                                    subRowRefs.current.get(keyToFocus)?.focus();
                                  },
                                )
                              }
                              className={cn(
                                "pointer-events-auto absolute z-50",
                                level3Pos.flipLeft ? "right-full pr-1.5" : "left-full pl-1.5",
                              )}
                            >
                              <div
                                data-side={level3Pos.flipLeft ? "left" : "right"}
                                className="text-popover-foreground floating-surface orbit-inline-flyout-side border-border-default flex w-max min-w-[132px] max-w-[184px] flex-col gap-0.5 rounded-[11px] border p-1"
                              >
                                {renderThinkingOptionButtons(hoveredSubModel, false)}
                              </div>
                            </div>
                          )}
                      </div>
                    ) : (
                      <div
                        data-side={submenuPos.flipLeft ? "left" : "right"}
                        className="text-popover-foreground floating-surface orbit-inline-flyout-side border-border-default flex w-max min-w-[132px] max-w-[184px] flex-col gap-0.5 rounded-[11px] border p-1"
                      >
                        {renderThinkingOptionButtons(hoveredRow, true)}

                        {hoveredRow.supportsFastMode && (() => {
                          const isHoveredModelActive = isModelLeafActive(hoveredRow.id);
                          const fastChecked = isHoveredModelActive && isFastActive;
                          const targetEffort = resolveLeafEffort(hoveredRow, isHoveredModelActive);
                          return (
                            <>
                              {hoveredRow.thinkingOptions.length > 0 && (
                                <div className="bg-border-subtle my-0.5 h-px" />
                              )}
                              <SimpleTooltip label={t("composer.fastModeDesc")} side="right">
                                <button
                                  data-l2-item="true"
                                  type="button"
                                  onClick={(e) => {
                                    e.stopPropagation();
                                    const nextFast = !fastChecked;
                                    if (isHoveredModelActive) {
                                      orbitActions.toggleActiveFastMode(nextFast);
                                    } else {
                                      handleSelectModelAndEffort(
                                        effectiveBrowsedProvider,
                                        hoveredRow.id,
                                        targetEffort,
                                        nextFast,
                                      );
                                    }
                                    setModelPopoverOpen(false);
                                  }}
                                  className={cn(
                                    "focus-visible:ring-ring/40 flex h-[28px] w-full cursor-pointer items-center justify-between gap-3 rounded-[7px] px-2 text-left outline-none transition-colors focus-visible:ring-1",
                                    fastChecked
                                      ? "bg-accent text-ink-primary"
                                      : "hover:bg-accent/65",
                                  )}
                                >
                                  <span
                                    className={cn(
                                      "inline-flex items-center gap-1.5 truncate text-[13px] leading-normal",
                                      fastChecked
                                        ? "text-ink-primary font-medium"
                                        : "text-ink-secondary font-normal",
                                    )}
                                  >
                                    <Zap
                                      className={cn(
                                        "size-3 shrink-0 stroke-[2]",
                                        fastChecked ? "text-signal-info" : "text-ink-muted",
                                      )}
                                    />
                                    <span>{t("composer.fast")}</span>
                                  </span>
                                  <span
                                    aria-hidden="true"
                                    className={cn(
                                      "inline-flex h-[14px] w-[24px] shrink-0 items-center rounded-full p-[2px] transition-colors",
                                      fastChecked
                                        ? "bg-action-primary-bg"
                                        : "bg-border-strong",
                                    )}
                                  >
                                    <span
                                      className={cn(
                                        "bg-surface-base size-[10px] rounded-full shadow-2xs transition-transform duration-150",
                                        fastChecked ? "translate-x-[10px]" : "translate-x-0",
                                      )}
                                    />
                                  </span>
                                </button>
                              </SimpleTooltip>
                            </>
                          );
                        })()}
                      </div>
                    )}
                  </div>
                )}
            </div>
          </div>
        </div>
      </PopoverContent>
    </Popover>
    {hermesLogin && selectedHostId && (
      <AccountLoginDialog
        open
        hostId={selectedHostId}
        provider="acp"
        slotId={`hermes:${hermesLogin.id}`}
        isolationKind={hermesLogin.key ? "api_key" : "env_dir"}
        hermesProvider={hermesLogin.name}
        onOpenChange={(open) => {
          if (!open) setHermesLogin(null);
        }}
        onCompleted={() => {
          setHermesFilter(hermesLogin.id);
          setHermesLogin(null);
          void refreshHermesSlots();
        }}
      />
    )}
    {nativeLoginProvider && selectedHostId && (
      <AccountLoginDialog
        open
        hostId={selectedHostId}
        provider={nativeLoginProvider}
        onOpenChange={(open) => {
          if (!open) setNativeLoginProvider(null);
        }}
        onCompleted={() => {
          setNativeLoginProvider(null);
          void orbitActions.refreshHostCapabilities(selectedHostId, true);
        }}
      />
    )}
    </>
  );
});
