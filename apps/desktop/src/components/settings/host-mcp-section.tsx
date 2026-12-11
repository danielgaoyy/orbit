import { useEffect, useMemo, useRef, useState } from "react";
import { Download, Globe, KeyRound, Loader2, Pencil, Play, Plus, Terminal, Trash2, Wrench, X } from "lucide-react";
import {
  HostResourceActions,
  HostSectionGuard,
  NameConflictBanner,
  SettingCard,
  SettingDrawer,
  SettingDrawerFooter,
  SettingErrorBanner,
  SettingGroupLabel,
  SettingResourceRow,
  SettingSelectField,
  SettingTextField,
  ToggleSwitch,
  errorMessage,
  formatArgsLine,
  parseArgsLine,
  useHostIsOnline,
  useHostScopedResource,
  useSerializedMutation,
} from "@/components/settings/settings-primitives";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldGroup, FieldLabel } from "@/components/ui/field";
import { IconButton } from "@/components/ui/icon-button";
import { Input } from "@/components/ui/input";
import { t } from "@/lib/i18n";
import { isAlreadyExistsError, suggestAvailableName } from "@/lib/name-conflict";
import {
  type ExternalMcpServerRecord,
  type McpProbeResult,
  type McpServerScope,
  type McpTransportKind,
  type McpWriteScope,
  type UpsertExternalMcpServerRequest,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { orbitActions } from "@/state/orbit-store";

interface KvDraftRow {
  id: string;
  key: string;
  value: string;
  existingMasked?: string | null;
}

const EMPTY_SERVERS: readonly ExternalMcpServerRecord[] = [];
const SECRET_KEY_RE = /(TOKEN|SECRET|KEY|PASS|AUTH|CREDENTIAL|COOKIE)/i;
const BLOCKED_ENV_RE =
  /^(LD_PRELOAD|LD_|DYLD_|ORBIT_|NODE_OPTIONS$|PYTHONSTARTUP$|PYTHONPATH$|PYTHONHOME$|BASH_ENV$|ENV$|IFS$|PROMPT_COMMAND$|GIT_SSH_COMMAND$|GIT_EXEC_PATH$|PERL5OPT$|RUBYOPT$|JAVA_TOOL_OPTIONS$|_JAVA_OPTIONS$|GCONV_PATH$|GLIBC_TUNABLES$)/i;

const isSecretKey = (key: string) => SECRET_KEY_RE.test(key.trim());
const makeRowId = () => `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 7)}`;

function scopeBadgeLabel(scope: McpServerScope): string {
  const staticLabels: Partial<Record<McpServerScope, string>> = {
    claude_user: "Claude",
    codex_user: "Codex",
    antigravity_user: "Antigravity",
  };
  return staticLabels[scope] ?? t(scope === "project_dot_mcp" ? "devTools.project" : "devTools.global");
}

function initKvRows(maskedMap: Record<string, string> | undefined): KvDraftRow[] {
  if (!maskedMap) return [];
  return Object.entries(maskedMap)
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([key, val]) => {
      const secret = isSecretKey(key);
      return { id: makeRowId(), key, value: secret ? "" : val, existingMasked: secret ? val : null };
    });
}

function collectKvRows(
  rows: readonly KvDraftRow[],
  validateKey: (key: string) => string | null,
): { map: Record<string, string>; keptAnySecret: boolean; error: string | null } {
  const map: Record<string, string> = {};
  let keptAnySecret = false;
  for (const row of rows) {
    const k = row.key.trim();
    if (!k) continue;
    const err = validateKey(k);
    if (err) return { map, keptAnySecret, error: err };
    if (row.existingMasked && isSecretKey(k) && !row.value) {
      map[k] = "";
      keptAnySecret = true;
    } else {
      map[k] = row.value;
    }
  }
  return { map, keptAnySecret, error: null };
}

