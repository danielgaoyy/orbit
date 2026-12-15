import { isTextInputEvent } from "@/lib/input-guards";
import { memo, useEffect, useLayoutEffect, useMemo, useState } from "react";
import { AlertTriangle, ArrowLeftRight, Search } from "lucide-react";
import {
  SettingCard,
  SettingGroupLabel,
  SettingSectionHeader,
} from "@/components/settings/settings-primitives";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { ShortcutKbd } from "@/components/ui/kbd";
import { useI18n } from "@/lib/i18n";
import { modSymbol } from "@/lib/keybindings";
import { isMacDesktop } from "@/lib/orbit-ipc";
import {
  SHORTCUT_ACTIONS,
  type ShortcutActionDefinition,
  type ShortcutActionId,
  eventToChord,
  findShortcutConflicts,
  formatChordForDisplay,
  getEffectiveChord,
  isOsReservedChord,
  swapShortcutBinding,
} from "@/lib/shortcut-registry";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

interface DisplayShortcutRow {
  group: string;
  action: string;
  keys: string;
  actionId?: ShortcutActionId;
  settingId?: string;
  isCustomized?: boolean;
}

interface PendingConflictState {
  actionId: ShortcutActionId;
  candidateChord: string;
  conflict: ShortcutActionDefinition;
}

