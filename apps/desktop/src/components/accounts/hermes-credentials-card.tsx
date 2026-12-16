import { memo, useMemo, useState } from "react";
import { Check, KeyRound, LogIn, Plus, Search, Trash2 } from "lucide-react";
import { SettingCard, SettingGroup } from "@/components/settings/settings-primitives";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ScrollArea } from "@/components/ui/scroll-area";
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

function partitionMethods(
  methods: readonly HermesLoginMethod[],
  query: string,
): {
  oauth: HermesLoginMethod[];
  custom: HermesLoginMethod[];
  apiKey: HermesLoginMethod[];
} {
  const q = query.trim().toLowerCase();
  const filtered = q
    ? methods.filter((m) => {
        const kindTag = m.key ? "api key" : "oauth";
        return (
          m.name.toLowerCase().includes(q) ||
          m.shortName.toLowerCase().includes(q) ||
          m.id.toLowerCase().includes(q) ||
          (m.requiresPlugin ?? "").toLowerCase().includes(q) ||
          kindTag.includes(q)
        );
      })
    : methods;
  const oauth: HermesLoginMethod[] = [];
  const custom: HermesLoginMethod[] = [];
  const apiKey: HermesLoginMethod[] = [];
  for (const m of filtered) {
    if (!m.key) oauth.push(m);
    else if (m.isCustom) custom.push(m);
    else apiKey.push(m);
  }
  return { oauth, custom, apiKey };
}

export const HermesAddLoginMenu = memo(function HermesAddLoginMenu({
  loginMethods = HERMES_LOGINS,
  onSelectMethod,
  disabled,
  size = "sm",
  variant = "outline",
  label,
}: {
  loginMethods?: readonly HermesLoginMethod[];
  onSelectMethod: (method: HermesLoginMethod) => void;
  disabled?: boolean;
  size?: "xs" | "sm";
  variant?: "default" | "outline" | "ghost";
  label?: string;
}) {
  const { t } = useI18n();
  const [query, setQuery] = useState("");
  const effectiveMethods = loginMethods.length > 0 ? loginMethods : HERMES_LOGINS;
  const { oauth, custom, apiKey } = useMemo(
    () => partitionMethods(effectiveMethods, query),
    [effectiveMethods, query],
  );
  const hasAny = oauth.length > 0 || custom.length > 0 || apiKey.length > 0;
  const showSearch = effectiveMethods.length > 8;

  return (
    <DropdownMenu onOpenChange={(open) => { if (!open) setQuery(""); }}>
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
      <DropdownMenuContent align="end" className="w-[272px] p-1">
        {showSearch && (
          <div className="px-1.5 pt-1 pb-1.5">
            <div className="bg-surface-recessed border-border-subtle flex h-[28px] items-center gap-1.5 rounded-[7px] border px-2">
              <Search className="text-ink-faint size-3 shrink-0" />
              <input
                type="text"
                value={query}
                onChange={(e) => setQuery(e.target.value)}
                onKeyDown={(e) => e.stopPropagation()}
                onClick={(e) => e.stopPropagation()}
                placeholder={t("usage.hermesSearchProviders")}
                className="text-ink-primary placeholder:text-ink-faint min-w-0 flex-1 bg-transparent text-[12px] outline-none"
              />
            </div>
          </div>
        )}
        <ScrollArea className="max-h-[320px]" viewportClassName="max-h-[320px]">
          {!hasAny ? (
            <div className="text-ink-muted px-2.5 py-3 text-center text-[12px]">
              {t("usage.hermesNoMatchingProviders")}
            </div>
          ) : (
            <>
              {oauth.length > 0 && (
                <>
                  <DropdownMenuLabel>OAuth</DropdownMenuLabel>
                  {oauth.map((method) => (
                    <DropdownMenuItem
                      key={`${method.id}:oauth`}
                      data-hermes-login-method={method.id}
                      onSelect={() => onSelectMethod(method)}
                    >
                      <span className="min-w-0 flex-1 truncate">{method.name}</span>
                      <span className="flex shrink-0 items-center gap-1">
                        {method.requiresPlugin && (
                          <Badge variant="outline" className="text-[10px]">
                            {t("usage.hermesPluginAutoInstall")}
                          </Badge>
                        )}
                        <Badge variant="secondary" className="text-[10px]">
                          OAuth
                        </Badge>
                      </span>
                    </DropdownMenuItem>
                  ))}
                </>
              )}
              {custom.length > 0 && (
                <>
                  {oauth.length > 0 && <DropdownMenuSeparator />}
                  <DropdownMenuLabel>{t("usage.hermesCustomEndpoints")}</DropdownMenuLabel>
                  {custom.map((method) => (
                    <DropdownMenuItem
                      key={`${method.id}:custom`}
                      data-hermes-login-method={method.id}
                      onSelect={() => onSelectMethod(method)}
                    >
                      <span className="min-w-0 flex-1 truncate">{method.name}</span>
                      <Badge variant="outline" className="shrink-0 text-[10px]">
                        API Key
                      </Badge>
                    </DropdownMenuItem>
                  ))}
                </>
              )}
              {apiKey.length > 0 && (
                <>
                  {(oauth.length > 0 || custom.length > 0) && <DropdownMenuSeparator />}
                  <DropdownMenuLabel>API Key</DropdownMenuLabel>
                  {apiKey.map((method) => (
                    <DropdownMenuItem
                      key={`${method.id}:key`}
                      data-hermes-login-method={method.id}
                      onSelect={() => onSelectMethod(method)}
                    >
                      <span className="min-w-0 flex-1 truncate">{method.name}</span>
                      <span className="flex shrink-0 items-center gap-1">
                        {method.requiresPlugin && (
                          <Badge variant="outline" className="text-[10px]">
                            {t("usage.hermesPluginAutoInstall")}
                          </Badge>
                        )}
                        <Badge variant="outline" className="text-[10px]">
                          API Key
                        </Badge>
                      </span>
                    </DropdownMenuItem>
                  ))}
                </>
              )}
            </>
          )}
        </ScrollArea>
      </DropdownMenuContent>
    </DropdownMenu>
  );
});

