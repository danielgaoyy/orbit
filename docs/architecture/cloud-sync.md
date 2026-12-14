# Orbit Zero-Server E2EE Cloud Sync (GitHub Secret Gist)

Orbit provides multi-device login and automatic configuration sync **without any Orbit-hosted backend server, user database, or infrastructure cost** using the **BYOS (Bring Your Own Storage)** model:

- **Identity & Auth**: GitHub OAuth 2.0 Device Authorization Grant (RFC 8628, public `client_id`, no `client_secret`) or a GitHub Personal Access Token with only the **`gist`** scope.
- **Storage**: Two private user-owned **GitHub Secret Gists**:
  1. `orbit-cloud-vault.v1.enc.json` (`orbit-cloud-vault/v1`) — Zstd-compressed, AES-256-GCM encrypted fleet, projects, preferences, and relay topology.
  2. `orbit-cloud-vault-key.v1.json` (`orbit-auto-unlock-key-v1`) — **Dual-Gist Instant Unlock** key envelope (bound to your GitHub account, enabled by default so new sign-ins unlock and sync immediately with **zero passphrase friction**). Users who prefer passphrase-only isolation across devices can enable **Require manual passphrase on new devices**, which requires supplying and verifying a Sync Passphrase first (re-encrypting the vault and verifying remote read-back decryption if the vault used a random instant-unlock key) before deleting `orbit-cloud-vault-key.v1.json` and requiring Argon2id passphrase entry on fresh logins.
