import { jsonResponse } from "./auth.ts";
import { computeWeakOrStrongEtag, sha256Hex } from "./crypto.ts";
import {
  type AuthenticatedSession,
  type Env,
  MAX_AUTO_KEY_ENVELOPE_BYTES,
  MAX_VAULT_ENVELOPE_BYTES,
} from "./types.ts";

interface VaultRow {
  user_id: string;
  envelope_json: string;
  etag: string;
  revision: number;
  updated_at_ms: number;
}

interface AutoKeyRow {
  user_id: string;
  envelope_json: string;
  updated_at_ms: number;
}

function normalizeEtag(raw: string): string {
  const trimmed = raw.trim();
  if (trimmed.startsWith("W/") || trimmed.startsWith("w/")) {
    return trimmed.slice(2).trim();
  }
  return trimmed;
}

function etagMatches(ifNoneMatch: string | null, currentEtag: string): boolean {
  if (!ifNoneMatch) return false;
  const target = normalizeEtag(currentEtag);
  for (const part of ifNoneMatch.split(",")) {
    const clean = part.trim();
    if (clean === "*" || normalizeEtag(clean) === target) {
      return true;
    }
  }
  return false;
}

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

function validateVaultEnvelope(envelope: unknown): string | null {
  if (!isPlainObject(envelope)) {
    return "Vault envelope must be a JSON object";
  }
  for (const field of ["format", "cipher", "kdf", "salt_b64", "nonce_b64", "ciphertext_b64"]) {
    if (typeof envelope[field] !== "string" || (envelope[field] as string).trim().length === 0) {
      return `Vault envelope missing required string field \`${field}\``;
    }
  }
  return null;
}

function validateAutoKeyEnvelope(envelope: unknown): string | null {
  if (!isPlainObject(envelope)) {
    return "Auto-unlock key envelope must be a JSON object";
  }
  if (envelope.format !== "orbit-auto-unlock-key-v1" || envelope.version !== 1) {
    return "Unsupported auto-unlock key format or version";
  }
  if (typeof envelope.key_b64 !== "string" || envelope.key_b64.trim().length === 0) {
    return "Auto-unlock key envelope missing `key_b64`";
  }
  return null;
}

export async function handleGetVault(
  request: Request,
  env: Env,
  session: AuthenticatedSession,
): Promise<Response> {
  const row = await env.DB.prepare(
    "SELECT user_id, envelope_json, etag, revision, updated_at_ms FROM vaults WHERE user_id = ?1",
  )
    .bind(session.userId)
    .first<VaultRow>();

  if (!row) {
    return jsonResponse({ error: "vault_not_found", message: "No cloud vault exists yet" }, 404);
  }

  if (etagMatches(request.headers.get("If-None-Match"), row.etag)) {
    return new Response(null, {
      status: 304,
      headers: {
        ETag: row.etag,
        "Cache-Control": "no-store",
        "X-Content-Type-Options": "nosniff",
      },
    });
  }

  return jsonResponse(
    {
      envelope: JSON.parse(row.envelope_json),
      revision: row.revision,
      updated_at_ms: row.updated_at_ms,
      etag: row.etag,
    },
    200,
    { ETag: row.etag },
  );
}

export async function handlePutVault(
  request: Request,
  env: Env,
  session: AuthenticatedSession,
): Promise<Response> {
  const rawBody = await request.text();
  if (new TextEncoder().encode(rawBody).byteLength > MAX_VAULT_ENVELOPE_BYTES) {
    return jsonResponse(
      { error: "payload_too_large", message: "Encrypted vault exceeds 4 MiB limit" },
      413,
    );
  }

  let parsed: { envelope?: unknown; revision?: unknown };
  try {
    parsed = JSON.parse(rawBody) as { envelope?: unknown; revision?: unknown };
  } catch {
    return jsonResponse({ error: "invalid_json", message: "Invalid JSON request body" }, 400);
  }

  const validationError = validateVaultEnvelope(parsed.envelope);
  if (validationError) {
    return jsonResponse({ error: "invalid_vault", message: validationError }, 400);
  }

  const envelopeJson = JSON.stringify(parsed.envelope);
  const etag = computeWeakOrStrongEtag(await sha256Hex(envelopeJson));
  const now = Date.now();
  const requestedRev =
    typeof parsed.revision === "number" && Number.isFinite(parsed.revision) && parsed.revision >= 0
      ? Math.floor(parsed.revision)
      : null;

  const existing = await env.DB.prepare("SELECT revision FROM vaults WHERE user_id = ?1")
    .bind(session.userId)
    .first<{ revision: number }>();

  const nextRevision = requestedRev !== null
    ? Math.max(requestedRev, (existing?.revision ?? 0) + 1)
    : (existing?.revision ?? 0) + 1;

  // PATCH is reserved for conditional background rotations. Legacy workers
  // reject this method, so an old deployment cannot silently ignore If-Match.
  const expected = request.headers.get("If-Match");
  if (request.method === "PATCH" && !expected) {
    return jsonResponse({ error: "precondition_required" }, 428);
  }
  if (expected !== null) {
    const result = await env.DB.prepare(
      `UPDATE vaults SET envelope_json = ?2, etag = ?3, revision = ?4, updated_at_ms = ?5
       WHERE user_id = ?1 AND etag = ?6`,
    )
      .bind(session.userId, envelopeJson, etag, nextRevision, now, expected)
      .run();
    if (result.meta?.changes !== 1) {
      return jsonResponse({ error: "vault_changed" }, 412);
    }
  } else {
    await env.DB.prepare(
      `INSERT INTO vaults (user_id, envelope_json, etag, revision, updated_at_ms)
       VALUES (?1, ?2, ?3, ?4, ?5)
       ON CONFLICT(user_id) DO UPDATE SET
         envelope_json = excluded.envelope_json,
         etag = excluded.etag,
         revision = excluded.revision,
         updated_at_ms = excluded.updated_at_ms`,
    )
      .bind(session.userId, envelopeJson, etag, nextRevision, now)
      .run();
  }

  return jsonResponse(
    {
      revision: nextRevision,
      updated_at_ms: now,
      etag,
    },
    200,
    { ETag: etag },
  );
}

