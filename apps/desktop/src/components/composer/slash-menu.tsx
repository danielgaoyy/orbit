import { useEffect, useMemo, useRef } from "react";
import { Check, ChevronDown, ChevronUp } from "lucide-react";
import { useI18n } from "@/lib/i18n";
import { modSymbol } from "@/lib/keybindings";
import type { SessionMode } from "@/lib/orbit-ipc";
import { resolveSlashCommandIcon } from "@/lib/slash-command-icon";
import {
  SLASH_GROUP_LABEL_KEY,
  filterSlashCommands,
  isSlashCommandDescriptor,
  isSlashCommandSessionRequired,
  isSlashPermissionModeSelected,
  resolveSlashCommandGroup,
  resolveSlashDescription,
  type AnySlashCommandItem,
  type SlashCommandGroupId,
} from "@/lib/slash-commands";
import { ShortcutKbd } from "@/components/ui/overlays";
import { ScrollArea } from "@/components/ui/scroll-area";
import { cn } from "@/lib/utils";

export {
  filterSlashCommands,
  isSlashCommandSessionRequired,
  resolveSlashCommandGroup,
  resolveSlashCommandIcon,
  resolveSlashDescription,
  type AnySlashCommandItem,
  type SlashCommandGroupId,
};

export const SLASH_MENU_LISTBOX_ID = "orbit-composer-slash-menu";

export function slashOptionId(index: number): string {
  return `orbit-slash-opt-${index}`;
}

interface SlashCommandMenuProps {
  items: AnySlashCommandItem[];
  query: string;
  activeIndex: number;
  activeMode?: SessionMode;
  fastModeActive?: boolean;
  moreCount?: number;
  moreExpanded?: boolean;
  onToggleMore?: () => void;
  onHoverIndex: (index: number) => void;
  onSelect: (item: AnySlashCommandItem) => void;
}

