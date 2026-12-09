import { useSyncExternalStore } from "react";
import { en, type MessageDictionary, type MessageKey } from "./locales/en.ts";
import type { LocaleMeta, OrbitLocale, TranslationParams } from "./types.ts";

export type { LocaleMeta, MessageDictionary, MessageKey, OrbitLocale, TranslationParams };

export const DEFAULT_LOCALE: OrbitLocale = "en";
export const LOCALE_STORAGE_KEY = "orbit.desktop.locale.v1";

/**
 * Extensible locale registry. `en` stays synchronously bundled as the canonical fallback;
 * non-default locales (`zh-CN`, `ja`) load asynchronously on demand so cold boot never
 * parses unused translation catalogs.
 */
export const LOCALES: readonly LocaleMeta[] = [
  { id: "en", nativeName: "English", englishName: "English", bcp47: "en" },
  { id: "zh-CN", nativeName: "简体中文", englishName: "Simplified Chinese", bcp47: "zh-CN" },
  { id: "ja", nativeName: "日本語", englishName: "Japanese", bcp47: "ja" },
];

const LOCALE_LOADERS: Record<OrbitLocale, () => Promise<MessageDictionary>> = {
  en: () => Promise.resolve(en),
  "zh-CN": () => import("./locales/zh-CN.ts").then((m) => m.zhCN),
  ja: () => import("./locales/ja.ts").then((m) => m.ja),
};

/**
 * Runtime registry of loaded locale dictionaries. `en` is always present synchronously;
 * non-default locales populate once `ensureLocaleLoaded(locale)` resolves.
 */
export const MESSAGES: Partial<Record<OrbitLocale, MessageDictionary>> & {
  en: MessageDictionary;
} = {
  en,
};

const inflightLocaleLoads = new Map<OrbitLocale, Promise<MessageDictionary>>();
let loadedLocaleRevision = 0;

export function resolveLocale(raw: unknown): OrbitLocale {
  if (typeof raw !== "string") return DEFAULT_LOCALE;
  const trimmed = raw.trim();
  if (trimmed === "en" || trimmed === "zh-CN" || trimmed === "ja") {
    return trimmed;
  }
  const lower = trimmed.toLowerCase();
  if (lower === "zh" || lower.startsWith("zh-cn") || lower.startsWith("zh-hans")) {
    return "zh-CN";
  }
  if (lower === "ja" || lower.startsWith("ja-")) {
    return "ja";
  }
  return DEFAULT_LOCALE;
}

function readStoredLocale(): OrbitLocale {
  if (typeof window === "undefined") return DEFAULT_LOCALE;
  try {
    const direct = window.localStorage.getItem(LOCALE_STORAGE_KEY);
    if (direct) return resolveLocale(direct);
    const prefsRaw = window.localStorage.getItem("orbit.desktop.prefs.v3");
    if (prefsRaw) {
      const parsed = JSON.parse(prefsRaw) as { locale?: unknown };
      if (parsed && typeof parsed.locale === "string") {
        return resolveLocale(parsed.locale);
      }
    }
  } catch {
    // Ignore unavailable storage
  }
  return DEFAULT_LOCALE;
}

function applyDocumentLang(locale: OrbitLocale): void {
  if (typeof document === "undefined") return;
  const meta = LOCALES.find((l) => l.id === locale);
  document.documentElement.lang = meta?.bcp47 ?? "en";
}

let currentLocale: OrbitLocale = readStoredLocale();
applyDocumentLang(currentLocale);

const listeners = new Set<() => void>();

function notifyListeners(): void {
  for (const listener of listeners) {
    listener();
  }
}

export function isLocaleLoaded(locale: OrbitLocale): boolean {
  return Boolean(MESSAGES[locale]);
}

export function getLoadedLocaleRevision(): number {
  return loadedLocaleRevision;
}

export function getLoadedLocaleDictionaries(): readonly MessageDictionary[] {
  const out: MessageDictionary[] = [MESSAGES.en];
  if (MESSAGES["zh-CN"]) out.push(MESSAGES["zh-CN"]);
  if (MESSAGES.ja) out.push(MESSAGES.ja);
  return out;
}