export async function handleGetAutoKey(
  env: Env,
  session: AuthenticatedSession,
): Promise<Response> {
  const row = await env.DB.prepare(
    "SELECT user_id, envelope_json, updated_at_ms FROM auto_unlock_keys WHERE user_id = ?1",
  )
    .bind(session.userId)
    .first<AutoKeyRow>();

  if (!row) {
    return jsonResponse(
      { error: "auto_key_not_found", message: "No auto-unlock key stored for this account" },
      404,
    );
  }

  return jsonResponse({
    envelope: JSON.parse(row.envelope_json),
    updated_at_ms: row.updated_at_ms,
  });
}

export async function handlePutAutoKey(
  request: Request,
  env: Env,
  session: AuthenticatedSession,
): Promise<Response> {
  const rawBody = await request.text();
  if (new TextEncoder().encode(rawBody).byteLength > MAX_AUTO_KEY_ENVELOPE_BYTES) {
    return jsonResponse(
      { error: "payload_too_large", message: "Auto-unlock key exceeds 16 KiB limit" },
      413,
    );
  }

  let parsed: { envelope?: unknown };
  try {
    parsed = JSON.parse(rawBody) as { envelope?: unknown };
  } catch {
    return jsonResponse({ error: "invalid_json", message: "Invalid JSON request body" }, 400);
  }

  const validationError = validateAutoKeyEnvelope(parsed.envelope);
  if (validationError) {
    return jsonResponse({ error: "invalid_auto_key", message: validationError }, 400);
  }

  const envelopeJson = JSON.stringify(parsed.envelope);
  const now = Date.now();
  await env.DB.prepare(
    `INSERT INTO auto_unlock_keys (user_id, envelope_json, updated_at_ms)
     VALUES (?1, ?2, ?3)
     ON CONFLICT(user_id) DO UPDATE SET
       envelope_json = excluded.envelope_json,
       updated_at_ms = excluded.updated_at_ms`,
  )
    .bind(session.userId, envelopeJson, now)
    .run();

  return jsonResponse({ ok: true, updated_at_ms: now });
}

export async function handleDeleteAutoKey(
  env: Env,
  session: AuthenticatedSession,
): Promise<Response> {
  await env.DB.prepare("DELETE FROM auto_unlock_keys WHERE user_id = ?1")
    .bind(session.userId)
    .run();
  return jsonResponse({ ok: true });
}

export async function handleGetVaultBundle(
  request: Request,
  env: Env,
  session: AuthenticatedSession,
): Promise<Response> {
  const url = new URL(request.url);
  const includeKey = url.searchParams.get("include_key") !== "false";

  const vaultRow = await env.DB.prepare(
    "SELECT user_id, envelope_json, etag, revision, updated_at_ms FROM vaults WHERE user_id = ?1",
  )
    .bind(session.userId)
    .first<VaultRow>();

  if (!includeKey && vaultRow && etagMatches(request.headers.get("If-None-Match"), vaultRow.etag)) {
    return new Response(null, {
      status: 304,
      headers: {
        ETag: vaultRow.etag,
        "Cache-Control": "no-store",
        "X-Content-Type-Options": "nosniff",
      },
    });
  }

  const autoKeyRow = includeKey
    ? await env.DB.prepare(
        "SELECT user_id, envelope_json, updated_at_ms FROM auto_unlock_keys WHERE user_id = ?1",
      )
        .bind(session.userId)
        .first<AutoKeyRow>()
    : null;

  const extraHeaders: Record<string, string> = {};
  if (vaultRow) {
    extraHeaders.ETag = vaultRow.etag;
  }

  return jsonResponse(
    {
      vault: vaultRow
        ? {
            envelope: JSON.parse(vaultRow.envelope_json),
            revision: vaultRow.revision,
            updated_at_ms: vaultRow.updated_at_ms,
            etag: vaultRow.etag,
          }
        : null,
      auto_unlock_key: autoKeyRow ? JSON.parse(autoKeyRow.envelope_json) : null,
    },
    200,
    extraHeaders,
  );
}
