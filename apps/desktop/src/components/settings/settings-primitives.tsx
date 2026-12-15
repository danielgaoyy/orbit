import { copyTextToClipboard } from "@/lib/clipboard";
import {
  createContext,
  memo,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type Dispatch,
  type ReactNode,
  type Ref,
  type SetStateAction,
} from "react";
import { Dialog } from "@base-ui/react/dialog";
import { ChevronRight, Loader2, Plus, X } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from "@/components/ui/collapsible";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldDescription, FieldError, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { Select, type SelectOption, type SelectProps } from "@/components/ui/select";
import { HostStatusIndicator } from "@/components/ui/status-indicator";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { t } from "@/lib/i18n";
import { isLocalHostCard } from "@/lib/projects";
import type { HostCardView, HostConnectionState } from "@/lib/orbit-ipc";
import { cn, errorMessage } from "@/lib/utils";
import { useAutoRevalidate } from "@/lib/auto-revalidate";
import { useOrbitSelector } from "@/state/orbit-store";

export { HostStatusIndicator, errorMessage };

/**
 * Subscribe strictly to a host's boolean online state rather than the volatile
 * `HostCardView` object, avoiding re-renders on unrelated agent/fleet ticks.
 */
export function useHostIsOnline(hostId: string | null | undefined): boolean {
  return useOrbitSelector((s) => {
    if (!hostId) return false;
    const state = s.fleet.hosts.find((h) => h.host_id === hostId)?.connection_state;
    return state === "online_direct" || state === "online_relay";
  });
}

export const ToggleSwitch = memo(function ToggleSwitch({
  checked,
  onChange,
  disabled = false,
  ariaLabel,
  "aria-label": ariaLabelAttr,
}: {
  checked: boolean;
  onChange: (next: boolean) => void;
  disabled?: boolean;
  ariaLabel?: string;
  "aria-label"?: string;
}) {
  return (
    <Switch
      checked={checked}
      disabled={disabled}
      aria-label={ariaLabel ?? ariaLabelAttr}
      onCheckedChange={(next) => {
        if (!disabled) onChange(Boolean(next));
      }}
    />
  );
});

export type SettingSelectOption<T extends string | number> = SelectOption<T>;

export function SettingSelect<T extends string | number>({
  align = "end",
  triggerClassName,
  menuClassName,
  ...props
}: SelectProps<T>) {
  return (
    <Select<T>
      align={align}
      triggerClassName={cn(
        "border-border-default bg-surface-base text-ink-primary text-[13px]",
        triggerClassName,
      )}
      menuClassName={cn(
        "settings-select-menu bg-surface-overlay border-border-default min-w-[180px]",
        menuClassName,
      )}
      {...props}
    />
  );
}

export const SettingPageHeader = memo(function SettingPageHeader({
  title,
  description,
  badge,
  action,
  breadcrumb,
  subpage = false,
}: {
  title: ReactNode;
  description?: ReactNode;
  badge?: ReactNode;
  action?: ReactNode;
  breadcrumb?: ReactNode;
  subpage?: boolean;
}) {
  const Heading = subpage || breadcrumb ? "h2" : "h1";
  return (
    <header className="flex flex-wrap items-start justify-between gap-x-4 gap-y-2 pb-1">
      <div className="min-w-0 flex-1">
        <div className="flex flex-wrap items-baseline gap-2">
          {breadcrumb && (
            <>
              <span className="text-ink-muted text-[13px]">{breadcrumb}</span>
              <span aria-hidden className="text-ink-faint">
                /
              </span>
            </>
          )}
          <Heading
            className={cn(
              "text-ink-primary font-semibold leading-tight tracking-[-0.025em]",
              subpage || breadcrumb ? "text-[17px]" : "text-[20px]",
            )}
          >
            {title}
          </Heading>
          {badge}
        </div>
        {description && (
          <p className="text-ink-secondary mt-1 text-[13px] leading-relaxed">{description}</p>
        )}
      </div>
      {action && <div className="flex shrink-0 items-center gap-2">{action}</div>}
    </header>
  );
});

export const SettingSectionHeader = SettingPageHeader;

export const SettingGroupLabel = memo(function SettingGroupLabel({
  children,
  action,
}: {
  children: ReactNode;
  action?: ReactNode;
}) {
  return (
    <div className="flex items-center justify-between gap-2">
      <h3 className="text-ink-muted text-[11px] font-semibold tracking-[0.05em] uppercase">{children}</h3>
      {action}
    </div>
  );
});

interface SettingAnchorProps {
  settingId?: string;
}