export const ShortcutsSection = memo(function ShortcutsSection({ jumpTo }: { jumpTo?: string }) {
  const { locale, t } = useI18n();
  const enterToSend = useOrbitSelector((s) => s.enterToSend);
  const activeTurnSendBehavior = useOrbitSelector((s) => s.activeTurnSendBehavior);
  const customKeybindings = useOrbitSelector((s) => s.customKeybindings);

  const [query, setQuery] = useState("");
  const [recordingId, setRecordingId] = useState<ShortcutActionId | null>(null);
  const [reservedWarning, setReservedWarning] = useState<{
    actionId: ShortcutActionId;
    chord: string;
  } | null>(null);
  const [pendingConflict, setPendingConflict] = useState<PendingConflictState | null>(null);

  const isMac = isMacDesktop();
  const mod = modSymbol();
  const shift = isMac ? "⇧" : "Shift+";

  useLayoutEffect(() => {
    if (jumpTo) setQuery("");
  }, [jumpTo]);

  // Capture live chord while recording
  useEffect(() => {
    if (!recordingId) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (isTextInputEvent(e)) return;
      e.preventDefault();
      e.stopPropagation();

      if (e.key === "Escape" && !e.metaKey && !e.ctrlKey && !e.altKey && !e.shiftKey) {
        setRecordingId(null);
        setReservedWarning(null);
        return;
      }

      const chord = eventToChord(e, isMac);
      if (!chord) return;

      if (isOsReservedChord(chord, isMac)) {
        setReservedWarning({ actionId: recordingId, chord });
        setPendingConflict(null);
        return;
      }

      const conflicts = findShortcutConflicts(recordingId, chord, customKeybindings);
      if (conflicts.length > 0) {
        setReservedWarning(null);
        setPendingConflict({
          actionId: recordingId,
          candidateChord: chord,
          conflict: conflicts[0],
        });
        setRecordingId(null);
        return;
      }

      orbitActions.setCustomKeybinding(recordingId, chord);
      setRecordingId(null);
      setReservedWarning(null);
      setPendingConflict(null);
    };

    window.addEventListener("keydown", onKeyDown, true);
    return () => window.removeEventListener("keydown", onKeyDown, true);
  }, [recordingId, isMac, customKeybindings]);

  const groups = useMemo(() => {
    const navGroup = t("settings.groupNavigation");
    const composerGroup = t("settings.groupComposer");
    const approvalsGroup = t("settings.groupApprovals");

    const rows: DisplayShortcutRow[] = SHORTCUT_ACTIONS.map((def) => {
      const effectiveChord = getEffectiveChord(def.id, customKeybindings);
      const isCustomized = effectiveChord !== def.defaultChord;
      const displayPrimary = formatChordForDisplay(effectiveChord, isMac);
      const displayKeys =
        !isCustomized && def.altDefaultChord
          ? `${displayPrimary} / ${formatChordForDisplay(def.altDefaultChord, isMac)}`
          : displayPrimary;

      return {
        group: t(def.groupKey),
        action: t(def.labelKey),
        keys: displayKeys,
        actionId: def.id,
        settingId: def.labelKey,
        isCustomized,
      };
    });

    // Read-only contextual shortcuts (fixed behavior / range chords)
    const primarySendKeys = enterToSend ? "Enter" : `${mod}Enter`;
    const alternateSendKeys = enterToSend ? `${mod}Enter` : `${mod}${shift}Enter`;
    rows.push(
      { group: navGroup, action: t("settings.scSwitchConversation"), keys: `${mod}1 .. ${mod}9` },
      {
        group: composerGroup,
        action:
          activeTurnSendBehavior === "steer"
            ? t("settings.scSendOrSteerPrompt")
            : t("settings.scSendPrompt"),
        keys: primarySendKeys,
      },
      {
        group: composerGroup,
        action: t("settings.scNewLine"),
        keys: enterToSend ? `${shift}Enter` : "Enter",
      },
      {
        group: composerGroup,
        action:
          activeTurnSendBehavior === "steer"
            ? t("settings.scQueueFollowUp")
            : t("settings.scSteerAgent"),
        keys: alternateSendKeys,
      },
      { group: composerGroup, action: t("settings.scStopGeneration"), keys: "Esc Esc" },
      { group: approvalsGroup, action: t("settings.scQuickSelectOption"), keys: "1 .. 9" },
    );

    const q = query.trim().toLowerCase();
    const filtered = q
      ? rows.filter(
          (b) =>
            b.action.toLowerCase().includes(q) ||
            b.group.toLowerCase().includes(q) ||
            b.keys.toLowerCase().includes(q),
        )
      : rows;

    const map = new Map<string, DisplayShortcutRow[]>();
    for (const item of filtered) {
      const list = map.get(item.group) ?? [];
      list.push(item);
      map.set(item.group, list);
    }
    return Array.from(map.entries());
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [locale, isMac, mod, shift, query, enterToSend, activeTurnSendBehavior, customKeybindings]);

  return (
    <div className="flex flex-col gap-6">
      <SettingSectionHeader
        title={t("settings.shortcutsTitle")}
        description={t("settings.shortcutsDesc")}
      />

      <div className="relative" data-setting-id="settings.searchShortcutsPlaceholder">
        <Search className="text-ink-faint pointer-events-none absolute top-1/2 left-3 size-[14px] -translate-y-1/2" />
        <Input
          type="text"
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          aria-label={t("settings.searchShortcutsPlaceholder")}
          placeholder={t("settings.searchShortcutsPlaceholder")}
          className="h-[34px] rounded-[10px] pl-[32px] text-[13px]"
        />
      </div>

      {groups.length === 0 ? (
        <div className="text-ink-muted py-8 text-center text-[13px]">
          {t("settings.noMatchingShortcuts")}
        </div>
      ) : (
        <div className="flex flex-col gap-6">
          {groups.map(([groupName, items]) => (
            <div key={groupName} className="flex flex-col gap-3">
              <SettingGroupLabel>{groupName}</SettingGroupLabel>
              <SettingCard>
                {items.map((item) => {
                  const isRecording = Boolean(item.actionId && recordingId === item.actionId);
                  const showReserved =
                    Boolean(item.actionId && reservedWarning?.actionId === item.actionId);
                  const showConflict =
                    Boolean(item.actionId && pendingConflict?.actionId === item.actionId);

                  return (
                    <div
                      key={item.actionId ?? item.action}
                      data-setting-id={item.settingId}
                      className="relative flex flex-col"
                    >
                      <div className="flex items-center justify-between gap-4 px-4 py-2">
                        <div className="flex min-w-0 items-center gap-2">
                          <span className="text-ink-primary truncate text-[13px]">
                            {item.action}
                          </span>
                          {item.isCustomized && (
                            <span className="bg-surface-recessed text-ink-muted rounded px-2 py-1 text-[11px] font-medium">
                              {t("settings.shortcutsCustomBadge")}
                            </span>
                          )}
                        </div>

                        <div className="flex shrink-0 items-center gap-2">
                          {item.actionId ? (
                            <button
                              type="button"
                              data-orbit-shortcut-recorder={isRecording ? "true" : undefined}
                              onClick={() => {
                                setReservedWarning(null);
                                setPendingConflict(null);
                                setRecordingId((cur) =>
                                  cur === item.actionId ? null : item.actionId!,
                                );
                              }}
                              onBlur={() => {
                                if (isRecording) setRecordingId(null);
                              }}
                              title={t("settings.shortcutsClickToRecord")}
                              aria-label={`${item.action}: ${item.keys}`}
                              className={cn(
                                "inline-flex min-h-[26px] cursor-pointer items-center justify-center rounded-[7px] transition-colors outline-none focus-visible:ring-1 focus-visible:ring-border-strong",
                                isRecording
                                  ? "border-border-strong bg-surface-raised text-ink-primary ring-border-strong min-w-[84px] border px-3 ring-1"
                                  : "hover:bg-surface-recessed -mr-2 px-2 py-1",
                              )}
                            >
                              {isRecording ? (
                                <span className="font-sans text-[11px] font-medium">
                                  {t("settings.shortcutsPressKeys")}
                                </span>
                              ) : (
                                <ShortcutKbd keys={item.keys} className="shrink-0" />
                              )}
                            </button>
                          ) : (
                            <ShortcutKbd keys={item.keys} className="shrink-0" />
                          )}
                        </div>
                      </div>

                      {showReserved && reservedWarning && (
                        <div className="border-border-subtle bg-signal-warning-bg text-signal-warning flex items-start justify-between gap-2 border-t px-4 py-2 text-[13px] leading-[1.45]">
                          <span className="flex min-w-0 items-start gap-2">
                            <span className="flex h-[1lh] shrink-0 items-center">
                              <AlertTriangle className="size-3.5 shrink-0" />
                            </span>
                            <span className="min-w-0 break-words">
                              {t("settings.shortcutsReservedError", {
                                keys: formatChordForDisplay(reservedWarning.chord, isMac),
                              })}
                            </span>
                          </span>
                        </div>
                      )}

                      {showConflict && pendingConflict && (
                        <div className="border-border-subtle bg-signal-warning-bg text-signal-warning flex flex-wrap items-start justify-between gap-2 border-t px-4 py-2 text-[13px] leading-[1.45]">
                          <span className="flex min-w-0 flex-1 items-start gap-2">
                            <span className="flex h-[1lh] shrink-0 items-center">
                              <AlertTriangle className="size-3.5 shrink-0" />
                            </span>
                            <span className="min-w-0 break-words">
                              {t("settings.shortcutsConflictNotice", {
                                keys: formatChordForDisplay(pendingConflict.candidateChord, isMac),
                                action: t(pendingConflict.conflict.labelKey),
                              })}
                            </span>
                          </span>
                          <div className="flex shrink-0 items-center gap-2">
                            <Button
                              type="button"
                              size="sm"
                              variant="outline"
                              onClick={() => setPendingConflict(null)}
                              className="h-[24px] px-2 text-[11px]"
                            >
                              {t("common.cancel")}
                            </Button>
                            <Button
                              type="button"
                              size="sm"
                              onClick={() => {
                                const previous = getEffectiveChord(pendingConflict.actionId, customKeybindings, isMac);
                                const reserved = [pendingConflict.candidateChord, previous].find(chord => isOsReservedChord(chord, isMac));
                                if (reserved) {
                                  setReservedWarning({ actionId: pendingConflict.actionId, chord: reserved });
                                  setPendingConflict(null);
                                  return;
                                }
                                const swapped = swapShortcutBinding(
                                  pendingConflict.actionId,
                                  pendingConflict.candidateChord,
                                  pendingConflict.conflict.id,
                                  customKeybindings,
                                  isMac,
                                );
                                orbitActions.setCustomKeybindings(swapped);
                                setPendingConflict(null);
                              }}
                              className="h-[24px] gap-1 px-2 text-[11px]"
                            >
                              <ArrowLeftRight className="size-3" />
                              {t("settings.shortcutsSwap")}
                            </Button>
                          </div>
                        </div>
                      )}
                    </div>
                  );
                })}
              </SettingCard>
            </div>
          ))}
        </div>
      )}
    </div>
  );
});
