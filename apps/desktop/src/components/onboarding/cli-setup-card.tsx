import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  Check,
  ChevronDown,
  ChevronRight,
  Copy,
  Download,
  KeyRound,
  RefreshCw,
  Terminal,
  X,
} from "lucide-react";
import { AccountLoginDialog } from "@/components/accounts/account-login-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { ProviderIcon } from "@/components/ui/provider-icons";
import { ScrollArea } from "@/components/ui/scroll-area";
import { useAutoRevalidate } from "@/lib/auto-revalidate";
import { useI18n } from "@/lib/i18n";
import {
  type CliHarnessInstallJob,
  type CliHarnessStatus,
  type ProviderKind,
  type ProviderReadinessInfo,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const EMPTY_INSTALL_JOBS: readonly CliHarnessInstallJob[] = [];
const EMPTY_READINESS: readonly ProviderReadinessInfo[] = [];

const FEATURED_HARNESS_IDS: readonly string[] = [
  "claude_code",
  "codex",
  "antigravity",
  "opencode",
  "pi",
  "gemini_cli",
  "acp:hermes",
];

function isJobActive(job: CliHarnessInstallJob | undefined): boolean {
  if (!job) return false;
  return (
    job.stage !== "completed" &&
    job.stage !== "failed" &&
    job.stage !== "cancelled"
  );
}

function harnessSortRank(h: CliHarnessStatus): [number, number, string] {
  const featuredIdx = FEATURED_HARNESS_IDS.indexOf(h.harness_id);
  const tier = h.installed ? 0 : h.can_install ? 1 : 2;
  const rank = featuredIdx >= 0 ? featuredIdx : 100;
  return [tier, rank, h.display_name.toLowerCase()];
}

interface CliSetupListProps {
  hostId: string | null;
  variant: "welcome" | "launchpad";
  onReadyCountChange?: (summary: { installed: number; ready: number }) => void;
}

/**
 * Shared one-click CLI installation + sign-in list used in BOTH the 1-step Welcome Guide
 * and the inline Launchpad 0-CLI Install Card.
 */
export const CliSetupList = memo(function CliSetupList({
  hostId,
  variant,
  onReadyCountChange,
}: CliSetupListProps) {
  const { t } = useI18n();
  const hostOnline = useOrbitSelector((s) => {
    if (!hostId) return false;
    const card = s.hostDetails[hostId]?.host ?? s.fleet.hosts.find((h) => h.host_id === hostId);
    return Boolean(card?.connection_state.startsWith("online"));
  });
  const installJobs = useOrbitSelector((s) =>
    hostId ? (s.hostDetails[hostId]?.cli_install_jobs ?? EMPTY_INSTALL_JOBS) : EMPTY_INSTALL_JOBS,
  );
  const hostReadiness = useOrbitSelector((s) =>
    hostId ? (s.hostDetails[hostId]?.provider_readiness ?? EMPTY_READINESS) : EMPTY_READINESS,
  );
  const hostSupportsInstall = useOrbitSelector((s) => {
    if (!hostId) return false;
    const card = s.hostDetails[hostId]?.host ?? s.fleet.hosts.find((h) => h.host_id === hostId);
    return card?.supports_cli_install !== false;
  });

  const [harnesses, setHarnesses] = useState<CliHarnessStatus[]>([]);
  const [loading, setLoading] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [showMore, setShowMore] = useState(false);
  const [startingIds, setStartingIds] = useState<Record<string, boolean>>({});
  const [copiedKey, setCopiedKey] = useState<string | null>(null);
  const [loginTarget, setLoginTarget] = useState<{
    provider: ProviderKind;
    displayName: string;
  } | null>(null);

  const prevJobStagesRef = useRef<Record<string, string>>({});
  const mountedRef = useRef(true);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  const fetchHarnesses = useCallback(
    async (opts?: { silent?: boolean; forceRefresh?: boolean }) => {
      const silent = Boolean(opts?.silent);
      if (!silent) {
        setLoading(true);
        setLoadError(null);
      }
      try {
        if (hostId && hostOnline) {
          if (opts?.forceRefresh) {
            await orbitActions.refreshHostCapabilities(hostId, true);
          }
          const list = await orbitIpc.listCliHarnesses(hostId, false);
          if (!mountedRef.current) return;
          setHarnesses(list);
          setLoadError(null);
        } else {
          // Offline / bootstrapping fallback: probe local machine read-only
          const local = await orbitIpc.probeLocalProviderReadiness();
          if (!mountedRef.current) return;
          const mapped: CliHarnessStatus[] = local.map((item) => ({
            harness_id: item.kind,
            provider: item.kind,
            acp_agent_id: null,
            display_name: item.display_name,
            binary_name: item.kind,
            installed: item.installed,
            executable_path: item.executable_path,
            installed_version: null,
            update_method: "unsupported",
            can_update: false,
            install_hint: item.install_hint,
            auth_status: item.auth_status,
            can_guided_login: item.kind === "claude_code" || item.kind === "codex" || item.kind === "antigravity",
            login_hint: item.login_hint,
            can_install: false,
          }));
          setHarnesses(mapped);
          setLoadError(null);
        }
      } catch (err) {
        if (!mountedRef.current) return;
        if (!silent) {
          setLoadError(err instanceof Error ? err.message : String(err));
        }
      } finally {
        if (mountedRef.current && !silent) {
          setLoading(false);
        }
      }
    },
    [hostId, hostOnline],
  );

  useEffect(() => {
    void fetchHarnesses();
  }, [fetchHarnesses]);

  useAutoRevalidate({
    scopeKey: `cli-setup-${hostId ?? "local"}-${variant}`,
    enabled: true,
    focusCooldownMs: 3_000,
    onRevalidate: () => fetchHarnesses({ silent: true, forceRefresh: true }),
  });

  // Refresh harness list + toast when any install job transitions to terminal state
  useEffect(() => {
    let anyCompleted = false;
    const prev = prevJobStagesRef.current;
    for (const job of installJobs) {
      const oldStage = prev[job.harness_id];
      if (oldStage !== job.stage) {
        prev[job.harness_id] = job.stage;
        if (oldStage && job.stage === "completed") {
          anyCompleted = true;
          orbitActions.showToast(t("onboarding.cliInstalledToast", { name: job.display_name }));
        } else if (oldStage && job.stage === "failed" && job.error) {
          orbitActions.showToast(t("onboarding.cliInstallFailed", { error: job.error }));
        }
      }
    }
    if (anyCompleted && hostId) {
      void fetchHarnesses({ silent: true });
      void orbitActions.reloadHostDetail(hostId, true);
    }
  }, [installJobs, hostId, fetchHarnesses, t]);

  const jobByHarness = useMemo(() => {
    const map = new Map<string, CliHarnessInstallJob>();
    for (const job of installJobs) {
      map.set(job.harness_id, job);
    }
    return map;
  }, [installJobs]);

  const readinessByProvider = useMemo(() => {
    const map = new Map<ProviderKind, ProviderReadinessInfo>();
    for (const r of hostReadiness) {
      map.set(r.kind, r);
    }
    return map;
  }, [hostReadiness]);

  const sortedHarnesses = useMemo(() => {
    const copy = [...harnesses];
    copy.sort((a, b) => {
      const ra = harnessSortRank(a);
      const rb = harnessSortRank(b);
      if (ra[0] !== rb[0]) return ra[0] - rb[0];
      if (ra[1] !== rb[1]) return ra[1] - rb[1];
      return ra[2].localeCompare(rb[2]);
    });
    return copy;
  }, [harnesses]);

  const { primaryRows, extraRows, summary } = useMemo(() => {
    let installedCount = 0;
    let readyCount = 0;
    const primary: CliHarnessStatus[] = [];
    const extra: CliHarnessStatus[] = [];
    for (const h of sortedHarnesses) {
      const liveReady = h.provider ? readinessByProvider.get(h.provider) : undefined;
      const isInstalled = h.installed || Boolean(liveReady?.installed);
      const auth = liveReady?.auth_status ?? h.auth_status ?? "unknown";
      if (isInstalled) {
        installedCount += 1;
        if (auth === "authenticated") readyCount += 1;
      }
      const isFeatured =
        isInstalled || FEATURED_HARNESS_IDS.includes(h.harness_id) || isJobActive(jobByHarness.get(h.harness_id));
      if (isFeatured) primary.push(h);
      else extra.push(h);
    }
    return {
      primaryRows: primary,
      extraRows: extra,
      summary: { installed: installedCount, ready: readyCount },
    };
  }, [sortedHarnesses, readinessByProvider, jobByHarness]);

  useEffect(() => {
    onReadyCountChange?.(summary);
  }, [summary, onReadyCountChange]);

  const visibleRows = showMore ? [...primaryRows, ...extraRows] : primaryRows;

  const handleInstall = useCallback(
    async (harness: CliHarnessStatus) => {
      if (!hostId || !hostOnline) return;
      setStartingIds((prev) => ({ ...prev, [harness.harness_id]: true }));
      try {
        await orbitIpc.installCliHarness(hostId, harness.harness_id, true);
        void orbitActions.reloadHostDetail(hostId, false);
      } catch (err) {
        orbitActions.showToast(
          t("onboarding.cliInstallFailed", {
            error: err instanceof Error ? err.message : String(err),
          }),
        );
      } finally {
        if (mountedRef.current) {
          setStartingIds((prev) => {
            const next = { ...prev };
            delete next[harness.harness_id];
            return next;
          });
        }
      }
    },
    [hostId, hostOnline, t],
  );

  const handleCancelInstall = useCallback(
    async (jobId: string) => {
      if (!hostId) return;
      try {
        await orbitIpc.cancelCliHarnessInstall(hostId, jobId);
      } catch {
        // Ignore cancellation race
      }
    },
    [hostId],
  );

  const copyText = useCallback(async (key: string, text: string) => {
    if (!text.trim()) return;
    try {
      await navigator.clipboard.writeText(text);
      setCopiedKey(key);
      window.setTimeout(() => {
        setCopiedKey((prev) => (prev === key ? null : prev));
      }, 1500);
    } catch {
      // Ignore clipboard failure
    }
  }, []);

  const rowsBody = (
    <div className="border-border bg-background/60 divide-border divide-y overflow-hidden rounded-[12px] border">
      {loading && visibleRows.length === 0 ? (
        <div className="text-muted-foreground flex items-center gap-2 px-4 py-5 text-[12.5px]">
          <OrbitSpinner size={14} className="size-[14px]" />
          <span>{t("onboarding.probingClis")}</span>
        </div>
      ) : loadError && visibleRows.length === 0 ? (
        <div className="text-muted-foreground flex items-center justify-between gap-2 px-4 py-4 text-[12.5px]">
          <span>{loadError}</span>
          <Button
            type="button"
            size="xs"
            variant="outline"
            onClick={() => void fetchHarnesses({ forceRefresh: true })}
          >
            {t("common.retry")}
          </Button>
        </div>
      ) : (
        visibleRows.map((h) => {
          const liveReady = h.provider ? readinessByProvider.get(h.provider) : undefined;
          const isInstalled = h.installed || Boolean(liveReady?.installed);
          const authStatus = liveReady?.auth_status ?? h.auth_status ?? "unknown";
          const activeJob = jobByHarness.get(h.harness_id);
          const installing = Boolean(startingIds[h.harness_id]) || isJobActive(activeJob);
          const failedJob = activeJob?.stage === "failed" ? activeJob : null;
          const canOneClickInstall = Boolean(
            hostId && hostOnline && hostSupportsInstall && h.can_install,
          );
          const canGuidedLogin = Boolean(
            hostId && hostOnline && h.provider && h.can_guided_login,
          );
          const providerIconKind: ProviderKind = h.provider ?? "acp";

          return (
            <div key={h.harness_id} className="flex flex-col gap-1.5 px-3.5 py-2.5">
              <div className="flex items-center justify-between gap-3">
                <div className="flex min-w-0 items-center gap-2.5">
                  <ProviderIcon provider={providerIconKind} className="size-[18px] shrink-0" />
                  <div className="min-w-0">
                    <div className="flex items-center gap-1.5">
                      <span className="text-foreground truncate text-[13px] font-medium">
                        {h.display_name}
                      </span>
                      {h.installed_version && isInstalled && (
                        <span className="text-muted-foreground font-mono text-[11px]">
                          v{h.installed_version.replace(/^v/i, "")}
                        </span>
                      )}
                      {h.managed_by_orbit && isInstalled && (
                        <Badge variant="outline" className="px-1.5 py-0 text-[10px]">
                          {t("onboarding.managedByOrbit")}
                        </Badge>
                      )}
                    </div>
                    {installing && activeJob?.stage_detail ? (
                      <div className="text-muted-foreground truncate text-[11px]">
                        {activeJob.stage_detail}
                        {typeof activeJob.progress_pct === "number"
                          ? ` (${activeJob.progress_pct}%)`
                          : ""}
                      </div>
                    ) : failedJob?.error ? (
                      <div className="text-signal-danger truncate text-[11px]">
                        {failedJob.error}
                      </div>
                    ) : !isInstalled && h.install_preview ? (
                      <div className="text-muted-foreground truncate font-mono text-[11px] opacity-80">
                        {h.install_preview}
                      </div>
                    ) : null}
                  </div>
                </div>

                <div className="flex shrink-0 items-center gap-1.5">
                  {installing ? (
                    <>
                      <Badge variant="secondary" className="gap-1.5 text-[11px] tabular-nums">
                        <OrbitSpinner size={11} />
                        <span>
                          {typeof activeJob?.progress_pct === "number"
                            ? `${activeJob.progress_pct}%`
                            : t("onboarding.installingCli")}
                        </span>
                      </Badge>
                      {activeJob && (
                        <Button
                          type="button"
                          size="xs"
                          variant="ghost"
                          className="size-6 p-0"
                          aria-label={t("common.cancel")}
                          onClick={() => void handleCancelInstall(activeJob.job_id)}
                        >
                          <X className="size-3.5" />
                        </Button>
                      )}
                    </>
                  ) : isInstalled ? (
                    authStatus === "authenticated" ? (
                      <Badge variant="success" className="gap-1 text-[11px]">
                        <Check className="size-3" />
                        <span>{t("onboarding.statusReady")}</span>
                      </Badge>
                    ) : authStatus === "unauthenticated" ? (
                      canGuidedLogin && h.provider ? (
                        <Button
                          type="button"
                          size="xs"
                          variant="default"
                          onClick={() =>
                            setLoginTarget({
                              provider: h.provider!,
                              displayName: h.display_name,
                            })
                          }
                        >
                          <KeyRound className="size-3" />
                          <span>{t("onboarding.signInCli")}</span>
                        </Button>
                      ) : h.login_hint ? (
                        <Button
                          type="button"
                          size="xs"
                          variant="outline"
                          onClick={() => void copyText(`login:${h.harness_id}`, h.login_hint!)}
                        >
                          {copiedKey === `login:${h.harness_id}` ? (
                            <Check className="size-3 text-signal-success" />
                          ) : (
                            <Copy className="size-3" />
                          )}
                          <span>{t("onboarding.copyLoginCmd")}</span>
                        </Button>
                      ) : (
                        <Badge variant="warning" className="text-[11px]">
                          {t("onboarding.statusLoginRequired")}
                        </Badge>
                      )
                    ) : (
                      <Badge variant="secondary" className="gap-1 text-[11px]">
                        <Check className="size-3 opacity-75" />
                        <span>{t("onboarding.statusInstalled")}</span>
                      </Badge>
                    )
                  ) : canOneClickInstall ? (
                    <Button
                      type="button"
                      size="xs"
                      variant="outline"
                      onClick={() => void handleInstall(h)}
                    >
                      <Download className="size-3" />
                      <span>{t("onboarding.installCli")}</span>
                    </Button>
                  ) : h.install_hint ? (
                    <Button
                      type="button"
                      size="xs"
                      variant="ghost"
                      title={h.install_hint}
                      onClick={() => void copyText(`install:${h.harness_id}`, h.install_hint!)}
                    >
                      {copiedKey === `install:${h.harness_id}` ? (
                        <Check className="size-3 text-signal-success" />
                      ) : (
                        <Terminal className="size-3" />
                      )}
                      <span>{t("onboarding.copyInstallCmd")}</span>
                    </Button>
                  ) : (
                    <Badge variant="outline" className="text-muted-foreground text-[11px]">
                      {t("onboarding.statusNotInstalled")}
                    </Badge>
                  )}
                </div>
              </div>

              {installing && typeof activeJob?.progress_pct === "number" && (
                <div className="bg-muted h-1 w-full overflow-hidden rounded-full">
                  <div
                    className="bg-action-primary-bg h-full rounded-full transition-[width] duration-200"
                    style={{ width: `${Math.min(100, Math.max(4, activeJob.progress_pct))}%` }}
                  />
                </div>
              )}
            </div>
          );
        })
      )}
    </div>
  );

  return (
    <div className="flex flex-col gap-2.5">
      <div className="flex items-center justify-between gap-2">
        <span className="text-muted-foreground text-[11.5px] font-medium tabular-nums">
          {t("onboarding.cliSummary", {
            ready: summary.ready,
            installed: summary.installed,
          })}
        </span>
        <Button
          type="button"
          size="xs"
          variant="ghost"
          disabled={loading}
          onClick={() => void fetchHarnesses({ forceRefresh: true })}
          className="text-muted-foreground hover:text-foreground h-6 px-2 text-[11.5px]"
        >
          <RefreshCw className={cn("size-3", loading && "animate-spin")} />
          <span>{t("common.refresh")}</span>
        </Button>
      </div>

      {variant === "welcome" ? (
        <ScrollArea className="max-h-[300px]">{rowsBody}</ScrollArea>
      ) : (
        rowsBody
      )}

      {extraRows.length > 0 && (
        <button
          type="button"
          onClick={() => setShowMore((prev) => !prev)}
          className="text-muted-foreground hover:text-foreground inline-flex cursor-pointer items-center gap-1 self-start text-[12px] transition-colors"
        >
          {showMore ? (
            <ChevronDown className="size-3.5" />
          ) : (
            <ChevronRight className="size-3.5" />
          )}
          <span>
            {showMore
              ? t("onboarding.hideMoreClis")
              : t("onboarding.showMoreClis", { count: extraRows.length })}
          </span>
        </button>
      )}

      {hostId && loginTarget && (
        <AccountLoginDialog
          open={Boolean(loginTarget)}
          onOpenChange={(nextOpen) => {
            if (!nextOpen) {
              setLoginTarget(null);
              void fetchHarnesses({ silent: true, forceRefresh: true });
            }
          }}
          hostId={hostId}
          provider={loginTarget.provider}
          onCompleted={() => {
            setLoginTarget(null);
            void fetchHarnesses({ silent: true, forceRefresh: true });
          }}
        />
      )}
    </div>
  );
});

/**
 * Inline 0-CLI Install Card shown directly on `NewSessionLaunchpad` whenever the active online
 * host has zero installed coding agent CLIs (so dismissing the Welcome Guide never strands a user).
 */
export const LaunchpadCliInstallCard = memo(function LaunchpadCliInstallCard({
  hostId,
}: {
  hostId: string;
}) {
  const { t } = useI18n();
  return (
    <div className="border-border-default bg-surface-raised mx-auto flex w-full max-w-[560px] flex-col gap-4 rounded-[14px] border p-5 shadow-xs">
      <div className="space-y-1">
        <h2 className="text-ink-primary text-[15px] font-semibold tracking-[-0.01em]">
          {t("onboarding.launchpadNoCliTitle")}
        </h2>
        <p className="text-ink-secondary text-[12.5px] leading-relaxed">
          {t("onboarding.launchpadNoCliDesc")}
        </p>
      </div>
      <CliSetupList hostId={hostId} variant="launchpad" />
    </div>
  );
});