export function SlashCommandMenu({
  items,
  query,
  activeIndex,
  activeMode,
  fastModeActive = false,
  moreCount = 0,
  moreExpanded = false,
  onToggleMore,
  onHoverIndex,
  onSelect,
}: SlashCommandMenuProps) {
  const { t } = useI18n();
  const listRef = useRef<HTMLDivElement | null>(null);
  const mod = modSymbol();
  const isUnfiltered = query.trim().length === 0;
  const showMoreRow = isUnfiltered && Boolean(onToggleMore) && moreCount > 0 && !moreExpanded;
  const showCollapseRow = isUnfiltered && Boolean(onToggleMore) && moreCount > 0 && moreExpanded;
  const moreRowIdx = items.length;

  useEffect(() => {
    const container = listRef.current;
    if (!container) return;
    const activeEl = container.querySelector<HTMLElement>(`[data-slash-idx="${activeIndex}"]`);
    activeEl?.scrollIntoView({ block: "nearest" });
  }, [activeIndex]);

  const groupStartIndices = useMemo(() => {
    const map = new Map<number, SlashCommandGroupId | "primary">();
    if (!isUnfiltered) return map;
    const hasTiers = items.some((c) => isSlashCommandDescriptor(c));
    let prev: SlashCommandGroupId | "primary" | null = null;
    for (let i = 0; i < items.length; i += 1) {
      const item = items[i];
      const g: SlashCommandGroupId | "primary" =
        hasTiers && isSlashCommandDescriptor(item) && item.tier === "primary"
          ? "primary"
          : resolveSlashCommandGroup(item);
      if (g !== prev) {
        // Omit header on Top-10 primary tier when secondary commands are collapsed for cleaner scan
        if (!(g === "primary" && !moreExpanded && hasTiers)) {
          map.set(i, g);
        }
        prev = g;
      }
    }
    return map;
  }, [items, isUnfiltered, moreExpanded]);

  if (items.length === 0) return null;

  const resolveBadgeLabel = (cmd: AnySlashCommandItem): string | null => {
    if (isSlashCommandDescriptor(cmd)) {
      if (cmd.source === "custom_command") return t("composer.slashBadgeCommand");
      if (cmd.source === "skill") return t("composer.slashBadgeSkill");
      if (cmd.source === "mcp_prompt") return cmd.source_badge || t("composer.slashBadgeMcp");
      if (cmd.source === "provider") return cmd.source_badge || t("composer.slashBadgeProvider");
    }
    if (cmd.icon_key === "command") return t("composer.slashBadgeCommand");
    if (cmd.icon_key === "skill") return t("composer.slashBadgeSkill");
    return null;
  };

  return (
    <div
      id={SLASH_MENU_LISTBOX_ID}
      role="listbox"
      aria-label={t("composer.actions")}
      className="text-popover-foreground floating-surface orbit-inline-menu-up border-border-default absolute right-0 bottom-full left-0 z-40 mb-2 overflow-hidden rounded-[14px] border"
    >
      <ScrollArea viewportRef={listRef} viewportClassName="max-h-72 p-1.5">
        {items.map((cmd, idx) => {
          const Icon = resolveSlashCommandIcon(cmd.id, cmd.icon_key);
          const active = idx === activeIndex;
          const groupHeader = groupStartIndices.get(idx);
          const shortcut = cmd.shortcut_key ? `${mod}${cmd.shortcut_key}` : null;
          const localizedDesc = resolveSlashDescription(cmd, t);
          const modeActive = isSlashPermissionModeSelected(cmd.id, activeMode);
          const isFastCmd = cmd.id === "fast";
          const argHint = "argument_hint" in cmd ? cmd.argument_hint : null;
          const badgeLabel = shortcut ? null : resolveBadgeLabel(cmd);

          return (
            <div key={cmd.id}>
              {groupHeader && (
                <div
                  className={cn(
                    "text-ink-faint px-2.5 pt-1 pb-1 text-[11px] font-medium tracking-[0.04em] uppercase select-none",
                    idx > 0 && "border-border-subtle mt-1 border-t pt-2",
                  )}
                >
                  {groupHeader === "primary"
                    ? t("composer.slashGroupPrimary")
                    : t(SLASH_GROUP_LABEL_KEY[groupHeader])}
                </div>
              )}
              <button
                id={slashOptionId(idx)}
                role="option"
                aria-selected={active}
                type="button"
                data-slash-idx={idx}
                title={[cmd.command, argHint, localizedDesc].filter(Boolean).join(" — ")}
                onMouseEnter={() => onHoverIndex(idx)}
                onMouseDown={(e) => {
                  // Keep focus inside composer textarea
                  e.preventDefault();
                  onSelect(cmd);
                }}
                className={cn(
                  "flex w-full cursor-pointer items-center justify-between gap-3 overflow-hidden rounded-[9px] px-2.5 py-1.5 text-left transition-colors duration-110",
                  active
                    ? "bg-accent text-ink-primary"
                    : "text-ink-secondary hover:bg-accent/60 hover:text-ink-primary",
                )}
              >
                <div className="flex min-w-0 flex-1 items-center gap-2.5">
                  <Icon
                    className={cn(
                      "size-4 shrink-0 stroke-[1.75]",
                      active || modeActive ? "text-ink-primary" : "text-ink-muted",
                    )}
                  />
                  <div className="flex min-w-0 flex-1 items-baseline gap-2">
                    <span
                      className={cn(
                        "text-ink-primary min-w-0 truncate font-mono text-[13px] font-medium",
                        argHint || localizedDesc ? "max-w-[55%] shrink-0" : "flex-1",
                      )}
                    >
                      {cmd.command}
                    </span>
                    {argHint && (
                      <span className="text-ink-faint min-w-0 max-w-[30%] shrink-0 truncate font-mono text-[11px]">
                        {argHint}
                      </span>
                    )}
                    {localizedDesc && (
                      <span className="text-ink-muted min-w-0 flex-1 truncate text-[11px]">
                        {localizedDesc}
                      </span>
                    )}
                  </div>
                </div>
                <div className="flex shrink-0 items-center gap-1.5">
                  {modeActive && (
                    <span className="text-ink-primary inline-flex items-center gap-1 text-[11px] font-medium">
                      <Check className="size-3.5 stroke-[2]" />
                    </span>
                  )}
                  {isFastCmd && fastModeActive && (
                    <span className="bg-signal-info-bg text-signal-info rounded px-1.5 py-0.5 text-[11px] font-medium">
                      {t("composer.slashStateOn")}
                    </span>
                  )}
                  {shortcut ? (
                    <ShortcutKbd keys={shortcut} className="shrink-0" />
                  ) : badgeLabel ? (
                    <span className="bg-surface-recessed text-ink-muted shrink-0 rounded px-1.5 py-0.5 text-[11px] font-medium">
                      {badgeLabel}
                    </span>
                  ) : null}
                </div>
              </button>
            </div>
          );
        })}

        {showMoreRow && (
          <div className="border-border-subtle mt-1 border-t pt-1">
            <button
              id={slashOptionId(moreRowIdx)}
              role="option"
              aria-selected={activeIndex === moreRowIdx}
              type="button"
              data-slash-idx={moreRowIdx}
              onMouseEnter={() => onHoverIndex(moreRowIdx)}
              onMouseDown={(e) => {
                e.preventDefault();
                onToggleMore?.();
              }}
              className={cn(
                "flex w-full cursor-pointer items-center justify-between gap-2 rounded-[9px] px-2.5 py-1.5 text-left text-[12px] font-medium transition-colors duration-110",
                activeIndex === moreRowIdx
                  ? "bg-accent text-ink-primary"
                  : "text-ink-muted hover:bg-accent/60 hover:text-ink-primary",
              )}
            >
              <span>{t("composer.slashMoreCommands", { count: moreCount })}</span>
              <ChevronDown className="size-3.5 shrink-0" />
            </button>
          </div>
        )}

        {showCollapseRow && (
          <div className="border-border-subtle mt-1 border-t pt-1">
            <button
              type="button"
              onMouseDown={(e) => {
                e.preventDefault();
                onToggleMore?.();
              }}
              className="text-ink-muted hover:bg-accent/60 hover:text-ink-primary flex w-full cursor-pointer items-center justify-between gap-2 rounded-[9px] px-2.5 py-1.5 text-left text-[12px] font-medium transition-colors duration-110"
            >
              <span>{t("composer.slashFewerCommands")}</span>
              <ChevronUp className="size-3.5 shrink-0" />
            </button>
          </div>
        )}
      </ScrollArea>
    </div>
  );
}
