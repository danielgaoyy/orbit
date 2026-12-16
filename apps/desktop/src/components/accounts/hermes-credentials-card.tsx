import { memo } from "react";
import { Check, KeyRound, LogIn, Plus, Trash2 } from "lucide-react";
import { SettingCard, SettingGroup } from "@/components/settings/settings-primitives";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@/components/ui/overlays";
import { authStateI18nKey } from "@/lib/accounts";
import { useI18n } from "@/lib/i18n";
import type { ProviderAccountSlot } from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import {
  HERMES_LOGINS,
  groupHermesCredentialsByPool,
  type HermesLoginMethod,
} from "./hermes-models";

const OAUTH_LOGINS = HERMES_LOGINS.filter((m) => !m.key);
const API_KEY_LOGINS = HERMES_LOGINS.filter((m) => m.key);

export const HermesAddLoginMenu = memo(function HermesAddLoginMenu({
  onSelectMethod,
  disabled,
  size = "sm",
  variant = "outline",
  label,
}: {
  onSelectMethod: (method: HermesLoginMethod) => void;
  disabled?: boolean;
  size?: "xs" | "sm";
  variant?: "default" | "outline" | "ghost";
  label?: string;
}) {
  const { t } = useI18n();
  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <Button
          type="button"
          size={size}
          variant={variant}
          disabled={disabled}
          data-hermes-add-login="true"
        >
          <Plus data-icon="inline-start" />
          {label ?? t("usage.hermesSignInButton")}
        </Button>
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end" className="min-w-[216px]">
        <DropdownMenuLabel>OAuth</DropdownMenuLabel>
        {OAUTH_LOGINS.map((method) => (
          <DropdownMenuItem
            key={method.id}
            data-hermes-login-method={method.id}
            onSelect={() => onSelectMethod(method)}
          >
            <span className="truncate">{method.name}</span>
            <Badge variant="secondary" className="text-[10px]">
              OAuth
            </Badge>
          </DropdownMenuItem>
        ))}
        <DropdownMenuSeparator />
        <DropdownMenuLabel>API Key</DropdownMenuLabel>
        {API_KEY_LOGINS.map((method) => (
          <DropdownMenuItem
            key={method.id}
            data-hermes-login-method={method.id}
            onSelect={() => onSelectMethod(method)}
          >
            <span className="truncate">{method.name}</span>
            <Badge variant="outline" className="text-[10px]">
              API Key
            </Badge>
          </DropdownMenuItem>
        ))}
      </DropdownMenuContent>
    </DropdownMenu>
  );
});

