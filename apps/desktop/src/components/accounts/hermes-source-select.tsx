import { useEffect, useMemo, useState } from "react";
import type { AcpAgentSpec, ProviderMultiAccountCapability } from "@/lib/orbit-ipc";
import { Select } from "@/components/ui/select";
import { Button } from "@/components/ui/button";
import { useI18n } from "@/lib/i18n";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { AccountLoginDialog } from "./account-login-dialog";
import { HermesAddLoginMenu } from "./hermes-credentials-card";
import {
  formatHermesSourceLabel,
  hermesSources,
  isStandardHermesSpec,
  resolveHermesLoginMethods,
  type HermesLoginMethod,
} from "./hermes-models";

const EMPTY_ACCOUNT_CAPABILITIES: readonly ProviderMultiAccountCapability[] = [];

export function HermesSourceSelect({
  hostId,
  models,
  value,
  onChange,
  disabled,
  compact,
  spec,
}: {
  hostId: string;
  models: readonly { id: string }[];
  value: string;
  onChange: (source: string) => void;
  disabled?: boolean;
  compact?: boolean;
  spec?: AcpAgentSpec | null;
}) {
  const { t } = useI18n();
  const hostAccountCapabilities = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.account_capabilities ?? EMPTY_ACCOUNT_CAPABILITIES,
  );
  const loginMethods = useMemo(
    () => resolveHermesLoginMethods(hostAccountCapabilities),
    [hostAccountCapabilities],
  );
  const [login, setLogin] = useState<HermesLoginMethod>();
  const [added, setAdded] = useState("");
  const allowLogin = isStandardHermesSpec(spec);
  const sources = hermesSources(models, loginMethods);
  const loading = Boolean(added && added === value && !sources.some((s) => s.value === added));

  useEffect(() => {
    if (!added) return;
    const timer = window.setTimeout(() => setAdded(""), 30_000);
    return () => window.clearTimeout(timer);
  }, [added]);

  if (value && !sources.some((s) => s.value === value)) {
    sources.push({
      value,
      label: formatHermesSourceLabel(value, false, loginMethods),
      shortLabel: formatHermesSourceLabel(value, true, loginMethods),
    });
  }

  return (
    <>
      <div className="flex flex-wrap items-center gap-1.5">
        <Select
          size={compact ? "sm" : "default"}
          triggerClassName={compact ? "max-w-[180px]" : "max-w-[200px]"}
          ariaLabel={t("settings.hermesSource")}
          disabled={disabled}
          value={value}
          options={[
            { value: "", label: t("settings.hermesAll") },
            ...sources.map((s) => ({ value: s.value, label: s.label })),
          ]}
          onChange={onChange}
        />
        {allowLogin && (
          <HermesAddLoginMenu
            loginMethods={loginMethods}
            size={compact ? "xs" : "sm"}
            variant="outline"
            disabled={disabled}
            onSelectMethod={(method) => setLogin(method)}
          />
        )}
        {!compact && (
          <Button
            type="button"
            size="sm"
            variant="ghost"
            disabled={disabled}
            onClick={() => orbitActions.openSettings(`host:${hostId}:usage`)}
          >
            {t("usage.hermesManageAccounts")}
          </Button>
        )}
        {loading && (
          <span role="status" className="text-ink-muted px-1 text-[11px]">
            {t("settings.agentRefreshingModels")}
          </span>
        )}
      </div>
      {login && (
        <AccountLoginDialog
          open
          hostId={hostId}
          provider="acp"
          slotId={`hermes:${login.id}`}
          isolationKind={login.key ? "api_key" : "env_dir"}
          hermesProvider={login.name}
          onOpenChange={(open) => {
            if (!open) setLogin(undefined);
          }}
          onCompleted={() => {
            setAdded(login.id);
            onChange(login.id);
            setLogin(undefined);
          }}
        />
      )}
    </>
  );
}
