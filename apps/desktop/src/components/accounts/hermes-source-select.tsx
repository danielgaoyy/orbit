import { useEffect, useState } from "react";
import type { AcpAgentSpec } from "@/lib/orbit-ipc";
import { Select } from "@/components/ui/select";
import { useI18n } from "@/lib/i18n";
import { AccountLoginDialog } from "./account-login-dialog";
import { HERMES_LOGINS, hermesSources } from "./hermes-models";

export function HermesSourceSelect({
  hostId, models, value, onChange, disabled, compact, spec,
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
  const [login, setLogin] = useState<(typeof HERMES_LOGINS)[number]>();
  const [added, setAdded] = useState("");
  const allowLogin = spec?.command === "hermes" && spec.args.length === 1 && spec.args[0] === "acp"
    && Object.keys(spec.env ?? {}).length === 0;
  const sources = hermesSources(models);
  const loading = added && added === value && !sources.some((s) => s.value === added);
  useEffect(() => {
    if (!added) return;
    const timer = window.setTimeout(() => setAdded(""), 30_000);
    return () => window.clearTimeout(timer);
  }, [added]);
  if (value && !sources.some((s) => s.value === value)) {
    sources.push({ value, label: HERMES_LOGINS.find((s) => s.id === value)?.name ?? value });
  }
  return (
    <>
      <Select
        size={compact ? "sm" : "default"}
        triggerClassName={compact ? "mx-1 max-w-[210px]" : "max-w-[240px]"}
        ariaLabel={t("settings.hermesSource")}
        disabled={disabled}
        value={value}
        options={[
          { value: "", label: t("settings.hermesAll") },
          ...sources,
          ...(allowLogin ? HERMES_LOGINS.map((method) => ({
            group: t("settings.hermesAdd"),
            value: `add:${method.id}`,
            label: method.name,
            badge: method.key ? "API Key" : "OAuth",
          })) : []),
        ]}
        onChange={(next) => {
          const method = HERMES_LOGINS.find((item) => next === `add:${item.id}`);
          if (method) setLogin(method);
          else onChange(next);
        }}
      />
      {loading && <span role="status" className="text-ink-muted px-2 text-[11px]">{t("settings.agentRefreshingModels")}</span>}
      {login && (
        <AccountLoginDialog
          open
          hostId={hostId}
          provider="acp"
          slotId={`hermes:${login.id}`}
          isolationKind={login.key ? "api_key" : "env_dir"}
          hermesProvider={login.name}
          onOpenChange={(open) => { if (!open) setLogin(undefined); }}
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
