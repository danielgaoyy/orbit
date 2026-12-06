import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Check, ChevronDown, Layers, RefreshCw, Search } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog-tabs";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { IconButton } from "@/components/ui/icon-button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { ProviderIcon } from "@/components/ui/provider-icons";
import { ScrollArea } from "@/components/ui/scroll-area";
import { useI18n } from "@/lib/i18n";
import { useImeCompositionGuard } from "@/lib/ime";
import {
  type ExternalSessionSummary,
  IMPORTABLE_SESSION_PROVIDERS,
  type ProviderKind,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { orbitActions } from "@/state/orbit-store";

export interface ImportSessionTarget {
  hostId: string;
  hostName: string;
  projectCwd: string;
}

type ProviderFilter = "all" | ProviderKind;

const PROVIDER_LABELS: Record<string, string> = {
  antigravity: "Antigravity",
  claude_code: "Claude",
  codex: "Codex",
};

export function ImportSessionDialog({
  target,
  onClose,
}: {
  target: ImportSessionTarget | null;
  onClose: () => void;
}) {
  const lastTargetRef = useRef<ImportSessionTarget | null>(null);
  if (target) lastTargetRef.current = target;
  const active = target ?? lastTargetRef.current;

  return (
    <Dialog
      open={Boolean(target)}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <DialogContent className="max-w-lg gap-0 p-0 select-none">
        {active ? <ImportSessionPanel key={active.hostId} target={active} onClose={onClose} /> : null}
      </DialogContent>
    </Dialog>
  );
}

function useRelativeTime() {
  const { t } = useI18n();
  return useCallback(
    (ms: number) => {
      const diff = Math.max(0, Date.now() - ms);
      const minutes = Math.floor(diff / 60_000);
      if (minutes < 1) return t("palette.justNow");
      if (minutes < 60) return t("palette.minutesAgo", { n: minutes });
      const hours = Math.floor(minutes / 60);
      if (hours < 24) return t("palette.hoursAgo", { n: hours });
      return t("palette.daysAgo", { n: Math.floor(hours / 24) });
    },
    [t],
  );
}

function ImportSessionPanel({
  target,
  onClose,
}: {
  target: ImportSessionTarget;
  onClose: () => void;
}) {
  const { t } = useI18n();
  const formatAgo = useRelativeTime();
  const ime = useImeCompositionGuard();
  const [query, setQuery] = useState("");
  const [debouncedQuery, setDebouncedQuery] = useState("");
  const [filter, setFilter] = useState<ProviderFilter>("all");
  const [sessions, setSessions] = useState<ExternalSessionSummary[] | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [importingKey, setImportingKey] = useState<string | null>(null);
  const [reloadTick, setReloadTick] = useState(0);
  const inputRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    const id = window.setTimeout(() => setDebouncedQuery(query.trim()), 220);
    return () => window.clearTimeout(id);
  }, [query]);

  useEffect(() => {
    let cancelled = false;
    setSessions(null);
    setError(null);
    orbitIpc
      .listExternalSessions({
        hostId: target.hostId,
        providers: filter === "all" ? [] : [filter],
        query: debouncedQuery || null,
        limit: 300,
      })
      .then((rows) => {
        if (!cancelled) setSessions(rows);
      })
      .catch((e: unknown) => {
        if (!cancelled) {
          setError(String(e));
          setSessions([]);
        }
      });
    return () => {
      cancelled = true;
    };
  }, [target.hostId, filter, debouncedQuery, reloadTick]);

  const filterLabel =
    filter === "all" ? t("importSession.allProviders") : (PROVIDER_LABELS[filter] ?? filter);

  const handleImport = async (row: ExternalSessionSummary) => {
    if (importingKey) return;
    if (row.imported_agent_id) {
      orbitActions.selectAgent(target.hostId, row.imported_agent_id);
      onClose();
      return;
    }
    const key = `${row.provider}:${row.session_id}`;
    setImportingKey(key);
    try {
      const agent = await orbitIpc.importExternalSession({
        hostId: target.hostId,
        provider: row.provider,
        sessionId: row.session_id,
        cwd: target.projectCwd,
        title: row.title,
      });
      orbitActions.showToast(t("importSession.imported", { title: agent.title || row.title }));
      onClose();
      window.setTimeout(() => orbitActions.selectAgent(target.hostId, agent.agent_id), 250);
    } catch (e) {
      orbitActions.showToast(t("importSession.failed", { error: String(e) }));
    } finally {
      setImportingKey(null);
    }
  };

  const rows = useMemo(() => sessions ?? [], [sessions]);

  return (
    <div className="flex min-h-0 flex-col">
      <DialogHeader className="gap-0.5 px-5 pt-5 pb-3 pr-[88px]">
        <DialogTitle className="text-[15px]">{t("importSession.title")}</DialogTitle>
        <DialogDescription className="text-[12.5px]">
          {t("importSession.subtitle", { host: target.hostName })}
        </DialogDescription>
      </DialogHeader>
      <div className="absolute top-3.5 right-[46px]">
        <IconButton
          size="md"
          tooltip={t("importSession.refresh")}
          onClick={() => setReloadTick((n) => n + 1)}
        >
          <RefreshCw className={cn("stroke-[1.75]", sessions === null && "animate-spin")} />
        </IconButton>
      </div>

      <div className="border-border-subtle flex items-center gap-2.5 border-y px-5 py-2.5">
        <Search className="text-ink-muted size-[15px] shrink-0 stroke-[1.75]" />
        <input
          ref={inputRef}
          autoFocus
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          {...ime.compositionProps}
          placeholder={t("importSession.searchPlaceholder")}
          className="text-ink-primary placeholder:text-ink-faint min-w-0 flex-1 bg-transparent text-[13px] outline-none"
        />
      </div>

      <div className="flex items-center px-4 pt-3 pb-1.5">
        <DropdownMenu>
          <DropdownMenuTrigger asChild>
            <Button type="button" variant="outline" size="sm" className="h-[28px] gap-1.5 px-2.5 text-[12.5px]">
              {filter === "all" ? (
                <Layers className="text-ink-muted size-[13.5px] stroke-[1.75]" />
              ) : (
                <ProviderIcon provider={filter} className="size-[13.5px]" />
              )}
              <span>{filterLabel}</span>
              <ChevronDown className="text-ink-muted size-[13px] stroke-[1.75]" />
            </Button>
          </DropdownMenuTrigger>
          <DropdownMenuContent align="start" sideOffset={6} finalFocus={false}>
            <DropdownMenuGroup>
              <DropdownMenuItem onSelect={() => setFilter("all")}>
                <span className="flex min-w-0 items-center gap-2 whitespace-nowrap">
                  <Layers className="text-ink-muted size-[13.5px] stroke-[1.75]" />
                  <span>{t("importSession.allProviders")}</span>
                </span>
                {filter === "all" && <Check className="text-ink-primary size-[13px] stroke-[2]" />}
              </DropdownMenuItem>
              {IMPORTABLE_SESSION_PROVIDERS.map((p) => (
                <DropdownMenuItem key={p} onSelect={() => setFilter(p)}>
                  <span className="flex min-w-0 items-center gap-2 whitespace-nowrap">
                    <ProviderIcon provider={p} className="size-[13.5px]" />
                    <span>{PROVIDER_LABELS[p] ?? p}</span>
                  </span>
                  {filter === p && <Check className="text-ink-primary size-[13px] stroke-[2]" />}
                </DropdownMenuItem>
              ))}
            </DropdownMenuGroup>
          </DropdownMenuContent>
        </DropdownMenu>
      </div>

      <ScrollArea className="h-[440px]" viewportClassName="px-2.5 pb-2.5 [&>div]:h-full">
        {sessions === null ? (
          <div className="text-ink-muted flex h-full items-center justify-center gap-2 text-[13px]">
            <OrbitSpinner size={14} />
            <span>{t("importSession.loading")}</span>
          </div>
        ) : rows.length === 0 ? (
          <div className="text-ink-muted flex h-full items-center justify-center px-6 text-center text-[13px]">
            {error ? t("importSession.failed", { error }) : t("importSession.empty")}
          </div>
        ) : (
          <div className="space-y-0.5">
            {rows.map((row) => {
              const key = `${row.provider}:${row.session_id}`;
              const busy = importingKey === key;
              return (
                <button
                  key={key}
                  type="button"
                  disabled={Boolean(importingKey) && !busy}
                  title={row.cwd ?? row.session_id}
                  onClick={() => void handleImport(row)}
                  className="group hover:bg-accent/65 flex h-[34px] w-full cursor-pointer items-center gap-2.5 rounded-[8px] px-2.5 text-left text-[13px] transition-colors disabled:cursor-default disabled:opacity-50"
                >
                  <ProviderIcon provider={row.provider} className="size-[14px]" />
                  <span className="text-ink-primary min-w-0 flex-1 truncate">{row.title}</span>
                  {row.imported_agent_id && (
                    <Badge variant="secondary" className="h-[18px] shrink-0 px-1.5 text-[10.5px] font-normal">
                      {t("importSession.alreadyImported")}
                    </Badge>
                  )}
                  {busy ? (
                    <OrbitSpinner size={12} />
                  ) : (
                    <span className="text-ink-muted shrink-0 text-[12px] tabular-nums">
                      {formatAgo(row.updated_at_ms)}
                    </span>
                  )}
                </button>
              );
            })}
          </div>
        )}
      </ScrollArea>
    </div>
  );
}