export function ensureLocaleLoaded(locale: OrbitLocale): Promise<MessageDictionary> {
  const resolved = resolveLocale(locale);
  const existing = MESSAGES[resolved];
  if (existing) return Promise.resolve(existing);

  const pending = inflightLocaleLoads.get(resolved);
  if (pending) return pending;

  const task = LOCALE_LOADERS[resolved]()
    .then((dict) => {
      MESSAGES[resolved] = dict;
      loadedLocaleRevision += 1;
      inflightLocaleLoads.delete(resolved);
      notifyListeners();
      return dict;
    })
    .catch((err) => {
      inflightLocaleLoads.delete(resolved);
      throw err;
    });

  inflightLocaleLoads.set(resolved, task);
  return task;
}

export async function ensureAllLocalesLoaded(): Promise<Record<OrbitLocale, MessageDictionary>> {
  await Promise.all(LOCALES.map((meta) => ensureLocaleLoaded(meta.id)));
  return MESSAGES as Record<OrbitLocale, MessageDictionary>;
}

export function getLocale(): OrbitLocale {
  return currentLocale;
}

export function setLocale(next: OrbitLocale): void {
  const resolved = resolveLocale(next);
  const changed = resolved !== currentLocale;
  currentLocale = resolved;
  applyDocumentLang(resolved);
  if (typeof window !== "undefined") {
    try {
      window.localStorage.setItem(LOCALE_STORAGE_KEY, resolved);
    } catch {
      // Ignore storage quota errors
    }
  }
  if (!isLocaleLoaded(resolved)) {
    void ensureLocaleLoaded(resolved).catch(() => undefined);
  }
  if (changed) {
    notifyListeners();
  }
}

export function subscribeLocale(listener: () => void): () => void {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function interpolate(template: string, params?: TranslationParams): string {
  if (!params) return template;
  return template.replace(/\{([a-zA-Z0-9_]+)\}/g, (match, token: string) => {
    const value = params[token];
    return value === undefined ? match : String(value);
  });
}

export function translate(
  locale: OrbitLocale,
  key: MessageKey,
  params?: TranslationParams,
): string {
  const dict = MESSAGES[locale] ?? MESSAGES.en;
  const raw = dict[key] ?? MESSAGES.en[key] ?? key;
  return interpolate(raw, params);
}

export function t(key: MessageKey, params?: TranslationParams): string {
  return translate(currentLocale, key, params);
}

export interface I18nHandle {
  readonly locale: OrbitLocale;
  readonly setLocale: (next: OrbitLocale) => void;
  readonly t: (key: MessageKey, params?: TranslationParams) => string;
}

const LOADED_HANDLES: Record<OrbitLocale, I18nHandle> = {
  en: { locale: "en", setLocale, t: (key, params) => translate("en", key, params) },
  "zh-CN": { locale: "zh-CN", setLocale, t: (key, params) => translate("zh-CN", key, params) },
  ja: { locale: "ja", setLocale, t: (key, params) => translate("ja", key, params) },
};

const PENDING_HANDLES: Record<OrbitLocale, I18nHandle> = {
  en: LOADED_HANDLES.en,
  "zh-CN": { locale: "zh-CN", setLocale, t: (key, params) => translate("zh-CN", key, params) },
  ja: { locale: "ja", setLocale, t: (key, params) => translate("ja", key, params) },
};

export function useLocale(): OrbitLocale {
  return useSyncExternalStore(subscribeLocale, getLocale, () => DEFAULT_LOCALE);
}

export function getI18nHandle(locale: OrbitLocale): I18nHandle {
  const resolved = resolveLocale(locale);
  return isLocaleLoaded(resolved) ? LOADED_HANDLES[resolved] : PENDING_HANDLES[resolved];
}

function getCurrentI18nHandle(): I18nHandle {
  return getI18nHandle(currentLocale);
}

function getDefaultI18nHandle(): I18nHandle {
  return LOADED_HANDLES[DEFAULT_LOCALE];
}

export function useI18n(): I18nHandle {
  return useSyncExternalStore(subscribeLocale, getCurrentI18nHandle, getDefaultI18nHandle);
}

export function useLoadedLocaleRevision(): number {
  return useSyncExternalStore(
    subscribeLocale,
    getLoadedLocaleRevision,
    getLoadedLocaleRevision,
  );
}
