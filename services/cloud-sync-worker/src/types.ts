export type AuthProvider = "github" | "google";

export interface D1PreparedStatementLike {
  bind(...values: unknown[]): D1PreparedStatementLike;
  first<T = Record<string, unknown>>(colName?: string): Promise<T | null>;
  run(): Promise<{ success: boolean; meta?: { changes?: number } }>;
  all<T = Record<string, unknown>>(): Promise<{ results: T[] }>;
}

export interface D1DatabaseLike {
  prepare(query: string): D1PreparedStatementLike;
}

export interface WorkerExecutionContextLike {
  waitUntil(promise: Promise<unknown>): void;
}

export interface Env {
  DB: D1DatabaseLike;
  PUBLIC_ORIGIN?: string;
  SESSION_TTL_DAYS?: string;
  GITHUB_CLIENT_ID?: string;
  GITHUB_CLIENT_SECRET?: string;
  GOOGLE_CLIENT_ID?: string;
  GOOGLE_CLIENT_SECRET?: string;
  /** Optional test hook for overriding upstream OAuth endpoints in unit tests. */
  GITHUB_WEB_BASE?: string;
  GITHUB_API_BASE?: string;
  GOOGLE_AUTH_BASE?: string;
  GOOGLE_TOKEN_URL?: string;
  GOOGLE_USERINFO_URL?: string;
}

export interface UserRecord {
  id: string;
  primary_provider: string;
  login: string;
  name: string | null;
  email: string | null;
  avatar_url: string | null;
  created_at_ms: number;
  updated_at_ms: number;
}

export interface AuthenticatedSession {
  tokenHash: string;
  userId: string;
  authProvider: AuthProvider;
  expiresAtMs: number;
  lastUsedAtMs: number;
  user: UserRecord;
}

export interface UserProfileView {
  id: string;
  provider: AuthProvider;
  login: string;
  name: string | null;
  avatar_url: string | null;
}

export const DEFAULT_SESSION_TTL_DAYS = 365;
export const SESSION_SLIDE_REFRESH_THRESHOLD_MS = 24 * 60 * 60 * 1000;
export const LOGIN_FLOW_TTL_MS = 10 * 60 * 1000;
export const LOGIN_FLOW_POLL_INTERVAL_SECS = 2;
export const MAX_VAULT_ENVELOPE_BYTES = 4 * 1024 * 1024; // 4 MiB
export const MAX_AUTO_KEY_ENVELOPE_BYTES = 16 * 1024; // 16 KiB
export const SESSION_TOKEN_PREFIX = "orb_v1_";
