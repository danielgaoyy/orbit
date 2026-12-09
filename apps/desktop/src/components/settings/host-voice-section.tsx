import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Mic, RefreshCw } from "lucide-react";
import {
  SettingCard,
  SettingErrorBanner,
  SettingGroup,
  SettingPageHeader,
  SettingSelectRow,
  SettingToggleRow,
  type SettingSelectOption,
  useHostIsOnline,
  useHostScopedResource,
  useSerializedMutation,
} from "@/components/settings/settings-primitives";
import { Button } from "@/components/ui/button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { useI18n } from "@/lib/i18n";
import { type SystemAudioInputDevice, type VoiceConfig, type VoiceConfigState, orbitIpc, parseVoiceRpcError } from "@/lib/orbit-ipc";
import {
  type AudioInputDeviceInfo,
  findMatchingWebDeviceId,
  listAudioInputDevices,
  mergeAudioInputDevices,
  parseLabelPrefixedDeviceId,
  requestMicrophoneLabels,
} from "@/lib/voice-recorder";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const SYSTEM_DEFAULT_MIC = "default";
const MIC_POLL_INTERVAL_MS = 2500;

const sameList = <T,>(a: readonly T[], b: readonly T[], eq: (x: T, y: T) => boolean) =>
  a.length === b.length && a.every((x, i) => eq(x, b[i]));

