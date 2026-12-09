import { memo, useEffect, useMemo, useState } from "react";
import { RefreshCw, ShieldCheck } from "lucide-react";
import {
  HostSectionGuard,
  SettingCard,
  SettingChipInput,
  SettingDisclosureCard,
  SettingErrorBanner,
  SettingGroup,
  SettingSectionHeader,
  SettingSelect,
  SettingSelectRow,
  SettingStatusCard,
  SettingToggleRow,
  type SettingSelectOption,
  ToggleSwitch,
  useHostIsOnline,
} from "@/components/settings/settings-primitives";
import { PermissionRulesPanel } from "@/components/settings/permission-rules-panel";
import { createHostPermissionRulesSelector } from "@/components/settings/permission-rules-model";
import { HostAuditChainSection, HostSandboxSection } from "@/components/settings/host-security-ops-panels";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { type MessageKey, useI18n } from "@/lib/i18n";
import type {
  GuardianAuditEntry,
  GuardianDecision,
  GuardianPolicyConfig,
  GuardianRiskLevel,
  ProviderKind,
} from "@/lib/orbit-ipc";
import { cn, formatAuditTime } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const EMPTY_AUDITS: readonly GuardianAuditEntry[] = [];
const DEFAULT_LLM_TIMEOUT_MS = 8_000;
const PRESET_LLM_TIMEOUTS_MS = [4_000, 8_000, 12_000, 15_000, 20_000] as const;

type LlmProviderOptionValue = "auto" | "claude_code" | "codex";

const RISK_META: Record<GuardianRiskLevel, { key: MessageKey; variant: "success" | "warning" | "destructive" }> = {
  low: { key: "guardian.riskLow", variant: "success" },
  medium: { key: "guardian.riskMedium", variant: "warning" },
  high: { key: "guardian.riskHigh", variant: "destructive" },
  critical: { key: "guardian.riskCritical", variant: "destructive" },
};
const DECISION_KEYS: Record<GuardianDecision, MessageKey> = {
  auto_allow: "guardian.decisionAllowed",
  require_human: "guardian.decisionEscalated",
  auto_deny: "guardian.decisionDenied",
};
const TIER_META: Record<string, { key: MessageKey; variant: "default" | "secondary" | "warning" | "outline" }> = {
  llm_tier2: { key: "guardian.tierLlm", variant: "default" },
  heuristic_fallback: { key: "guardian.tierHeuristic", variant: "secondary" },
  ai_rubric: { key: "guardian.tierHeuristic", variant: "secondary" },
  fail_closed: { key: "guardian.tierFailClosed", variant: "warning" },
};

function PatternListEditor({
  title, description, placeholder, addLabel, removeAriaLabel, items, disabled, onChange,
}: {
  title: string; description: string; placeholder: string; addLabel: string;
  removeAriaLabel: (item: string) => string; items: string[]; disabled: boolean; onChange: (next: string[]) => void;
}) {
  return (
    <div className="flex flex-col gap-3 px-4 py-3">
      <div className={cn("transition-opacity", disabled && "opacity-55")}>
        <div className="text-ink-primary text-[13px] font-medium">{title}</div>
        <div className="text-ink-secondary mt-1 text-[13px] leading-[1.45]">{description}</div>
      </div>
      <SettingChipInput
        values={items}
        onChange={onChange}
        placeholder={placeholder}
        addLabel={addLabel}
        removeAriaLabel={removeAriaLabel}
        disabled={disabled}
        dedupeCaseInsensitive
      />
    </div>
  );
}

export const HostGuardianSection = memo(function HostGuardianSection({ hostId }: { hostId: string | null }) {
  const { t } = useI18n();
  const isOnline = useHostIsOnline(hostId);
  const [refreshing, setRefreshing] = useState(false);
  const loadingGuardian = useOrbitSelector((s) => {
    if (!hostId) return false;
    const status = s.guardianByHost[hostId]?.status;
    return !status || status === "idle" || status === "loading";
  });
  const isRefreshing = refreshing || (isOnline && loadingGuardian);

  return (
    <div className="flex flex-col gap-6">
      <SettingSectionHeader
        title={t("settings.nav4Safety")}
        description={t("settings.agentSafetyDesc")}
        action={
          hostId && isOnline ? (
            <Button
              type="button"
              variant="outline"
              size="sm"
              disabled={isRefreshing}
              onClick={async () => {
                setRefreshing(true);
                try {
                  await Promise.all([orbitActions.loadGuardianConfig(hostId), orbitActions.loadPermissionRules(hostId)]);
                } finally {
                  setRefreshing(false);
                }
              }}
              className="text-[13px]"
            >
              {isRefreshing ? <OrbitSpinner size={13} /> : <RefreshCw className="size-[13px]" />}
              <span>{t("guardian.refresh")}</span>
            </Button>
          ) : undefined
        }
      />
      {hostId ? (
        <GuardianPolicies key={hostId} hostId={hostId} />
      ) : (
        <SettingStatusCard settingId="guardian.groupPolicy" fallback message={t("guardian.offline")} />
      )}
    </div>
  );
});

