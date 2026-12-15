import { memo, useState, useEffect, useRef } from "react";
import { ArrowRight, Compass } from "lucide-react";
import { HostMigrationSection } from "@/components/settings/host-security-ops-panels";
import {
  SettingCard,
  SettingToggleRow,
  SettingGroup,
  SettingRow,
  SettingSectionHeader,
  SettingSelectRow,
  useHostIsOnline,
} from "@/components/settings/settings-primitives";
import { Button } from "@/components/ui/button";
import { LOCALES, useI18n } from "@/lib/i18n";
import { modSymbol } from "@/lib/keybindings";
import { isWindowsDesktop } from "@/lib/platform";
import { orbitIpc, type InstallCliResult, type DesktopShellPrefs, isWebRuntime, normalizeSemver, type SessionMode } from "@/lib/orbit-ipc";
import { type ActiveTurnSendBehavior, orbitActions, useOrbitSelector } from "@/state/orbit-store";

const languageOptions = LOCALES.map((item) => ({
  value: item.id,
  label: item.nativeName,
  description: item.nativeName !== item.englishName ? item.englishName : undefined,
}));

export const GeneralSection = memo(function GeneralSection({ hostId }: { hostId: string | null }) {
  const { locale, t } = useI18n();
  const enterToSend = useOrbitSelector((s) => s.enterToSend);
  const activeTurnSendBehavior = useOrbitSelector((s) => s.activeTurnSendBehavior);
  const draftMode = useOrbitSelector((s) => s.draftMode);
  const storeAppVersion = useOrbitSelector((s) => s.appVersion);
  const releaseUpdateInfo = useOrbitSelector((s) => s.releaseUpdateInfo);
  const checkingUpdate = useOrbitSelector((s) => s.checkingReleaseUpdate);
  const releaseCheckError = useOrbitSelector((s) => s.releaseCheckError);
  const isBrowserOffline = useOrbitSelector((s) => s.isBrowserOffline);
  const online = useHostIsOnline(hostId);
  const projectCwd = useOrbitSelector((s) => (s.selectedHostId === hostId ? s.selectedWorkspaceCwd : null));
  const mod = modSymbol();
  const autoCheckedRef = useRef(false);

  useEffect(() => {
    if (isWebRuntime() || autoCheckedRef.current || releaseUpdateInfo || checkingUpdate || isBrowserOffline) return;
    autoCheckedRef.current = true;
    void orbitActions.checkFleetUpdates({ silent: true });
  }, [releaseUpdateInfo, checkingUpdate, isBrowserOffline]);

  const normalizedDefaultMode =
    typeof draftMode === "string" && ["default", "accept_edits", "auto", "full_access"].includes(draftMode)
      ? draftMode
      : "accept_edits";
  const appVersion = normalizeSemver(storeAppVersion) ?? "0.15.29";

  return (
    <div className="flex flex-col gap-6">
      <SettingSectionHeader title={t("settings.generalTitle")} description={t("settings.generalDesc")} />

      <SettingGroup title={t("settings.groupGeneral")}>
        <SettingCard>
          <SettingSelectRow
            settingId="settings.language"
            title={t("settings.language")}
            description={t("settings.languageDesc")}
            value={locale}
            options={languageOptions}
            onChange={(nextLocale) => orbitActions.setLocale(nextLocale)}
            menuClassName="w-[216px]"
          />
          {!isWebRuntime() && <ShellSettings />}
          <SettingRow settingId="settings.setupGuide" title={t("settings.setupGuide")} description={t("settings.setupGuideDesc")}>
            <Button variant="outline" size="sm" onClick={() => orbitActions.openOnboardingGuide()} className="text-[13px]">
              <Compass className="text-ink-muted size-[13px]" />
              <span>{t("settings.openSetupGuide")}</span>
            </Button>
          </SettingRow>
        </SettingCard>
      </SettingGroup>

      <SettingGroup title={t("settings.groupSend")}>
        <SettingCard>
          <SettingSelectRow<"enter" | "mod_enter">
            settingId="settings.sendWithEnter"
            title={t("settings.sendWithEnter")}
            description={enterToSend ? t("settings.sendWithEnterOnDesc") : t("settings.sendWithEnterOffDesc", { mod })}
            value={enterToSend ? "enter" : "mod_enter"}
            options={[
              { value: "enter", label: "Enter", description: t("settings.sendShortcutEnterDesc") },
              { value: "mod_enter", label: mod === "⌘" ? "⌘ + Enter" : "Ctrl + Enter", description: t("settings.sendShortcutModEnterDesc") },
            ]}
            onChange={(val) => orbitActions.setEnterToSend(val === "enter")}
            menuClassName="w-[216px]"
          />
          <SettingSelectRow<ActiveTurnSendBehavior>
            settingId="settings.activeTurnSendBehavior"
            title={t("settings.activeTurnSendBehavior")}
            description={t("settings.activeTurnSendBehaviorDesc")}
            value={activeTurnSendBehavior}
            options={[
              { value: "queue", label: t("settings.activeTurnSendQueue"), description: t("settings.activeTurnSendQueueDesc") },
              { value: "steer", label: t("settings.activeTurnSendSteer"), description: t("settings.activeTurnSendSteerDesc") },
            ]}
            onChange={(val) => orbitActions.setActiveTurnSendBehavior(val)}
            menuClassName="w-[248px]"
          />
          <SettingSelectRow<string>
            settingId="settings.defaultPermissionMode"
            title={t("settings.defaultPermissionMode")}
            description={t("settings.defaultPermissionModeDesc")}
            value={normalizedDefaultMode}
            options={[
              { value: "default", label: t("composer.modeAlwaysAsk"), description: t("composer.modeAlwaysAskDesc") },
              { value: "accept_edits", label: t("composer.modeAcceptEdits"), description: t("composer.modeAcceptEditsDesc") },
              { value: "auto", label: t("composer.modeAuto"), description: t("composer.modeAutoDesc") },
              { value: "full_access", label: t("composer.modeFullAccess"), description: t("composer.modeFullAccessDesc") },
            ]}
            onChange={(val) => orbitActions.setDraftConfig({ mode: val as SessionMode })}
            menuClassName="w-[248px]"
          />
        </SettingCard>
      </SettingGroup>

      {!isWebRuntime() && (
        <SettingGroup title={t("settings.groupAppVersion")}>
          <SettingCard>
            <SettingRow
              settingId="settings.appVersion"
              title={t("settings.appVersion")}
              description={
                checkingUpdate ? t("settings.checking") : releaseCheckError ||
                (releaseUpdateInfo?.has_newer_version
                  ? t("settings.latestBadge", { version: releaseUpdateInfo.latest_version })
                  : releaseUpdateInfo ? t("common.upToDate") : undefined)
              }
            >
              <div className="flex items-center gap-3">
                <span className="text-ink-secondary font-mono text-[13px]">v{appVersion}</span>
                <Button variant="outline" size="sm" className="text-[13px]" onClick={() => orbitActions.openSettings("hosts")}>
                  {t("settings.manageFleet")} <ArrowRight aria-hidden className="size-[13px]" />
                </Button>
              </div>
            </SettingRow>
          </SettingCard>
        </SettingGroup>
      )}

      {hostId && <HostMigrationSection key={JSON.stringify([hostId, projectCwd])} hostId={hostId} isOnline={online} />}
    </div>
  );
});