export const HermesCredentialsSection = memo(function HermesCredentialsSection({
  slots,
  allowLogin,
  busy,
  onSelectLoginMethod,
  onSetActive,
  onRemove,
}: {
  slots: readonly ProviderAccountSlot[];
  allowLogin: boolean;
  busy: boolean;
  onSelectLoginMethod: (method: HermesLoginMethod) => void;
  onSetActive: (slotId: string) => void;
  onRemove: (slotId: string) => void;
}) {
  const { t } = useI18n();
  const groups = groupHermesCredentialsByPool(slots);

  return (
    <SettingGroup
      settingId="usage.hermesAccounts"
      title={t("usage.hermesAccounts")}
      action={
        allowLogin ? (
          <HermesAddLoginMenu
            size="sm"
            variant="default"
            disabled={busy}
            onSelectMethod={onSelectLoginMethod}
          />
        ) : undefined
      }
    >
      <SettingCard>
        <div className="text-ink-secondary px-4 py-2.5 text-[12px] leading-[1.45]">
          {t("usage.hermesAccountsDesc")}
        </div>
        {groups.length === 0 ? (
          <div className="text-ink-muted px-4 py-4 text-[13px] leading-[1.45]">
            {t("usage.hermesNoCredentials")}
          </div>
        ) : (
          groups.map((group) => (
            <div key={group.pool} className="divide-border-subtle/70 divide-y">
              <div className="bg-surface-recessed/40 flex items-center justify-between gap-2 px-4 py-1.5">
                <span className="text-ink-secondary text-[11px] font-medium">
                  {group.label}
                </span>
                <span className="text-ink-faint font-mono text-[11px] tabular-nums">
                  {group.credentials.length}
                </span>
              </div>
              {group.credentials.map((slot) => {
                const needsAuth =
                  slot.auth_state === "auth_required" || slot.auth_state === "unauthenticated";
                const authMethodLabel = slot.isolation_kind === "api_key" ? "API Key" : "OAuth";
                return (
                  <div
                    key={slot.slot_id}
                    data-hermes-credential-id={slot.slot_id}
                    className="flex flex-wrap items-center justify-between gap-2 px-4 py-2.5"
                  >
                    <div className="flex min-w-0 items-center gap-2">
                      <KeyRound className="text-ink-muted size-3.5 shrink-0" />
                      <span className="text-ink-primary truncate text-[13px] font-medium">
                        {slot.label}
                      </span>
                      <Badge variant="outline" className="shrink-0 text-[10px]">
                        {authMethodLabel}
                      </Badge>
                      {slot.is_default && (
                        <Badge variant="secondary" className="shrink-0 text-[10px]">
                          {t("usage.hermesActiveBadge")}
                        </Badge>
                      )}
                      <Badge
                        variant={
                          slot.auth_state === "ready"
                            ? "success"
                            : slot.auth_state === "exhausted" ||
                                slot.auth_state === "auth_required" ||
                                slot.auth_state === "cooldown"
                              ? "warning"
                              : "secondary"
                        }
                      >
                        {t(authStateI18nKey(slot.auth_state))}
                      </Badge>
                    </div>
                    <div className="flex shrink-0 items-center gap-1.5">
                      {needsAuth && allowLogin && group.loginMethod && (
                        <Button
                          type="button"
                          size="xs"
                          variant="default"
                          disabled={busy}
                          onClick={() => onSelectLoginMethod(group.loginMethod!)}
                        >
                          <LogIn data-icon="inline-start" />
                          {t("accounts.signInAction")}
                        </Button>
                      )}
                      {!slot.is_default && !needsAuth && (
                        <Button
                          type="button"
                          size="xs"
                          variant="outline"
                          disabled={busy}
                          onClick={() => onSetActive(slot.slot_id)}
                        >
                          {t("usage.hermesSwitchActive")}
                        </Button>
                      )}
                      <Button
                        type="button"
                        size="icon-xs"
                        variant="ghost"
                        disabled={busy}
                        aria-label={t("common.delete")}
                        onClick={() => onRemove(slot.slot_id)}
                      >
                        <Trash2 />
                      </Button>
                    </div>
                  </div>
                );
              })}
            </div>
          ))
        )}
      </SettingCard>
    </SettingGroup>
  );
});

