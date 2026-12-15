import { t as translateGlobal } from "@/lib/i18n";
import {
  useCallback,
  useEffect,
  useRef,
  useState,
  type ButtonHTMLAttributes,
  type MouseEvent,
  type ReactNode,
  type RefObject,
  type WheelEvent,
} from "react";
import { AlertCircle, Search, X } from "lucide-react";
import { Input } from "@/components/ui/input";
import { SimpleTooltip } from "@/components/ui/overlays";
import { cancelHoverPrefetch, makePrefetchTriggerProps } from "@/lib/file-prefetch";
import { cn } from "@/lib/utils";
import { orbitActions } from "@/state/orbit-store";

export function SidePanelHeader({
  children,
  className,
  height = 36,
  ...rest
}: {
  children: ReactNode;
  className?: string;
  height?: 32 | 36 | 38;
} & React.HTMLAttributes<HTMLDivElement>) {
  return (
    <div
      className={cn(
        "border-border flex shrink-0 items-center justify-between gap-2 border-b px-3",
        height === 32 ? "h-[32px]" : height === 38 ? "h-[38px]" : "h-[36px]",
        className,
      )}
      {...rest}
    >
      {children}
    </div>
  );
}

export interface SidePanelIconBtnProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  active?: boolean;
  danger?: boolean;
  size?: "xs" | "sm" | "md";
  tooltip?: string;
  shortcut?: string;
  tooltipSide?: "top" | "bottom" | "left" | "right";
}

export function SidePanelIconBtn({
  active = false,
  danger = false,
  size = "sm",
  tooltip,
  shortcut,
  tooltipSide,
  title,
  className,
  type = "button",
  ...rest
}: SidePanelIconBtnProps) {
  const sizeClass =
    size === "xs"
      ? "size-[22px] rounded"
      : size === "md"
        ? "size-[26px] rounded-lg"
        : "size-[24px] rounded-md";
  const btn = (
    <button
      type={type}
      title={tooltip ? undefined : title}
      className={cn(
        "inline-flex shrink-0 cursor-pointer items-center justify-center transition-colors disabled:pointer-events-none disabled:cursor-default disabled:opacity-35",
        sizeClass,
        active
          ? "bg-accent text-foreground"
          : danger
            ? "text-muted-foreground hover:text-destructive hover:bg-accent"
            : "text-muted-foreground hover:text-foreground hover:bg-accent",
        className,
      )}
      {...rest}
    />
  );
  return tooltip ? (
    <SimpleTooltip label={tooltip} shortcut={shortcut} side={tooltipSide}>
      {btn}
    </SimpleTooltip>
  ) : (
    btn
  );
}

export interface SegmentedOption<T extends string> {
  value: T;
  label?: ReactNode;
  title?: string;
  icon?: ReactNode;
  tooltip?: string;
  shortcut?: string;
  disabled?: boolean;
}

export function SidePanelSegmented<T extends string>({
  value,
  options,
  onChange,
  size = "sm",
  className,
  ariaLabel,
  role,
}: {
  value: T;
  options: readonly SegmentedOption<T>[];
  onChange: (value: T) => void;
  size?: "xs" | "sm";
  className?: string;
  ariaLabel?: string;
  role?: "radiogroup";
}) {
  const isXs = size === "xs";
  return (
    <div
      role={role}
      aria-label={ariaLabel}
      className={cn(
        "bg-muted inline-flex shrink-0 items-center p-0.5",
        isXs ? "h-[24px] rounded-md text-[11px]" : "h-[26px] rounded-lg text-[11.5px]",
        className,
      )}
    >
      {options.map((opt) => {
        const selected = opt.value === value;
        const iconOnly = !opt.label && Boolean(opt.icon);
        const btn = (
          <button
            key={opt.value}
            type="button"
            role={role === "radiogroup" ? "radio" : undefined}
            aria-checked={role === "radiogroup" ? selected : undefined}
            title={opt.tooltip ? undefined : opt.title}
            disabled={opt.disabled}
            onClick={() => onChange(opt.value)}
            className={cn(
              "inline-flex cursor-pointer items-center justify-center gap-1 font-medium transition-colors disabled:opacity-45",
              isXs
                ? iconOnly
                  ? "size-[20px] rounded"
                  : "h-[20px] rounded px-1.5"
                : iconOnly
                  ? "size-[22px] rounded-md"
                  : "h-[22px] rounded-md px-2",
              selected
                ? "bg-background text-foreground shadow-2xs"
                : "text-muted-foreground hover:text-foreground",
            )}
          >
            {opt.icon}
            {opt.label}
          </button>
        );
        return opt.tooltip ? (
          <SimpleTooltip key={opt.value} label={opt.tooltip} shortcut={opt.shortcut}>
            {btn}
          </SimpleTooltip>
        ) : (
          btn
        );
      })}
    </div>
  );
}

export function SidePanelEmptyState({
  icon,
  title,
  description,
  action,
  className,
}: {
  icon?: ReactNode;
  title?: ReactNode;
  description?: ReactNode;
  action?: ReactNode;
  className?: string;
}) {
  return (
    <div
      className={cn(
        "text-muted-foreground flex flex-1 flex-col items-center justify-center gap-2.5 px-6 py-10 text-center",
        className,
      )}
    >
      {icon}
      {title && <div className="text-foreground/85 text-[13px] font-medium">{title}</div>}
      {description && (
        <div className="text-muted-foreground max-w-xs text-[12px] leading-relaxed">
          {description}
        </div>
      )}
      {action}
    </div>
  );
}

