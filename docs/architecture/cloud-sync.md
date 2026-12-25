# Orbit Zero-Knowledge E2EE Cloud Sync (Cloudflare Workers + D1)

Orbit provides 1-click multi-device login and automatic configuration sync backed by **Orbit Cloud Sync**, a lightweight serverless **Cloudflare Workers + D1** service (`services/cloud-sync-worker/`) designed to run within Cloudflare's free tier with zero server maintenance and no per-user device limits:

- **Identity & Auth (1-Click GitHub or Google OAuth)**:
  - Clients start a short-lived browser login flow (`POST /v1/auth/start`) and open `/v1/auth/authorize` directly — no 8-character Device Flow codes to copy and no manual Personal Access Tokens.
  - **GitHub** requests only minimal `read:user` identity scope and the Worker immediately revokes the one-shot GitHub OAuth token in the background after reading the profile (0/10 GitHub token slots consumed, eliminating GitHub's 10-token eviction limit permanently).
  - **Google** uses non-sensitive `openid email profile` scopes with PKCE `S256` (no restricted-scope review required).
  - After callback verification, the Worker mints an independent, unlimited-device Orbit bearer session (`orb_v1_...`, stored SHA-256 hashed in D1 `sessions`) with a **365-day sliding TTL** (automatically extended once per 24 hours on active use). Signing out on one device revokes only that device's session.
- **Storage**: Opaque client-encrypted blobs stored per account in Cloudflare D1:
  1. `vaults` (`orbit-cloud-vault/v1`) — Zstd-compressed, AES-256-GCM encrypted fleet, projects, preferences, and relay topology, versioned with strong `ETag` (`If-None-Match` -> `304 Not Modified`).
  2. `auto_unlock_keys` (`orbit-auto-unlock-key-v1`) — **Instant Unlock** key envelope enabled by default so new sign-ins unlock and sync immediately with **zero passphrase friction**. Users who prefer passphrase-only isolation across devices can enable **Require manual passphrase on new devices**, which requires supplying and verifying a Sync Passphrase first (re-encrypting the vault and verifying remote read-back decryption if the vault used a random instant-unlock key) before deleting the remote auto-unlock key (`DELETE /v1/vault/key`) and requiring Argon2id passphrase entry on fresh logins.
- **1-Scan Device Link QR (`orbit://sync-login?v=2&p=...`) & Session Reuse**: Already-signed-in Desktop / CLI / mobile instances can export a self-contained v2 QR/URI payload carrying the active `session_token` + `server_url` + master vault key + fleet Relay URL. Scanning it on mobile or running `orbit login --device-link-stdin` on a headless host signs in, unlocks, and hydrates the full fleet in one step. `orbit login` also reuses an existing valid local session (checking CLI `cloud-sync.json` and Desktop's SQLite replica) unless `--reauth` is passed, and Desktop mirrors login/logout state into `$ORBIT_HOME/cloud-sync.json`.
- **Rate-Limit, Auth-Expiry & Resilience Guardrails**:
  - Sessions are persisted immediately upon claim before vault sync so transient network errors never lose authentication. Switching accounts clears stale `last_etag` and cached keys before fetching.
  - All HTTP calls inspect status codes and `Retry-After` headers **before** parsing JSON, avoiding opaque parse failures on HTML 429/5xx responses.
  - `CloudSyncStatusView` exposes structured `last_error_kind` (`auth_expired`, `rate_limited`, `network`, `vault_locked`, `other`) and `retry_after_unix_ms` (persisted across restarts). Only `auth_expired` (HTTP 401) stops background ETag polling (`120s` interval, conditional `If-None-Match` on clean `sync_now`) and prompts re-authentication; rate limits display a live countdown without prompting re-login.
- **Zero-Knowledge Ciphertext**: All paired hosts, pinned projects, project order, user preferences, and account-level fleet network topology are Zstd-compressed and encrypted client-side with **AES-256-GCM** (and **Argon2id 19 MiB, t=2, p=1** when using a Sync Passphrase) before upload.
- **Conflict Resolution**: Deterministic per-entity Last-Write-Wins (LWW) with soft-delete tombstones across hosts, projects, manual order, and preferences. Machine-local loopback endpoints (`127.0.0.1` / `localhost` / `[::1]`) are automatically stripped before upload, while shareable LAN/Tailscale endpoints advertised via `HostInfo.direct_endpoints` merge automatically.
- **Zero-Config Fleet Network Fabric**:
  - `CloudVaultPayload.fleet_network` synchronizes the account's canonical Auto-Scoped Mesh identifier (`fleet_id`, anchored to the remote vault so newly signed-in devices converge onto the same isolated mesh automatically instead of forking), account-wide primary relay (`primary_relay_url` with dynamic `?ft=` fleet admission token, plus `relay_urls` and `primary_relay_host_id`) via LWW timestamp (`updated_at_ms`), while per-host `SyncedHostEntry.mesh_participate` (default `true`) controls mesh participation and `SyncedHostEntry.bridge_host_ids` unions Peer-Bridge reachability metadata across devices.
  - Clients signed into Cloud Sync enforce an **initial-pull delete guard**: `SyncMeshMembers` withholds deletion/opt-out tombstones until the first vault pull in the current process completes, preventing a stale or freshly signed-in client from evicting active peers before remote state converges.
  - When Cloud Sync has SSH-paired hosts and no relay is configured yet, desktop auto-provisions a private `orbit relay` over SSH using `--fleet-token-stdin` (no secrets in `argv`, stored `0600`), or users can deploy a **Zero-Port Cloudflare Tunnel Relay** (`orbit relay tunnel` / Desktop UI) with zero inbound firewall ports.
  - Legacy allowlist-only `ssh+relay://` URLs without `?ft=` are never sprayed onto unauthorized peers and are automatically upgraded across online hosts once an authenticated fleet Relay (`?ft=` / Cloudflare Tunnel) is configured.
  - **Peer-Bridged Multi-Hop E2EE Tunneling**: LAN-isolated hosts unreachable from the internet can be reached transparently through any online Peer-Bridge Daemon via `/ws/e2ee` and `PeerBridgeOpen` / `PeerBridgeData` frames (staggered 600 ms race against direct/relay paths); the bridge daemon forwards strictly opaque `Noise_NKpsk0` ciphertext.
  - **Instant Cross-Device Convergence**: Cloud Sync uses conditional HTTP polling (`If-None-Match` ETag against `GET /v1/vault`) plus account-wide `NotifyFleetVaultChanged` / `FleetVaultChanged` daemon broadcasts whenever another device pushes an update.

---

## Deploying & Configuring Orbit Cloud Sync

Deployment instructions for the Cloudflare Worker + D1 service live in [`services/cloud-sync-worker/README.md`](../../services/cloud-sync-worker/README.md).

Once deployed (e.g. `https://orbit-cloud-sync.<subdomain>.workers.dev` or a custom domain):

1. **Compile-time default (official releases / forks)**: Set the GitHub Actions Repository Variable `ORBIT_CLOUD_SYNC_URL` — picked up automatically by `.github/workflows/ci.yml` and `.github/workflows/release.yml` via `option_env!("ORBIT_CLOUD_SYNC_URL")`.
2. **Runtime or per-device override**: Set `ORBIT_CLOUD_SYNC_URL` in the environment, pass `--server-url <URL>` to `orbit login`, or enter it directly in **Settings → Cloud Sync**. Non-loopback URLs must use `https://`.

---

## Quick Start

### 1. Register each host (Linux / macOS server or workstation)
```bash
orbit login                    # 1-click GitHub sign-in (or --provider google)
# Optional: also wire all synced hosts into this daemon's cross-host mesh
orbit sync --mesh
```

### 2. Sync on Desktop / iOS / Android / HarmonyOS
Open **Settings → Cloud Sync** and click **Continue with GitHub** or **Continue with Google** (Orbit opens your browser, completes sign-in automatically once approved, and brings Desktop back to focus) — or expand **Import from signed-in device** to scan/paste an `orbit://sync-login?v=2&p=...` Device Link URI. With Instant Unlock enabled by default, all paired hosts, pinned projects, manual order, and preferences appear automatically (or enter your **Sync Passphrase** / **Recovery Key** if manual passphrase mode is enabled).

## Quick Tunnel address recovery

### Previously paired devices

`orbit-client-core` handles cold start and reconnect for desktop and mobile. A failed ordinary Quick Tunnel dial in Auto or RelayOnly mode may look up an encrypted hostname using the existing host pairing and the prior fleet route. There is no account dependency. Healthy connections, authentication failures, mismatched identities, direct-only and SSH-only profiles do not trigger this recovery. Successful Noise authentication with the original keys is required before a live profile changes. The existing Welcome path persists the result. Newer user edits and pending overrides win.

A connected CLI daemon verifies relay admission and publishes a pairing-specific hint. A supervised relay publishes a separate hint for each verified predecessor, allowing disconnected daemons and older saved routes to catch up. When the two hints disagree during a rotation, the client uses the existing staggered relay race and saves only the authenticated winner. Both refresh every twelve hours and expire after seven days without refresh. The rolling predecessor list is capped at 16. Pair-specific hints work across longer outages while the daemon remains online and the underlying pairing and fleet token are unchanged. Memory is bounded to 128 lookup slots, six concurrent reads and a 30-second cache. The service returns a hostname candidate, never a pairing or admission credential.

Use `ORBIT_RELAY_DIRECTORY_URL` to configure the same self-hosted HTTPS origin on participants, or `off` to opt out. The default is the compiled Orbit Cloud origin with the runtime server environment override. The directory is independent of the account's encrypted vault and auto-sync preference. See [security boundaries](security-architecture.md) and the [operator rollout](../../deploy/README.md).

### Optional signed-in vault sync

A CLI supervisor with auto-sync, an authenticated Orbit Cloud session and a cached unlock key can publish a verified Quick Tunnel successor without a running desktop. The previous primary must belong to its own recorded tunnel history and match the fleet admission token. Rotation preserves unknown vault fields, unrelated relay addresses, deleted hosts and direct-only or SSH-only profiles. The desktop and mobile connection paths coalesce a refresh on selected failed dials using their existing auto-sync scheduler.

The publisher sends encrypted envelopes using `PATCH /v1/vault` and the last strong ETag in `If-Match`. A single conditional database update rejects stale writers with 412. A missing precondition returns 428. Older Workers reject the method, so the publisher retries without falling back to an unconditional overwrite. Existing interactive sync continues to use PUT. Deploy the Worker before enabling unattended publishing. See the [relay setup guide](../../deploy/README.md) for the initial migration and login requirements.

## Mobile replica storage

Keyed opens authenticate the master key and atomically migrate plaintext `client_hosts.pairing_secret`, the Cloud Sync `session_token` and cached vault key in `client_kv.cloud_sync_config_v1`, and pending outbox payloads. The AES-256-GCM envelope uses a fresh nonce and authenticates the field and owner. Its stored representation is `enc:v1:<base64(nonce || ciphertext)>`. The existing Orbit vault codec compresses the plaintext before encryption. A database enrolled with a key requires that same key on subsequent opens. Unkeyed desktop databases keep their existing format.

Local host, project and thread preference writes update `cloud_sync_dirty` in the same SQLite transaction. A successful sync clears the revision it captured. Concurrent edits keep a newer dirty revision. Reconnection and foreground resume retry pending syncs when auto-sync is enabled and the account is unlocked. Thread preferences travel in the encrypted vault as per-host, per-agent preference entries and use their edit timestamps for merging.

## Cross-Device UI Preferences (Dual-Path Sync)

UI preferences (`ClientUiPrefsState` / `ClientUiPreferencesView`, persisted locally under SQLite `client_kv` key `client_ui_prefs_v2`) synchronize across Desktop, iOS, Android, and HarmonyOS through two complementary channels:

1. **Real-Time Daemon Channel (zero-cloud / LAN & Relay)**: Online clients connected to a host daemon exchange field-level LWW snapshots via `HostSyncState.client_ui_prefs` and `WireMessage::MergeHostClientUiPrefs` (plus per-project LWW deletion tombstones in `HostSyncState.deleted_projects` and `WireMessage::ReorderPinnedAgents` for deterministic pinned-thread order), providing sub-second convergence across devices connected to the same daemon even without Cloud Sync enabled.
2. **Encrypted Cloud Vault Channel (`orbit.ui_pref.v2/*`)**: When Cloud Sync is unlocked, `orbit-client-core` mirrors each non-default `ClientUiPrefsState` field into `CloudVaultPayload.preferences` under `orbit.ui_pref.v2/<field>` with independent per-field LWW timestamps (`updated_at_ms`), and performs one-time backward-compatible migration from legacy unprefixed camelCase preference keys (`sidebarProjectSort`, `activeTurnSendBehavior`, `theme`, `locale`, etc.).

Synchronized fields include sidebar sort & filter modes (`sidebar_sort_mode`, `sidebar_filter_mode`), collapsed project and workspace keys (`collapsed_project_ids`, `collapsed_workspace_ids`), hidden project keys, per-project manual thread order (`thread_manual_order`), active-turn send behavior (`queue` or `steer`; legacy `interrupt` values automatically normalize to `queue`), outer step-group display mode (`step_display_mode`: `always_collapsed`, `expand_active` [default], or `always_expanded`, dual-synced with legacy `coalesce_exploration`), worktree defaults, default session mode, theme, locale, notification settings, dismissed goal IDs, Personal Agent last-visit timestamp, and APP-level primary router selection. Per-entity collapse/order maps are capped at 512 entries with oldest-entry eviction to keep vault payloads bounded.
