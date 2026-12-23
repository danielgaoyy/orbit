import { useMemo, useState } from "react";
import { Check, Laptop, Plus, RefreshCw } from "lucide-react";
import { CliSetupList } from "@/components/onboarding/cli-setup-card";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog-tabs";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { useI18n } from "@/lib/i18n";
import { orbitIpc } from "@/lib/orbit-ipc";
import { isLocalHostCard } from "@/lib/projects";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

export function OnboardingGuide() {
  const open = useOrbitSelector((s) => s.onboardingOpen);

  return (
    <Dialog
      open={open}
      onOpenChange={(nextOpen) => {
        if (!nextOpen) {
          orbitActions.closeOnboardingGuide(true);
        }
      }}
    >
      <DialogContent className="max-w-[520px] gap-0 overflow-hidden p-0">
        {open && <OnboardingGuideBody />}
      </DialogContent>
    </Dialog>
  );
}

/**
 * Minimalist 1-step Welcome Guide:
 * - Local engine auto-connects silently in the background (only shows Retry if failed/opted-out)
 * - Live one-click CLI install & guided sign-in via shared `CliSetupList`
 * - One-click jump into coding (`Start coding`) or optional remote host setup
 */
function OnboardingGuideBody() {
  const { t } = useI18n();
  const fleet = useOrbitSelector((s) => s.fleet);
  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  const [retryingLocal, setRetryingLocal] = useState(false);

  const localHost = useMemo(
    () => fleet.hosts.find((h) => isLocalHostCard(h)) ?? null,
    [fleet.hosts],
  );
  const activeHost = useMemo(() => {
    return (
      fleet.hosts.find((h) => h.host_id === selectedHostId) ??
      localHost ??
      fleet.hosts[0] ??
      null
    );
  }, [fleet.hosts, selectedHostId, localHost]);

  const localOnline = Boolean(localHost?.connection_state.startsWith("online"));
  const bootstrap = fleet.local_bootstrap;
  const bootstrapStage = bootstrap?.stage ?? "idle";
  const bootstrapFailed = !localOnline && bootstrapStage === "failed";
  const bootstrapOptedOut = !localOnline && Boolean(bootstrap?.opted_out);
  const bootstrapInFlight =
    !localOnline &&
    !bootstrapFailed &&
    !bootstrapOptedOut &&
    (bootstrapStage === "installing_runtime" ||
      bootstrapStage === "starting_daemon" ||
      bootstrapStage === "connecting" ||
      (localHost !== null && localHost.connection_state.startsWith("connecting")));

  const statusText = localOnline
    ? t("onboarding.localReady")
    : bootstrapFailed
      ? t("onboarding.localFailed")
      : bootstrapOptedOut
        ? t("onboarding.localOptedOut")
        : bootstrapStage === "installing_runtime"
          ? t("onboarding.localInstalling")
          : bootstrapStage === "connecting"
            ? t("onboarding.localConnecting")
            : t("onboarding.localStarting");

  const handleRetryLocal = async () => {
    setRetryingLocal(true);
    try {
      await orbitIpc.retryLocalBootstrap();
      await orbitActions.reloadFleetAndHosts(false);
    } finally {
      window.setTimeout(() => setRetryingLocal(false), 400);
    }
  };

  const handleAddRemoteHost = () => {
    orbitActions.closeOnboardingGuide(true);
    orbitActions.openSettings("add_host");
  };

  const handleStartCoding = () => {
    orbitActions.closeOnboardingGuide(true);
    orbitActions.startNewThreadDraft();
  };

  return (
    <div className="flex flex-col">
      <div className="border-border border-b px-6 pt-5 pb-4">
        <DialogHeader className="gap-1 pr-6">
          <DialogTitle className="text-[16px] font-semibold tracking-[-0.015em]">
            {t("onboarding.title")}
          </DialogTitle>
          <DialogDescription className="text-[12.5px]">
            {t("onboarding.welcomeMinimalSubtitle")}
          </DialogDescription>
        </DialogHeader>

        {/* Quiet local engine status pill — zero manual "Connect" ceremony unless failed/opted-out */}
        <div className="border-border/80 bg-muted/40 mt-3.5 flex items-center justify-between gap-2.5 rounded-[10px] border px-3 py-2">
          <div className="flex min-w-0 items-center gap-2 text-[12.5px]">
            {localOnline ? (
              <span className="bg-signal-success/15 text-signal-success inline-flex size-5 shrink-0 items-center justify-center rounded-full">
                <Check className="size-3 stroke-[2.2]" />
              </span>
            ) : bootstrapInFlight || retryingLocal ? (
              <OrbitSpinner size={14} className="size-[14px] shrink-0" />
            ) : (
              <Laptop className="text-muted-foreground size-4 shrink-0" />
            )}
            <div className="min-w-0">
              <div className="text-foreground truncate font-medium">{statusText}</div>
              {bootstrapFailed && bootstrap?.error && (
                <div className="text-signal-danger truncate text-[11px]">
                  {bootstrap.error}
                </div>
              )}
            </div>
          </div>

          {(bootstrapFailed || bootstrapOptedOut) && (
            <Button
              type="button"
              size="xs"
              variant="outline"
              disabled={retryingLocal}
              onClick={() => void handleRetryLocal()}
            >
              <RefreshCw className="size-3" />
              <span>
                {bootstrapOptedOut
                  ? t("onboarding.connectThisMachine")
                  : t("onboarding.retryLocal")}
              </span>
            </Button>
          )}
        </div>
      </div>

      <div className="px-6 py-4">
        <CliSetupList hostId={activeHost?.host_id ?? null} variant="welcome" />
      </div>

      <div className="border-border flex items-center justify-between gap-2 border-t px-6 py-3.5">
        <Button
          type="button"
          variant="ghost"
          size="sm"
          onClick={handleAddRemoteHost}
          className="text-muted-foreground hover:text-foreground h-[32px] text-[12.5px]"
        >
          <Plus className="size-3.5" />
          <span>{t("onboarding.addRemoteHost")}</span>
        </Button>

        <Button
          type="button"
          size="sm"
          onClick={handleStartCoding}
          className="h-[32px] px-4 text-[12.5px]"
        >
          {t("onboarding.startCoding")}
        </Button>
      </div>
    </div>
  );
}