export function cliInstallHint(res: InstallCliResult | string, t: ReturnType<typeof useI18n>["t"]) {
  if (typeof res === "string") return t("shell.cliLegacy");
  const status = res.status ?? (res.already_on_path ? "already_on_path" :
    res.added_to_path || res.restart_shell_required ? "installed_and_added_to_path" :
      "installed_manual_path_required");
  const paths = { path: res.installed_path, dir: res.bin_dir };
  if (status === "installed_manual_path_required") return t("shell.cliManual", paths);
  const installed = t(status === "already_on_path" ? "shell.cliReady" : "shell.cliAdded", paths);
  return (res.restart_shell_required ?? status === "installed_and_added_to_path")
    ? installed + " " + t("shell.cliRestart") : installed;
}

function ShellSettings() {
  const { t } = useI18n();
  const [result, setResult] = useState<InstallCliResult | string>();
  const [prefs, setPrefs] = useState<DesktopShellPrefs>();
  const [busy, setBusy] = useState(false);
  useEffect(() => {
    let active = true;
    void orbitIpc.getDesktopShellPrefs().then(value => {
      if (active) setPrefs(value);
    }).catch(error => { if (active) orbitActions.showToast(String(error)); });
    return () => { active = false; };
  }, []);
  if (!prefs) return null;

  const update = async (request: Promise<DesktopShellPrefs>) => {
    setBusy(true);
    try {
      setPrefs(await request);
    } catch (error) {
      orbitActions.showToast(String(error));
    } finally {
      setBusy(false);
    }
  };
  return <>
    <SettingToggleRow title={t("shell.tray")} checked={prefs.close_to_tray} disabled={busy}
      onChange={closeToTray => void update(orbitIpc.setDesktopShellPrefs({ closeToTray }))} />
    <SettingToggleRow title={t("shell.login")} checked={prefs.launch_at_login} disabled={busy}
      onChange={launchAtLogin => void update(orbitIpc.setDesktopShellPrefs({ launchAtLogin }))} />
    <SettingRow title="orbit CLI" description={t(isWindowsDesktop() ? "shell.cliWindows" : "shell.cliUnix")}>
      <Button size="sm" variant="outline" disabled={busy || prefs.cli_on_path}
        onClick={() => void update(orbitIpc.installCliToPath().then(res => {
          setResult(res);
          orbitActions.showToast(cliInstallHint(res, t));
          return orbitIpc.getDesktopShellPrefs();
        }))}>
        {t(prefs.cli_on_path ? "shell.installed" : isWindowsDesktop() ? "shell.install" : "shell.installUnix")}
      </Button>
    </SettingRow>
    {result !== undefined && <p data-cli-result="" className="text-ink-secondary select-text">{cliInstallHint(result, t)}</p>}
  </>;
}
