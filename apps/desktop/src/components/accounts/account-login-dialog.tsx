import { memo, useCallback, useEffect, useRef, useState } from "react";
import {
  AlertTriangle,
  Check,
  CheckCircle2,
  Copy,
  ExternalLink,
  RefreshCw,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { ProviderIcon } from "@/components/ui/provider-icons";
import { useI18n } from "@/lib/i18n";
import {
  type AccountIsolationKind,
  type AccountLoginSession,
  type ProviderKind,
  formatProviderLabel,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import {
  isRemoteLoopbackManualFallback,
  shouldAutoOpenLoginUrl,
} from "./account-login-helpers";

export interface AccountLoginDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  hostId: string;
  provider: ProviderKind;
  slotId?: string | null;
  hermesProvider?: string;
  isolationKind?: AccountIsolationKind | null;
  /** When provided, automatically switches this conversation to the newly signed-in account. */
  autoSwitchAgentId?: string | null;
  /** Whether switching after a mid-turn pause should resume manually. */
  resumePartialTurn?: boolean;
  onCompleted?: (session: AccountLoginSession) => void;
}

const EMPTY_LOGINS: readonly AccountLoginSession[] = [];

export const AccountLoginDialog = memo(function AccountLoginDialog({
  open,
  onOpenChange,
  hostId,
  provider,
  slotId = null,
  hermesProvider,
  isolationKind = null,
  autoSwitchAgentId = null,
  resumePartialTurn = false,
  onCompleted,
}: AccountLoginDialogProps) {
  const { t } = useI18n();
  const keyLogin = Boolean(hermesProvider && isolationKind === "api_key");
  const hostName = useOrbitSelector((s) => s.fleet.hosts.find((h) => h.host_id === hostId)?.display_name ?? hostId);
  const [keySent, setKeySent] = useState(false);
  const attempt = useRef(0);
  const isLocalHost = useOrbitSelector((s) => {
    const h = s.fleet?.hosts.find((item) => item.host_id === hostId);
    if (h) return Boolean(h.is_local);
    return Boolean(s.hostDetails[hostId]?.host?.is_local);
  });
  const activeLogins = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.active_account_logins ?? EMPTY_LOGINS,
  );

  const [sessionId, setSessionId] = useState<string | null>(null);
  const [localSession, setLocalSession] = useState<AccountLoginSession | null>(null);
  const [startError, setStartError] = useState<string | null>(null);
  const [codeDraft, setCodeDraft] = useState("");
  const [submittingCode, setSubmittingCode] = useState(false);
  const [switchingAfterLogin, setSwitchingAfterLogin] = useState(false);
  const [copiedKey, setCopiedKey] = useState<"url" | "code" | null>(null);

  const openedUrlRef = useRef<string | null>(null);
  const handledCompletionRef = useRef<string | null>(null);
  const mountedRef = useRef(true);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  const liveSession =
    (sessionId ? activeLogins.find((s) => s.session_id === sessionId) : null) ?? localSession;
  const pendingHermes = useRef<string | null>(null);
  useEffect(() => {
    pendingHermes.current = hermesProvider && liveSession &&
      (liveSession.status === "starting" || liveSession.status === "waiting_for_browser")
      ? liveSession.session_id : null;
  }, [hermesProvider, liveSession]);
  useEffect(() => () => {
    if (pendingHermes.current) {
      void orbitIpc.cancelAccountSlotLogin(hostId, pendingHermes.current).catch(() => null);
      pendingHermes.current = null;
    }
  }, [hostId]);

  const beginLogin = useCallback(async () => {
    const request = ++attempt.current;
    setKeySent(false);
    setStartError(null);
    setLocalSession(null);
    setSessionId(null);
    setCodeDraft("");
    setSwitchingAfterLogin(false);
    openedUrlRef.current = null;
    handledCompletionRef.current = null;

    try {
      const started = await orbitIpc.startAccountSlotLogin(hostId, provider, {
        slotId,
        isolationKind,
        remoteMode: !isLocalHost,
      });
      if (!mountedRef.current || request !== attempt.current) {
        if (started && (started.status === "starting" || started.status === "waiting_for_browser")) {
          void orbitIpc.cancelAccountSlotLogin(hostId, started.session_id).catch(() => null);
        }
        return;
      }
      if (!started) {
        setStartError(t("accounts.loginRetry"));
        return;
      }
      setSessionId(started.session_id);
      setLocalSession(started);
    } catch (err) {
      if (!mountedRef.current || request !== attempt.current) return;
      setStartError(String(err));
    }
  }, [hostId, isLocalHost, isolationKind, provider, slotId, t]);

  // Auto-start guided login immediately when the dialog opens — zero extra clicks or forms.
  useEffect(() => {
    if (!open) {
      setSessionId(null);
      setLocalSession(null);
      setStartError(null);
      setCodeDraft("");
      setSwitchingAfterLogin(false);
      openedUrlRef.current = null;
      handledCompletionRef.current = null;
      return;
    }
    // Defer one microtask so StrictMode setup/cleanup cannot launch two sign-ins.
    let cancelled = false;
    queueMicrotask(() => { if (!cancelled) void beginLogin(); });
    return () => { cancelled = true; attempt.current++; };
  }, [open, beginLogin]);

  const status = liveSession?.status ?? (startError ? "failed" : "starting");
  const isWaiting = status === "starting" || status === "waiting_for_browser";
  const remoteLoopbackManual = isRemoteLoopbackManualFallback(liveSession, isLocalHost);

  // Auto-open the browser once as soon as the daemon captures the OAuth URL,
  // except when falling back to manual remote loopback callback paste.
  useEffect(() => {
    if (!open || !isWaiting || !liveSession?.auth_url) return;
    if (!shouldAutoOpenLoginUrl(liveSession, isLocalHost)) return;
    if (openedUrlRef.current === liveSession.auth_url) return;
    openedUrlRef.current = liveSession.auth_url;
    void orbitIpc.openExternalBrowserUrl(liveSession.auth_url).catch(() => {
      // User can still click "Open browser sign-in" or copy the link manually.
    });
  }, [isLocalHost, isWaiting, liveSession, open]);

  // Refresh slots/quotas and optionally auto-switch the exhausted conversation upon completion.
  useEffect(() => {
    if (!open || !liveSession || liveSession.status !== "completed") return;
    if (handledCompletionRef.current === liveSession.session_id) return;
    handledCompletionRef.current = liveSession.session_id;

    if (hermesProvider) {
      onCompleted?.(liveSession);
      return;
    }
    const finish = async () => {
      const accountLabel = liveSession.account_email ?? liveSession.slot_id;
      void orbitIpc.listAccountSlots(hostId).catch(() => null);
      void orbitIpc.refreshQuotas(hostId).catch(() => null);

      if (autoSwitchAgentId) {
        setSwitchingAfterLogin(true);
        try {
          const res = await orbitIpc.switchConversationAccount(
            hostId,
            autoSwitchAgentId,
            liveSession.slot_id,
            resumePartialTurn,
          );
          if (res?.deferred) {
            orbitActions.showToast(t("accounts.switchDeferredToast", { label: accountLabel }));
          } else if (res?.transfer_tier === "tier2_tail_handoff") {
            orbitActions.showToast(t("accounts.switchedRestoredToast", { label: accountLabel }));
          } else {
            orbitActions.showToast(t("accounts.switchedToast", { label: accountLabel }));
          }
          onCompleted?.(liveSession);
          if (mountedRef.current) {
            onOpenChange(false);
          }
          return;
        } catch (err) {
          orbitActions.showToast(String(err));
        } finally {
          if (mountedRef.current) {
            setSwitchingAfterLogin(false);
          }
        }
      }
      onCompleted?.(liveSession);
    };

    void finish();
  }, [autoSwitchAgentId, hermesProvider, hostId, liveSession, onCompleted, onOpenChange, open, resumePartialTurn, t]);

  const handleCloseChange = useCallback(
    (nextOpen: boolean) => {
      if (!nextOpen && liveSession) {
        const activeStatus = liveSession.status;
        if (activeStatus === "starting" || activeStatus === "waiting_for_browser") {
          pendingHermes.current = null;
          void orbitIpc.cancelAccountSlotLogin(hostId, liveSession.session_id).catch(() => null);
        }
      }
      onOpenChange(nextOpen);
    },
    [hostId, liveSession, onOpenChange],
  );

  const handleSubmitCode = useCallback(async () => {
    const trimmed = codeDraft.trim();
    if (!trimmed || !liveSession || submittingCode) return;
    setSubmittingCode(true);
    try {
      const updated = await orbitIpc.submitAccountSlotLoginCode(
        hostId,
        liveSession.session_id,
        trimmed,
      );
      if (updated && mountedRef.current) {
        setLocalSession(updated);
        if (keyLogin) setKeySent(true);
        setCodeDraft("");
      }
    } catch (err) {
      if (mountedRef.current) orbitActions.showToast(String(err));
    } finally {
      if (mountedRef.current) setSubmittingCode(false);
    }
  }, [codeDraft, hostId, keyLogin, liveSession, submittingCode]);

  const copyText = useCallback(
    async (kind: "url" | "code", value: string) => {
      try {
        await navigator.clipboard.writeText(value);
        setCopiedKey(kind);
        orbitActions.showToast(
          kind === "code" ? t("accounts.loginCopiedCode") : t("accounts.loginCopiedLink"),
        );
        window.setTimeout(() => {
          if (mountedRef.current) setCopiedKey((prev) => (prev === kind ? null : prev));
        }, 1600);
      } catch {
        // Ignore clipboard errors in non-secure contexts
      }
    },
    [t],
  );

  const providerName = hermesProvider ? `Hermes · ${hermesProvider}` : formatProviderLabel(provider);

  return (
    <Dialog open={open} onOpenChange={handleCloseChange}>
      <DialogContent className="max-w-[440px] gap-4 p-5" closeDisabled={switchingAfterLogin}>
        <DialogHeader className="gap-1 pr-6">
          <DialogTitle className="flex items-center gap-2 text-[17px]">
            <ProviderIcon provider={provider} className="size-[17px] shrink-0" />
            <span>{t("accounts.loginDialogTitle", { provider: providerName })}</span>
          </DialogTitle>
          <DialogDescription className="text-[13px] leading-[1.45]">
            {hermesProvider ? t("settings.hermesLoginHint", { host: hostName }) : t("accounts.loginDialogDesc")}
          </DialogDescription>
        </DialogHeader>

        {keyLogin && isWaiting && liveSession?.needs_code_input && !keySent && (
          <form className="flex items-center gap-2" onSubmit={(event) => {
            event.preventDefault();
            void handleSubmitCode();
          }}>
            <Input autoFocus type="password" autoComplete="off" spellCheck={false} aria-label="API Key"
              placeholder="API Key" value={codeDraft} disabled={submittingCode}
              onChange={(event) => setCodeDraft(event.target.value)} />
            <Button type="submit" size="sm" disabled={submittingCode || !codeDraft.trim()}>
              {submittingCode && <OrbitSpinner size={12} />}
              {t("common.save")}
            </Button>
          </form>
        )}

        {status === "starting" && (!keyLogin || keySent || !liveSession) && !liveSession?.auth_url && !liveSession?.device_code && (
          <div className="bg-surface-recessed border-border-subtle flex items-center gap-2.5 rounded-xl border px-3.5 py-3 text-[13px]">
            <OrbitSpinner size={14} className="shrink-0" />
            <span className="text-ink-secondary">{t(hermesProvider ? "common.loading" : "accounts.loginStepStarting")}</span>
          </div>
        )}

        {isWaiting && (liveSession?.auth_url || liveSession?.device_code) && (
          <div className="flex flex-col gap-3">
            <div className="bg-surface-recessed border-border-subtle flex flex-col gap-2 rounded-xl border p-3.5">
              <div className="flex items-start gap-2">
                <span className="flex h-[1lh] shrink-0 items-center">
                  <OrbitSpinner size={13} />
                </span>
                <div className="min-w-0 flex-1">
                  <div className="text-ink-primary text-[13px] font-medium">
                    {t("accounts.loginStepBrowserTitle")}
                  </div>
                  <p className="text-ink-secondary mt-1 text-[12px] leading-[1.45] text-pretty">
                    {remoteLoopbackManual
                      ? t("accounts.loginRemoteLoopbackTip", { host: hostName })
                      : hermesProvider && liveSession?.needs_code_input && liveSession.detail
                        ? liveSession.detail
                        : t(hermesProvider ? "accounts.loginWaiting" : "accounts.loginStepBrowserTip")}
                  </p>
                </div>
              </div>

              {liveSession?.device_code && (
                <div className="bg-surface-raised border-border-default mt-1 flex items-center justify-between gap-2 rounded-lg border px-3 py-2.5">
                  <div className="min-w-0">
                    <div className="text-ink-muted text-[11px]">
                      {t("accounts.loginDeviceCodeLabel")}
                    </div>
                    <div className="text-ink-primary mt-0.5 font-mono text-[19px] font-semibold tracking-[0.14em] tabular-nums select-all">
                      {liveSession.device_code}
                    </div>
                  </div>
                  <Button
                    type="button"
                    size="xs"
                    variant="outline"
                    onClick={() => void copyText("code", liveSession.device_code ?? "")}
                  >
                    {copiedKey === "code" ? (
                      <Check data-icon="inline-start" className="text-signal-success" />
                    ) : (
                      <Copy data-icon="inline-start" />
                    )}
                    {t("accounts.loginCopyCode")}
                  </Button>
                </div>
              )}

              {liveSession?.auth_url && (
                <div className="mt-1 flex flex-wrap items-center gap-2">
                  <Button
                    type="button"
                    size="sm"
                    variant="default"
                    onClick={() => void orbitIpc.openExternalBrowserUrl(liveSession.auth_url ?? "")}
                  >
                    <ExternalLink data-icon="inline-start" />
                    {t("accounts.loginOpenBrowser")}
                  </Button>
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    onClick={() => void copyText("url", liveSession.auth_url ?? "")}
                  >
                    {copiedKey === "url" ? (
                      <Check data-icon="inline-start" className="text-signal-success" />
                    ) : (
                      <Copy data-icon="inline-start" />
                    )}
                    {t("accounts.loginCopyLink")}
                  </Button>
                </div>
              )}
            </div>

            {liveSession?.needs_code_input && (
              <form
                className="flex items-center gap-2"
                onSubmit={(e) => {
                  e.preventDefault();
                  void handleSubmitCode();
                }}
              >
                <Input
                  value={codeDraft}
                  onChange={(e) => setCodeDraft(e.target.value)}
                  placeholder={t("accounts.loginCodePlaceholder")}
                  className="min-w-0 flex-1 text-[13px]"
                  autoFocus
                />
                <Button
                  type="submit"
                  size="sm"
                  disabled={submittingCode || !codeDraft.trim()}
                >
                  {submittingCode && <OrbitSpinner size={12} />}
                  {t("accounts.loginSubmitCode")}
                </Button>
              </form>
            )}

            {!hermesProvider && <p className="text-ink-muted text-[11px]">{t("accounts.loginWaiting")}</p>}
          </div>
        )}

        {status === "completed" && (
          <div className="border-signal-success-border bg-signal-success-bg/60 flex items-start gap-2.5 rounded-xl border px-3.5 py-3 text-[13px]">
            <span className="flex h-[1lh] shrink-0 items-center">
              {switchingAfterLogin ? (
                <OrbitSpinner size={14} />
              ) : (
                <CheckCircle2 className="text-signal-success size-[15px]" />
              )}
            </span>
            <div className="min-w-0 flex-1">
              <div className="text-ink-primary font-medium">
                {liveSession?.account_email
                  ? t("accounts.loginCompleted", { account: liveSession.account_email })
                  : t("accounts.loginCompletedGeneric")}
              </div>
              {switchingAfterLogin && (
                <p className="text-ink-secondary mt-0.5 text-[12px]">
                  {t("accounts.loginSwitchingNow", {
                    account: liveSession?.account_email ?? liveSession?.slot_id ?? "",
                  })}
                </p>
              )}
            </div>
          </div>
        )}

        {status === "duplicate_account" && (
          <div className="border-signal-warning-border bg-signal-warning-bg flex items-start gap-2.5 rounded-xl border px-3.5 py-3 text-[13px]">
            <span className="flex h-[1lh] shrink-0 items-center">
              <AlertTriangle className="text-signal-warning size-[15px]" />
            </span>
            <div className="min-w-0 flex-1">
              <div className="text-ink-primary font-medium">
                {t("accounts.loginDuplicateTitle")}
              </div>
              <p className="text-ink-secondary mt-0.5 text-[12px] leading-[1.45] text-pretty">
                {t("accounts.loginDuplicateDesc", {
                  account: liveSession?.account_email ?? providerName,
                })}
              </p>
            </div>
          </div>
        )}

        {status === "failed" && (
          <div className="border-signal-danger-border bg-signal-danger-bg flex items-start gap-2.5 rounded-xl border px-3.5 py-3 text-[13px]">
            <span className="flex h-[1lh] shrink-0 items-center">
              <AlertTriangle className="text-signal-danger size-[15px]" />
            </span>
            <div className="text-ink-primary min-w-0 flex-1 text-[13px] leading-[1.45] break-words">
              {startError ?? liveSession?.error ?? liveSession?.detail ?? t("accounts.loginRetry")}
            </div>
          </div>
        )}

        <DialogFooter className="gap-2">
          {status === "duplicate_account" && (
            <Button type="button" size="sm" variant="default" onClick={() => void beginLogin()}>
              <RefreshCw data-icon="inline-start" />
              {t("accounts.loginRetryAnother")}
            </Button>
          )}
          {status === "failed" && (
            <Button type="button" size="sm" variant="default" onClick={() => void beginLogin()}>
              <RefreshCw data-icon="inline-start" />
              {t("accounts.loginRetry")}
            </Button>
          )}
          {status === "completed" && !switchingAfterLogin ? (
            <Button type="button" size="sm" variant="default" onClick={() => onOpenChange(false)}>
              {t("accounts.loginDone")}
            </Button>
          ) : (
            <Button
              type="button"
              size="sm"
              variant="ghost"
              disabled={switchingAfterLogin}
              onClick={() => handleCloseChange(false)}
            >
              {t("common.cancel")}
            </Button>
          )}
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
});
