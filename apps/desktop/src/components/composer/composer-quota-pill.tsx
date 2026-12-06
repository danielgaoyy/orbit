import { memo, useEffect, useMemo, useRef, useState } from "react";
import { RotateCw } from "lucide-react";
import {
  type ProviderKind,
  type ProviderQuotaSnapshot,
  type QuotaWindow,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { useOrbitSelector } from "@/state/orbit-store";
import { cn } from "@/lib/utils";

const EMPTY_QUOTAS: readonly ProviderQuotaSnapshot[] = Object.freeze([]);

function formatResetCountdown(resetsAt: string | null): string | null {
  if (!resetsAt) return null;
  const targetMs = Date.parse(resetsAt);
  if (!Number.isFinite(targetMs)) return null;
  const diffSec = Math.max(0, Math.floor((targetMs - Date.now()) / 1000));
  if (diffSec < 60) return "Resets in <1m";
  const days = Math.floor(diffSec / 86400);
  const hours = Math.floor((diffSec % 86400) / 3600);
  const mins = Math.floor((diffSec % 3600) / 60);
  if (days > 0) return `Resets in ${days}d ${hours}h`;
  if (hours > 0) return `Resets in ${hours}h ${mins}m`;
  return `Resets in ${mins}m`;
}

function leftPercentFromWindow(w: QuotaWindow): number {
  const used = Number.isFinite(w.used_percent) ? w.used_percent : 0;
  return Math.max(0, Math.min(100, Math.round(100 - used)));
}

function ringStrokeClass(leftPct: number): string {
  if (leftPct <= 0) return "text-muted-foreground/45";
  if (leftPct <= 15) return "text-amber-500";
  return "text-emerald-500";
}

function QuotaRing({
  leftPct,
  size = 16,
  strokeWidth = 2,
  showDiamond = false,
  className,
}: {
  leftPct: number | null;
  size?: number;
  strokeWidth?: number;
  showDiamond?: boolean;
  className?: string;
}) {
  const r = (size - strokeWidth) / 2;
  const circ = 2 * Math.PI * r;
  const pct = leftPct == null ? 0 : Math.max(0, Math.min(100, leftPct));
  const dashOffset = circ * (1 - pct / 100);

  return (
    <svg
      width={size}
      height={size}
      viewBox={`0 0 ${size} ${size}`}
      className={cn("shrink-0", className)}
      aria-hidden="true"
    >
      <circle
        cx={size / 2}
        cy={size / 2}
        r={r}
        fill="none"
        stroke="currentColor"
        strokeWidth={strokeWidth}
        className="opacity-20"
      />
      {leftPct != null && pct > 0 && (
        <circle
          cx={size / 2}
          cy={size / 2}
          r={r}
          fill="none"
          stroke="currentColor"
          strokeWidth={strokeWidth}
          strokeLinecap="round"
          strokeDasharray={circ}
          strokeDashoffset={dashOffset}
          transform={`rotate(-90 ${size / 2} ${size / 2})`}
          className={showDiamond ? "text-foreground/75" : ringStrokeClass(pct)}
        />
      )}
      {showDiamond && (
        <rect
          x={size / 2 - 2.1}
          y={size / 2 - 2.1}
          width={4.2}
          height={4.2}
          rx={0.6}
          transform={`rotate(45 ${size / 2} ${size / 2})`}
          fill="currentColor"
          className="opacity-35"
        />
      )}
    </svg>
  );
}

interface GroupedQuotaSection {
  title: string;
  rows: Array<{ label: string; leftPct: number; resetText: string | null }>;
}

function groupAntigravityWindows(windows: readonly QuotaWindow[]): GroupedQuotaSection[] {
  const map = new Map<string, GroupedQuotaSection>();
  for (const w of windows) {
    const sepIdx = w.label.indexOf(" · ");
    const groupName = sepIdx >= 0 ? w.label.slice(0, sepIdx).trim() : "Models";
    const bucketName = sepIdx >= 0 ? w.label.slice(sepIdx + 3).trim() : w.label.trim();
    let sec = map.get(groupName);
    if (!sec) {
      sec = { title: groupName, rows: [] };
      map.set(groupName, sec);
    }
    sec.rows.push({
      label: bucketName || w.label,
      leftPct: leftPercentFromWindow(w),
      resetText: formatResetCountdown(w.resets_at),
    });
  }
  // Sort sections so Gemini comes first, then Claude/GPT, then others
  return Array.from(map.values()).sort((a, b) => {
    const rank = (name: string) => {
      const lower = name.toLowerCase();
      if (lower.includes("gemini")) return 0;
      if (lower.includes("claude") || lower.includes("gpt")) return 1;
      return 2;
    };
    return rank(a.title) - rank(b.title);
  });
}

function normalizeWindowLabel(raw: string): string {
  const lower = raw.toLowerCase();
  if (lower.includes("week") || lower.includes("7d")) return "Weekly limit";
  if (lower.includes("5h") || lower.includes("5 h") || lower.includes("session")) return "5h limit";
  return raw;
}

export const ComposerQuotaPill = memo(function ComposerQuotaPill({
  hostId,
  provider,
}: {
  hostId: string | null;
  provider: ProviderKind;
}) {
  const [open, setOpen] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const wrapRef = useRef<HTMLDivElement | null>(null);

  const quotas = useOrbitSelector((s) =>
    hostId ? (s.hostDetails[hostId]?.quotas ?? EMPTY_QUOTAS) : EMPTY_QUOTAS,
  );

  const snapshot = useMemo(
    () => quotas.find((q) => q.provider === provider) ?? null,
    [quotas, provider],
  );

  // Pick representative remaining % for the toolbar ring (prefer weekly window)
  const primaryLeftPct = useMemo(() => {
    if (!snapshot || snapshot.windows.length === 0) return null;
    const weekly =
      snapshot.windows.find(
        (w) =>
          w.label.toLowerCase().includes("week") || w.label.toLowerCase().includes("7d"),
      ) ?? snapshot.windows[0]!;
    return leftPercentFromWindow(weekly);
  }, [snapshot]);

  const triggerRefresh = () => {
    if (!hostId || refreshing) return;
    setRefreshing(true);
    void orbitIpc
      .refreshQuotas(hostId)
      .catch(() => {})
      .finally(() => setRefreshing(false));
  };

  useEffect(() => {
    if (!open) return;
    triggerRefresh();
    const onPointerDown = (e: MouseEvent) => {
      if (wrapRef.current && !wrapRef.current.contains(e.target as Node)) {
        setOpen(false);
      }
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") setOpen(false);
    };
    window.addEventListener("mousedown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("mousedown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [open]); // eslint-disable-line react-hooks/exhaustive-deps

  const agySections = useMemo(
    () =>
      provider === "antigravity" && snapshot
        ? groupAntigravityWindows(snapshot.windows)
        : [],
    [provider, snapshot],
  );

  const sortedStandardWindows = useMemo(() => {
    if (!snapshot || provider === "antigravity") return [];
    return [...snapshot.windows].sort((a, b) => {
      const rank = (l: string) => {
        const lower = l.toLowerCase();
        if (lower.includes("week") || lower.includes("7d")) return 0;
        if (lower.includes("5h")) return 1;
        return 2;
      };
      return rank(a.label) - rank(b.label);
    });
  }, [snapshot, provider]);

  if (!hostId) return null;

  return (
    <div ref={wrapRef} className="relative inline-flex items-center">
      <button
        type="button"
        title={
          primaryLeftPct != null
            ? `Usage (${primaryLeftPct}% left)`
            : "Usage & Quota"
        }
        aria-expanded={open}
        aria-label="Usage & Quota"
        onClick={() => setOpen((v) => !v)}
        className={cn(
          "text-ink-muted hover:text-ink-primary hover:bg-surface-recessed inline-flex h-6 w-6 cursor-pointer items-center justify-center rounded-full transition-colors",
          open && "bg-surface-recessed text-ink-primary",
        )}
      >
        <QuotaRing leftPct={primaryLeftPct} size={15} strokeWidth={1.7} showDiamond />
      </button>

      {open && (
        <div className="border-border bg-popover text-popover-foreground absolute right-0 bottom-full z-50 mb-2 w-[272px] rounded-xl border p-3 shadow-lg">
          {/* Header */}
          <div className="mb-2 flex items-center justify-between gap-2">
            <span className="text-muted-foreground truncate text-[12px] font-medium">
              {provider === "codex"
                ? `Usage source: ${snapshot?.account_label || "Codex"}`
                : "Usage"}
            </span>
            <button
              type="button"
              title="Refresh usage"
              disabled={refreshing}
              onClick={triggerRefresh}
              className="text-muted-foreground hover:text-foreground inline-flex h-5 w-5 cursor-pointer items-center justify-center rounded transition-colors disabled:opacity-40"
            >
              <RotateCw className={cn("h-3 w-3", refreshing && "animate-spin")} />
            </button>
          </div>

          <div className="bg-border mb-2.5 h-px w-full" />

          {!snapshot ? (
            <div className="text-muted-foreground py-2 text-center text-[12px]">
              {refreshing ? "Loading usage…" : "No usage data yet"}
            </div>
          ) : provider === "antigravity" ? (
            <div className="flex flex-col gap-3">
              {agySections.length === 0 ? (
                <div className="text-muted-foreground text-[12px]">
                  {snapshot.error || "No model quota windows reported"}
                </div>
              ) : (
                agySections.map((sec) => (
                  <div key={sec.title} className="flex flex-col gap-2">
                    <div className="text-foreground text-[12.5px] font-semibold">
                      {sec.title}
                    </div>
                    {sec.rows.map((row) => (
                      <div
                        key={`${sec.title}:${row.label}`}
                        className="flex items-center justify-between gap-2"
                      >
                        <div className="flex min-w-0 flex-col">
                          <span className="text-muted-foreground text-[12px] leading-tight">
                            {row.label}
                          </span>
                          {row.resetText && (
                            <span className="text-muted-foreground/75 text-[11px] leading-tight">
                              {row.resetText}
                            </span>
                          )}
                        </div>
                        <div className="flex shrink-0 items-center gap-1.5">
                          <span
                            className={cn(
                              "text-[12px] font-medium tabular-nums",
                              row.leftPct <= 0
                                ? "text-amber-500"
                                : "text-foreground",
                            )}
                          >
                            {row.leftPct}% left
                          </span>
                          <QuotaRing leftPct={row.leftPct} size={15} strokeWidth={2} />
                        </div>
                      </div>
                    ))}
                  </div>
                ))
              )}
              {snapshot.credits_remaining != null && (
                <>
                  <div className="bg-border h-px w-full" />
                  <div className="flex items-center justify-between gap-2 text-[12px]">
                    <span className="text-foreground font-medium">Credits</span>
                    <span className="text-foreground tabular-nums">
                      {Math.round(snapshot.credits_remaining).toLocaleString()} credits
                    </span>
                  </div>
                </>
              )}
            </div>
          ) : (
            <div className="flex flex-col gap-2.5">
              {sortedStandardWindows.map((w) => {
                const leftPct = leftPercentFromWindow(w);
                const resetText = formatResetCountdown(w.resets_at);
                return (
                  <div
                    key={w.label}
                    className="flex items-center justify-between gap-2"
                  >
                    <div className="flex min-w-0 flex-col">
                      <span className="text-foreground text-[12.5px] leading-tight">
                        {normalizeWindowLabel(w.label)}
                      </span>
                      {resetText && (
                        <span className="text-muted-foreground/75 text-[11px] leading-tight">
                          {resetText}
                        </span>
                      )}
                    </div>
                    <div className="flex shrink-0 items-center gap-1.5">
                      <span
                        className={cn(
                          "text-[12.5px] font-medium tabular-nums",
                          leftPct <= 0 ? "text-amber-500" : "text-foreground",
                        )}
                      >
                        {leftPct}% left
                      </span>
                      <QuotaRing leftPct={leftPct} size={15} strokeWidth={2} />
                    </div>
                  </div>
                );
              })}

              {snapshot.credits_remaining != null && (
                <div className="flex items-center justify-between gap-2 text-[12.5px]">
                  <span className="text-foreground">Credits</span>
                  <span className="text-foreground font-medium tabular-nums">
                    {Math.round(snapshot.credits_remaining).toLocaleString()} credits
                  </span>
                </div>
              )}

              {sortedStandardWindows.length === 0 &&
                snapshot.credits_remaining == null && (
                  <div className="text-muted-foreground text-[12px]">
                    {snapshot.error || "No usage data reported"}
                  </div>
                )}
            </div>
          )}
        </div>
      )}
    </div>
  );
});