export const HostVoiceSection = memo(function HostVoiceSection({ hostId }: { hostId: string }) {
  const { locale, t } = useI18n();
  const isOnline = useHostIsOnline(hostId);
  const voiceInputDeviceId = useOrbitSelector((s) => s.voiceInputDeviceId);
  const latestConfigRef = useRef<VoiceConfig | null>(null);
  const patchMutation = useSerializedMutation();

  const { data: state, setData: setState, loading, error, setError, reload: loadConfig } =
    useHostScopedResource<VoiceConfigState | null>({
      scopeKey: hostId,
      enabled: isOnline,
      initialData: null,
      resetOnScopeChange: false,
      fetcher: () => orbitIpc.getVoiceConfig(hostId),
      formatError: (err) => parseVoiceRpcError(err).message,
      onSuccess: (next) => {
        if (!next) return;
        latestConfigRef.current = next.config;
        orbitActions.setHostVoiceEnabled(hostId, next.config.enabled);
      },
    });

  useEffect(() => { latestConfigRef.current = null; patchMutation.reset(); }, [hostId, isOnline, patchMutation]);

  const [webAudioInputs, setWebAudioInputs] = useState<AudioInputDeviceInfo[]>([]);
  const [systemAudioInputs, setSystemAudioInputs] = useState<SystemAudioInputDevice[]>([]);
  const [needsMicPermission, setNeedsMicPermission] = useState(false);
  const [micSupported, setMicSupported] = useState(true);
  const [requestingMic, setRequestingMic] = useState(false);

  const refreshMicrophones = useCallback(async (options?: { probe?: boolean; notifyDenied?: boolean }) => {
    try {
      const [webRes, sysDevices] = await Promise.all([listAudioInputDevices(), orbitIpc.listSystemAudioInputs()]);
      let webDevices = webRes.devices;
      let needsPerm = webRes.needsPermission;
      setMicSupported((prev) => (prev === webRes.supported ? prev : webRes.supported));
      setSystemAudioInputs((prev) =>
        sameList(prev, sysDevices, (a, b) => a.name === b.name && a.is_default === b.is_default && a.transport === b.transport) ? prev : sysDevices,
      );
      if (options?.probe && webRes.supported) {
        const probed = await requestMicrophoneLabels();
        if (probed.granted) { webDevices = probed.devices; needsPerm = false; }
        else if (options.notifyDenied) orbitActions.showToast(t("voice.micAccessDenied"));
      }
      setWebAudioInputs((prev) =>
        sameList(prev, webDevices, (a, b) => a.deviceId === b.deviceId && a.label === b.label) ? prev : webDevices,
      );
      setNeedsMicPermission((prev) => (prev === needsPerm ? prev : needsPerm));
      const current = orbitActions.getSnapshot().voiceInputDeviceId;
      if (parseLabelPrefixedDeviceId(current)) {
        const matched = findMatchingWebDeviceId(webDevices, current);
        if (matched && matched !== current) orbitActions.setVoiceInputDeviceId(matched);
      }
    } catch {
      setWebAudioInputs([]);
      setNeedsMicPermission(false);
    }
  }, [t]);

  useEffect(() => {
    void refreshMicrophones();
    const onRefresh = () => void refreshMicrophones();
    const onVisible = () => { if (document.visibilityState === "visible") void refreshMicrophones(); };
    const mediaDevices = typeof navigator !== "undefined" ? navigator.mediaDevices : undefined;
    mediaDevices?.addEventListener?.("devicechange", onRefresh);
    window.addEventListener("focus", onRefresh);
    document.addEventListener("visibilitychange", onVisible);
    const pollId = window.setInterval(onVisible, MIC_POLL_INTERVAL_MS);
    return () => {
      mediaDevices?.removeEventListener?.("devicechange", onRefresh);
      window.removeEventListener("focus", onRefresh);
      document.removeEventListener("visibilitychange", onVisible);
      window.clearInterval(pollId);
    };
  }, [refreshMicrophones]);

  const patchConfig = useCallback((patch: Partial<VoiceConfig>) => {
    const prevConfig = latestConfigRef.current;
    if (!prevConfig) return;
    const nextConfig: VoiceConfig = { ...prevConfig, ...patch };
    latestConfigRef.current = nextConfig;
    setError(null);
    setState((cur) => (cur ? { ...cur, config: nextConfig } : cur));
    if (patch.enabled !== undefined) orbitActions.setHostVoiceEnabled(hostId, nextConfig.enabled);
    patchMutation.enqueue(async (isLatest) => {
      try {
        const updated = await orbitIpc.updateVoiceConfig(hostId, nextConfig);
        if (isLatest()) {
          latestConfigRef.current = updated.config;
          setState(updated);
          orbitActions.setHostVoiceEnabled(hostId, updated.config.enabled);
        }
      } catch (err) {
        const msg = parseVoiceRpcError(err).message;
        if (isLatest()) {
          latestConfigRef.current = prevConfig;
          setState((cur) => (cur ? { ...cur, config: prevConfig } : cur));
          orbitActions.setHostVoiceEnabled(hostId, prevConfig.enabled);
          setError(msg);
        }
        orbitActions.showToast(msg);
      }
    });
  }, [hostId, patchMutation, setError, setState]);

  const mergedMicrophones = useMemo(() => mergeAudioInputDevices(webAudioInputs, systemAudioInputs), [webAudioInputs, systemAudioInputs]);
  const micOptions = useMemo<SettingSelectOption<string>[]>(() => {
    const defaultLabel = mergedMicrophones.defaultSystemDeviceName
      ? t("voice.micSystemDefaultNamed", { name: mergedMicrophones.defaultSystemDeviceName })
      : t("voice.micSystemDefault");
    const opts: SettingSelectOption<string>[] = [
      { value: SYSTEM_DEFAULT_MIC, label: defaultLabel },
      ...mergedMicrophones.devices.map((dev, idx) => ({ value: dev.deviceId, label: dev.label || t("voice.micDeviceFallback", { index: idx + 1 }) })),
    ];
    if (voiceInputDeviceId && !opts.some((opt) => opt.value === voiceInputDeviceId)) {
      opts.push({ value: voiceInputDeviceId, label: t("voice.micUnavailable") });
    }
    return opts;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [mergedMicrophones, voiceInputDeviceId, locale]);

  const languageOptions: SettingSelectOption<string>[] = [
    { value: "auto", label: t("voice.langAuto") },
    { value: "en", label: "English" },
    { value: "zh", label: "中文" },
    { value: "ja", label: "日本語" },
  ];

  const cfg = state?.config;
  const voiceSubDisabled = !isOnline || Boolean(cfg && !cfg.enabled);
  const micDisabled = (!micSupported && systemAudioInputs.length === 0) || Boolean(cfg && !cfg.enabled);

  const microphoneRow = (
    <SettingSelectRow<string>
      settingId="voice.microphoneTitle"
      title={t("voice.microphoneTitle")}
      description={t("voice.microphoneDesc")}
      disabled={micDisabled}
      value={voiceInputDeviceId ?? SYSTEM_DEFAULT_MIC}
      options={micOptions}
      menuClassName="w-[280px]"
      onOpenChange={(open) => { if (open) void refreshMicrophones(); }}
      onChange={(val) => orbitActions.setVoiceInputDeviceId(val === SYSTEM_DEFAULT_MIC ? null : val)}
      extra={
        micSupported && (needsMicPermission || mergedMicrophones.hasMissingSystemDevice) ? (
          <Button
            type="button"
            variant="outline"
            size="sm"
            disabled={requestingMic || Boolean(cfg && !cfg.enabled)}
            onClick={async () => {
              setRequestingMic(true);
              try { await refreshMicrophones({ probe: true, notifyDenied: true }); } finally { setRequestingMic(false); }
            }}
          >
            {requestingMic ? <OrbitSpinner size={12} /> : <Mic data-icon="inline-start" />}
            {t("voice.micAllowAccess")}
          </Button>
        ) : undefined
      }
    />
  );

  return (
    <div className="flex flex-col gap-6">
      <SettingPageHeader
        title={t("voice.title")}
        description={t("voice.subtitle")}
        action={
          <Button variant="outline" size="sm" disabled={loading || !isOnline} onClick={() => { void refreshMicrophones(); void loadConfig(); }}>
            <RefreshCw data-icon="inline-start" className={loading ? "animate-spin" : undefined} />
            {t("common.refresh")}
          </Button>
        }
      />

      {!isOnline && <p className="text-ink-muted text-[13px]">{t("voice.offline")}</p>}
      <SettingErrorBanner message={isOnline ? error : null} className="rounded-[10px] px-3.5 py-2.5" />

      <SettingGroup title={t("voice.sectionControl")}>
        <SettingCard>
          {loading && !cfg ? (
            <div className="text-ink-muted flex items-center gap-2.5 px-4 py-6 text-[13px]">
              <OrbitSpinner size={14} /><span>{t("common.loading")}</span>
            </div>
          ) : cfg ? (
            <>
              <SettingToggleRow settingId="voice.enableTitle" title={t("voice.enableTitle")} description={t("voice.enableDesc")} checked={cfg.enabled} disabled={!isOnline} onChange={(enabled) => patchConfig({ enabled })} />
              {microphoneRow}
              <SettingSelectRow<string>
                settingId="voice.languageTitle"
                title={t("voice.languageTitle")}
                description={t("voice.languageDesc")}
                disabled={voiceSubDisabled}
                value={cfg.language ?? "auto"}
                options={languageOptions}
                onChange={(val) => patchConfig({ language: val === "auto" ? null : val })}
              />
              <SettingToggleRow
                settingId="voice.autoSpeakTitle"
                title={t("voice.autoSpeakTitle")}
                description={t("voice.autoSpeakDesc")}
                disabled={voiceSubDisabled}
                checked={cfg.auto_speak_responses}
                onChange={(auto_speak_responses) => patchConfig({ auto_speak_responses })}
              />
            </>
          ) : (
            microphoneRow
          )}
        </SettingCard>
      </SettingGroup>
    </div>
  );
});
