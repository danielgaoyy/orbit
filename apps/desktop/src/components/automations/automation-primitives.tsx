import type { ReactNode } from "react";
import { ArrowUpRight } from "lucide-react";
import {
  PROVIDER_LIST,
  formatProviderLabel,
  type ProviderKind,
  type SessionMode,
} from "@/lib/orbit-ipc";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog-tabs";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { SimpleTooltip } from "@/components/ui/overlays";
import { ScrollArea } from "@/components/ui/scroll-area";
import type { SettingSelectOption } from "@/components/settings/settings-primitives";
import { orbitActions } from "@/state/orbit-store";
import { cn, shortDir } from "@/lib/utils";

export type SimpleSessionMode = "auto" | "accept_edits" | "full_access" | "plan" | "default";

export interface ProjectChoice {
  path: string;
  name: string;
  branch: string | null;
}

export const PROVIDER_OPTIONS: SettingSelectOption<ProviderKind>[] = PROVIDER_LIST.map((p) => ({
  value: p.id,
  label: p.label,
}));

export const PERMISSION_OPTIONS: SettingSelectOption<SimpleSessionMode>[] = [
  { value: "auto", label: "Auto", description: "Guardian risk filter" },
  { value: "accept_edits", label: "Accept Edits", description: "Auto-approve file edits" },
  { value: "full_access", label: "Full Access", description: "Unattended edits & commands" },
  { value: "plan", label: "Plan (Read-only)", description: "Inspect without modifying files" },
  { value: "default", label: "Ask", description: "Prompt before tool calls" },
];

export const shortWorkspaceName = shortDir;

export function toDefaultSimpleMode(mode: SessionMode | string | undefined): SimpleSessionMode {
  return mode === "default" || mode === "auto" || mode === "accept_edits" || mode === "full_access"
    ? mode
    : "accept_edits";
}

export function buildProviderOptions(
  installed: readonly ProviderKind[],
  current?: ProviderKind,
): SettingSelectOption<ProviderKind>[] {
  const opts =
    installed.length > 0
      ? PROVIDER_LIST.filter((p) => installed.includes(p.id)).map((p) => ({ value: p.id, label: p.label }))
      : [...PROVIDER_OPTIONS];
  if (current && !opts.some((o) => o.value === current)) {
    opts.push({ value: current, label: formatProviderLabel(current) });
  }
  return opts;
}

export function buildProjectOptions(
  projects: readonly ProjectChoice[],
  currentCwd?: string,
): SettingSelectOption<string>[] {
  const opts: SettingSelectOption<string>[] = projects.map((p) => ({
    value: p.path,
    label: p.name,
    description: p.branch ?? undefined,
  }));
  if (currentCwd && !opts.some((o) => o.value === currentCwd)) {
    opts.unshift({ value: currentCwd, label: shortWorkspaceName(currentCwd) });
  }
  return opts;
}

export const AUTOMATION_CARD_CLASS =
  "border-border/80 bg-elevated/35 divide-border/70 divide-y overflow-hidden rounded-xl border";
export const AUTOMATION_ROW_CLASS =
  "group flex items-center justify-between gap-3 px-4 py-2.5 transition-colors hover:bg-black/[0.02] dark:hover:bg-white/[0.025]";

export function AutomationSection({
  title,
  count,
  actions,
  empty,
  emptyMessage,
  children,
}: {
  title: string;
  count?: ReactNode;
  actions?: ReactNode;
  empty?: boolean;
  emptyMessage?: string;
  children?: ReactNode;
}) {
  return (
    <div className="flex flex-col gap-2">
      <div className="flex items-center justify-between gap-2 px-0.5">
        <div className="text-muted-foreground/80 flex items-center gap-1.5 text-[11.5px] font-medium">
          <span>{title}</span>
          {count !== undefined && count !== null && (
            <span className="text-muted-foreground/60 tabular-nums">{count}</span>
          )}
        </div>
        {actions}
      </div>
      {empty && emptyMessage ? (
        <div className="border-border/65 text-muted-foreground/75 rounded-xl border border-dashed px-4 py-3 text-[12px]">
          {emptyMessage}
        </div>
      ) : (
        children
      )}
    </div>
  );
}

