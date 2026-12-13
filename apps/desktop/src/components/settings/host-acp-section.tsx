import { useEffect, useMemo, useRef, useState } from "react";
import { ArrowUpCircle, Check, Copy, ExternalLink, Loader2, Pencil, Play, Search, TerminalSquare, Trash2 } from "lucide-react";
import {
  HostResourceActions,
  HostSectionGuard,
  SettingCard,
  SettingDrawer,
  SettingDrawerFooter,
  SettingErrorBanner,
  SettingGroup,
  SettingResourceRow,
  SettingTextField,
  SettingTextareaField,
  errorMessage,
  formatArgsLine,
  formatKeyValueLines,
  parseArgsLine,
  parseKeyValueLines,
  useCopyFeedback,
} from "@/components/settings/settings-primitives";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { FieldGroup } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Segmented } from "@/components/ui/segmented";
import { shouldRunWithTtl, useAutoRevalidate } from "@/lib/auto-revalidate";
import { useI18n } from "@/lib/i18n";
import { type AcpAgentAvailability, type AcpAgentSpec, type AcpProbeResult, type CliHarnessStatus, orbitIpc } from "@/lib/orbit-ipc";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

type AcpFilter = "installed" | "all" | "custom";
const EMPTY_ACP_AGENTS: readonly AcpAgentAvailability[] = [];
const ENV_KEY_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;
const ACP_REGISTRY_REFRESH_TTL_MS = 30 * 60_000;
const lastAcpRegistryRefreshByHost = new Map<string, number>();

function isHttpsUrl(raw: string | null | undefined): raw is string {
  if (!raw) return false;
  const trimmed = raw.trim();
  if (!trimmed || /[\s\u0000-\u001f\u007f]/.test(trimmed)) return false;
  try {
    const parsed = new URL(trimmed);
    return parsed.protocol === "https:" && Boolean(parsed.hostname) && !parsed.username && !parsed.password;
  } catch {
    return false;
  }
}