export const SettingGroup = memo(function SettingGroup({
  title,
  action,
  children,
  settingId,
}: SettingAnchorProps & {
  title: ReactNode;
  action?: ReactNode;
  children: ReactNode;
}) {
  return (
    <section data-setting-id={settingId} className="flex flex-col gap-3">
      <SettingGroupLabel action={action}>{title}</SettingGroupLabel>
      {children}
    </section>
  );
});

export const SettingCard = memo(function SettingCard({
  children,
  className,
  settingId,
}: SettingAnchorProps & {
  children: ReactNode;
  className?: string;
}) {
  return (
    <div
      data-setting-id={settingId}
      className={cn(
        "relative border-border-subtle bg-surface-raised divide-border-subtle divide-y overflow-hidden rounded-[12px] border",
        className,
      )}
    >
      {children}
    </div>
  );
});

export const SettingRow = memo(function SettingRow({
  title,
  description,
  children,
  disabled = false,
  settingId,
}: SettingAnchorProps & {
  title: ReactNode;
  description?: ReactNode;
  children: ReactNode;
  disabled?: boolean;
}) {
  return (
    <div
      data-setting-id={settingId}
      data-disabled={disabled ? "" : undefined}
      className="flex flex-wrap items-center justify-between gap-x-4 gap-y-2 px-4 py-3"
    >
      <div className={cn("min-w-[140px] flex-1 transition-opacity", disabled && "opacity-55")}>
        <div className="text-ink-primary text-[13px] font-medium">{title}</div>
        {description && (
          <div className="text-ink-secondary mt-1 text-[13px] leading-[1.45]">{description}</div>
        )}
      </div>
      <div className="max-w-full shrink-0">{children}</div>
    </div>
  );
});

export const SettingToggleRow = memo(function SettingToggleRow({
  title,
  description,
  checked,
  onChange,
  disabled = false,
  settingId,
  ariaLabel,
  extra,
}: SettingAnchorProps & {
  title: ReactNode;
  description?: ReactNode;
  checked: boolean;
  onChange: (next: boolean) => void;
  disabled?: boolean;
  ariaLabel?: string;
  extra?: ReactNode;
}) {
  const control = (
    <ToggleSwitch
      checked={checked}
      disabled={disabled}
      ariaLabel={ariaLabel ?? (typeof title === "string" ? title : undefined)}
      onChange={onChange}
    />
  );
  return (
    <SettingRow settingId={settingId} title={title} description={description} disabled={disabled}>
      {extra ? <div className="flex items-center gap-2">{extra}{control}</div> : control}
    </SettingRow>
  );
});

export function SettingSelectRow<T extends string | number>({
  title,
  description,
  settingId,
  disabled = false,
  extra,
  ariaLabel,
  ...selectProps
}: SettingAnchorProps & {
  title: ReactNode;
  description?: ReactNode;
  disabled?: boolean;
  extra?: ReactNode;
} & SelectProps<T>) {
  const control = (
    <SettingSelect<T>
      {...selectProps}
      disabled={disabled}
      ariaLabel={ariaLabel ?? (typeof title === "string" ? title : undefined)}
    />
  );
  return (
    <SettingRow settingId={settingId} title={title} description={description} disabled={disabled}>
      {extra ? <div className="flex items-center gap-2">{extra}{control}</div> : control}
    </SettingRow>
  );
}

export function SettingTextField({
  id,
  label,
  value,
  onChange,
  placeholder,
  type = "text",
  disabled = false,
  required = false,
  pattern,
  autoFocus = false,
  mono = false,
  inputRef,
  labelClassName,
  inputClassName,
  description,
  error,
  list,
  min,
  max,
  step,
  autoComplete,
  children,
}: {
  id?: string;
  label: ReactNode;
  value: string;
  onChange: (next: string) => void;
  placeholder?: string;
  type?: string;
  disabled?: boolean;
  required?: boolean;
  pattern?: string;
  autoFocus?: boolean;
  mono?: boolean;
  inputRef?: Ref<HTMLInputElement>;
  labelClassName?: string;
  inputClassName?: string;
  description?: ReactNode;
  error?: ReactNode;
  list?: string;
  min?: number;
  max?: number;
  step?: number;
  autoComplete?: string;
  children?: ReactNode;
}) {
  return (
    <Field data-invalid={error ? "" : undefined}>
      <FieldLabel htmlFor={id} className={labelClassName}>{label}</FieldLabel>
      <Input
        id={id}
        ref={inputRef}
        type={type}
        value={value}
        disabled={disabled}
        required={required}
        pattern={pattern}
        autoFocus={autoFocus}
        list={list}
        min={min}
        max={max}
        step={step}
        autoComplete={autoComplete}
        placeholder={placeholder}
        aria-invalid={error ? true : undefined}
        onChange={(e) => onChange(e.target.value)}
        className={cn(mono && "font-mono text-[13px]", inputClassName)}
      />
      {description && <FieldDescription className="text-[11px]">{description}</FieldDescription>}
      {error && <FieldError className="text-[11px]">{error}</FieldError>}
      {children}
    </Field>
  );
}