export function AutomationFormDialog({
  open,
  onOpenChange,
  title,
  description,
  descriptionSrOnly = false,
  maxWidthClass = "max-w-[480px]",
  scrollable = false,
  saving = false,
  submitDisabled = false,
  submitLabel,
  showSpinner = false,
  onSubmit,
  children,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  description: string;
  descriptionSrOnly?: boolean;
  maxWidthClass?: string;
  scrollable?: boolean;
  saving?: boolean;
  submitDisabled?: boolean;
  submitLabel: string;
  showSpinner?: boolean;
  onSubmit: () => void;
  children: ReactNode;
}) {
  return (
    <Dialog open={open} onOpenChange={(next) => !saving && onOpenChange(next)}>
      <DialogContent
        closeDisabled={saving}
        onKeyDown={(e) => {
          if (e.key === "Escape" && (e.nativeEvent.isComposing || e.keyCode === 229)) {
            e.stopPropagation();
          }
        }}
        className={cn("gap-0 p-0", maxWidthClass)}
      >
        <DialogHeader className="px-5 pt-5 pb-3">
          <DialogTitle className="text-[15px]">{title}</DialogTitle>
          <DialogDescription className={descriptionSrOnly ? "sr-only" : "text-[12px]"}>
            {description}
          </DialogDescription>
        </DialogHeader>
        {scrollable ? (
          <ScrollArea viewportClassName="max-h-[min(72vh,580px)] px-5 pb-4">{children}</ScrollArea>
        ) : (
          <div className="px-5 pb-4">{children}</div>
        )}
        <DialogFooter className="border-border-subtle border-t px-5 py-3">
          <Button type="button" variant="outline" size="sm" disabled={saving} onClick={() => onOpenChange(false)}>
            Cancel
          </Button>
          <Button type="button" size="sm" disabled={saving || submitDisabled} onClick={onSubmit}>
            {showSpinner && saving && <OrbitSpinner size={12} />}
            <span>{submitLabel}</span>
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

export function OpenAgentButton({
  hostId,
  agentId,
  compact = false,
}: {
  hostId: string;
  agentId: string;
  compact?: boolean;
}) {
  return (
    <button
      type="button"
      onClick={() => orbitActions.selectAgent(hostId, agentId)}
      className={cn(
        "text-muted-foreground hover:text-foreground hover:bg-accent inline-flex shrink-0 cursor-pointer items-center rounded-md font-medium transition-colors",
        compact ? "h-[24px] gap-0.5 px-1.5 text-[11px]" : "h-[26px] gap-1 px-2 text-[11.5px]",
      )}
    >
      <span>Open</span>
      <ArrowUpRight className="size-3" />
    </button>
  );
}

export function InlineDeleteConfirm({
  onConfirm,
  onCancel,
}: {
  onConfirm: () => void;
  onCancel: () => void;
}) {
  return (
    <div className="flex items-center gap-1">
      <button
        type="button"
        onClick={onConfirm}
        className="cursor-pointer rounded-md bg-rose-500/12 px-2 py-1 text-[11.5px] font-medium text-rose-600 transition-colors hover:bg-rose-500/20 dark:text-rose-400"
      >
        Delete
      </button>
      <button
        type="button"
        onClick={onCancel}
        className="text-muted-foreground hover:text-foreground cursor-pointer rounded-md px-1.5 py-1 text-[11.5px]"
      >
        Cancel
      </button>
    </div>
  );
}

export function RowIconAction({
  label,
  ariaLabel,
  onClick,
  disabled,
  danger,
  children,
}: {
  label: string;
  ariaLabel?: string;
  onClick: () => void;
  disabled?: boolean;
  danger?: boolean;
  children: ReactNode;
}) {
  return (
    <SimpleTooltip label={label}>
      <button
        type="button"
        disabled={disabled}
        aria-label={ariaLabel ?? label}
        onClick={onClick}
        className={cn(
          "text-muted-foreground/75 hover:bg-accent inline-flex size-[26px] cursor-pointer items-center justify-center rounded-md transition-colors disabled:opacity-40",
          danger ? "hover:text-rose-500" : "hover:text-foreground",
        )}
      >
        {children}
      </button>
    </SimpleTooltip>
  );
}
