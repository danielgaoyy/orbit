import { constantTimeEqual, sha256Hex } from "./crypto.ts";
import type { Env } from "./types.ts";

const MAX_BYTES = 384;
const MAX_AGE_MS = 7 * 86_400_000;
const CLOCK_SKEW_MS = 300_000;
const HEADERS = { "Cache-Control": "no-store" };

function status(code: number): Response {
  return new Response(null, { status: code, headers: HEADERS });
}

async function readHint(request: Request) {
  const reader = request.body?.getReader();
  if (!reader) return null;
  const buf = new Uint8Array(MAX_BYTES);
  let n = 0;
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      if (value.length > MAX_BYTES - n) {
        await reader.cancel();
        return null;
      }
      buf.set(value, n);
      n += value.length;
    }
    const hint = JSON.parse(new TextDecoder().decode(buf.subarray(0, n)));
    if (!hint || Object.keys(hint).length !== 2 ||
        !Number.isSafeInteger(hint.issued_at_ms) ||
        typeof hint.ciphertext !== "string" ||
        !/^[A-Za-z0-9_-]{39,168}$/.test(hint.ciphertext)) return null;
    return hint as { ciphertext: string; issued_at_ms: number };
  } catch {
    return null;
  } finally {
    reader.releaseLock();
  }
}

// A slot is SHA-256 of a write capability, independent of the encryption
// key. Authenticated Orbit Cloud sessions and vault data are never involved.
export async function relayRoute(request: Request, env: Env, slot: string): Promise<Response> {
  const now = Date.now();
  if (!/^[a-f0-9]{64}$/.test(slot)) return status(404);
  if (request.method === "GET") {
    const hint = await env.DB.prepare(
      "SELECT ciphertext, issued_at_ms FROM relay_routes WHERE slot = ?1 AND issued_at_ms >= ?2",
    ).bind(slot, now - MAX_AGE_MS).first();
    if (!hint) return status(404);
    return Response.json(hint, { headers: HEADERS });
  }
  if (request.method !== "PUT") return status(405);
  const cap = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(request.headers.get("Authorization") ?? "")?.[1];
  if (!cap || !constantTimeEqual(slot, await sha256Hex(cap))) return status(403);
  const hint = await readHint(request);
  if (!hint || Math.abs(hint.issued_at_ms - now) > CLOCK_SKEW_MS) return status(400);

  // Bound anonymous slot creation per origin and hour. Keep no raw IPs.
  const ip = request.headers.get("CF-Connecting-IP") ?? "local";
  const bucket = await sha256Hex("relay-v1/" + Math.floor(now / 3_600_000) + "/" + ip);
  await env.DB.prepare(
    "DELETE FROM relay_routes WHERE slot IN (SELECT slot FROM relay_routes WHERE issued_at_ms < ?1 LIMIT 64)",
  ).bind(now - MAX_AGE_MS).run();
  const result = await env.DB.prepare(
    "INSERT INTO relay_routes(slot, ciphertext, issued_at_ms, writer_bucket) " +
    "SELECT ?1, ?2, ?3, ?4 WHERE EXISTS(SELECT 1 FROM relay_routes WHERE slot=?1) " +
    "OR (SELECT COUNT(*) FROM relay_routes WHERE writer_bucket=?4) < 128 " +
    "ON CONFLICT(slot) DO UPDATE SET ciphertext=excluded.ciphertext, issued_at_ms=excluded.issued_at_ms " +
    "WHERE excluded.issued_at_ms > relay_routes.issued_at_ms",
  ).bind(slot, hint.ciphertext, hint.issued_at_ms, bucket).run();
  if (result.meta?.changes === 1) return status(204);
  const existing = await env.DB.prepare(
    "SELECT issued_at_ms FROM relay_routes WHERE slot=?1",
  ).bind(slot).first();
  return status(existing ? 409 : 429);
}
