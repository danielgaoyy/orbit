# Orbit Cloud Sync Worker (Cloudflare Workers + D1)

Serverless, zero-knowledge E2EE Cloud Sync backend for Orbit Desktop, CLI, iOS, Android, and HarmonyOS.

- **Zero Server Ops & Free Tier Ready**: Runs on Cloudflare Workers + D1 (5 GB storage, 100k requests/day free, **never pauses** on inactivity).
- **1-Click GitHub & Google Sign-In**: Standard OAuth 2.0 Web Flow with zero manual device code entry and zero PATs.
  - **GitHub**: Requests only `read:user` (no repo or gist access) and immediately revokes the one-shot GitHub token after reading the user ID, completely eliminating GitHub's 10-token eviction limit.
  - **Google**: Requests only non-sensitive `openid email profile` scopes with PKCE `S256` (no sensitive-scope video review required).
- **Unlimited Devices & 365-Day Sliding Sessions**: Every device receives its own `orb_v1_...` bearer token (stored SHA-256 hashed in D1). Active sessions silently slide forward by 365 days on use, so devices stay signed in indefinitely across unlimited machines.
- **Zero-Knowledge Ciphertext**: Vault payloads are Zstd-compressed and AES-256-GCM encrypted client-side (`orbit-cloud-vault/v1`) before upload. The Worker stores only opaque ciphertext.

---

## 5-Minute Deployment Guide

For an existing installation, confirm the production D1 binding, apply `0002_relay_routes.sql` using `npx wrangler d1 migrations apply orbit-cloud-sync --remote`, then deploy the Worker using `npx wrangler deploy`. The new table is independent of users, sessions and vaults. No new OAuth configuration is needed. Verify that a GET for a missing 64-hex slot under `/v1/relay-routes/` returns an empty 404 with `Cache-Control: no-store`. Check a test pairing from an old address before rolling out to clients.

Quick Tunnel recovery works without an Orbit account. Reads use an opaque slot. PUT requires a matching high-entropy write capability, accepts at most 384 bytes and rejects stale writes. An origin may create up to 128 new slots per hour. Records expire after seven days. Periodic writes prune expired entries. See [the security model](../../docs/architecture/security-architecture.md) for the encryption and trust boundaries. The separate signed-in `PATCH /v1/vault` still requires `If-Match` and returns 412 for a stale write. Existing GET and PUT clients remain compatible.

### 1. Install Wrangler & sign in to Cloudflare
```bash
cd services/cloud-sync-worker
npm install
npx wrangler login
```

### 2. Create the D1 database & apply migrations
```bash
npx wrangler d1 create orbit-cloud-sync
```
Copy the printed `database_id` into `services/cloud-sync-worker/wrangler.toml`, then apply the schema:
```bash
npx wrangler d1 migrations apply orbit-cloud-sync --remote
```

### 3. Deploy the Worker once to get your `*.workers.dev` URL
```bash
npx wrangler deploy
```
Note your deployed URL (e.g., `https://orbit-cloud-sync.<your-subdomain>.workers.dev`). You can later attach a custom domain (e.g., `https://sync.yourdomain.com`) in Cloudflare Dashboard → Workers & Pages → Triggers → Custom Domains.

### 4. Configure GitHub & Google OAuth Secrets

#### GitHub OAuth App
1. Open [GitHub Developer Settings → OAuth Apps](https://github.com/settings/developers) → **New OAuth App**.
2. Set **Authorization callback URL** to:
   `https://<your-worker-domain>/v1/auth/callback/github`
3. Store secrets in Cloudflare (never commit secrets to Git):
   ```bash
   npx wrangler secret put GITHUB_CLIENT_ID
   npx wrangler secret put GITHUB_CLIENT_SECRET
   ```

#### Google OAuth Client
1. Open [Google Cloud Console → Credentials](https://console.cloud.google.com/apis/credentials) → **Create Credentials → OAuth client ID** (`Web application`).
2. Under **Authorized redirect URIs**, add:
   `https://<your-worker-domain>/v1/auth/callback/google`
3. Under **OAuth consent screen**, publish to **In production** (only `openid`, `email`, `profile` are used — non-sensitive scopes).
4. Store secrets in Cloudflare:
   ```bash
   npx wrangler secret put GOOGLE_CLIENT_ID
   npx wrangler secret put GOOGLE_CLIENT_SECRET
   ```

### 5. Point Orbit Clients to Your Worker URL
Set the repository variable `ORBIT_CLOUD_SYNC_URL` in GitHub Actions (used automatically by CI/Release builds), or set `BUILTIN_CLOUD_SYNC_URL` in `crates/orbit-client-core/src/cloud_sync.rs`, or configure the Sync Server URL directly in Orbit Desktop / Mobile Settings or `ORBIT_CLOUD_SYNC_URL=... orbit login`.

---

## Local Verification
```bash
npm test
```