export function SettingTextareaField({
  id,
  label,
  value,
  onChange,
  placeholder,
  rows = 4,
  disabled = false,
  required = false,
  mono = false,
  labelClassName,
  textareaClassName,
  description,
  error,
}: {
  id?: string;
  label: ReactNode;
  value: string;
  onChange: (next: string) => void;
  placeholder?: string;
  rows?: number;
  disabled?: boolean;
  required?: boolean;
  mono?: boolean;
  labelClassName?: string;
  textareaClassName?: string;
  description?: ReactNode;
  error?: ReactNode;
}) {
  return (
    <Field data-invalid={error ? "" : undefined}>
      <FieldLabel htmlFor={id} className={labelClassName}>{label}</FieldLabel>
      <Textarea
        id={id}
        rows={rows}
        value={value}
        disabled={disabled}
        required={required}
        placeholder={placeholder}
        aria-invalid={error ? true : undefined}
        onChange={(e) => onChange(e.target.value)}
        className={cn(mono && "font-mono text-[13px]", textareaClassName)}
      />
      {description && <FieldDescription className="text-[11px]">{description}</FieldDescription>}
      {error && <FieldError className="text-[11px]">{error}</FieldError>}
    </Field>
  );
}

export function SettingSelectField<T extends string | number>({
  label,
  labelClassName,
  description,
  ariaLabel,
  children,
  ...selectProps
}: {
  label: ReactNode;
  labelClassName?: string;
  description?: ReactNode;
  children?: ReactNode;
} & SelectProps<T>) {
  return (
    <Field>
      <FieldLabel className={labelClassName}>{label}</FieldLabel>
      <SettingSelect<T>
        {...selectProps}
        ariaLabel={ariaLabel ?? (typeof label === "string" ? label : undefined)}
      />
      {description && <FieldDescription className="text-[11px]">{description}</FieldDescription>}
      {children}
    </Field>
  );
}

export const HostResourceActions = memo(function HostResourceActions({
  online = true,
  addLabel,
  addSettingId,
  addVariant = "outline",
  onAdd,
  extra,
}: {
  online?: boolean;
  addLabel?: ReactNode;
  addSettingId?: string;
  addVariant?: "default" | "outline";
  onAdd?: () => void;
  extra?: ReactNode;
}) {
  if (!extra && !(addLabel && onAdd)) return null;
  return (
    <div className="flex items-center gap-2">
      {extra}
      {addLabel && onAdd && (
        <Button
          type="button"
          data-setting-id={addSettingId}
          variant={addVariant}
          size="sm"
          disabled={!online}
          onClick={onAdd}
          className="text-[13px]"
        >
          <Plus data-icon="inline-start" />
          {addLabel}
        </Button>
      )}
    </div>
  );
});

export function HostSectionGuard({
  online = true,
  offlineMessage,
  loading = false,
  loadingLabel,
  error,
  onRetry,
  empty = false,
  emptyMessage,
  emptyContent,
  cardClassName,
  settingId,
  fallback = false,
  children,
}: {
  online?: boolean;
  offlineMessage?: ReactNode;
  loading?: boolean;
  loadingLabel?: ReactNode;
  error?: string | null;
  onRetry?: () => void;
  empty?: boolean;
  emptyMessage?: ReactNode;
  emptyContent?: ReactNode;
  cardClassName?: string;
  settingId?: string;
  fallback?: boolean;
  children: ReactNode;
}) {
  if (!online && offlineMessage) {
    return (
      <SettingStatusCard
        settingId={settingId}
        fallback={fallback}
        className={cardClassName}
        message={offlineMessage}
      />
    );
  }
  if (loading) {
    return (
      <>
        <SettingErrorBanner message={error} onRetry={onRetry} />
        <SettingStatusCard loading loadingLabel={loadingLabel} className={cardClassName} />
      </>
    );
  }
  if (empty) {
    return (
      <>
        <SettingErrorBanner message={error} onRetry={onRetry} />
        {emptyContent ?? (
          <SettingStatusCard
            settingId={settingId}
            fallback={fallback}
            className={cardClassName}
            message={emptyMessage}
          />
        )}
      </>
    );
  }
  return (
    <>
      <SettingErrorBanner message={error} onRetry={onRetry} />
      {children}
    </>
  );
}