function CustomAcpAgentDrawer({
  editing, onClose, onSave,
}: {
  editing: AcpAgentSpec | null;
  onClose: () => void;
  onSave: (spec: AcpAgentSpec) => Promise<unknown>;
}) {
  const { t } = useI18n();
  const [open, setOpen] = useState(true);
  const [id, setId] = useState(editing?.id ?? "");
  const [name, setName] = useState(editing?.name ?? "");
  const [description, setDescription] = useState(editing?.description ?? "");
  const [command, setCommand] = useState(editing?.command ?? "");
  const [argsText, setArgsText] = useState(editing ? formatArgsLine(editing.args) : "");
  const [envText, setEnvText] = useState(editing ? formatKeyValueLines(editing.env, "=", true) : "");
  const [installHint, setInstallHint] = useState(editing?.install_hint ?? "");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (saving) return;
    const cleanId = id.trim();
    const cleanCmd = command.trim();
    if (!/^[a-z0-9][a-z0-9._-]{0,63}$/.test(cleanId)) return setError(t("settings.acpInvalidId"));
    if (!cleanCmd) return setError(t("settings.acpMissingCommand"));
    const parsedEnv = editing && envText === formatKeyValueLines(editing.env, "=", true)
      ? { values: editing.env, invalidLine: null }
      : parseKeyValueLines(envText, "=", { skipComments: true, trimValue: false, keyPattern: ENV_KEY_RE });
    if (parsedEnv.invalidLine) return setError(t("settings.acpInvalidEnvironment"));

    setError(null);
    setSaving(true);
    try {
      await onSave({
        id: cleanId,
        name: name.trim() || cleanId,
        description: description.trim(),
        command: cleanCmd,
        args: editing && argsText === formatArgsLine(editing.args) ? editing.args : parseArgsLine(argsText),
        env: parsedEnv.values,
        install_hint: installHint.trim() || null,
        homepage: editing?.homepage ?? null,
        version: editing?.version ?? null,
        source: "custom",
        enabled: editing?.enabled ?? true,
      });
      setOpen(false);
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setSaving(false);
    }
  };

  return (
    <SettingDrawer
      open={open}
      onOpenChange={(next) => { if (!saving) setOpen(next); }}
      onOpenChangeComplete={(visible) => { if (!visible) onClose(); }}
      title={t(editing ? "settings.acpEdit" : "settings.acpAdd")}
      description={t("settings.acpDescription")}
    >
      <form onSubmit={(e) => void handleSubmit(e)}>
        <FieldGroup className="gap-3">
          <div className="grid grid-cols-2 gap-3">
            <SettingTextField id="acp-id" label={t("settings.acpId")} labelClassName="text-[11px]" autoFocus={!editing} value={id} disabled={Boolean(editing)} placeholder="my-coder" mono onChange={setId} />
            <SettingTextField id="acp-name" label={t("settings.agentName")} labelClassName="text-[11px]" autoFocus={Boolean(editing)} value={name} placeholder={t("settings.acpNamePlaceholder")} onChange={setName} />
          </div>
          <div className="grid grid-cols-2 gap-3">
            <SettingTextField id="acp-command" label={t("settings.acpCommand")} labelClassName="text-[11px]" value={command} placeholder="/usr/local/bin/agent" mono onChange={setCommand} />
            <SettingTextField id="acp-args" label={t("settings.acpArguments")} labelClassName="text-[11px]" value={argsText} placeholder="acp --stdio" mono onChange={setArgsText} />
          </div>
          <SettingTextareaField id="acp-env" label={t("settings.acpEnvironment")} labelClassName="text-[11px]" rows={3} value={envText} placeholder={"API_BASE=https://api.example.com\nLOG_LEVEL=warn"} textareaClassName="min-h-[72px] resize-none font-mono text-[13px]" onChange={setEnvText} />
          <SettingTextField id="acp-description" label={t("settings.acpDescLabel")} labelClassName="text-[11px]" value={description} placeholder={t("settings.acpDescLabel")} onChange={setDescription} />
          <SettingTextField id="acp-install-hint" label={t("settings.acpInstallHint")} labelClassName="text-[11px]" value={installHint} placeholder="brew install my-coder" mono onChange={setInstallHint} />
          <SettingErrorBanner message={error} />
          <SettingDrawerFooter saving={saving} canSubmit={Boolean(id.trim() && command.trim())} submitLabel={t(editing ? "common.save" : "settings.acpAdd")} onCancel={() => setOpen(false)} />
        </FieldGroup>
      </form>
    </SettingDrawer>
  );
}

