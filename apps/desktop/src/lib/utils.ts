import { type ClassValue, clsx } from "clsx";
import { twMerge } from "tailwind-merge";

export function cn(...inputs: ClassValue[]) {
  return twMerge(clsx(inputs));
}

export function errorMessage(err: unknown, fallback = "Unknown error"): string {
  const raw = err instanceof Error ? err.message : String(err);
  return raw.trim() || fallback;
}

export function prefersReducedMotion(): boolean {
  return typeof window !== "undefined" && Boolean(window.matchMedia?.("(prefers-reduced-motion: reduce)").matches);
}

export function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function basenameOfPath(path: string, fallback = ""): string {
  const trimmed = path.replace(/[\\/]+$/, "");
  if (!trimmed || trimmed === "~") return trimmed || fallback;
  const idx = Math.max(trimmed.lastIndexOf("/"), trimmed.lastIndexOf("\\"));
  return idx >= 0 ? trimmed.slice(idx + 1) || trimmed : trimmed;
}

export function shortDir(path: string): string {
  if (!path || path === "~") return "~";
  if (/^[A-Za-z]:[\\/]*$/.test(path)) return `${path[0].toUpperCase()}:/`;
  const clean = path.replace(/[\\/]+$/, "");
  return clean ? clean.split(/[\\/]/).pop() || clean : "/";
}

export function splitDisplayPath(filePath: string): { name: string; dir: string } {
  const normalized = filePath.replace(/\\/g, "/").replace(/\/+$/, "");
  const slashIdx = normalized.lastIndexOf("/");
  if (slashIdx < 0) return { name: normalized, dir: "" };
  return { name: normalized.slice(slashIdx + 1) || normalized, dir: normalized.slice(0, slashIdx) };
}

export function formatAuditTime(tsMs: number): string {
  try {
    return new Date(tsMs).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit" });
  } catch {
    return "";
  }
}

export function splitCommaList(raw: string): string[] {
  return Array.from(new Set(raw.split(",").map((s) => s.trim()).filter(Boolean)));
}

export function estimateTokensApprox(text: string): number {
  if (!text.trim()) return 0;
  let cjk = 0;
  let other = 0;
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (
      (code >= 0x3040 && code <= 0x30ff) ||
      (code >= 0x3400 && code <= 0x4dbf) ||
      (code >= 0x4e00 && code <= 0x9fff) ||
      (code >= 0xac00 && code <= 0xd7af) ||
      (code >= 0xf900 && code <= 0xfaff)
    ) {
      cjk += 1;
    } else {
      other += 1;
    }
  }
  return Math.max(1, Math.ceil((cjk * 5 + other) / 4));
}

export function triggerTextDownload(filename: string, content: string, mimeType: string): void {
  if (typeof document === "undefined") return;
  const url = URL.createObjectURL(new Blob([content], { type: mimeType }));
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
}

const relativeTimeFormatters = new Map<string, Intl.RelativeTimeFormat>();

export function formatRelativeTime(tsMs: number, locale: string): string {
  let formatter = relativeTimeFormatters.get(locale);
  if (!formatter) {
    formatter = new Intl.RelativeTimeFormat(locale, { numeric: "auto", style: "short" });
    relativeTimeFormatters.set(locale, formatter);
  }
  const diffSec = Math.max(0, Math.floor((Date.now() - tsMs) / 1000));
  if (diffSec < 60) return formatter.format(-diffSec, "second");
  const minutes = Math.floor(diffSec / 60);
  if (minutes < 60) return formatter.format(-minutes, "minute");
  const hours = Math.floor(minutes / 60);
  return hours < 24
    ? formatter.format(-hours, "hour")
    : formatter.format(-Math.floor(hours / 24), "day");
}