export function formatKeyValueLines(
  map: Record<string, string>,
  sep: string,
  sort = false,
): string {
  const entries = Object.entries(map);
  if (sort) entries.sort(([a], [b]) => a.localeCompare(b));
  return entries.map(([k, v]) => `${k}${sep}${v}`).join("\n");
}

export function parseKeyValueLines(
  raw: string,
  sep: "=" | ":",
  opts?: { skipComments?: boolean; trimValue?: boolean; keyPattern?: RegExp },
): { values: Record<string, string>; invalidLine: string | null } {
  const values: Record<string, string> = Object.create(null);
  const trimValue = opts?.trimValue ?? true;
  for (const line of raw.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || (opts?.skipComments && trimmed.startsWith("#"))) continue;
    const idx = trimmed.indexOf(sep);
    if (idx <= 0) return { values, invalidLine: trimmed };
    const key = trimmed.slice(0, idx).trim();
    const val = trimValue ? trimmed.slice(idx + 1).trim() : trimmed.slice(idx + 1);
    if (!key || (opts?.keyPattern && !opts.keyPattern.test(key))) {
      return { values, invalidLine: trimmed };
    }
    values[key] = val;
  }
  return { values, invalidLine: null };
}

export const SETTING_INTERACTIVE_ROW_CLASS =
  "transition-colors outline-none hover:bg-accent/65 focus-visible:bg-accent/65 focus-visible:ring-1 focus-visible:ring-inset focus-visible:ring-ring/40";

export const SETTING_SPLIT_ROW_CONTAINER_CLASS =
  "transition-colors hover:bg-accent/65 has-[>button:focus-visible]:bg-accent/65 has-[>button:focus-visible]:ring-1 has-[>button:focus-visible]:ring-inset has-[>button:focus-visible]:ring-ring/40";

export const SettingDisclosureCard = memo(function SettingDisclosureCard({
  title,
  description,
  meta,
  open,
  defaultOpen = false,
  onOpenChange,
  settingId,
  contentClassName,
  children,
}: SettingAnchorProps & {
  title: ReactNode;
  description?: ReactNode;
  meta?: ReactNode;
  open?: boolean;
  defaultOpen?: boolean;
  onOpenChange?: (open: boolean) => void;
  contentClassName?: string;
  children: ReactNode;
}) {
  return (
    <Collapsible
      data-setting-id={settingId}
      open={open}
      defaultOpen={defaultOpen}
      onOpenChange={onOpenChange}
      className="border-border-subtle bg-surface-raised overflow-hidden rounded-[12px] border"
    >
      <CollapsibleTrigger className={cn("group/disclosure flex w-full cursor-pointer items-center justify-between gap-3 px-4 py-3 text-left", SETTING_INTERACTIVE_ROW_CLASS)}>
        <span className="flex min-w-0 flex-1 items-center gap-2">
          <ChevronRight
            aria-hidden
            className="text-ink-muted size-[14px] shrink-0 transition-transform duration-150 group-data-[panel-open]/disclosure:rotate-90 motion-reduce:transition-none"
          />
          <span className="min-w-0 flex-1">
            <span className="text-ink-primary block truncate text-[13px] font-medium">{title}</span>
            {description && (
              <span className="text-ink-secondary mt-1 block truncate text-[11px]">{description}</span>
            )}
          </span>
        </span>
        {meta && <span className="flex shrink-0 items-center gap-2">{meta}</span>}
      </CollapsibleTrigger>
      <CollapsibleContent>
        <div className={cn("border-border-subtle border-t", contentClassName)}>{children}</div>
      </CollapsibleContent>
    </Collapsible>
  );
});

interface ResourceRowProps {
  title: ReactNode;
  description?: ReactNode;
  icon?: ReactNode;
  status?: ReactNode;
  action?: ReactNode;
  onClick?: () => void;
  settingId?: string;
}