export function SidePanelErrorBar({
  message,
  onDismiss,
  dismissLabel = "Dismiss",
  tone = "danger",
  className,
}: {
  message: string;
  onDismiss?: () => void;
  dismissLabel?: string;
  tone?: "danger" | "warning";
  className?: string;
}) {
  return (
    <div
      className={cn(
        "flex shrink-0 items-center justify-between gap-2 border-b px-3 py-1.5 text-[11.5px]",
        tone === "warning"
          ? "border-signal-warning-border bg-signal-warning-bg text-signal-warning"
          : "border-signal-danger-border bg-signal-danger-bg text-signal-danger",
        className,
      )}
    >
      <div className="flex min-w-0 items-center gap-1.5">
        <AlertCircle className="size-[12.5px] shrink-0" />
        <span className="min-w-0 truncate">{message}</span>
      </div>
      {onDismiss && (
        <button
          type="button"
          aria-label={dismissLabel}
          onClick={onDismiss}
          className={cn(
            "inline-flex size-[20px] shrink-0 cursor-pointer items-center justify-center rounded",
            tone === "warning" ? "hover:bg-signal-warning/15" : "hover:bg-signal-danger/15",
          )}
        >
          <X className="size-[12px]" />
        </button>
      )}
    </div>
  );
}

export function SidePanelSearchBar({
  value,
  onChange,
  placeholder,
  clearLabel = "Clear",
  className,
  inputClassName,
  inputRef,
}: {
  value: string;
  onChange: (value: string) => void;
  placeholder: string;
  clearLabel?: string;
  className?: string;
  inputClassName?: string;
  inputRef?: RefObject<HTMLInputElement | null>;
}) {
  return (
    <div className={cn("relative flex items-center", className)}>
      <Search className="text-muted-foreground pointer-events-none absolute top-1/2 left-2.5 size-[12px] -translate-y-1/2" />
      <Input
        ref={inputRef}
        type="text"
        value={value}
        onChange={(e) => onChange(e.target.value)}
        placeholder={placeholder}
        className={cn("h-[26px] rounded-[6px] pl-7 text-[11.5px]", value && "pr-6", inputClassName)}
      />
      {value && (
        <button
          type="button"
          aria-label={clearLabel}
          onClick={() => onChange("")}
          className="text-muted-foreground hover:text-foreground absolute top-1/2 right-1.5 inline-flex size-[16px] -translate-y-1/2 cursor-pointer items-center justify-center rounded"
        >
          <X className="size-[11px]" />
        </button>
      )}
    </div>
  );
}

export function useTransientCopied(durationMs = 1400) {
  const [copied, setCopied] = useState(false);
  const timerRef = useRef<number | null>(null);

  useEffect(() => {
    return () => {
      if (timerRef.current !== null) window.clearTimeout(timerRef.current);
    };
  }, []);

  const triggerCopied = useCallback(() => {
    setCopied(true);
    if (timerRef.current !== null) window.clearTimeout(timerRef.current);
    timerRef.current = window.setTimeout(() => {
      timerRef.current = null;
      setCopied(false);
    }, durationMs);
  }, [durationMs]);

  const copyText = useCallback(
    async (text: string, errorToast?: string): Promise<boolean> => {
      try {
        await navigator.clipboard.writeText(text);
        triggerCopied();
        return true;
      } catch {
        orbitActions.showToast(errorToast ?? translateGlobal("shell.clipboard"));
        return false;
      }
    },
    [triggerCopied],
  );

  return { copied, triggerCopied, copyText };
}

export function createScopeLruCache<T>(maxEntries = 24) {
  const map = new Map<string, T>();
  return {
    read(scopeKey: string): T | undefined {
      const value = map.get(scopeKey);
      if (value !== undefined) {
        map.delete(scopeKey);
        map.set(scopeKey, value);
      }
      return value;
    },
    write(scopeKey: string, value: T): void {
      map.delete(scopeKey);
      map.set(scopeKey, value);
      while (map.size > maxEntries) {
        const oldest = map.keys().next().value;
        if (oldest === undefined) break;
        map.delete(oldest);
      }
    },
    clear(): void {
      map.clear();
    },
  };
}

export function makeFilePrefetchProps(
  filePath: string,
  opts?: { hostId?: string; cwd?: string; onOpen?: () => void },
) {
  const target = opts?.hostId !== undefined || opts?.cwd !== undefined
    ? { hostId: opts.hostId, cwd: opts.cwd }
    : undefined;
  return {
    ...makePrefetchTriggerProps((intent) =>
      orbitActions.prefetchWorkspaceFile(filePath, { ...target, intent }),
    ),
    onClick: (e: MouseEvent) => {
      cancelHoverPrefetch();
      if (opts?.onOpen) {
        opts.onOpen();
      } else {
        e.stopPropagation();
        orbitActions.openFileInSidePanel(filePath, target);
      }
    },
  };
}

export function handleWheelHorizontalScroll(
  ref: RefObject<HTMLDivElement | null>,
): (e: WheelEvent<HTMLDivElement>) => void {
  return (e) => {
    const el = ref.current;
    if (!el || el.scrollWidth <= el.clientWidth) return;
    if (Math.abs(e.deltaY) > Math.abs(e.deltaX)) {
      el.scrollLeft += e.deltaY;
    }
  };
}
