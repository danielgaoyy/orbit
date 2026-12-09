import { memo, useCallback, useEffect, useMemo, useState } from "react";
import { Check, Copy, Loader2, MessageSquare, Send, Trash2 } from "lucide-react";
import {
  HostResourceActions,
  HostSectionGuard,
  SettingCard,
  SettingChipInput,
  SettingDrawer,
  SettingDrawerFooter,
  SettingErrorBanner,
  SettingGroupLabel,
  SettingPageHeader,
  SettingResourceRow,
  SettingSelectField,
  SettingTextField,
  SettingToggleRow,
  ToggleSwitch,
  type SettingSelectOption,
  useCopyFeedback,
  useHostIsOnline,
} from "@/components/settings/settings-primitives";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldDescription, FieldError, FieldGroup, FieldLabel } from "@/components/ui/field";
import { IconButton } from "@/components/ui/icon-button";
import { Input } from "@/components/ui/input";
import { type MessageKey, useI18n } from "@/lib/i18n";
import {
  type ImChannelRecord,
  type ImConnectionStatus,
  type ImPlatform,
  type ImThreadBinding,
  type ImTransportMode,
  PROVIDER_LIST,
  type ProviderKind,
  type RouterImMirrorPolicy,
  type SessionMode,
  type UpsertImChannelRequest,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const EMPTY_CHANNELS: readonly ImChannelRecord[] = [];
const EMPTY_BINDINGS: readonly ImThreadBinding[] = [];
const PROVIDER_OPTIONS: SettingSelectOption<ProviderKind>[] = PROVIDER_LIST.map((p) => ({
  value: p.id,
  label: p.label,
}));

const PLATFORM_META: Record<
  ImPlatform,
  {
    labelKey?: MessageKey;
    label: string;
    showAppId: boolean;
    appIdLabelKey?: MessageKey;
    appIdPlaceholderKey?: MessageKey;
    primaryLabelKey: MessageKey;
    primaryPlaceholderKey?: MessageKey;
    primaryPlaceholder?: string;
    signingLabelKey: MessageKey;
    signingPlaceholderKey?: MessageKey;
    signingPlaceholder?: string;
    signingHintKey?: MessageKey;
    longHintKey: MessageKey;
    webhookHintKey: MessageKey;
    chatPlaceholder: string;
    userPlaceholder: string;
  }
> = {
  lark: {
    labelKey: "im.larkLabel",
    label: "Lark / Feishu",
    showAppId: true,
    appIdLabelKey: "im.larkAppIdLabel",
    appIdPlaceholderKey: "im.larkAppIdPlaceholder",
    primaryLabelKey: "im.larkAppSecretLabel",
    primaryPlaceholderKey: "im.larkAppSecretPlaceholder",
    signingLabelKey: "im.larkSigningLabel",
    signingPlaceholderKey: "im.larkSigningPlaceholder",
    signingHintKey: "im.larkSigningHint",
    longHintKey: "im.larkLongConnHint",
    webhookHintKey: "im.larkWebhookHint",
    chatPlaceholder: "oc_7c9a...",
    userPlaceholder: "ou_3f8b...",
  },
  telegram: {
    label: "Telegram",
    showAppId: false,
    primaryLabelKey: "im.botTokenLabel",
    primaryPlaceholder: "123456789:AAH...",
    signingLabelKey: "im.telegramSigningLabel",
    signingPlaceholder: "X-Telegram-Bot-Api-Secret-Token",
    signingHintKey: "im.telegramSigningHint",
    longHintKey: "im.telegramLongConnHint",
    webhookHintKey: "im.telegramWebhookHint",
    chatPlaceholder: "-1001234567890",
    userPlaceholder: "123456789",
  },
  slack: {
    label: "Slack",
    showAppId: false,
    primaryLabelKey: "im.botTokenLabel",
    primaryPlaceholder: "xoxb-...",
    signingLabelKey: "im.slackSigningLabel",
    signingPlaceholderKey: "im.slackSigningPlaceholder",
    signingHintKey: "im.slackSigningHint",
    longHintKey: "im.slackLongConnHint",
    webhookHintKey: "im.slackWebhookHint",
    chatPlaceholder: "C0123456789",
    userPlaceholder: "U0123456789",
  },
  discord: {
    label: "Discord",
    showAppId: false,
    primaryLabelKey: "im.botTokenLabel",
    primaryPlaceholderKey: "im.discordBotTokenPlaceholder",
    signingLabelKey: "im.discordSigningLabel",
    signingPlaceholder: "",
    longHintKey: "im.discordLongConnHint",
    webhookHintKey: "im.discordWebhookHint",
    chatPlaceholder: "123456789012345678",
    userPlaceholder: "987654321098765432",
  },
};

const PLATFORMS: readonly ImPlatform[] = ["lark", "telegram", "slack", "discord"];
type PresetSessionMode = "default" | "accept_edits" | "auto" | "plan" | "full_access";
const PRESET_MODES = new Set<string>(["default", "accept_edits", "auto", "plan", "full_access"]);

const platformLabel = (platform: ImPlatform, tr: (key: MessageKey) => string) =>
  PLATFORM_META[platform].labelKey ? tr(PLATFORM_META[platform].labelKey) : PLATFORM_META[platform].label;

const toPresetSessionMode = (mode: SessionMode): PresetSessionMode =>
  typeof mode === "string" && PRESET_MODES.has(mode) ? (mode as PresetSessionMode) : "default";

const resolveTransportMode = (ch: ImChannelRecord): ImTransportMode =>
  ch.transport_mode ?? "long_connection";

const mergeDraftIntoIds = (values: string[], draft: string): string[] => {
  const pieces = draft.split(/[\s,]+/).map((s) => s.trim()).filter(Boolean);
  return pieces.length ? Array.from(new Set([...values, ...pieces])) : values;
};

const statusDotClass = (s: ImConnectionStatus, on: boolean) =>
  !on ? "bg-ink-faint" : s === "connected" ? "bg-signal-success" : s === "connecting" || s === "reconnecting" ? "bg-signal-warning animate-pulse" : s === "error" ? "bg-signal-danger" : "bg-ink-faint";

const statusBadgeVariant = (s: ImConnectionStatus, on: boolean): "success" | "warning" | "destructive" | "secondary" =>
  !on ? "secondary" : s === "connected" ? "success" : s === "connecting" || s === "reconnecting" ? "warning" : s === "error" ? "destructive" : "secondary";

function SecretField({
  id, label, value, placeholder, masked, hasExisting, showSaved, hint, disabled, onChange,
}: {
  id: string; label: string; value: string; placeholder: string; masked: string | null;
  hasExisting: boolean; showSaved: boolean; hint?: string; disabled: boolean; onChange: (v: string) => void;
}) {
  const { t } = useI18n();
  return (
    <Field>
      <div className="flex items-center justify-between">
        <FieldLabel htmlFor={id} className="text-[13px]">{label}</FieldLabel>
        {showSaved && masked && (
          <span className="text-ink-muted font-mono text-[11px]">{t("im.savedMasked", { masked })}</span>
        )}
      </div>
      <Input
        id={id}
        type="password"
        value={value}
        disabled={disabled}
        onChange={(e) => onChange(e.target.value)}
        placeholder={showSaved && hasExisting ? t("im.keepSavedPlaceholder") : placeholder}
        className="font-mono text-[13px]"
      />
      {hint && <FieldDescription className="text-[11px]">{hint}</FieldDescription>}
    </Field>
  );
}

interface ChannelFormState {
  channelId: string | null;
  name: string;
  platform: ImPlatform;
  transportMode: ImTransportMode;
  enabled: boolean;
  appId: string;
  primarySecret: string;
  signingSecret: string;
  appToken: string;
  publicKey: string;
  clearExistingSecrets: boolean;
  hasExistingPrimary: boolean;
  hasExistingSigning: boolean;
  hasExistingAppToken: boolean;
  maskedPrimary: string | null;
  maskedSigning: string | null;
  maskedAppToken: string | null;
  allowedChatIds: string[];
  allowedUserIds: string[];
  defaultWorkspaceCwd: string;
  defaultProvider: ProviderKind;
  defaultMode: SessionMode;
  forwardApprovals: boolean;
  routeToPersonalRouter: boolean;
  mirrorPolicy: RouterImMirrorPolicy;
}

function buildInitialChannelForm(
  ch: ImChannelRecord | null,
  fallbackWorkspace: string,
  draftMode: SessionMode | null,
): ChannelFormState {
  return {
    channelId: ch?.channel_id ?? null,
    name: ch?.name ?? "",
    platform: ch?.platform ?? "lark",
    transportMode: ch ? resolveTransportMode(ch) : "long_connection",
    enabled: ch?.enabled ?? true,
    appId: ch?.app_id ?? "",
    primarySecret: "",
    signingSecret: "",
    appToken: "",
    publicKey: ch?.public_key ?? "",
    clearExistingSecrets: false,
    hasExistingPrimary: Boolean(ch?.has_primary_secret),
    hasExistingSigning: Boolean(ch?.has_signing_secret),
    hasExistingAppToken: Boolean(ch?.has_app_token),
    maskedPrimary: ch?.masked_primary_secret ?? null,
    maskedSigning: ch?.masked_signing_secret ?? null,
    maskedAppToken: ch?.masked_app_token ?? null,
    allowedChatIds: ch ? [...ch.allowed_chat_ids] : [],
    allowedUserIds: ch ? [...ch.allowed_user_ids] : [],
    defaultWorkspaceCwd: ch?.default_workspace_cwd ?? fallbackWorkspace,
    defaultProvider: ch?.default_provider ?? "claude_code",
    defaultMode: ch?.default_mode ?? (draftMode && draftMode !== "plan" ? draftMode : "default"),
    forwardApprovals: ch?.forward_approvals ?? true,
    routeToPersonalRouter: ch?.routing_mode === "personal_router",
    mirrorPolicy: ch?.router_mirror_policy ?? "milestones_and_approvals",
  };
}

function ChannelForm({
  initial, workspaceOptions, saving, serverError, onClose, onSubmit,
}: {
  initial: ChannelFormState;
  workspaceOptions: string[];
  saving: boolean;
  serverError: string | null;
  onClose: () => void;
  onSubmit: (req: UpsertImChannelRequest) => Promise<void>;
}) {
  const { t } = useI18n();
  const [form, setForm] = useState<ChannelFormState>(initial);
  const [chatDraft, setChatDraft] = useState("");
  const [userDraft, setUserDraft] = useState("");
  const [localError, setLocalError] = useState<string | null>(null);
  const meta = PLATFORM_META[form.platform];
  const isEditing = Boolean(form.channelId);
  const patch = (next: Partial<ChannelFormState>) => setForm((f) => ({ ...f, ...next }));

  const showSaved = isEditing && !form.clearExistingSecrets;
  const hasAnySavedSecret = form.hasExistingPrimary || form.hasExistingSigning || form.hasExistingAppToken;
  const canSubmit = Boolean(form.name.trim()) && Boolean(form.defaultWorkspaceCwd.trim());

  const handleSave = async () => {
    setLocalError(null);
    if (!form.name.trim()) return setLocalError(t("im.errNameRequired"));
    if (!form.defaultWorkspaceCwd.trim()) return setLocalError(t("im.errWorkspaceRequired"));

    const finalChatIds = mergeDraftIntoIds(form.allowedChatIds, chatDraft);
    const finalUserIds = mergeDraftIntoIds(form.allowedUserIds, userDraft);
    if (chatDraft.trim()) setChatDraft("");
    if (userDraft.trim()) setUserDraft("");
    if (finalChatIds !== form.allowedChatIds || finalUserIds !== form.allowedUserIds) {
      patch({ allowedChatIds: finalChatIds, allowedUserIds: finalUserIds });
    }

    await onSubmit({
      channel_id: form.channelId,
      name: form.name.trim(),
      platform: form.platform,
      enabled: form.enabled,
      transport_mode: form.transportMode,
      app_id: meta.showAppId ? form.appId.trim() || null : null,
      primary_secret: form.primarySecret.trim() || null,
      signing_secret: form.signingSecret.trim() || null,
      app_token: form.platform === "slack" ? form.appToken.trim() || null : null,
      public_key: form.platform === "discord" ? form.publicKey.trim() || null : null,
      keep_existing_secrets: !form.clearExistingSecrets,
      allowed_chat_ids: finalChatIds,
      allowed_user_ids: finalUserIds,
      default_workspace_cwd: form.defaultWorkspaceCwd.trim(),
      default_provider: form.defaultProvider,
      default_mode: form.defaultMode,
      forward_approvals: form.forwardApprovals,
      routing_mode: form.routeToPersonalRouter ? "personal_router" : "per_thread_agent",
      router_mirror_policy: form.mirrorPolicy,
    });
  };

  const displayError = localError ?? serverError;

  return (
    <form
      className="flex flex-col gap-4"
      onSubmit={(e) => { e.preventDefault(); if (!saving && canSubmit) void handleSave(); }}
    >
      <FieldGroup className="gap-4">
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <SettingSelectField<ImPlatform>
            label={t("im.platform")}
            labelClassName="text-ink-primary"
            value={form.platform}
            options={PLATFORMS.map((p) => ({ value: p, label: platformLabel(p, t) }))}
            disabled={isEditing || saving}
            triggerClassName="w-full"
            onChange={(platform) => {
              patch({
                platform, appId: "", primarySecret: "", signingSecret: "",
                appToken: "", publicKey: "", allowedChatIds: [], allowedUserIds: [],
              });
              setChatDraft(""); setUserDraft("");
            }}
          />
          <SettingTextField
            id="im-channel-name"
            label={t("im.channelName")}
            labelClassName="text-ink-primary"
            value={form.name}
            disabled={saving}
            placeholder={t("im.channelNamePlaceholder", { platform: platformLabel(form.platform, t) })}
            onChange={(name) => patch({ name })}
          />
        </div>

        <SettingSelectField<ImTransportMode>
          label={t("im.connectionMode")}
          labelClassName="text-ink-primary"
          value={form.transportMode}
          options={[
            { value: "long_connection", label: t("im.modeLongConnection") },
            { value: "webhook", label: t("im.modeWebhook") },
          ]}
          disabled={saving}
          triggerClassName="w-full"
          description={t(form.transportMode === "long_connection" ? meta.longHintKey : meta.webhookHintKey)}
          onChange={(transportMode) => patch({ transportMode })}
        />

        <div className="border-border-subtle bg-surface-recessed rounded-xl border p-4">
          <FieldGroup className="gap-3">
            <div className="flex items-center justify-between gap-2">
              <span className="text-ink-primary text-[13px] font-medium">{t("im.credentials")}</span>
              {isEditing && hasAnySavedSecret && (
                <label className={cn("text-ink-muted flex cursor-pointer items-center gap-2 text-[11px] select-none", saving && "pointer-events-none opacity-55")}>
                  <Checkbox
                    size="sm"
                    checked={form.clearExistingSecrets}
                    disabled={saving}
                    onCheckedChange={(clearExistingSecrets) => patch({ clearExistingSecrets })}
                  />
                  <span>{t("im.clearSavedSecrets")}</span>
                </label>
              )}
            </div>
            {meta.showAppId && (
              <SettingTextField
                id="im-app-id"
                label={meta.appIdLabelKey ? t(meta.appIdLabelKey) : ""}
                labelClassName="text-[13px]"
                value={form.appId}
                disabled={saving}
                mono
                placeholder={meta.appIdPlaceholderKey ? t(meta.appIdPlaceholderKey) : ""}
                onChange={(appId) => patch({ appId })}
              />
            )}
            <SecretField
              id="im-primary-secret"
              label={t(meta.primaryLabelKey)}
              value={form.primarySecret}
              placeholder={meta.primaryPlaceholderKey ? t(meta.primaryPlaceholderKey) : (meta.primaryPlaceholder ?? "")}
              masked={form.maskedPrimary}
              hasExisting={form.hasExistingPrimary}
              showSaved={showSaved}
              disabled={saving}
              onChange={(primarySecret) => patch({ primarySecret })}
            />
            {form.platform === "slack" && form.transportMode === "long_connection" && (
              <SecretField
                id="im-app-token"
                label={t("im.slackAppTokenLabel")}
                value={form.appToken}
                placeholder={t("im.slackAppTokenPlaceholder")}
                masked={form.maskedAppToken}
                hasExisting={form.hasExistingAppToken}
                showSaved={showSaved}
                hint={t("im.slackAppTokenHint")}
                disabled={saving}
                onChange={(appToken) => patch({ appToken })}
              />
            )}
            {form.platform === "discord" && form.transportMode === "webhook" && (
              <SettingTextField
                id="im-discord-public-key"
                label={t("im.discordPublicKeyLabel")}
                labelClassName="text-[13px]"
                value={form.publicKey}
                disabled={saving}
                mono
                placeholder={t("im.discordPublicKeyPlaceholder")}
                description={t("im.discordPublicKeyHint")}
                onChange={(publicKey) => patch({ publicKey })}
              />
            )}
            {form.transportMode === "webhook" && form.platform !== "discord" && (
              <SecretField
                id="im-signing-secret"
                label={t(meta.signingLabelKey)}
                value={form.signingSecret}
                placeholder={meta.signingPlaceholderKey ? t(meta.signingPlaceholderKey) : (meta.signingPlaceholder ?? "")}
                masked={form.maskedSigning}
                hasExisting={form.hasExistingSigning}
                showSaved={showSaved}
                hint={meta.signingHintKey ? t(meta.signingHintKey) : undefined}
                disabled={saving}
                onChange={(signingSecret) => patch({ signingSecret })}
              />
            )}
          </FieldGroup>
        </div>

        <FieldGroup className="gap-3">
          {(
            [
              { label: t("im.allowedChatIds"), placeholder: meta.chatPlaceholder, values: form.allowedChatIds, draft: chatDraft, setDraft: setChatDraft, key: "allowedChatIds" as const },
              { label: t("im.allowedUserIds"), placeholder: meta.userPlaceholder, values: form.allowedUserIds, draft: userDraft, setDraft: setUserDraft, key: "allowedUserIds" as const },
            ]
          ).map((cfg) => (
            <Field key={cfg.key}>
              <FieldLabel className="text-ink-primary">{cfg.label}</FieldLabel>
              <SettingChipInput
                inputAriaLabel={cfg.label}
                placeholder={cfg.placeholder}
                addLabel={t("im.addId")}
                removeAriaLabel={(id) => t("im.removeId", { id })}
                values={cfg.values}
                draft={cfg.draft}
                onDraftChange={cfg.setDraft}
                onChange={(next) => patch({ [cfg.key]: next })}
                splitPattern={/[\s,]+/}
                flushOnBlur
              />
            </Field>
          ))}
          <FieldDescription className="text-[11px]">{t("im.allowlistDefaultDenyHint")}</FieldDescription>
        </FieldGroup>

        <SettingTextField
          id="im-default-workspace"
          label={t("im.defaultWorkspace")}
          labelClassName="text-ink-primary"
          list="orbit-im-workspaces"
          value={form.defaultWorkspaceCwd}
          disabled={saving}
          mono
          placeholder={t("im.defaultWorkspacePlaceholder")}
          onChange={(defaultWorkspaceCwd) => patch({ defaultWorkspaceCwd })}
        >
          {workspaceOptions.length > 0 && (
            <datalist id="orbit-im-workspaces">
              {workspaceOptions.map((dir) => <option key={dir} value={dir} />)}
            </datalist>
          )}
        </SettingTextField>

        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <SettingSelectField<ProviderKind>
            label={t("im.defaultProvider")}
            labelClassName="text-ink-primary"
            value={form.defaultProvider}
            options={PROVIDER_OPTIONS}
            disabled={saving}
            triggerClassName="w-full"
            onChange={(defaultProvider) => patch({ defaultProvider })}
          />
          <SettingSelectField<PresetSessionMode>
            label={t("im.defaultMode")}
            labelClassName="text-ink-primary"
            value={toPresetSessionMode(form.defaultMode)}
            options={[
              { value: "default", label: t("common.default") },
              { value: "accept_edits", label: t("composer.modeAcceptEdits") },
              { value: "auto", label: t("im.modeAutoGuardian") },
              { value: "plan", label: t("plan.label") },
              { value: "full_access", label: t("composer.modeFullAccess") },
            ]}
            disabled={saving}
            triggerClassName="w-full"
            onChange={(defaultMode) => patch({ defaultMode })}
          />
        </div>

        <SettingCard>
          <SettingToggleRow
            title={t("im.routePersonalRouter")}
            description={t("im.routePersonalRouterDesc")}
            checked={form.routeToPersonalRouter}
            disabled={saving}
            onChange={(routeToPersonalRouter) => patch({ routeToPersonalRouter })}
          />
          <SettingToggleRow
            title={t("im.forwardApprovals")}
            description={t("im.forwardApprovalsDesc")}
            checked={form.forwardApprovals}
            disabled={saving}
            onChange={(forwardApprovals) => patch({ forwardApprovals })}
          />
        </SettingCard>

        {displayError && (
          <FieldError className="border-signal-danger-border bg-signal-danger-bg text-signal-danger rounded-lg border px-3 py-2">
            {displayError}
          </FieldError>
        )}
      </FieldGroup>

      <SettingDrawerFooter
        sticky
        saving={saving}
        canSubmit={canSubmit}
        submitLabel={isEditing ? t("im.saveChanges") : t("im.createChannel")}
        onCancel={onClose}
      />
    </form>
  );
}

const ImTestMessageDrawer = memo(function ImTestMessageDrawer({
  hostId, channel, baseWebhookUrl, isOnline, copiedId, onCopyWebhook, onClose,
}: {
  hostId: string;
  channel: ImChannelRecord | null;
  baseWebhookUrl: string;
  isOnline: boolean;
  copiedId: string | null;
  onCopyWebhook: (channelId: string, fullUrl: string) => void;
  onClose: () => void;
}) {
  const { t } = useI18n();
  const [testChatId, setTestChatId] = useState(channel?.allowed_chat_ids[0] ?? "");
  const [testMessage, setTestMessage] = useState(() => t("im.testMessageDefault"));
  const [testBusy, setTestBusy] = useState(false);
  const [testResult, setTestResult] = useState<{ channelId: string; ok: boolean; detail: string } | null>(null);

  const handleSendTest = async (ch: ImChannelRecord) => {
    if (!testChatId.trim()) return;
    setTestBusy(true);
    const res = await orbitActions.testImChannel(
      hostId, ch.channel_id, testChatId.trim(), (testMessage || t("im.testMessageDefault")).trim(),
    );
    setTestBusy(false);
    setTestResult({ channelId: ch.channel_id, ok: res.ok, detail: res.detail });
  };

  return (
    <SettingDrawer
      open={Boolean(channel)}
      title={t("im.testChannelTitle", { name: channel?.name ?? "" })}
      onOpenChange={(open) => { if (!open) onClose(); }}
    >
      {channel && (
        <div className="flex flex-col gap-5">
          <div className="text-ink-secondary flex flex-col gap-1 text-[13px]">
            <span>
              {platformLabel(channel.platform, t)} ·{" "}
              {resolveTransportMode(channel) === "webhook"
                ? t("im.modeBadgeWebhook")
                : channel.platform === "telegram" ? t("im.modeBadgePolling") : t("im.modeBadgeWs")}
            </span>
            {channel.status_message && <span>{channel.status_message}</span>}
            <span>{t("im.allowlistSummary", { chats: channel.allowed_chat_ids.length, users: channel.allowed_user_ids.length })}</span>
            <span>{t("im.messagesCount", { count: channel.message_count })}</span>
            <code className="text-ink-muted break-all text-[11px]">{channel.default_workspace_cwd}</code>
          </div>
          {resolveTransportMode(channel) === "webhook" && (
            <div className="bg-surface-recessed flex items-center justify-between gap-2 rounded-lg p-3">
              <code className="min-w-0 break-all text-[11px]">{baseWebhookUrl}{channel.webhook_path}</code>
              <IconButton size="sm" tooltip={t("im.copyWebhookUrl")} onClick={() => onCopyWebhook(channel.channel_id, baseWebhookUrl + channel.webhook_path)}>
                {copiedId === channel.channel_id ? <Check /> : <Copy />}
              </IconButton>
            </div>
          )}
          <FieldGroup>
            <SettingTextField
              id="im-test-chat"
              label={t("im.testChatLabel")}
              value={testChatId}
              placeholder={PLATFORM_META[channel.platform].chatPlaceholder}
              onChange={setTestChatId}
            />
            <SettingTextField
              id="im-test-message"
              label={t("im.testMessagePlaceholder")}
              value={testMessage}
              onChange={setTestMessage}
            />
          </FieldGroup>
          <Button
            type="button"
            size="sm"
            className="self-end"
            disabled={!isOnline || testBusy || !testChatId.trim()}
            onClick={() => void handleSendTest(channel)}
          >
            {testBusy ? <Loader2 className="animate-spin" /> : <Send data-icon="inline-start" />}
            {t("common.send")}
          </Button>
          {testResult?.channelId === channel.channel_id && (
            <p role="status" className={testResult.ok ? "text-signal-success" : "text-signal-danger"}>
              {testResult.detail}
            </p>
          )}
        </div>
      )}
    </SettingDrawer>
  );
});

export const HostImChannelsSection = memo(function HostImChannelsSection({ hostId }: { hostId: string }) {
  const { t } = useI18n();
  const isOnline = useHostIsOnline(hostId);
  const hostDetail = useOrbitSelector((s) => s.hostDetails[hostId] ?? null);
  const fleetProjects = useOrbitSelector((s) => s.fleet.projects);
  const imState = useOrbitSelector((s) => s.imChannelsByHost[hostId]);
  const draftMode = useOrbitSelector((s) => s.draftMode);

  const channels = imState?.channels ?? EMPTY_CHANNELS;
  const bindings = imState?.bindings ?? EMPTY_BINDINGS;
  const baseWebhookUrl = imState?.baseWebhookUrl || "http://127.0.0.1:7788";
  const loading = isOnline && (!imState || imState.status === "idle" || imState.status === "loading") && channels.length === 0;
  const saving = Boolean(imState?.saving);
  const error = imState?.error ?? null;

  const [refreshing, setRefreshing] = useState(false);
  const [drawerInitial, setDrawerInitial] = useState<ChannelFormState | null>(null);
  const [formServerError, setFormServerError] = useState<string | null>(null);
  const { copiedKey: copiedId, copy: copyFeedback } = useCopyFeedback<string>(1800);
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null);
  const [testingId, setTestingId] = useState<string | null>(null);

  useEffect(() => {
    if (hostId && isOnline) void orbitActions.loadImChannels(hostId);
  }, [hostId, isOnline]);

  const hasTransitioningChannel = useMemo(
    () => channels.some((ch) => ch.enabled && (ch.status === "connecting" || ch.status === "reconnecting")),
    [channels],
  );

  useEffect(() => {
    if (!hostId || !isOnline || !hasTransitioningChannel || saving || drawerInitial || confirmDeleteId) return;
    const timer = window.setInterval(() => void orbitActions.loadImChannels(hostId), 3_000);
    return () => window.clearInterval(timer);
  }, [hostId, isOnline, hasTransitioningChannel, saving, drawerInitial, confirmDeleteId]);

  const workspaceOptions = useMemo(() => {
    const dirs = new Set<string>();
    for (const ws of hostDetail?.workspaces ?? []) if (ws.cwd && !ws.archived_at) dirs.add(ws.cwd);
    for (const proj of fleetProjects ?? []) {
      if (proj.host_id === hostId) for (const d of proj.directories) if (d) dirs.add(d);
    }
    return Array.from(dirs);
  }, [hostDetail, fleetProjects, hostId]);

  const openDrawer = (ch: ImChannelRecord | null) => {
    setFormServerError(null);
    setDrawerInitial(buildInitialChannelForm(ch, workspaceOptions[0] ?? "", draftMode));
  };

  const handleToggleEnabled = (ch: ImChannelRecord, nextEnabled: boolean) => {
    void orbitActions.upsertImChannel(hostId, {
      channel_id: ch.channel_id,
      name: ch.name,
      platform: ch.platform,
      enabled: nextEnabled,
      transport_mode: resolveTransportMode(ch),
      app_id: ch.app_id ?? null,
      primary_secret: null,
      signing_secret: null,
      app_token: null,
      public_key: ch.public_key ?? null,
      keep_existing_secrets: true,
      allowed_chat_ids: ch.allowed_chat_ids,
      allowed_user_ids: ch.allowed_user_ids,
      default_workspace_cwd: ch.default_workspace_cwd,
      default_provider: ch.default_provider,
      default_mode: ch.default_mode,
      forward_approvals: ch.forward_approvals,
      routing_mode: ch.routing_mode ?? "per_thread_agent",
      router_mirror_policy: ch.router_mirror_policy ?? "milestones_and_approvals",
    });
  };

  const handleCopyWebhook = useCallback((id: string, url: string) => void copyFeedback(url, id), [copyFeedback]);
  const handleCloseTestDrawer = useCallback(() => setTestingId(null), []);

  const bindingsCountByChannel = useMemo(() => {
    const counts = new Map<string, number>();
    for (const b of bindings) counts.set(b.channel_id, (counts.get(b.channel_id) ?? 0) + 1);
    return counts;
  }, [bindings]);

  const formatStatusPillLabel = (ch: ImChannelRecord): string => {
    if (!ch.enabled) return t("im.statusDisabled");
    if (ch.status === "connected") {
      if (resolveTransportMode(ch) === "webhook") return t("im.statusWebhookReady");
      return ch.platform === "telegram" ? t("im.statusConnected") : t("im.statusConnectedWs");
    }
    const statusMap: Partial<Record<ImConnectionStatus, MessageKey>> = {
      connecting: "im.statusConnecting",
      reconnecting: "im.statusReconnecting",
      error: "im.statusError",
    };
    return t(statusMap[ch.status] ?? "im.statusIdle");
  };

  const formatTransportLabel = (ch: ImChannelRecord) =>
    resolveTransportMode(ch) === "webhook"
      ? t("im.modeBadgeWebhook")
      : ch.platform === "telegram" ? t("im.modeBadgePolling") : t("im.modeBadgeWs");

  const testChannel = channels.find((ch) => ch.channel_id === testingId);
  const deleteChannel = channels.find((ch) => ch.channel_id === confirmDeleteId);

  return (
    <div className="flex flex-col gap-6">
      <SettingPageHeader
        title={t("settings.subTabImChannels")}
        description={t("im.description")}
        action={
          <HostResourceActions
            online={isOnline}
            loading={refreshing || loading}
            refreshLabel={t("im.refreshChannels")}
            refreshStyle="outline-icon"
            onRefresh={async () => {
              if (!isOnline) return;
              setRefreshing(true);
              try { await orbitActions.loadImChannels(hostId); } finally { setRefreshing(false); }
            }}
            addLabel={t("im.addChannel")}
            addSettingId="im.addChannel"
            addVariant="default"
            onAdd={() => openDrawer(null)}
          />
        }
      />

      {!isOnline && (
        <div className="border-border-subtle bg-surface-recessed text-ink-secondary rounded-xl border px-4 py-3 text-[13px]">
          {t("im.hostOffline")}
        </div>
      )}

      <SettingErrorBanner message={!drawerInitial ? error : null} className="rounded-xl px-4 py-3" />

      <div data-setting-id="im.configuredChannels" className="flex flex-col gap-3">
        <SettingGroupLabel>
          {t("im.configuredChannels")}{channels.length > 0 ? ` (${channels.length})` : ""}
        </SettingGroupLabel>

        <HostSectionGuard
          loading={loading}
          loadingLabel={t("im.loading")}
          cardClassName="justify-start py-5"
          empty={channels.length === 0}
          emptyContent={
            <SettingCard>
              <div className="flex flex-col items-center justify-center gap-2 px-6 py-8 text-center">
                <MessageSquare className="text-ink-muted size-5" />
                <div className="text-ink-primary text-[13px] font-medium">{t("im.emptyTitle")}</div>
                <p className="text-ink-secondary max-w-[360px] text-[13px] leading-relaxed">{t("im.emptyDesc")}</p>
              </div>
            </SettingCard>
          }
        >
          <SettingCard>
            {channels.map((ch) => {
              const boundCount = bindingsCountByChannel.get(ch.channel_id) ?? 0;
              const hasAllowlist = Boolean(ch.allowed_chat_ids.length || ch.allowed_user_ids.length);
              const pillLabel = formatStatusPillLabel(ch);
              const detail = ch.status_message?.trim();

              return (
                <SettingResourceRow
                  key={ch.channel_id}
                  icon={<MessageSquare />}
                  title={ch.name}
                  description={
                    <span className="flex flex-wrap items-baseline gap-x-2">
                      <span>{platformLabel(ch.platform, t)} · {formatTransportLabel(ch)}</span>
                      {!hasAllowlist && <span className="text-signal-warning">{t("im.allowlistEmpty")}</span>}
                      {boundCount > 0 && <span>{t("im.activeSessions", { count: boundCount })}</span>}
                      {detail && detail !== pillLabel && ch.status === "error" && (
                        <span className="text-signal-danger">{detail}</span>
                      )}
                    </span>
                  }
                  status={
                    <Badge variant={statusBadgeVariant(ch.status, ch.enabled)}>
                      <span className={cn("size-[6px] rounded-full", statusDotClass(ch.status, ch.enabled))} />
                      {pillLabel}
                    </Badge>
                  }
                  onClick={isOnline ? () => openDrawer(ch) : undefined}
                  action={
                    <div className="flex items-center gap-2">
                      <IconButton size="sm" tooltip={t("im.test")} disabled={!isOnline} onClick={() => setTestingId(ch.channel_id)}>
                        <Send />
                      </IconButton>
                      <IconButton size="sm" tone="danger" tooltip={t("common.delete")} disabled={!isOnline} onClick={() => setConfirmDeleteId(ch.channel_id)}>
                        <Trash2 />
                      </IconButton>
                      <ToggleSwitch checked={ch.enabled} disabled={!isOnline} ariaLabel={ch.name} onChange={(next) => handleToggleEnabled(ch, next)} />
                    </div>
                  }
                />
              );
            })}
          </SettingCard>
        </HostSectionGuard>
      </div>

      <ConfirmDialog
        open={Boolean(deleteChannel)}
        onOpenChange={(open) => { if (!open) setConfirmDeleteId(null); }}
        title={t("im.deleteNamedChannel", { name: deleteChannel?.name ?? "" })}
        confirmLabel={t("common.delete")}
        tone="danger"
        onConfirm={async () => {
          if (!deleteChannel || !isOnline) throw new Error(t("im.hostOffline"));
          if (!(await orbitActions.deleteImChannel(hostId, deleteChannel.channel_id))) {
            throw new Error(t("common.actionFailed"));
          }
        }}
      />

      <ImTestMessageDrawer
        key={testChannel?.channel_id ?? "closed"}
        hostId={hostId}
        channel={testChannel ?? null}
        baseWebhookUrl={baseWebhookUrl}
        isOnline={isOnline}
        copiedId={copiedId}
        onCopyWebhook={handleCopyWebhook}
        onClose={handleCloseTestDrawer}
      />

      <SettingDrawer
        open={Boolean(drawerInitial)}
        title={drawerInitial?.channelId ? t("im.editChannel") : t("im.addChannelTitle")}
        onOpenChange={(open) => { if (!open && !saving) setDrawerInitial(null); }}
      >
        {drawerInitial && (
          <ChannelForm
            initial={drawerInitial}
            workspaceOptions={workspaceOptions}
            saving={saving}
            serverError={formServerError ?? error}
            onClose={() => setDrawerInitial(null)}
            onSubmit={async (req) => {
              if (!isOnline) return setFormServerError(t("im.hostOffline"));
              setFormServerError(null);
              const snapshot = await orbitActions.upsertImChannel(hostId, req);
              if (snapshot) setDrawerInitial(null);
              else setFormServerError(orbitActions.getSnapshot().imChannelsByHost[hostId]?.error ?? t("im.errSaveFailed"));
            }}
          />
        )}
      </SettingDrawer>
    </div>
  );
});