export const SettingResourceRow = memo(function SettingResourceRow({
  title,
  description,
  icon,
  status,
  action,
  onClick,
  settingId,
}: ResourceRowProps) {
  const body = (
    <>
      {icon && (
        <span className="text-ink-muted flex size-[18px] shrink-0 items-center justify-center [&_svg]:size-[15px] [&_svg]:stroke-[1.75]">
          {icon}
        </span>
      )}
      <span className="min-w-0 flex-1">
        <span className="text-ink-primary block break-words text-[13px] font-medium">{title}</span>
        {description && (
          <span className="text-ink-muted mt-1 block break-words text-[11px]">{description}</span>
        )}
      </span>
      {status && (
        <span className="text-ink-secondary shrink-0 font-mono text-[11px] tabular-nums">{status}</span>
      )}
      {onClick && (
        <ChevronRight className="text-ink-faint group-hover/resbtn:text-ink-secondary size-[14px] shrink-0 transition-colors" />
      )}
    </>
  );
  const layout = cn(
    "flex min-h-[44px] min-w-0 flex-1 items-center gap-3 py-2 pl-4 text-left",
    action ? "pr-3" : "pr-4",
  );
  return (
    <div
      data-slot="setting-resource-row"
      data-setting-id={settingId}
      className={cn(
        "group/resrow flex min-w-0 items-center",
        onClick && SETTING_SPLIT_ROW_CONTAINER_CLASS,
      )}
    >
      {onClick ? (
        <button
          type="button"
          onClick={onClick}
          className={cn(layout, "group/resbtn cursor-pointer outline-none")}
        >
          {body}
        </button>
      ) : (
        <div className={layout}>{body}</div>
      )}
      {action && <div className="flex shrink-0 items-center gap-2 pr-4">{action}</div>}
    </div>
  );
});

export function SettingNavRow(props: ResourceRowProps & { onClick: () => void }) {
  return <SettingResourceRow {...props} />;
}

export const SettingsDrawerPortalContext = createContext<HTMLElement | null>(null);

