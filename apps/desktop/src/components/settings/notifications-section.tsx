import { memo, useEffect, useState } from "react";
import { Bell, Check, Send, Volume2 } from "lucide-react";
import {
  SettingCard,
  SettingGroup,
  SettingRow,
  SettingSectionHeader,
  SettingSelect,
  SettingToggleRow,
  type SettingSelectOption,
} from "@/components/settings/settings-primitives";
import { Button } from "@/components/ui/button";
import { type MessageKey, useI18n } from "@/lib/i18n";
import { playSoftNotificationChime } from "@/lib/notification-sound";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const HOUR_OPTIONS: readonly SettingSelectOption<number>[] = Array.from({ length: 24 }, (_, h) => ({
  value: h,
  label: `${String(h).padStart(2, "0")}:00`,
  mono: true,
}));

const readNotificationPermission = () =>
  typeof window !== "undefined" && "Notification" in window ? Notification.permission : "unsupported";

export const NotificationsSection = memo(function NotificationsSection() {
  const { t } = useI18n();
  const notifyOnApproval = useOrbitSelector((s) => s.notifyOnApproval);
  const notifyOnTurnComplete = useOrbitSelector((s) => s.notifyOnTurnComplete);
  const notifyOnAgentError = useOrbitSelector((s) => s.notifyOnAgentError);
  const notifyOnGoalFinished = useOrbitSelector((s) => s.notifyOnGoalFinished);
  const notifySoundEnabled = useOrbitSelector((s) => s.notifySoundEnabled);
  const notifyQuietHoursEnabled = useOrbitSelector((s) => s.notifyQuietHoursEnabled);
  const notifyQuietStartHour = useOrbitSelector((s) => s.notifyQuietStartHour);
  const notifyQuietEndHour = useOrbitSelector((s) => s.notifyQuietEndHour);
  const [permission, setPermission] = useState<string>(readNotificationPermission);

  useEffect(() => {
    if (typeof window === "undefined") return;
    const sync = () => setPermission(readNotificationPermission());
    window.addEventListener("focus", sync);
    return () => window.removeEventListener("focus", sync);
  }, []);

  const ensurePermissionIfDefault = async () => {
    if (typeof window === "undefined" || !("Notification" in window) || Notification.permission !== "default") return;
    try { setPermission(await Notification.requestPermission()); }
    catch { setPermission(readNotificationPermission()); }
  };

  const isBlocked = permission === "denied" || permission === "unsupported";
  const alertCategories: { id: MessageKey; desc: MessageKey; checked: boolean; prefKey: "notifyOnApproval" | "notifyOnTurnComplete" | "notifyOnAgentError" | "notifyOnGoalFinished" }[] = [
    { id: "settings.notifyApproval", desc: "settings.notifyApprovalDesc", checked: notifyOnApproval, prefKey: "notifyOnApproval" },
    { id: "settings.notifyTurnComplete", desc: "settings.notifyTurnCompleteDesc", checked: notifyOnTurnComplete, prefKey: "notifyOnTurnComplete" },
    { id: "settings.notifyAgentError", desc: "settings.notifyAgentErrorDesc", checked: notifyOnAgentError, prefKey: "notifyOnAgentError" },
    { id: "settings.notifyGoalFinished", desc: "settings.notifyGoalFinishedDesc", checked: notifyOnGoalFinished, prefKey: "notifyOnGoalFinished" },
  ];

  return (
    <div className="flex flex-col gap-6">
      <SettingSectionHeader title={t("settings.notificationsTitle")} description={t("settings.notificationsDesc")} />

      <SettingGroup title={t("settings.notifyPermissionGroup")}>
        <SettingCard>
          <SettingRow
            settingId="settings.desktopNotificationPermission"
            title={t("settings.desktopNotificationPermission")}
            description={t(
              permission === "granted" ? "settings.notifyPermissionGranted"
                : permission === "denied" ? "settings.notifyPermissionDenied"
                : "settings.notifyPermissionDefault",
            )}
          >
            {permission === "granted" ? (
              <div className="flex items-center gap-2">
                <Button type="button" variant="outline" size="xs" onClick={() => orbitActions.sendTestDesktopNotification()} className="h-[28px] gap-2 text-[13px]">
                  <Send className="size-[12px]" /><span>{t("settings.notifyTest")}</span>
                </Button>
                <span className="text-signal-success inline-flex items-center gap-2 text-[13px] font-medium">
                  <Check className="size-[14px]" />{t("settings.notifyEnabled")}
                </span>
              </div>
            ) : permission === "default" ? (
              <Button type="button" size="sm" className="text-[13px]" onClick={() => void ensurePermissionIfDefault()}>
                <Bell className="size-[14px]" /><span>{t("settings.notifyEnable")}</span>
              </Button>
            ) : (
              <span className="text-ink-muted text-[13px]">{t(permission === "denied" ? "settings.notifyBlocked" : "settings.notifyUnavailable")}</span>
            )}
          </SettingRow>
        </SettingCard>
      </SettingGroup>

      <SettingGroup title={t("settings.notifyDesktopEvents")}>
        <SettingCard>
          {alertCategories.map((cat) => (
            <SettingToggleRow
              key={cat.id}
              settingId={cat.id}
              title={t(cat.id)}
              description={t(cat.desc)}
              checked={cat.checked}
              disabled={isBlocked}
              onChange={(v) => {
                orbitActions.setNotificationPrefs({ [cat.prefKey]: v });
                if (v) void ensurePermissionIfDefault();
              }}
            />
          ))}

          <SettingToggleRow
            settingId="settings.notificationSoundTitle"
            title={t("settings.notificationSoundTitle")}
            description={t("settings.notificationSoundDesc")}
            checked={notifySoundEnabled}
            disabled={isBlocked}
            onChange={(v) => orbitActions.setNotificationPrefs({ notifySoundEnabled: v })}
            extra={
              <Button type="button" variant="outline" size="xs" disabled={isBlocked} onClick={() => void playSoftNotificationChime("default")} className="h-[28px] gap-2 text-[13px]">
                <Volume2 className="text-ink-muted size-[13px]" /><span>{t("settings.testSound")}</span>
              </Button>
            }
          />

          <SettingToggleRow
            settingId="settings.notifyQuietHours"
            title={t("settings.notifyQuietHours")}
            description={t("settings.notifyQuietHoursDesc")}
            checked={notifyQuietHoursEnabled}
            disabled={isBlocked}
            onChange={(v) => orbitActions.setNotificationPrefs({ notifyQuietHoursEnabled: v })}
          />

          {notifyQuietHoursEnabled && (
            <div data-disabled={isBlocked ? "" : undefined} className="bg-surface-recessed/35 flex flex-wrap items-center justify-between gap-x-6 gap-y-2 px-4 py-3">
              {[
                { label: t("settings.notifyQuietStart"), value: notifyQuietStartHour, key: "notifyQuietStartHour" as const },
                { label: t("settings.notifyQuietEnd"), value: notifyQuietEndHour, key: "notifyQuietEndHour" as const },
              ].map((item) => (
                <div key={item.key} className="flex items-center gap-2">
                  <span className={cn("text-ink-secondary text-[13px] transition-opacity", isBlocked && "opacity-55")}>{item.label}</span>
                  <SettingSelect<number>
                    size="sm"
                    ariaLabel={item.label}
                    value={item.value}
                    options={HOUR_OPTIONS}
                    disabled={isBlocked}
                    triggerClassName="min-w-[86px]"
                    menuClassName="min-w-[104px]"
                    onChange={(hour) => orbitActions.setNotificationPrefs({ [item.key]: hour })}
                  />
                </div>
              ))}
            </div>
          )}
        </SettingCard>
      </SettingGroup>
    </div>
  );
});