export const HermesCredentialsSection = memo(function HermesCredentialsSection({
  slots,
  loginMethods = HERMES_LOGINS,
  allowLogin,
  busy,
  onSelectLoginMethod,
  onSetActive,
  onRemove,
}: {
  slots: readonly ProviderAccountSlot[];
  loginMethods?: readonly HermesLoginMethod[];
  allowLogin: boolean;
  busy: boolean;
  onSelectLoginMethod: (method: HermesLoginMethod) => void;
  onSetActive: (slotId: string) => void;
  onRemove: (slotId: string) => void;
}) {
  const { t } = useI18n();
  const effectiveMethods = loginMethods.length > 0 ? loginMethods : HERMES_LOGINS;
  const groups = useMemo(
    () => groupHermesCredentialsByPool(slots, effectiveMethods),
    [slots, effectiveMethods],
  );

  return (
    <SettingGroup
      settingId="usage.hermesAccounts"
      title={t("usage.hermesAccounts")}
      action={
        allowLogin ? (
          <HermesAddLoginMenu
            loginMethods={effectiveMethods}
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
  loginMethods = HERMES_LOGINS,
  allowLogin,
  busy,
  onSelectLoginMethod,
  onSetActive,
  onRemove,
  onManageInSettings,
}: {
  slots: readonly ProviderAccountSlot[];
  loginMethods?: readonly HermesLoginMethod[];
  allowLogin: boolean;
  busy: boolean;
  onSelectLoginMethod: (method: HermesLoginMethod) => void;
  onSetActive: (slotId: string) => void;
  onRemove: (slotId: string) => void;
  onManageInSettings?: () => void;
}) {
  const { t } = useI18n();
  const [query, setQuery] = useState("");
  const effectiveMethods = loginMethods.length > 0 ? loginMethods : HERMES_LOGINS;
  const groups = useMemo(
    () => groupHermesCredentialsByPool(slots, effectiveMethods),
    [slots, effectiveMethods],
  );
  const { oauth, custom, apiKey } = useMemo(
    () => partitionMethods(effectiveMethods, query),
    [effectiveMethods, query],
  );
  const hasAnyMethod = oauth.length > 0 || custom.length > 0 || apiKey.length > 0;
  const showSearch = effectiveMethods.length > 8;

  const renderInlineMethodRow = (method: HermesLoginMethod) => (
    <button
      key={`${method.id}:${method.key ? "key" : "oauth"}`}
      type="button"
      disabled={busy}
      data-hermes-inline-add={method.id}
      data-hermes-inline-kind={method.key ? "api_key" : "oauth"}
      title={method.id}
      onClick={() => onSelectLoginMethod(method)}
      className="text-ink-secondary hover:bg-accent/70 hover:text-ink-primary flex h-[27px] w-full cursor-pointer items-center justify-between gap-2 rounded-[7px] px-1.5 text-left text-[12.5px] transition-colors disabled:opacity-50"
    >
      <span className="flex min-w-0 items-center gap-1.5">
        <Plus className="text-ink-muted size-3 shrink-0" />
        <span className="truncate">{method.name}</span>
      </span>
      <span className="flex shrink-0 items-center gap-1.5 text-[10.5px]">
        {method.requiresPlugin && (
          <span className="text-ink-muted bg-surface-recessed rounded px-1 py-0.25 text-[10px]">
            {t("usage.hermesPluginAutoInstall")}
          </span>
        )}
        <span className="text-ink-faint">{method.key ? "API Key" : "OAuth"}</span>
      </span>
    </button>
  );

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
        <div className="border-border-subtle flex flex-col gap-1 border-t pt-1.5">
          <div className="text-ink-muted px-1.5 text-[10.5px] font-medium">
            {t("settings.hermesAdd")}
          </div>
          {showSearch && (
            <div className="px-0.5">
              <div className="bg-surface-recessed border-border-subtle flex h-[27px] items-center gap-1.5 rounded-[7px] border px-2">
                <Search className="text-ink-faint size-3 shrink-0" />
                <input
                  type="text"
                  value={query}
                  onChange={(e) => setQuery(e.target.value)}
                  placeholder={t("usage.hermesSearchProviders")}
                  className="text-ink-primary placeholder:text-ink-faint min-w-0 flex-1 bg-transparent text-[12px] outline-none"
                />
              </div>
            </div>
          )}
          <ScrollArea className="max-h-[210px]" viewportClassName="max-h-[210px] flex flex-col gap-0.5 pr-1">
            {!hasAnyMethod ? (
              <div className="text-ink-muted px-2 py-2 text-center text-[11.5px]">
                {t("usage.hermesNoMatchingProviders")}
              </div>
            ) : (
              <>
                {oauth.map(renderInlineMethodRow)}
                {custom.length > 0 && (
                  <>
                    {oauth.length > 0 && (
                      <div className="text-ink-faint px-1.5 pt-1 text-[10px] font-medium">
                        {t("usage.hermesCustomEndpoints")}
                      </div>
                    )}
                    {custom.map(renderInlineMethodRow)}
                  </>
                )}
                {apiKey.length > 0 && (
                  <>
                    {(oauth.length > 0 || custom.length > 0) && (
                      <div className="bg-border-subtle/70 my-1 h-px" />
                    )}
                    {apiKey.map(renderInlineMethodRow)}
                  </>
                )}
              </>
            )}
          </ScrollArea>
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