export function SettingDrawer({
  open,
  onOpenChange,
  onOpenChangeComplete,
  title,
  description,
  children,
}: {
  open: boolean;
  onOpenChange: (value: boolean) => void;
  onOpenChangeComplete?: (value: boolean) => void;
  title: ReactNode;
  description?: ReactNode;
  children: ReactNode;
}) {
  const portalContainer = useContext(SettingsDrawerPortalContext);
  const contained = Boolean(portalContainer);
  const popupRef = useRef<HTMLDivElement>(null);
  return (
    <Dialog.Root open={open} onOpenChange={onOpenChange} onOpenChangeComplete={onOpenChangeComplete}>
      <Dialog.Portal container={portalContainer ?? undefined}>
        <Dialog.Backdrop
          className={cn(
            "settings-drawer-scrim pointer-events-auto bg-ink-primary/15 inset-0 z-50",
            contained ? "absolute" : "fixed",
          )}
        />
        <Dialog.Popup
          ref={popupRef}
          data-slot="setting-drawer"
          initialFocus={() => {
            const popup = popupRef.current;
            if (!popup) return false;
            const active = document.activeElement;
            if (active instanceof HTMLElement && active !== popup && popup.contains(active)) {
              return false;
            }
            return popup;
          }}
          className={cn(
            "settings-drawer pointer-events-auto border-border-default bg-surface-overlay text-ink-primary inset-y-0 right-0 z-50 flex w-[480px] max-w-full flex-col border-l text-[13px] outline-none",
            contained ? "absolute shadow-xl" : "fixed",
          )}
        >
          <header className="border-border-subtle flex items-start gap-4 border-b p-5">
            <div className="min-w-0 flex-1">
              <Dialog.Title className="text-[17px] font-semibold">{title}</Dialog.Title>
              {description && (
                <Dialog.Description className="text-ink-secondary mt-1 text-[13px]">
                  {description}
                </Dialog.Description>
              )}
            </div>
            <Dialog.Close aria-label={t("common.close")} render={<Button size="icon" variant="ghost" />}>
              <X className="size-[16px]" />
            </Dialog.Close>
          </header>
          <div className="orbit-native-scroll min-h-0 flex-1 overflow-y-auto overscroll-contain p-5">
            {children}
          </div>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}

export function settingsHostTransport(host: HostCardView): string {
  if (isLocalHostCard(host)) return t("common.local");
  if (host.connection_state.endsWith("_relay")) return t("common.relay");
  if (host.via_ssh_tunnel) return host.ssh_alias ? `SSH · ${host.ssh_alias}` : "SSH";
  if (host.connection_state.endsWith("_direct")) return t("common.direct");
  if (host.route_mode === "relay_only") return t("common.relay");
  if (host.route_mode === "ssh_tunnel") return "SSH";
  return host.route_mode === "direct_only" ? t("common.direct") : t("common.offline");
}

export function hostConnectionLabel(state: HostConnectionState): string {
  switch (state) {
    case "online_direct":
      return t("settings.onlineDirect");
    case "online_relay":
      return t("settings.onlineRelay");
    case "connecting_direct":
    case "connecting_relay":
      return t("settings.statusConnecting");
    default:
      return t("settings.statusOffline");
  }
}

export function parseArgsLine(raw: string): string[] {
  const out: string[] = [];
  let cur = "";
  let quote: '"' | "'" | null = null;
  for (let i = 0; i < raw.length; i += 1) {
    const ch = raw[i];
    if (quote) {
      if (ch === quote) quote = null;
      else if (ch === "\\" && quote === '"' && i + 1 < raw.length) { cur += raw[++i]; }
      else cur += ch;
    } else if (ch === '"' || ch === "'") quote = ch;
    else if (/\s/.test(ch)) { if (cur) { out.push(cur); cur = ""; } }
    else cur += ch;
  }
  if (cur) out.push(cur);
  return out;
}

export const formatArgsLine = (args: string[]): string =>
  args.map((a) => (/[\s"'\\]/.test(a) ? `"${a.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"` : a)).join(" ");

export function useCopyFeedback<K extends string = "default">(timeoutMs = 1800) {
  const [copiedKey, setCopiedKey] = useState<K | null>(null);
  const timerRef = useRef<number | null>(null);
  const mountedRef = useRef(true);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      if (timerRef.current !== null) window.clearTimeout(timerRef.current);
    };
  }, []);
  const copy = useCallback(async (text: string, key: K = "default" as K): Promise<boolean> => {
    try {
      if (!await copyTextToClipboard(text)) return false;
      if (!mountedRef.current) return true;
      if (timerRef.current !== null) window.clearTimeout(timerRef.current);
      setCopiedKey(key);
      timerRef.current = window.setTimeout(() => {
        timerRef.current = null;
        if (mountedRef.current) setCopiedKey((cur) => (cur === key ? null : cur));
      }, timeoutMs);
      return true;
    } catch {
      return false;
    }
  }, [timeoutMs]);
  return { copiedKey, copy };
}

export function useSerializedMutation() {
  const seqRef = useRef(0);
  const chainRef = useRef<Promise<void>>(Promise.resolve());
  const reset = useCallback(() => { seqRef.current += 1; }, []);
  const enqueue = useCallback((run: (isLatest: () => boolean) => Promise<void>) => {
    const seq = ++seqRef.current;
    chainRef.current = chainRef.current.then(() => run(() => seqRef.current === seq).catch(() => {}));
  }, []);
  return useMemo(() => ({ enqueue, reset, seqRef }), [enqueue, reset]);
}

export function useHostScopedResource<T>(opts: {
  scopeKey: string;
  enabled?: boolean;
  initialData: T;
  resetOnScopeChange?: boolean;
  debounceMs?: number;
  revalidateOnFocus?: boolean;
  focusCooldownMs?: number;
  pollIntervalMs?: number;
  shouldSkip?: () => boolean;
  fetcher: () => Promise<T>;
  onSuccess?: (value: T) => void;
  onError?: (err: unknown, formatted: string) => void;
  formatError?: (err: unknown) => string;
}): {
  data: T;
  setData: Dispatch<SetStateAction<T>>;
  loading: boolean;
  error: string | null;
  setError: Dispatch<SetStateAction<string | null>>;
  reload: (opts?: { silent?: boolean }) => Promise<T | undefined>;
} {
  const {
    scopeKey,
    enabled = true,
    initialData,
    resetOnScopeChange = true,
    debounceMs = 0,
    revalidateOnFocus = true,
    focusCooldownMs = 15_000,
    pollIntervalMs = 0,
    shouldSkip,
  } = opts;
  const [data, setData] = useState<T>(initialData);
  const [loading, setLoading] = useState(() => enabled);
  const [error, setError] = useState<string | null>(null);
  const mountedRef = useRef(true);
  const seqRef = useRef(0);
  const inFlightTokenRef = useRef<number | null>(null);
  const hasLoadedRef = useRef(false);
  const prevScopeRef = useRef(scopeKey);
  const markFreshRef = useRef<() => void>(() => {});
  const optsRef = useRef(opts);
  optsRef.current = opts;

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      seqRef.current += 1;
      inFlightTokenRef.current = null;
    };
  }, []);

  const reload = useCallback(async (runOpts?: { silent?: boolean }): Promise<T | undefined> => {
    const isSilent = Boolean(runOpts?.silent);
    if (isSilent && inFlightTokenRef.current !== null) return undefined;
    markFreshRef.current();
    const reqScope = optsRef.current.scopeKey;
    const seq = ++seqRef.current;
    if (!enabled) {
      setLoading(false);
      return undefined;
    }
    const isCurrent = () =>
      mountedRef.current && optsRef.current.scopeKey === reqScope && seqRef.current === seq;
    inFlightTokenRef.current = seq;
    if (!isSilent) {
      setLoading(true);
      setError(null);
    }
    try {
      const result = await optsRef.current.fetcher();
      if (isCurrent()) {
        hasLoadedRef.current = true;
        setData(result);
        setError(null);
        optsRef.current.onSuccess?.(result);
      }
      return result;
    } catch (err) {
      if (isCurrent() && !(isSilent && hasLoadedRef.current)) {
        const msg = (optsRef.current.formatError ?? errorMessage)(err);
        setError(msg);
        optsRef.current.onError?.(err, msg);
      }
      return undefined;
    } finally {
      if (inFlightTokenRef.current === seq) {
        inFlightTokenRef.current = null;
      }
      if (isCurrent() && !isSilent) {
        setLoading(false);
      }
    }
  }, [enabled]);

  const { markFresh } = useAutoRevalidate({
    scopeKey,
    enabled,
    revalidateOnFocus,
    focusCooldownMs,
    pollIntervalMs,
    shouldSkip,
    onRevalidate: () => reload({ silent: true }),
  });
  markFreshRef.current = markFresh;

  useEffect(() => {
    if (prevScopeRef.current !== scopeKey) {
      prevScopeRef.current = scopeKey;
      seqRef.current += 1;
      inFlightTokenRef.current = null;
      hasLoadedRef.current = false;
      setError(null);
      if (resetOnScopeChange) setData(optsRef.current.initialData);
    }
    if (!enabled) {
      setLoading(false);
      return;
    }
    if (debounceMs > 0) {
      const timer = window.setTimeout(() => void reload(), debounceMs);
      return () => {
        seqRef.current += 1;
        window.clearTimeout(timer);
      };
    }
    void reload();
    return () => {
      seqRef.current += 1;
    };
  }, [scopeKey, enabled, debounceMs, resetOnScopeChange, reload]);

  return { data, setData, loading, error, setError, reload };
}