function KvEditorRows({
  label, addLabel, keyPlaceholder, valuePlaceholder, rows, onChange,
}: {
  label: string; addLabel: string; keyPlaceholder: string; valuePlaceholder: string;
  rows: KvDraftRow[]; onChange: (next: KvDraftRow[]) => void;
}) {
  return (
    <div className="flex flex-col gap-2">
      <div className="flex items-center justify-between">
        <span className="text-ink-muted text-[11px] font-medium">{label}</span>
        <button
          type="button"
          onClick={() => onChange([...rows, { id: makeRowId(), key: "", value: "" }])}
          className="text-ink-muted hover:text-ink-primary inline-flex cursor-pointer items-center gap-1 text-[11px] font-medium transition-colors"
        >
          <Plus className="size-[12px]" />
          <span>{addLabel}</span>
        </button>
      </div>
      {rows.length === 0 ? (
        <div className="border-border-subtle/70 text-ink-muted/75 rounded-lg border border-dashed px-3 py-2 text-[11px]">
          {t("devTools.none")}
        </div>
      ) : (
        <div className="flex flex-col gap-2">
          {rows.map((row) => {
            const secret = isSecretKey(row.key);
            const placeholder = row.existingMasked && secret ? t("devTools.blankToKeep", { value: row.existingMasked }) : valuePlaceholder;
            return (
              <div key={row.id} className="flex items-center gap-2">
                <Input
                  type="text"
                  aria-label={keyPlaceholder}
                  value={row.key}
                  onChange={(e) => onChange(rows.map((r) => (r.id === row.id ? { ...r, key: e.target.value, existingMasked: null } : r)))}
                  placeholder={keyPlaceholder}
                  className="h-[30px] w-[42%] font-mono text-[13px]"
                />
                <Input
                  type={secret ? "password" : "text"}
                  aria-label={valuePlaceholder}
                  value={row.value}
                  onChange={(e) => onChange(rows.map((r) => (r.id === row.id ? { ...r, value: e.target.value } : r)))}
                  placeholder={placeholder}
                  className="h-[30px] flex-1 font-mono text-[13px]"
                />
                <Button
                  type="button"
                  variant="ghost"
                  size="icon"
                  aria-label={t("common.delete")}
                  onClick={() => onChange(rows.filter((r) => r.id !== row.id))}
                  className="size-[28px] shrink-0"
                >
                  <X className="size-[13px]" />
                </Button>
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}

function McpServerDrawer({
  open, onClosed, hostId, importProjects, workspaceCwd, editing, importingFrom,
  existingServers, onOpenExisting, onClose, onSave,
}: {
  open: boolean;
  onClosed: () => void;
  importProjects: readonly { value: string; label: string; description: string }[];
  hostId: string;
  workspaceCwd: string | null;
  editing: ExternalMcpServerRecord | null;
  importingFrom: ExternalMcpServerRecord | null;
  existingServers: readonly ExternalMcpServerRecord[];
  onOpenExisting: (server: ExternalMcpServerRecord) => void;
  onClose: () => void;
  onSave: (req: UpsertExternalMcpServerRequest) => Promise<void>;
}) {
  const seed = editing ?? importingFrom;
  const isEdit = Boolean(editing);
  const [destination, setDestination] = useState(workspaceCwd ?? "");
  const targetCwd = importingFrom ? destination || null : workspaceCwd;
  const scope: McpWriteScope = targetCwd ? "project" : "user";
  const [transportKind, setTransportKind] = useState<"stdio" | "streamable_http">(() =>
    seed?.transport.kind === "streamable_http" ? "streamable_http" : "stdio",
  );
  const [name, setName] = useState(() => seed?.name ?? "");
  const [command, setCommand] = useState(() => (seed?.transport.kind === "stdio" ? seed.transport.command : ""));
  const [argsText, setArgsText] = useState(() => (seed?.transport.kind === "stdio" ? formatArgsLine(seed.transport.args) : ""));
  const [url, setUrl] = useState(() => (seed?.transport.kind === "streamable_http" ? seed.transport.url : ""));
  const [envRows, setEnvRows] = useState<KvDraftRow[]>(() => initKvRows(seed?.masked_env));
  const [headerRows, setHeaderRows] = useState<KvDraftRow[]>(() => initKvRows(seed?.masked_headers));
  const [enabled, setEnabled] = useState(() => seed?.enabled ?? true);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [conflict, setConflict] = useState<{ name: string; suggestion: string } | null>(null);
  const [replaceOpen, setReplaceOpen] = useState(false);
  const nameInputRef = useRef<HTMLInputElement | null>(null);

  const targetScopeId = scope === "project" ? "project_dot_mcp" : "orbit_user";
  const precheckable = scope === "user" || targetCwd === workspaceCwd;
  const takenNames = useMemo(
    () => existingServers.filter((sv) => sv.scope === targetScopeId).map((sv) => sv.name),
    [existingServers, targetScopeId],
  );
  const canSubmit = Boolean(name.trim()) && Boolean((transportKind === "stdio" ? command : url).trim());

  const submit = async (replace: boolean) => {
    if (saving) return;
    const cleanName = name.trim();
    if (!/^[A-Za-z0-9_][A-Za-z0-9._-]{0,63}$/.test(cleanName)) return setError(t("devTools.nameInvalid"));
    if (cleanName.toLowerCase() === "orbit") return setError(t("devTools.nameReserved"));

    const envRes = collectKvRows(envRows, (k) =>
      !/^[A-Za-z_][A-Za-z0-9_]*$/.test(k) ? t("devTools.invalidEnv", { name: k }) :
      BLOCKED_ENV_RE.test(k) ? t("devTools.blockedEnv", { name: k }) : null,
    );
    if (envRes.error) return setError(envRes.error);

    const hdrRes = collectKvRows(headerRows, (k) =>
      /[\s\r\n:]/.test(k) ? t("devTools.invalidHeader", { name: k }) : null,
    );
    if (hdrRes.error) return setError(hdrRes.error);

    let transport: McpTransportKind;
    if (transportKind === "stdio") {
      const cleanCmd = command.trim();
      if (!cleanCmd) return setError(t("devTools.requireCommand"));
      transport = { kind: "stdio", command: cleanCmd, args: parseArgsLine(argsText) };
    } else {
      const cleanUrl = url.trim();
      if (!/^https?:\/\//i.test(cleanUrl)) return setError(t("devTools.requireHttp"));
      transport = { kind: "streamable_http", url: cleanUrl, header_keys: Object.keys(hdrRes.map) };
    }

    const createOnly = !isEdit && !replace;
    if (createOnly && precheckable && takenNames.includes(cleanName)) {
      setError(null);
      setConflict({ name: cleanName, suggestion: suggestAvailableName(cleanName, takenNames) });
      nameInputRef.current?.focus();
      return;
    }

    setError(null);
    setSaving(true);
    try {
      await onSave({
        host_id: hostId,
        scope,
        cwd: targetCwd,
        name: cleanName,
        transport,
        env: transportKind === "stdio" ? envRes.map : {},
        headers: transportKind === "streamable_http" ? hdrRes.map : {},
        keep_existing_secrets: Boolean(seed) && (envRes.keptAnySecret || hdrRes.keptAnySecret),
        enabled,
        create_only: createOnly,
      });
      setConflict(null);
      onClose();
    } catch (err) {
      if (createOnly && isAlreadyExistsError(err)) {
        setConflict({ name: cleanName, suggestion: suggestAvailableName(cleanName, takenNames) });
        nameInputRef.current?.focus();
      } else {
        setError(errorMessage(err));
      }
    } finally {
      setSaving(false);
    }
  };

  const title = isEdit ? t("devTools.editServer") : importingFrom ? t("devTools.importServer") : t("devTools.addServer");

  return (
    <SettingDrawer
      open={open}
      onOpenChangeComplete={(visible) => { if (!visible) onClosed(); }}
      onOpenChange={(next) => { if (!next && !saving) onClose(); }}
      title={title}
      description={scope === "user" ? t("devTools.global") : (targetCwd ?? undefined)}
    >
      <form onSubmit={(e) => { e.preventDefault(); void submit(false); }} className="flex flex-col">
        <FieldGroup>
          {importingFrom && importProjects.length > 0 && (
            <SettingSelectField
              label={t("devTools.scope")}
              value={destination}
              options={[{ value: "", label: t("devTools.global") }, ...importProjects]}
              onChange={(next) => { setDestination(next); setConflict(null); setReplaceOpen(false); }}
            />
          )}
          <SettingSelectField
            label={t("devTools.transport")}
            value={transportKind}
            options={[
              { value: "stdio", label: "stdio" },
              { value: "streamable_http", label: "Streamable HTTP" },
            ]}
            onChange={setTransportKind}
          />
          <SettingTextField
            id="mcp-server-name"
            label={t("devTools.name")}
            labelClassName="text-[11px]"
            inputRef={nameInputRef}
            autoFocus={!isEdit}
            value={name}
            disabled={isEdit}
            placeholder="github"
            mono
            onChange={(v) => { setName(v); setConflict(null); }}
          >
            {conflict && (
              <NameConflictBanner
                className="mt-1"
                title={t("devTools.conflictTitle")}
                description={t("devTools.conflictExists", { name: conflict.name })}
                renameLabel={t("devTools.conflictRename", { name: conflict.suggestion })}
                openLabel={
                  precheckable && existingServers.some((sv) => sv.scope === targetScopeId && sv.name === conflict.name)
                    ? t("devTools.conflictOpen")
                    : undefined
                }
                replaceLabel={t("devTools.conflictReplace")}
                busy={saving}
                onRename={() => { setName(conflict.suggestion); setConflict(null); nameInputRef.current?.focus(); }}
                onOpenExisting={() => {
                  const existing = existingServers.find((sv) => sv.scope === targetScopeId && sv.name === conflict.name);
                  setConflict(null);
                  if (existing) onOpenExisting(existing);
                }}
                onReplace={() => setReplaceOpen(true)}
                replaceOpen={replaceOpen}
                onReplaceOpenChange={setReplaceOpen}
                replaceTitle={t("devTools.conflictReplaceTitle", { name: conflict.name })}
                replaceBody={t("devTools.conflictReplaceBody", { name: conflict.name })}
                onConfirmReplace={async () => { setReplaceOpen(false); setConflict(null); await submit(true); }}
              />
            )}
          </SettingTextField>

          {transportKind === "stdio" ? (
            <>
              <div className="grid grid-cols-2 gap-3">
                <SettingTextField id="mcp-server-command" label={t("devTools.command")} labelClassName="text-[11px]" value={command} placeholder="npx" mono onChange={setCommand} />
                <SettingTextField id="mcp-server-args" label={t("devTools.args")} labelClassName="text-[11px]" value={argsText} placeholder="-y @modelcontextprotocol/server-github" mono onChange={setArgsText} />
              </div>
              <KvEditorRows label={t("devTools.env")} addLabel={t("devTools.addVar")} keyPlaceholder="GITHUB_TOKEN" valuePlaceholder={t("devTools.value")} rows={envRows} onChange={setEnvRows} />
            </>
          ) : (
            <>
              <SettingTextField id="mcp-server-url" label={t("devTools.endpoint")} labelClassName="text-[11px]" value={url} placeholder="https://mcp.example.com/mcp" mono onChange={setUrl} />
              <KvEditorRows label={t("devTools.headers")} addLabel={t("devTools.addHeader")} keyPlaceholder="Authorization" valuePlaceholder="Bearer …" rows={headerRows} onChange={setHeaderRows} />
            </>
          )}

          <Field orientation="horizontal" className="pt-1">
            <FieldLabel className="font-normal">{t("devTools.enabled")}</FieldLabel>
            <ToggleSwitch checked={enabled} disabled={saving} onChange={setEnabled} ariaLabel={t("devTools.enabled")} />
          </Field>

          <SettingErrorBanner message={error} />

          <SettingDrawerFooter
            saving={saving}
            canSubmit={canSubmit}
            submitLabel={isEdit ? t("common.save") : importingFrom ? t("devTools.importServer") : t("devTools.addServer")}
            onCancel={onClose}
          />
        </FieldGroup>
      </form>
    </SettingDrawer>
  );
}

export function HostMcpSection({
  hostId, workspaceCwd = null, importProjects = [], onSelectDestination,
}: {
  hostId: string;
  workspaceCwd?: string | null;
  importProjects?: readonly { value: string; label: string; description: string }[];
  onSelectDestination?: (cwd: string) => void;
}) {
  const online = useHostIsOnline(hostId);
  const { data: servers, setData: setServers, loading, error: loadError, reload: refreshServers } =
    useHostScopedResource<readonly ExternalMcpServerRecord[]>({
      scopeKey: `${hostId}::${workspaceCwd ?? ""}`,
      enabled: online,
      initialData: EMPTY_SERVERS,
      shouldSkip: () => Boolean(editor?.open || removing),
      fetcher: () => orbitActions.refreshExternalMcpServers(hostId, workspaceCwd),
      onSuccess: () => setLocalProbes({}),
    });

  const [expandedId, setExpandedId] = useState<string | null>(null);
  const [probingIds, setProbingIds] = useState<Record<string, boolean>>({});
  const [localProbes, setLocalProbes] = useState<Record<string, McpProbeResult>>({});
  const [removing, setRemoving] = useState<ExternalMcpServerRecord | null>(null);
  const [editor, setEditor] = useState<{
    open: boolean; editing: ExternalMcpServerRecord | null; importingFrom: ExternalMcpServerRecord | null;
  } | null>(null);

  const mountedRef = useRef(true);
  const activeHostRef = useRef(hostId);
  const probeSeqRef = useRef<Record<string, number>>({});
  const toggleMutation = useSerializedMutation();

  useEffect(() => {
    mountedRef.current = true;
    activeHostRef.current = hostId;
    return () => { mountedRef.current = false; };
  }, [hostId]);

  const filteredServers = useMemo(
    () => servers.filter((server) => (server.scope === "project_dot_mcp") === Boolean(workspaceCwd)),
    [servers, workspaceCwd],
  );

  const handleProbe = async (serverId: string) => {
    const reqHost = hostId;
    const seq = (probeSeqRef.current[serverId] ?? 0) + 1;
    probeSeqRef.current[serverId] = seq;
    const isCurrent = () => mountedRef.current && activeHostRef.current === reqHost && probeSeqRef.current[serverId] === seq;
    setProbingIds((prev) => ({ ...prev, [serverId]: true }));
    try {
      const result = await orbitActions.probeExternalMcpServer(reqHost, serverId, workspaceCwd);
      if (!isCurrent()) return;
      setLocalProbes((prev) => ({ ...prev, [serverId]: result }));
      if (result.ok && result.tools.length > 0) setExpandedId(serverId);
    } catch (err) {
      if (!isCurrent()) return;
      setLocalProbes((prev) => ({
        ...prev,
        [serverId]: { ok: false, tools: [], latency_ms: 0, error: errorMessage(err), probed_at_ms: Date.now() },
      }));
    } finally {
      if (isCurrent()) {
        setProbingIds((prev) => { const next = { ...prev }; delete next[serverId]; return next; });
      }
    }
  };

  const handleToggle = (server: ExternalMcpServerRecord, nextEnabled: boolean) => {
    const reqHost = hostId;
    setServers((prev) => prev.map((item) => (item.id === server.id ? { ...item, enabled: nextEnabled } : item)));
    toggleMutation.enqueue(async (isLatest) => {
      try {
        await orbitActions.toggleExternalMcpServer(reqHost, server.id, nextEnabled, workspaceCwd);
        if (mountedRef.current && activeHostRef.current === reqHost && isLatest()) {
          await refreshServers({ silent: true });
        }
      } catch (err) {
        if (mountedRef.current && activeHostRef.current === reqHost) {
          setServers((prev) => prev.map((item) => (item.id === server.id ? { ...item, enabled: !nextEnabled } : item)));
          orbitActions.showToast(errorMessage(err, t("common.actionFailed")));
        }
      }
    });
  };

  const handleSave = async (req: UpsertExternalMcpServerRequest) => {
    await orbitActions.upsertExternalMcpServer(req);
    if (!mountedRef.current) return;
    if (req.cwd && req.cwd !== workspaceCwd && onSelectDestination) onSelectDestination(req.cwd);
    else await refreshServers();
  };

  return (
    <section data-setting-id="settings.subTabMcp" className="flex flex-col gap-3">
      <SettingGroupLabel
        action={
          <HostResourceActions
            online={online}
            addLabel={t("devTools.addServer")}
            addSettingId="devTools.addServer"
            addVariant="default"
            onAdd={() => setEditor({ open: true, editing: null, importingFrom: null })}
          />
        }
      >
        {t("devTools.servers")}
      </SettingGroupLabel>

      <HostSectionGuard
        online={online}
        offlineMessage={t("devTools.offline")}
        loading={loading && filteredServers.length === 0}
        error={loadError}
        onRetry={() => void refreshServers()}
        empty={filteredServers.length === 0}
        emptyMessage={t("devTools.emptyServers")}
        cardClassName="py-8"
      >
        <SettingCard>
          {filteredServers.map((server) => {
            const expanded = expandedId === server.id;
            const probe = localProbes[server.id] ?? server.last_probe ?? null;
            const isProbing = Boolean(probingIds[server.id]);
            const isHttp = server.transport.kind === "streamable_http";
            const summaryLine = server.transport.kind === "stdio"
              ? [server.transport.command, ...server.transport.args].join(" ")
              : server.transport.url;
            const maskedEntries = Object.entries((isHttp ? server.masked_headers : server.masked_env) ?? {});

            return (
              <div key={server.id}>
                <SettingResourceRow
                  title={server.name}
                  description={<span className="font-mono">{summaryLine}</span>}
                  icon={isHttp ? <Globe /> : <Terminal />}
                  status={scopeBadgeLabel(server.scope)}
                  onClick={() => setExpandedId(expanded ? null : server.id)}
                  action={
                    <div className="flex items-center gap-1">
                      <IconButton tooltip={t("devTools.test")} disabled={isProbing} onClick={() => void handleProbe(server.id)}>
                        {isProbing ? <Loader2 className="animate-spin" /> : <Play />}
                      </IconButton>
                      {server.editable ? (
                        <>
                          <IconButton tooltip={t("common.edit")} onClick={() => setEditor({ open: true, editing: server, importingFrom: null })}>
                            <Pencil />
                          </IconButton>
                          <IconButton tooltip={t("common.delete")} tone="danger" onClick={() => setRemoving(server)}>
                            <Trash2 />
                          </IconButton>
                          <ToggleSwitch
                            checked={server.enabled}
                            disabled={!online}
                            ariaLabel={t("devTools.toggle", { name: server.name })}
                            onChange={(enabled) => handleToggle(server, enabled)}
                          />
                        </>
                      ) : (
                        <IconButton tooltip={t("devTools.importServer")} onClick={() => setEditor({ open: true, editing: null, importingFrom: server })}>
                          <Download />
                        </IconButton>
                      )}
                    </div>
                  }
                />
                {probe && (
                  <p className={cn("px-4 pb-2 text-[11px]", probe.ok ? "text-signal-success" : "text-signal-danger")}>
                    {probe.ok
                      ? t("devTools.probeResult", { count: probe.tools.length, ms: probe.latency_ms })
                      : probe.error || t("devTools.probeFailed")}
                  </p>
                )}
                {expanded && (
                  <div className="border-border-subtle bg-surface-recessed flex flex-col gap-3 border-t px-4 py-3 text-[13px]">
                    <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-[11px]">
                      <span className="text-ink-muted">
                        {t("devTools.source")} · <code className="text-ink-primary/85 font-mono">{server.source_path}</code>
                      </span>
                      {probe?.server_name && (
                        <span className="text-ink-muted">
                          {t("devTools.server")} ·{" "}
                          <code className="text-ink-primary/85 font-mono">
                            {probe.server_name}{probe.server_version ? ` ${probe.server_version}` : ""}
                          </code>
                        </span>
                      )}
                      {probe?.protocol_version && (
                        <span className="text-ink-muted">
                          MCP <code className="text-ink-primary/85 font-mono">{probe.protocol_version}</code>
                        </span>
                      )}
                    </div>
                    {maskedEntries.length > 0 && (
                      <div className="flex flex-col gap-1">
                        <div className="text-ink-muted flex items-center gap-1 text-[11px] font-medium">
                          <KeyRound className="size-[11px]" />
                          <span>{isHttp ? t("devTools.headers") : t("devTools.env")}</span>
                        </div>
                        <div className="flex flex-wrap gap-2">
                          {maskedEntries.map(([k, v]) => (
                            <span key={k} className="border-border-subtle/70 bg-surface-raised/70 text-ink-primary/85 inline-flex items-center gap-1 rounded border px-2 py-1 font-mono text-[11px]">
                              <span>{k}</span>
                              {v && <span className="text-ink-muted">= {v}</span>}
                            </span>
                          ))}
                        </div>
                      </div>
                    )}
                    {probe?.ok && (
                      <div className="flex flex-col gap-2">
                        <div className="text-ink-muted flex items-center gap-1 text-[11px] font-medium">
                          <Wrench className="size-[11px]" />
                          <span>{t("devTools.tools", { count: probe.tools.length })}</span>
                        </div>
                        {probe.tools.length === 0 ? (
                          <div className="text-ink-muted/75 text-[11px]">{t("devTools.emptyTools")}</div>
                        ) : (
                          <div className="orbit-native-scroll border-border-subtle/60 bg-surface-raised/50 divide-border-subtle/50 max-h-[210px] divide-y overflow-y-auto overscroll-contain rounded-lg border">
                            {probe.tools.map((tool) => (
                              <div key={tool.name} className="px-3 py-2">
                                <div className="text-ink-primary font-mono text-[11px] font-medium">{tool.name}</div>
                                {tool.description && (
                                  <div className="text-ink-muted mt-1 line-clamp-2 text-[11px] leading-snug">{tool.description}</div>
                                )}
                              </div>
                            ))}
                          </div>
                        )}
                      </div>
                    )}
                  </div>
                )}
              </div>
            );
          })}
        </SettingCard>
      </HostSectionGuard>

      <ConfirmDialog
        open={Boolean(removing)}
        onOpenChange={(open) => { if (!open) setRemoving(null); }}
        title={t("devTools.removeServer", { name: removing?.name ?? "" })}
        tone="danger"
        confirmLabel={t("common.delete")}
        onConfirm={async () => {
          if (!removing) return;
          await orbitActions.deleteExternalMcpServer(hostId, removing.id, workspaceCwd);
          await refreshServers();
        }}
      />
      {editor && (
        <McpServerDrawer
          key={editor.editing?.id ?? editor.importingFrom?.id ?? "new"}
          open={editor.open}
          onClosed={() => setEditor(null)}
          importProjects={importProjects}
          hostId={hostId}
          workspaceCwd={workspaceCwd}
          editing={editor.editing}
          importingFrom={editor.importingFrom}
          existingServers={servers}
          onOpenExisting={(server) => setEditor({ open: true, editing: server, importingFrom: null })}
          onClose={() => setEditor((state) => state && { ...state, open: false })}
          onSave={handleSave}
        />
      )}
    </section>
  );
}