const GuardianPolicies = memo(function GuardianPolicies({ hostId }: { hostId: string }) {
  const { t } = useI18n();
  const isOnline = useHostIsOnline(hostId);
  const entry = useOrbitSelector((s) => s.guardianByHost[hostId] ?? null);
  const rulesSelector = useMemo(() => createHostPermissionRulesSelector(hostId), [hostId]);
  const permRulesCount = useOrbitSelector((s) => rulesSelector(s).rules.length);

  useEffect(() => {
    if (isOnline && hostId) {
      void orbitActions.loadGuardianConfig(hostId);
      void orbitActions.loadPermissionRules(hostId);
    }
  }, [isOnline, hostId]);

  const config = entry?.config ?? null;
  const audits = entry?.recentAudits ?? EMPTY_AUDITS;
  const isLoading = isOnline && (!entry || entry.status === "idle" || entry.status === "loading") && !config;
  const persistedModel = config?.llm_model ?? "";
  const [modelDraft, setModelDraft] = useState(persistedModel);
  useEffect(() => { setModelDraft(persistedModel); }, [hostId, persistedModel]);

  const maxRiskOptions: SettingSelectOption<"low" | "medium">[] = useMemo(() => [
    { value: "low", label: t("guardian.thresholdLowLabel"), description: t("guardian.thresholdLowDesc") },
    { value: "medium", label: t("guardian.thresholdMediumLabel"), description: t("guardian.thresholdMediumDesc") },
  ], [t]);

  const llmProviderOptions: SettingSelectOption<LlmProviderOptionValue>[] = useMemo(() => [
    { value: "auto", label: t("guardian.llmProviderAuto"), description: t("guardian.llmProviderAutoDesc") },
    { value: "claude_code", label: "Claude Code" },
    { value: "codex", label: "Codex" },
  ], [t]);

  const llmTier2Enabled = config?.llm_tier2_enabled ?? true;
  const llmTimeoutMs = config?.llm_timeout_ms ?? DEFAULT_LLM_TIMEOUT_MS;
  const llmTimeoutOptions: SettingSelectOption<string>[] = useMemo(() => {
    const values = Array.from(new Set([...PRESET_LLM_TIMEOUTS_MS, llmTimeoutMs])).sort((a, b) => a - b);
    return values.map((ms) => ({ value: String(ms), label: ms % 1000 === 0 ? `${ms / 1000}s (${ms}ms)` : `${ms}ms` }));
  }, [llmTimeoutMs]);

  const effectiveLlmProvider: LlmProviderOptionValue =
    config?.llm_provider === "claude_code" || config?.llm_provider === "codex" ? config.llm_provider : "auto";
  const effectiveMaxRisk: "low" | "medium" = config?.auto_approve_max_risk === "medium" ? "medium" : "low";
  const customRuleCount = config ? config.trusted_command_prefixes.length + config.blocked_command_patterns.length : 0;

  const commitConfig = (patch: Partial<GuardianPolicyConfig>) => {
    if (!config) return;
    void orbitActions.updateGuardianConfig(hostId, {
      ...config,
      llm_tier2_enabled: config.llm_tier2_enabled ?? true,
      llm_timeout_ms: config.llm_timeout_ms ?? DEFAULT_LLM_TIMEOUT_MS,
      ...patch,
    });
  };

  const commitModelDraft = () => {
    const clean = modelDraft.trim();
    if (clean !== (config?.llm_model ?? "").trim()) commitConfig({ llm_model: clean || null });
  };

  return (
    <div className="flex flex-col gap-6">
      <HostSandboxSection hostId={hostId} isOnline={isOnline} />

      <SettingGroup
        settingId="guardian.groupPolicy"
        title={t("guardian.title")}
        action={
          config ? (
            <Badge variant={config.enabled ? "success" : "secondary"}>
              {config.enabled
                ? t(effectiveMaxRisk === "medium" ? "guardian.thresholdMediumLabel" : "guardian.thresholdLowLabel")
                : t("securityOps.sandboxOff")}
            </Badge>
          ) : undefined
        }
      >
        <div className="flex flex-col gap-3">
          <HostSectionGuard
            online={isOnline}
            offlineMessage={t("guardian.offline")}
            loading={isLoading}
            loadingLabel={t("guardian.loading")}
            empty={!config}
            emptyMessage={entry?.error || t("guardian.loadError")}
            fallback
          >
            {config && (
              <>
                <SettingErrorBanner message={entry?.error} className="rounded-[10px] px-4" />
                <SettingCard>
                  <SettingToggleRow
                    settingId="guardian.enableTitle"
                    title={t("guardian.enableTitle")}
                    description={t("guardian.enableDesc")}
                    checked={config.enabled}
                    onChange={(enabled) => commitConfig({ enabled })}
                  />
                  <SettingSelectRow
                    settingId="guardian.thresholdTitle"
                    title={t("guardian.thresholdTitle")}
                    description={t("guardian.thresholdDesc")}
                    disabled={!config.enabled}
                    value={effectiveMaxRisk}
                    options={maxRiskOptions}
                    onChange={(val) => commitConfig({ auto_approve_max_risk: val })}
                    triggerClassName="w-[180px]"
                    menuClassName="w-[260px]"
                  />
                  <SettingToggleRow
                    settingId="guardian.readOnlyTitle"
                    title={t("guardian.readOnlyTitle")}
                    description={t("guardian.readOnlyDesc")}
                    disabled={!config.enabled}
                    checked={config.allow_read_only_tools}
                    onChange={(allow_read_only_tools) => commitConfig({ allow_read_only_tools })}
                  />
                  <SettingToggleRow
                    settingId="guardian.workspaceTestsTitle"
                    title={t("guardian.workspaceTestsTitle")}
                    description={t("guardian.workspaceTestsDesc")}
                    disabled={!config.enabled}
                    checked={config.allow_workspace_tests}
                    onChange={(allow_workspace_tests) => commitConfig({ allow_workspace_tests })}
                  />
                  <SettingToggleRow
                    settingId="guardian.tier2Title"
                    title={t("guardian.tier2Title")}
                    description={t("guardian.tier2Desc")}
                    disabled={!config.enabled}
                    checked={config.use_ai_classifier_for_medium}
                    onChange={(use_ai_classifier_for_medium) => commitConfig({ use_ai_classifier_for_medium })}
                  />

                  {config.use_ai_classifier_for_medium && (
                    <div className="bg-surface-recessed/45 flex flex-col gap-3 px-4 py-3">
                      <div className="flex items-center justify-between gap-4">
                        <div className={cn("min-w-0 transition-opacity", !config.enabled && "opacity-55")}>
                          <div className="text-ink-primary text-[13px] font-medium">{t("guardian.llmTier2Title")}</div>
                          <div className="text-ink-secondary mt-1 text-[13px] leading-[1.45]">
                            {t("guardian.llmTier2Desc", { timeoutMs: String(llmTimeoutMs) })}
                          </div>
                        </div>
                        <ToggleSwitch
                          checked={llmTier2Enabled}
                          disabled={!config.enabled}
                          ariaLabel={t("guardian.llmTier2Title")}
                          onChange={(llm_tier2_enabled) => commitConfig({ llm_tier2_enabled })}
                        />
                      </div>

                      {llmTier2Enabled && (
                        <div className="grid grid-cols-1 gap-3 pt-1 sm:grid-cols-3">
                          <div className="flex flex-col gap-2">
                            <span className="text-ink-muted text-[11px] font-medium">{t("guardian.llmProviderLabel")}</span>
                            <SettingSelect
                              value={effectiveLlmProvider}
                              options={llmProviderOptions}
                              disabled={!config.enabled}
                              onChange={(val) => commitConfig({ llm_provider: val === "auto" ? null : (val as ProviderKind) })}
                              triggerClassName="h-[30px] w-full text-[13px]"
                              menuClassName="w-[240px]"
                            />
                          </div>
                          <div className="flex flex-col gap-2">
                            <span className="text-ink-muted text-[11px] font-medium">{t("guardian.llmModelLabel")}</span>
                            <Input
                              type="text"
                              value={modelDraft}
                              disabled={!config.enabled}
                              onChange={(e) => setModelDraft(e.target.value)}
                              onBlur={commitModelDraft}
                              onKeyDown={(e) => { if (e.key === "Enter") { e.preventDefault(); commitModelDraft(); } }}
                              placeholder={t("guardian.llmModelPlaceholder")}
                              className="h-[30px] font-mono text-[13px]"
                            />
                          </div>
                          <div className="flex flex-col gap-2">
                            <span className="text-ink-muted text-[11px] font-medium">{t("guardian.llmTimeoutLabel")}</span>
                            <SettingSelect
                              value={String(llmTimeoutMs)}
                              options={llmTimeoutOptions}
                              disabled={!config.enabled}
                              onChange={(val) => {
                                const parsed = Number.parseInt(val, 10);
                                if (Number.isFinite(parsed)) commitConfig({ llm_timeout_ms: parsed });
                              }}
                              triggerClassName="h-[30px] w-full font-mono text-[13px] tabular-nums"
                              menuClassName="w-[180px]"
                            />
                          </div>
                        </div>
                      )}
                    </div>
                  )}
                </SettingCard>

                <SettingDisclosureCard
                  settingId="guardian.groupCustomRules"
                  title={t("guardian.groupCustomRules")}
                  meta={<Badge variant="secondary" className="font-mono tabular-nums">{customRuleCount}</Badge>}
                  contentClassName="divide-border-subtle divide-y"
                >
                  <PatternListEditor
                    title={t("guardian.trustedPrefixesTitle")}
                    description={t("guardian.trustedPrefixesDesc")}
                    placeholder={t("guardian.trustedPrefixesPlaceholder")}
                    addLabel={t("guardian.addRule")}
                    removeAriaLabel={(item) => t("guardian.removeRule", { item })}
                    items={config.trusted_command_prefixes}
                    disabled={!config.enabled}
                    onChange={(trusted_command_prefixes) => commitConfig({ trusted_command_prefixes })}
                  />
                  <PatternListEditor
                    title={t("guardian.blockedPatternsTitle")}
                    description={t("guardian.blockedPatternsDesc")}
                    placeholder={t("guardian.blockedPatternsPlaceholder")}
                    addLabel={t("guardian.addRule")}
                    removeAriaLabel={(item) => t("guardian.removeRule", { item })}
                    items={config.blocked_command_patterns}
                    disabled={false}
                    onChange={(blocked_command_patterns) => commitConfig({ blocked_command_patterns })}
                  />
                </SettingDisclosureCard>

                <SettingDisclosureCard
                  settingId="guardian.groupRecentDecisions"
                  title={t("guardian.groupRecentDecisions")}
                  meta={<Badge variant="secondary" className="font-mono tabular-nums">{audits.length}</Badge>}
                >
                  {audits.length === 0 ? (
                    <div className="text-ink-muted flex items-center justify-center gap-2 px-4 py-7 text-[13px]">
                      <ShieldCheck className="size-[14px] opacity-65" />
                      <span>{t("guardian.noAudits")}</span>
                    </div>
                  ) : (
                    <div className="orbit-native-scroll divide-border-subtle max-h-[280px] divide-y overflow-y-auto overscroll-contain">
                      {audits.slice(0, 40).map((item) => {
                        const risk = RISK_META[item.assessment.risk_level];
                        const tier = TIER_META[item.assessment.classifier_tier] ?? { key: "guardian.tierDeterministic" as MessageKey, variant: "outline" as const };
                        return (
                          <div key={item.id} className="flex flex-col gap-1 px-4 py-3">
                            <div className="flex items-center justify-between gap-2">
                              <div className="flex min-w-0 flex-wrap items-center gap-2">
                                <Badge variant={risk.variant}>{t(risk.key)}</Badge>
                                <Badge variant={tier.variant}>{t(tier.key)}</Badge>
                                <span className="text-ink-primary shrink-0 text-[11px] font-medium">
                                  {t(DECISION_KEYS[item.assessment.decision])}
                                </span>
                                <span aria-hidden className="text-ink-faint">·</span>
                                <span className="text-ink-muted truncate font-mono text-[11px]">{item.tool_name}</span>
                              </div>
                              <span className="text-ink-muted shrink-0 font-mono text-[11px] tabular-nums">
                                {item.assessment.latency_ms}ms · {formatAuditTime(item.decided_at_ms)}
                              </span>
                            </div>
                            <div className="text-ink-primary truncate font-mono text-[11px]">{item.target_summary}</div>
                            <div className="text-ink-secondary truncate text-[11px]">{item.assessment.reason}</div>
                          </div>
                        );
                      })}
                    </div>
                  )}
                </SettingDisclosureCard>
              </>
            )}
          </HostSectionGuard>

          <SettingDisclosureCard
            settingId="permissionRules.sectionTitle"
            title={t("permissionRules.sectionTitle")}
            meta={<Badge variant="secondary" className="font-mono tabular-nums">{permRulesCount}</Badge>}
          >
            <PermissionRulesPanel hostId={hostId} isOnline={isOnline} embedded />
          </SettingDisclosureCard>
        </div>
      </SettingGroup>

      <HostAuditChainSection hostId={hostId} isOnline={isOnline} />
    </div>
  );
});