- **1-Scan Device Link QR (`orbit://sync-login?v=1&p=...`) & Token Reuse**: Already-signed-in Desktop / CLI / mobile instances can export a self-contained QR/URI payload carrying the active GitHub session + master vault key + fleet Relay URL. Scanning it on iOS or running `orbit login --device-link-stdin` on a CLI host signs in, unlocks, and hydrates the full fleet in **one step without minting an extra GitHub OAuth token** (avoiding GitHub's 10-token-per-OAuth-App eviction limit). `orbit login` also automatically reuses an existing valid GitHub token (falling back to Desktop's persisted SQLite token when CLI's `cloud-sync.json` is missing or stale) unless `--reauth` is passed, and Desktop mirrors login/logout state into `$ORBIT_HOME/cloud-sync.json`.
- **Rate-Limit, Auth-Expiry & Resilience Guardrails**:
  - Verified tokens are persisted immediately after `verify_token` before any Gist discovery/sync calls so transient post-login API errors never burn GitHub's 10-token cap. Switching GitHub accounts clears stale `gist_id` / `key_gist_id` / `last_etag` before discovery.
  - All GitHub Device Flow and REST endpoints check HTTP status and rate-limit headers (`Retry-After`, `X-RateLimit-Remaining`, `X-RateLimit-Reset`, plus `"abuse detection"` secondary rate limits) **before** parsing JSON, avoiding opaque parse failures on HTML 429/5xx pages.
  - `CloudSyncStatusView` exposes structured `last_error_kind` (`auth_expired`, `rate_limited`, `network`, `vault_locked`, `other`) and `retry_after_unix_ms` (persisted across restarts). Only `auth_expired` stops background ETag polling (`120s` interval, conditional `If-None-Match` on clean `sync_now`) and prompts re-authentication; rate limits display a live countdown without prompting re-login.
  - Classic PAT (`gist` scope) sign-in is available directly in Desktop Settings as a Device Flow fallback; fine-grained `github_pat_` tokens and zero-scope tokens are rejected upfront with actionable guidance.
- **Zero-Knowledge Ciphertext**: All paired hosts, pinned projects, project order, user preferences, and account-level fleet network topology are Zstd-compressed and encrypted client-side with **AES-256-GCM** (and **Argon2id 19 MiB, t=2, p=1** when using a Sync Passphrase) before upload.
- **Conflict Resolution**: Deterministic per-entity Last-Write-Wins (LWW) with soft-delete tombstones across hosts, projects, manual order, and preferences. Machine-local loopback endpoints (`127.0.0.1` / `localhost` / `[::1]`) are automatically stripped before upload, while shareable LAN/Tailscale endpoints advertised via `HostInfo.direct_endpoints` merge automatically.
- **Zero-Config Fleet Network Fabric**:
  - `CloudVaultPayload.fleet_network` synchronizes the account's canonical Auto-Scoped Mesh identifier (`fleet_id`, anchored to the remote vault so newly signed-in devices converge onto the same isolated mesh automatically instead of forking), account-wide primary relay (`primary_relay_url` with dynamic `?ft=` fleet admission token, plus `relay_urls` and `primary_relay_host_id`) via LWW timestamp (`updated_at_ms`), while per-host `SyncedHostEntry.mesh_participate` (default `true`) controls mesh participation and `SyncedHostEntry.bridge_host_ids` unions Peer-Bridge reachability metadata across devices.
  - Clients signed into Cloud Sync enforce an **initial-pull delete guard**: `SyncMeshMembers` withholds deletion/opt-out tombstones until the first vault pull in the current process completes, preventing a stale or freshly signed-in client from evicting active peers before remote state converges.
  - When Cloud Sync has SSH-paired hosts and no relay is configured yet, desktop auto-provisions a private `orbit relay` over SSH using `--fleet-token-stdin` (no secrets in `argv`, stored `0600`), or users can deploy a **Zero-Port Cloudflare Tunnel Relay** (`orbit relay tunnel` / Desktop UI) with zero inbound firewall ports.
  - Legacy allowlist-only `ssh+relay://` URLs without `?ft=` are never sprayed onto unauthorized peers and are automatically upgraded across online hosts once an authenticated fleet Relay (`?ft=` / Cloudflare Tunnel) is configured.
  - **Peer-Bridged Multi-Hop E2EE Tunneling**: LAN-isolated hosts unreachable from the internet can be reached transparently through any online Peer-Bridge Daemon via `/ws/e2ee` and `PeerBridgeOpen` / `PeerBridgeData` frames (staggered 600 ms race against direct/relay paths); the bridge daemon forwards strictly opaque `Noise_NKpsk0` ciphertext.
  - **Instant Cross-Device Convergence**: Cloud Sync uses conditional HTTP polling (`If-None-Match` ETag against GitHub Gist) plus account-wide `NotifyFleetVaultChanged` / `FleetVaultChanged` daemon broadcasts whenever another device pushes an update.

---

## Official & Custom GitHub OAuth App Configuration

Official Orbit builds ship with Orbit's built-in public GitHub OAuth App Client ID (`Ov23lit3VKcNBq6uNUfp`, RFC 8628 Device Flow enabled, zero client secret), so **Sign in with GitHub** works out of the box on CLI, Desktop, iOS, Android, and HarmonyOS.

If you fork or self-host a custom Orbit build and want your own OAuth App branding:

1. Open [GitHub Developer Settings → OAuth Apps](https://github.com/settings/developers) and click **New OAuth App**.
2. Check **Enable Device Flow** and save.
3. Copy the public **Client ID** (`Ov23li...`) and either:
   - Set the GitHub Actions Repository Variable `ORBIT_GITHUB_CLIENT_ID` (picked up automatically by CI and Release workflows), **or**
   - Pass `ORBIT_GITHUB_CLIENT_ID` at runtime / override it in `crates/orbit-client-core/src/cloud_sync.rs`.

Users can also sign in at any time using a `gist`-scoped GitHub Personal Access Token.

---

## Quick Start

### 1. Register each host (Linux / macOS server or workstation)
```bash
orbit login
# Optional: also wire all synced hosts into this daemon's cross-host mesh
orbit sync --mesh
```

### 2. Sync on Desktop / iOS / Android
Open **Settings → Cloud Sync** and click **Sign in with GitHub** (Desktop automatically copies the verification code to your clipboard, opens GitHub in your browser, accelerates polling when you return, and brings Orbit back to focus on approval) — or expand **Import from signed-in device** to paste an `orbit://sync-login` Device Link URI. With Dual-Gist Instant Unlock enabled by default, all paired hosts, pinned projects, manual order, and preferences appear automatically (or enter your **Sync Passphrase** / **Recovery Key** if manual passphrase mode is enabled).

## Mobile replica storage

Keyed opens authenticate the master key and atomically migrate plaintext `client_hosts.pairing_secret`, the GitHub access token and cached vault key in `client_kv.cloud_sync_config_v1`, and pending outbox payloads. The AES-256-GCM envelope uses a fresh nonce and authenticates the field and owner. Its stored representation is `enc:v1:<base64(nonce || ciphertext)>`. The existing Orbit vault codec compresses the plaintext before encryption. A database enrolled with a key requires that same key on subsequent opens. Unkeyed desktop databases keep their existing format.

Local host, project and thread preference writes update `cloud_sync_dirty` in the same SQLite transaction. A successful sync clears the revision it captured. Concurrent edits keep a newer dirty revision. Reconnection and foreground resume retry pending syncs when auto-sync is enabled and the account is unlocked. Thread preferences travel in the encrypted vault as per-host, per-agent preference entries and use their edit timestamps for merging.

## Cross-Device UI Preferences (Dual-Path Sync)

UI preferences (`ClientUiPrefsState` / `ClientUiPreferencesView`, persisted locally under SQLite `client_kv` key `client_ui_prefs_v2`) synchronize across Desktop, iOS, Android, and HarmonyOS through two complementary channels:

1. **Real-Time Daemon Channel (zero-cloud / LAN & Relay)**: Online clients connected to a host daemon exchange field-level LWW snapshots via `HostSyncState.client_ui_prefs` and `WireMessage::MergeHostClientUiPrefs` (plus `WireMessage::ReorderPinnedAgents` for deterministic pinned-thread order), providing sub-second convergence across devices connected to the same daemon even without GitHub Cloud Sync enabled.
2. **Encrypted Cloud Vault Channel (`orbit.ui_pref.v2/*`)**: When Cloud Sync is unlocked, `orbit-client-core` mirrors each non-default `ClientUiPrefsState` field into `CloudVaultPayload.preferences` under `orbit.ui_pref.v2/<field>` with independent per-field LWW timestamps (`updated_at_ms`), and performs one-time backward-compatible migration from legacy unprefixed camelCase preference keys (`sidebarProjectSort`, `activeTurnSendBehavior`, `theme`, `locale`, etc.).

Synchronized fields include sidebar sort & filter modes (`sidebar_sort_mode`, `sidebar_filter_mode`), collapsed project and workspace keys (`collapsed_project_ids`, `collapsed_workspace_ids`), hidden project keys, per-project manual thread order (`thread_manual_order`), active-turn send behavior (`queue` or `steer`; legacy `interrupt` values automatically normalize to `queue`), outer step-group display mode (`step_display_mode`: `always_collapsed`, `expand_active` [default], or `always_expanded`, dual-synced with legacy `coalesce_exploration`), worktree defaults, default session mode, theme, locale, notification settings, dismissed goal IDs, Personal Agent last-visit timestamp, and APP-level primary router selection. Per-entity collapse/order maps are capped at 512 entries with oldest-entry eviction to keep vault payloads bounded.