export const HermesAccountsInlinePanel = memo(function HermesAccountsInlinePanel({
  slots,
  allowLogin,
  busy,
  onSelectLoginMethod,
  onSetActive,
  onRemove,
  onManageInSettings,
}: {
  slots: readonly ProviderAccountSlot[];
  allowLogin: boolean;
  busy: boolean;
  onSelectLoginMethod: (method: HermesLoginMethod) => void;
  onSetActive: (slotId: string) => void;
  onRemove: (slotId: string) => void;
  onManageInSettings?: () => void;
}) {
  const { t } = useI18n();
  const groups = groupHermesCredentialsByPool(slots);

  return (
    <div className="flex flex-col gap-2 px-1 py-0.5" data-hermes-accounts-panel="true">
      {groups.length > 0 ? (
        <div className="flex flex-col gap-1.5">
          {groups.map((group) => (
            <div key={group.pool} className="flex flex-col gap-0.5">
              <div className="text-ink-muted px-1.5 text-[10.5px] font-medium">
                {group.label}
              </div>
              {group.credentials.map((slot) => {
                const isActive = slot.is_default;
                const needsAuth =
                  slot.auth_state === "auth_required" || slot.auth_state === "unauthenticated";
                return (
                  <div
                    key={slot.slot_id}
                    data-hermes-inline-slot={slot.slot_id}
                    className={cn(
                      "flex min-h-[28px] items-center justify-between gap-1.5 rounded-[7px] px-1.5 py-1 transition-colors",
                      isActive ? "bg-accent/70" : "hover:bg-accent/50",
                    )}
                  >
                    <button
                      type="button"
                      disabled={busy || isActive || needsAuth}
                      onClick={() => onSetActive(slot.slot_id)}
                      className="flex min-w-0 flex-1 cursor-pointer items-center gap-1.5 text-left disabled:cursor-default"
                    >
                      <span
                        className={cn(
                          "min-w-0 truncate text-[12.5px]",
                          isActive ? "text-ink-primary font-medium" : "text-ink-secondary",
                        )}
                      >
                        {slot.label}
                      </span>
                      {slot.auth_state !== "ready" && (
                        <span className="text-signal-warning shrink-0 text-[10.5px]">
                          {t(authStateI18nKey(slot.auth_state))}
                        </span>
                      )}
                    </button>
                    <div className="flex shrink-0 items-center gap-1">
                      {isActive ? (
                        <Check className="text-ink-primary size-3.5 stroke-[1.9]" />
                      ) : !needsAuth ? (
                        <button
                          type="button"
                          disabled={busy}
                          onClick={() => onSetActive(slot.slot_id)}
                          className="text-ink-secondary hover:text-ink-primary hover:bg-accent cursor-pointer rounded-[5px] px-1.5 py-0.5 text-[11px] font-medium transition-colors disabled:opacity-50"
                        >
                          {t("usage.hermesSwitchActive")}
                        </button>
                      ) : null}
                      <button
                        type="button"
                        disabled={busy}
                        aria-label={t("common.delete")}
                        onClick={() => onRemove(slot.slot_id)}
                        className="text-ink-muted hover:text-signal-danger flex size-[20px] cursor-pointer items-center justify-center rounded-[5px] transition-colors disabled:opacity-50"
                      >
                        <Trash2 className="size-3" />
                      </button>
                    </div>
                  </div>
                );
              })}
            </div>
          ))}
        </div>
      ) : (
        <p className="text-ink-muted px-1.5 py-1 text-[11.5px] leading-[1.4]">
          {t("usage.hermesNoCredentials")}
        </p>
      )}

      {allowLogin && (
        <div className="border-border-subtle flex flex-col gap-0.5 border-t pt-1.5">
          <div className="text-ink-muted px-1.5 pb-0.5 text-[10.5px] font-medium">
            {t("settings.hermesAdd")}
          </div>
          {HERMES_LOGINS.map((method) => (
            <button
              key={method.id}
              type="button"
              disabled={busy}
              data-hermes-inline-add={method.id}
              onClick={() => onSelectLoginMethod(method)}
              className="text-ink-secondary hover:bg-accent/70 hover:text-ink-primary flex h-[27px] w-full cursor-pointer items-center justify-between gap-2 rounded-[7px] px-1.5 text-left text-[12.5px] transition-colors disabled:opacity-50"
            >
              <span className="flex min-w-0 items-center gap-1.5">
                <Plus className="text-ink-muted size-3 shrink-0" />
                <span className="truncate">{method.name}</span>
              </span>
              <span className="text-ink-faint shrink-0 text-[10.5px]">
                {method.key ? "API Key" : "OAuth"}
              </span>
            </button>
          ))}
        </div>
      )}

      {onManageInSettings && (
        <div className="border-border-subtle border-t pt-1">
          <button
            type="button"
            onClick={onManageInSettings}
            className="text-ink-muted hover:text-ink-primary hover:bg-accent/65 flex h-[26px] w-full cursor-pointer items-center rounded-[7px] px-1.5 text-left text-[12px] transition-colors"
          >
            {t("settings.hermesManageInUsage")}
          </button>
        </div>
      )}
    </div>
  );
});