export const SettingErrorBanner = memo(function SettingErrorBanner({
  message,
  action,
  onRetry,
  className,
}: {
  message: string | null | undefined;
  action?: ReactNode;
  onRetry?: () => void;
  className?: string;
}) {
  if (!message) return null;
  const effectiveAction =
    action ??
    (onRetry ? (
      <Button type="button" variant="outline" size="xs" onClick={onRetry}>
        {t("common.retry")}
      </Button>
    ) : undefined);
  return (
    <div
      role="alert"
      className={cn(
        "border-signal-danger-border bg-signal-danger-bg text-signal-danger rounded-lg border px-3 py-2 text-[13px]",
        effectiveAction && "flex flex-wrap items-center justify-between gap-2",
        className,
      )}
    >
      <span className={effectiveAction ? "min-w-0 flex-1 break-words" : undefined}>{message}</span>
      {effectiveAction}
    </div>
  );
});

export const SettingStatusCard = memo(function SettingStatusCard({
  loading = false, loadingLabel, message, settingId, fallback = false, className,
}: {
  loading?: boolean; loadingLabel?: ReactNode; message?: ReactNode; settingId?: string; fallback?: boolean; className?: string;
}) {
  return (
    <SettingCard>
      <div
        data-setting-id={settingId}
        data-setting-fallback={fallback ? "" : undefined}
        className={cn("text-ink-muted flex items-center justify-center gap-2 px-4 py-6 text-center text-[13px]", className)}
      >
        {loading ? (<><OrbitSpinner size={13} /><span>{loadingLabel ?? t("common.loading")}</span></>) : message}
      </div>
    </SettingCard>
  );
});

export const SettingDrawerFooter = memo(function SettingDrawerFooter({
  saving = false, busy = saving, canSubmit = true, submitLabel, cancelLabel, onCancel, left, sticky = false,
}: {
  saving?: boolean; busy?: boolean; canSubmit?: boolean; submitLabel: ReactNode; cancelLabel?: ReactNode; onCancel: () => void; left?: ReactNode; sticky?: boolean;
}) {
  return (
    <div className={cn(
      "flex items-center gap-2",
      left ? "justify-between" : "justify-end",
      sticky ? "bg-surface-overlay border-border-subtle sticky -bottom-5 -mx-5 -mb-5 border-t px-5 py-3" : "pt-2",
    )}>
      {left}
      <div className="flex items-center gap-2">
        <Button type="button" variant="outline" size="sm" disabled={busy} onClick={onCancel}>
          {cancelLabel ?? t("common.cancel")}
        </Button>
        <Button type="submit" size="sm" disabled={busy || !canSubmit}>
          {saving && <Loader2 className="size-[12.5px] animate-spin" />}
          <span>{submitLabel}</span>
        </Button>
      </div>
    </div>
  );
});