export function HostAcpSection({ hostId }: { hostId: string }) {
  const { t } = useI18n();
  const acpAgents = useOrbitSelector((s) => s.hostDetails[hostId]?.acp_agents ?? EMPTY_ACP_AGENTS);
  const selectedCwd = useOrbitSelector((s) => (s.selectedHostId === hostId ? s.selectedWorkspaceCwd : null));

  const [filter, setFilter] = useState<AcpFilter>(() => (acpAgents.some((a) => a.installed) ? "installed" : "all"));
  const [query, setQuery] = useState("");
  const [detailsOpen, setDetailsOpen] = useState(false);
  const [expandedId, setExpandedId] = useState<string | null>(null);
  const [initialLoading, setInitialLoading] = useState(() => acpAgents.length === 0);
  const [probingIds, setProbingIds] = useState<Record<string, boolean>>({});
  const [probeResults, setProbeResults] = useState<Record<string, AcpProbeResult>>({});
  const [acpHarnesses, setAcpHarnesses] = useState<Record<string, CliHarnessStatus>>({});
  const [updatingAcpId, setUpdatingAcpId] = useState<string | null>(null);
  const { copiedKey: copiedHintId, copy: copyInstallHint } = useCopyFeedback<string>(1400);
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null);
  const [modalState, setModalState] = useState<{ open: boolean; editing: AcpAgentSpec | null }>({ open: false, editing: null });
  const [didInitFilter, setDidInitFilter] = useState(() => acpAgents.length > 0);

  const activeHostRef = useRef(hostId);
  const mountedRef = useRef(true);
  const probeSeqRef = useRef<Record<string, number>>({});

  useEffect(() => {
    mountedRef.current = true;
    let cancelled = false;
    if (activeHostRef.current !== hostId) {
      setInitialLoading(true);
      setDidInitFilter(false);
      setFilter("all");
    }
    activeHostRef.current = hostId;
    void orbitIpc
      .refreshAcpAgents(hostId)
      .catch((err) => { if (!cancelled && mountedRef.current) orbitActions.showToast(String(err)); })
      .finally(() => { if (!cancelled && mountedRef.current && activeHostRef.current === hostId) setInitialLoading(false); });
    void orbitIpc
      .listCliHarnesses(hostId, true)
      .then((list) => {
        if (cancelled || !mountedRef.current || activeHostRef.current !== hostId) return;
        const map: Record<string, CliHarnessStatus> = {};
        for (const h of list) {
          if (h.acp_agent_id) map[h.acp_agent_id] = h;
        }
        setAcpHarnesses(map);
      })
      .catch(() => undefined);
    if (shouldRunWithTtl(lastAcpRegistryRefreshByHost, hostId, ACP_REGISTRY_REFRESH_TTL_MS)) {
      void orbitIpc.refreshAcpRegistry(hostId).catch(() => undefined);
    }
    return () => { cancelled = true; mountedRef.current = false; };
  }, [hostId]);

  useAutoRevalidate({
    scopeKey: hostId,
    enabled: true,
    focusCooldownMs: 30_000,
    shouldSkip: () => modalState.open || detailsOpen,
    onRevalidate: () => orbitIpc.refreshAcpAgents(hostId),
  });

  const installedCount = useMemo(() => acpAgents.filter((a) => a.installed).length, [acpAgents]);
  const customCount = useMemo(() => acpAgents.filter((a) => a.spec.source === "custom").length, [acpAgents]);

  useEffect(() => {
    if (!didInitFilter && acpAgents.length > 0) {
      setDidInitFilter(true);
      if (installedCount > 0) setFilter("installed");
    }
  }, [didInitFilter, acpAgents.length, installedCount]);

  const filteredAgents = useMemo(() => {
    const q = query.trim().toLowerCase();
    return acpAgents.filter(({ spec, installed }) =>
      (filter !== "installed" || installed) &&
      (filter !== "custom" || spec.source === "custom") &&
      (!q || [spec.name, spec.id, spec.command, spec.description].some((v) => v.toLowerCase().includes(q))),
    );
  }, [acpAgents, filter, query]);

  const handleProbe = async (agentId: string) => {
    const reqHost = hostId;
    const seq = (probeSeqRef.current[agentId] ?? 0) + 1;
    probeSeqRef.current[agentId] = seq;
    const isCurrent = () => mountedRef.current && activeHostRef.current === reqHost && probeSeqRef.current[agentId] === seq;
    setProbingIds((prev) => ({ ...prev, [agentId]: true }));
    try {
      const res = await orbitIpc.testAcpAgent(reqHost, agentId, selectedCwd || null);
      if (isCurrent()) setProbeResults((prev) => ({ ...prev, [agentId]: res }));
    } catch (err) {
      if (isCurrent()) {
        setProbeResults((prev) => ({
          ...prev,
          [agentId]: { agent_id: agentId, ok: false, capabilities_summary: [], auth_methods: [], latency_ms: 0, error: errorMessage(err) },
        }));
      }
    } finally {
      if (isCurrent()) setProbingIds((prev) => { const next = { ...prev }; delete next[agentId]; return next; });
    }
  };

  const handleUpdateAcpAgent = async (agentId: string) => {
    if (updatingAcpId) return;
    const reqHost = hostId;
    setUpdatingAcpId(agentId);
    try {
      const report = await orbitIpc.updateCliHarnesses(reqHost, {
        harnessIds: [`acp:${agentId}`],
        includeAcp: true,
        refreshModels: true,
      });
      if (!mountedRef.current || activeHostRef.current !== reqHost) return;
      const item = report.results[0];
      if (item?.status === "failed") {
        orbitActions.showToast(item.error ?? t("settings.agentCliUpdateFailed"));
      } else if (item?.summary) {
        orbitActions.showToast(`${item.display_name}: ${item.summary}`);
      } else {
        orbitActions.showToast(t("settings.agentCliUpgraded"));
      }
      const [nextList] = await Promise.all([
        orbitIpc.listCliHarnesses(reqHost, true).catch(() => null),
        orbitIpc.refreshAcpAgents(reqHost).catch(() => undefined),
      ]);
      if (nextList && mountedRef.current && activeHostRef.current === reqHost) {
        const map: Record<string, CliHarnessStatus> = {};
        for (const h of nextList) {
          if (h.acp_agent_id) map[h.acp_agent_id] = h;
        }
        setAcpHarnesses(map);
      }
    } catch (err) {
      if (mountedRef.current && activeHostRef.current === reqHost) {
        orbitActions.showToast(String(err));
      }
    } finally {
      if (mountedRef.current && activeHostRef.current === reqHost) {
        setUpdatingAcpId(null);
      }
    }
  };

  const selected = acpAgents.find((agent) => agent.spec.id === expandedId);
  const selectedHarness = selected ? acpHarnesses[selected.spec.id] : undefined;
  const probe = expandedId ? probeResults[expandedId] : null;
  const deleting = acpAgents.find((agent) => agent.spec.id === confirmDeleteId);

  return (
    <SettingGroup
      title={t("settings.subTabAcpRegistry")}
      settingId="settings.subTabAcpRegistry"
      action={
        <HostResourceActions
          addLabel={t("settings.acpAdd")}
          onAdd={() => setModalState({ open: true, editing: null })}
        />
      }
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <Segmented<AcpFilter>
          value={filter}
          onValueChange={setFilter}
          ariaLabel={t("settings.subTabAcpRegistry")}
          options={[
            { value: "installed", label: `${t("settings.agentInstalled")} · ${installedCount}` },
            { value: "all", label: `${t("settings.acpAll")} · ${acpAgents.length}` },
            { value: "custom", label: `${t("settings.acpCustom")} · ${customCount}` },
          ]}
        />
        <div className="relative w-[180px]">
          <Search className="text-ink-muted pointer-events-none absolute top-1/2 left-2.5 size-[13px] -translate-y-1/2" />
          <Input
            type="search"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            aria-label={t("settings.acpFilter")}
            placeholder={t("settings.acpFilter")}
            className="h-[30px] pl-8"
          />
        </div>
      </div>

      <HostSectionGuard
        loading={initialLoading && acpAgents.length === 0}
        empty={!filteredAgents.length}
        emptyMessage={t("settings.acpEmpty")}
      >
        <SettingCard>
          {filteredAgents.map(({ spec, installed }) => (
            <SettingResourceRow
              key={spec.id}
              title={spec.name}
              icon={<TerminalSquare className="size-[15px]" />}
              description={[spec.command, ...spec.args].join(" ")}
              status={t(installed ? "settings.agentInstalled" : "settings.agentNotInstalled")}
              onClick={() => { setExpandedId(spec.id); setDetailsOpen(true); }}
              action={
                spec.source === "custom" && (
                  <>
                    <Button variant="ghost" size="icon-sm" aria-label={t("settings.acpEditName", { name: spec.name })} onClick={() => setModalState({ open: true, editing: spec })}>
                      <Pencil />
                    </Button>
                    <Button variant="ghost" size="icon-sm" aria-label={t("settings.acpDeleteName", { name: spec.name })} onClick={() => setConfirmDeleteId(spec.id)}>
                      <Trash2 />
                    </Button>
                  </>
                )
              }
            />
          ))}
        </SettingCard>
      </HostSectionGuard>

      {selected && (
        <SettingDrawer
          open={detailsOpen}
          onOpenChange={setDetailsOpen}
          onOpenChangeComplete={(visible) => { if (!visible) setExpandedId(null); }}
          title={selected.spec.name}
          description={selected.spec.description}
        >
          <div className="text-ink-secondary grid gap-4 break-words text-[13px]">
            <code className="bg-surface-recessed rounded-lg p-3 break-all">
              {[selected.resolved_path || selected.spec.command, ...selected.spec.args].join(" ")}
            </code>
            <div className="flex items-center justify-between gap-2">
              <span>{selected.spec.id}</span>
              {isHttpsUrl(selected.spec.homepage) && (
                <Button
                  size="sm"
                  variant="link"
                  onClick={() => {
                    if (isHttpsUrl(selected.spec.homepage)) {
                      void orbitIpc.openExternalBrowserUrl(selected.spec.homepage).catch((err) => orbitActions.showToast(String(err)));
                    }
                  }}
                >
                  <ExternalLink />
                  {t("settings.acpDocs")}
                </Button>
              )}
            </div>
            {selected.installed && (
              <div className="flex flex-wrap items-center gap-2">
                <Button disabled={Boolean(probingIds[selected.spec.id])} variant="outline" onClick={() => void handleProbe(selected.spec.id)}>
                  {probingIds[selected.spec.id] ? <Loader2 className="animate-spin" /> : <Play />}
                  {t("settings.acpTest")}
                </Button>
                {selectedHarness?.can_update && (
                  <Button
                    disabled={updatingAcpId === selected.spec.id}
                    variant="outline"
                    title={selectedHarness.update_command_preview ?? undefined}
                    onClick={() => void handleUpdateAcpAgent(selected.spec.id)}
                  >
                    {updatingAcpId === selected.spec.id ? <Loader2 className="animate-spin" /> : <ArrowUpCircle />}
                    {t(updatingAcpId === selected.spec.id ? "settings.agentUpdatingClis" : "settings.acpUpdate")}
                  </Button>
                )}
              </div>
            )}
            {probe && (
              <div role="status" className="bg-surface-recessed flex flex-col gap-2 rounded-lg p-3">
                {probe.ok ? (
                  <>
                    <div className="text-signal-success">
                      {[probe.server_name ?? selected.spec.name, probe.server_version, probe.protocol_version && `ACP v${probe.protocol_version}`, `${probe.latency_ms}ms`].filter(Boolean).join(" · ")}
                    </div>
                    {probe.capabilities_summary.length > 0 && <p>{probe.capabilities_summary.join(", ")}</p>}
                    {probe.auth_methods.length > 0 && <p>{probe.auth_methods.join(", ")}</p>}
                  </>
                ) : (
                  <span className="text-signal-danger">{probe.error ?? t("settings.acpTestFailed")}</span>
                )}
              </div>
            )}
            {!selected.installed && selected.spec.install_hint && (
              <div className="bg-surface-recessed flex min-w-0 items-center gap-2 rounded-lg p-3">
                <code className="flex-1 break-all">{selected.spec.install_hint}</code>
                <Button aria-label={t("common.copy")} size="icon-sm" variant="ghost" onClick={() => { if (selected.spec.install_hint) void copyInstallHint(selected.spec.install_hint, selected.spec.id); }}>
                  {copiedHintId === selected.spec.id ? <Check /> : <Copy />}
                </Button>
              </div>
            )}
          </div>
        </SettingDrawer>
      )}
      {modalState.open && (
        <CustomAcpAgentDrawer
          editing={modalState.editing}
          onClose={() => setModalState({ open: false, editing: null })}
          onSave={(spec) => orbitIpc.upsertCustomAcpAgent(hostId, spec)}
        />
      )}
      <ConfirmDialog
        open={Boolean(deleting)}
        onOpenChange={(open) => { if (!open) setConfirmDeleteId(null); }}
        title={t("settings.acpDeleteName", { name: deleting?.spec.name ?? "" })}
        tone="danger"
        confirmLabel={t("common.delete")}
        onConfirm={async () => {
          if (!deleting) return;
          await orbitIpc.deleteCustomAcpAgent(hostId, deleting.spec.id);
          if (mountedRef.current) {
            setProbeResults((prev) => { const next = { ...prev }; delete next[deleting.spec.id]; return next; });
          }
        }}
      />
    </SettingGroup>
  );
}