export const SettingChipInput = memo(function SettingChipInput({
  values, draft: controlledDraft, onDraftChange, onChange, placeholder, addLabel,
  removeAriaLabel, inputAriaLabel, disabled = false, splitPattern, dedupeCaseInsensitive = false, flushOnBlur = false,
}: {
  values: string[]; draft?: string; onDraftChange?: (next: string) => void; onChange: (next: string[]) => void;
  placeholder: string; addLabel: string; removeAriaLabel: (item: string) => string; inputAriaLabel?: string;
  disabled?: boolean; splitPattern?: RegExp; dedupeCaseInsensitive?: boolean; flushOnBlur?: boolean;
}) {
  const [localDraft, setLocalDraft] = useState("");
  const draft = controlledDraft ?? localDraft;
  const setDraft = onDraftChange ?? setLocalDraft;
  const commit = () => {
    const pieces = (splitPattern ? draft.split(splitPattern) : [draft]).map((s) => s.trim()).filter(Boolean);
    if (!pieces.length) return;
    const next = [...values];
    for (const p of pieces) {
      if (!(dedupeCaseInsensitive ? next.some((x) => x.toLowerCase() === p.toLowerCase()) : next.includes(p))) next.push(p);
    }
    if (next.length !== values.length) onChange(next);
    if (draft.trim()) setDraft("");
  };
  return (
    <>
      <div className="flex items-center gap-2">
        <Input
          type="text" aria-label={inputAriaLabel} value={draft} disabled={disabled} placeholder={placeholder}
          onChange={(e) => setDraft(e.target.value)}
          onBlur={flushOnBlur ? commit : undefined}
          onKeyDown={(e) => {
            if (!e.nativeEvent.isComposing && e.keyCode !== 229 && e.key === "Enter") { e.preventDefault(); commit(); }
          }}
          className="h-[30px] flex-1 font-mono text-[13px]"
        />
        <Button type="button" variant="outline" size="sm" disabled={disabled || !draft.trim()} onClick={commit} className="text-[13px]">
          <Plus className="size-[12.5px]" /><span>{addLabel}</span>
        </Button>
      </div>
      {values.length > 0 && (
        <div className="flex flex-wrap gap-1.5 pt-1">
          {values.map((item) => (
            <span key={item} className="border-border-subtle bg-surface-recessed text-ink-primary inline-flex items-center gap-1 rounded-[6px] border px-2 py-1 font-mono text-[11px]">
              <span className="max-w-[280px] truncate">{item}</span>
              <button
                type="button" disabled={disabled} aria-label={removeAriaLabel(item)}
                onClick={() => onChange(values.filter((x) => x !== item))}
                className="text-ink-muted hover:text-ink-primary cursor-pointer transition-colors disabled:opacity-45"
              >
                <X className="size-[11px]" />
              </button>
            </span>
          ))}
        </div>
      )}
    </>
  );
});

export const NameConflictBanner = memo(function NameConflictBanner({
  title, description, renameLabel, openLabel, replaceLabel, busy = false,
  onRename, onOpenExisting, onReplace, replaceOpen, onReplaceOpenChange, replaceTitle, replaceBody, onConfirmReplace, className,
}: {
  title: string; description: string; renameLabel: string; openLabel?: string; replaceLabel: string; busy?: boolean;
  onRename: () => void; onOpenExisting?: () => void; onReplace: () => void;
  replaceOpen: boolean; onReplaceOpenChange: (open: boolean) => void; replaceTitle: string; replaceBody: string;
  onConfirmReplace: () => Promise<void> | void; className?: string;
}) {
  return (
    <>
      <div className={cn("border-border-subtle bg-surface-raised flex flex-col gap-2 rounded-md border p-3", className)}>
        <span className="text-ink-primary text-[13px] font-medium">{title}</span>
        <span className="text-ink-muted text-[11px]">{description}</span>
        <div className="flex flex-wrap items-center gap-2 pt-1">
          <Button type="button" size="sm" variant="outline" disabled={busy} onClick={onRename}>{renameLabel}</Button>
          {openLabel && onOpenExisting && (
            <Button type="button" size="sm" variant="outline" disabled={busy} onClick={onOpenExisting}>{openLabel}</Button>
          )}
          <Button type="button" size="sm" variant="ghost" disabled={busy} className="text-signal-danger" onClick={onReplace}>
            {replaceLabel}
          </Button>
        </div>
      </div>
      <ConfirmDialog
        open={replaceOpen} onOpenChange={onReplaceOpenChange} tone="danger"
        title={replaceTitle} description={replaceBody} confirmLabel={replaceLabel} onConfirm={onConfirmReplace}
      />
    </>
  );
});
