# Orbit Security Architecture & Threat Boundaries

Detailed security specifications backing [`SECURITY.md`](../../SECURITY.md). This document defines Orbit's cryptographic boundaries, network authentication walls, OS kernel sandboxes, scoped capability tokens, and audit controls.

---

## 1. Loopback Daemon & Anti-CSWSH Protection

- `orbit daemon` binds strictly to `127.0.0.1:6868` by default.
- WebSocket connections require a persisted per-host `pairing_secret` and enforce strict `Origin` header validation to block Cross-Site WebSocket Hijacking (CSWSH) from local browsers.
- `GET /metrics` requires a loopback peer, an accepted `Origin`, and the active `pairing_secret` as a Bearer token, emitting aggregate operational counters only.
- Diagnostic bundles export allowlisted configuration and per-line log severity without secrets; OTLP exports static event metadata only.

---

## 2. End-to-End Encryption, Scoped Mesh Tokens & Relay Hardening

### Mutual E2EE (`Noise_NKpsk0`)

- Remote client-to-daemon traffic uses `Noise_NKpsk0_25519_ChaChaPoly_SHA256` (domain-separated prologue `orbit-relay-e2ee/2`) with a 32-byte PSK derived from the host's `pairing_secret` and contributory X25519 DH validation (rejecting low-order Curve25519 points).
- Rotating a host's `pairing_secret` (`orbit pair --rotate-secret`) actively disconnects existing E2EE sessions and cascades revocation to all Scoped Mesh Tokens.

### Revocable Least-Privilege Scoped Mesh Tokens

Peer daemons joining an Auto-Scoped Fleet Mesh authenticate using per-mesh `StoredMeshToken` secrets (issued via `IssueMeshToken`, capped at `MAX_ACTIVE_MESH_TOKENS = 64`, stored hashed/indexed in SQLite WAL with constant-time verification) rather than copying a host's master `pairing_secret` onto shared machines. Both `/ws` Bearer auth and `Noise_NKpsk0` (`/ws/e2ee`, `/v1/daemon/tunnel`) enforce a server-side wire security wall:

- Administrative, terminal/PTY, credential/secret, relay/sandbox/hook/trigger/plugin configuration, peer-bridge, preview-tunnel, and mesh-mutation RPCs are denied with `mesh_token_forbidden`.
- Agent, schedule, broadcast stream, and token-revocation operations outside the token's `mesh_id` / `allowed_host_ids` are denied with `mesh_scope_forbidden` (including cross-mesh `RevokeMeshToken`).
- `RevokeMeshToken`, disabling `mesh_participate`, or rotating `pairing_secret` wakes the session revocation supervisor and closes active E2EE/WS peer sessions immediately.

### Relay Admission & Tunnel Hardening

- The public `x-orbit-instance` health header is a per-process routing check. It confers no authority. Quick Tunnel discovery accepts only a single DNS label below `trycloudflare.com`, uses HTTPS without redirects and requires the same fleet token before an admission probe. Cloud rotations are encrypted and conditional on the prior vault ETag. Normal relay and Noise authentication still apply.

- `orbit relay` enforces `--allow-pubkey` allowlisting and optional constant-time `fleet_token` Bearer admission (`Authorization: Bearer` or `--fleet-token-stdin` persisted `0600`, always redacted from `?ft=` / `&ft=` query parameters in logs and UI) before WebSocket upgrade.
- Daemon control channels authenticate via 1-RTT `Noise_NK` Proof-of-Possession (`orbit-relay-pop/1`), and `/v1/daemon/tunnel` attachment authenticates via HMAC-SHA256.
- For firewalled/intranet hosts (`orbit relay tunnel`), `orbit relay` binds strictly to `127.0.0.1:<port>` behind an outbound-only `cloudflared` tunnel (Named Tunnel tokens stored `0600` in `$ORBIT_HOME/cloudflared-tunnel.env`). `orbit daemon` validates matching `fleet_token`/allowlists before engaging loopback Relay fallback.
- The relay forwards strictly opaque ciphertext and cannot inspect prompts, diffs, or terminal streams.

### Peer-Bridged Multi-Hop E2EE Tunneling & SSRF Guards

- Daemons expose an `Origin`-validated, semaphore-bounded `/ws/e2ee` endpoint enforcing direct client-to-target `Noise_NKpsk0` mutual authentication.
- Intermediate bridge daemons (`PeerBridgeOpen` / `PeerBridgeData`) dial only targets explicitly allowlisted in their `connected_hosts` store (blocking arbitrary SSRF) and forward strictly opaque ciphertext without ever holding target `pairing_secret`s or plaintext.

---

### Paired relay directory

`/v1/relay-routes/{slot}` is isolated from OAuth and vault APIs. Each scope uses two domain-separated SHA-256 derivations from an Orbit-generated random 32-byte credential. Pairing hints bind the pairing secret to the pinned public key and fleet token digest. Predecessor hints bind the fleet token to the exact old Quick Tunnel name. The slot is the SHA-256 digest of a derived write capability sent only in the HTTPS Authorization header on PUT. The service cannot derive a decryption key from that capability. A fresh AES-256-GCM nonce protects each hostname and the issue time is authenticated as associated data. Clients reject invalid tags, stale or future records and noncanonical hostnames. Lookups never follow redirects. Only the original token is used with the candidate. Normal Noise mutual authentication and host checks remain mandatory.

The service observes network metadata, opaque slot identifiers, ciphertext length and times. D1 stores an hourly hash of the writer address for rate limiting. It accepts bounded records, rejects non-increasing timestamps and expires hints after seven days. Compromise or loss of the directory can delay recovery. It grants no access to an existing pairing. Opt out using `ORBIT_RELAY_DIRECTORY_URL=off`.

## 3. Cloud Sync Vault

- **Cloud Sync Vault**: Optional Orbit Cloud Sync (Cloudflare Workers + D1) authenticates users via 1-click GitHub (`read:user`, upstream token immediately revoked) or Google (`openid email profile` + PKCE `S256`) OAuth, minting unlimited-device 365-day sliding `orb_v1_...` sessions stored SHA-256 hashed in D1. Client state is compressed and encrypted locally with Zstd + `AES-256-GCM` (`orbit-cloud-vault/v1`) before upload. By default, Instant Unlock stores an account-scoped key envelope (`orbit-auto-unlock-key-v1`) for zero-passphrase onboarding; users can switch to manual-only `Argon2id` passphrase mode (which deletes the remote auto-unlock key). Self-contained `orbit://sync-login?v=2&p=...` Device Link QR/URIs transfer sessions directly via camera scan or `--device-link-stdin` and are never written to logs or process `argv`. See [`cloud-sync.md`](cloud-sync.md).

---

## 4. OS Kernel Tool Sandbox, `/btw` Isolation & Egress Proxy

### Host `sandbox_policy`

A host can configure `sandbox_policy` in `$ORBIT_HOME/config.json` or via the authenticated sandbox configuration RPC (existing sessions retain their launch policy):

- **Credential exclusions**: Every enabled policy protects `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, and `$ORBIT_HOME` host credentials (including `$ORBIT_HOME/accounts.json`, `$ORBIT_HOME/account_slots`, `$ORBIT_HOME/task_routing.json`, and `$ORBIT_HOME/task_routing_recommended.json`). Remote recommended routing manifests require HTTPS-only non-private URLs (redirects disabled, 256 KiB cap), and CLI harness inspection/update RPCs (`ListCliHarnesses`, `UpdateCliHarnesses`, `RefreshRecommendedTaskRouting`) are `MasterOnly` (denied for scoped Mesh tokens) and execute only server-resolved, shell-free update commands.
- **OS backends**: macOS uses Seatbelt (`sandbox-exec`); Linux requires working `bubblewrap` user and network namespaces; Windows strips credential environment variables and isolates workspace-local temp directories (cooperative filesystem/network policy). `orbit doctor` reports active backend and kernel enforcement.

### Default-On `/btw` Side-Session Sandbox

- macOS side sessions deny new top-level entries in the provider runtime root. Existing runtime subdirectories retain their scoped permissions. The live sandbox test runs from the same workspace directory as the provider launcher.

`/btw` side sessions automatically enable an OS-level workspace-read-only / copy-on-write sandbox (intersecting with any configured host `sandbox_policy`):

- **Linux**: `bubblewrap` (`>= 0.8`, kernel `>= 5.11`) mounts disk-backed copy-on-write overlays over `$HOME` and `<cwd>` (falling back to read-only mounts on `bwrap 0.6.x`), hides `$ORBIT_HOME` (selectively re-exposing only safe worktree/attachment paths and, when an isolated file-backed account slot is active, a strictly validated single `<orbit_home>/account_slots/<provider>/<slot_id>` CoW overlay / RO+safe-runtime-subdirs mount while keeping sibling slots, `accounts.json`, and all other `$ORBIT_HOME` secrets hidden and stripping slot exposure from ACP `terminal/create` shells), blocks local IPC sockets (`/run/user/$UID`, `/run/podman`, `docker.sock`, `$SSH_AUTH_SOCK`), hides expanded host credentials (`~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.config/gh`, `~/.git-credentials`, `~/.netrc`, `~/.docker/config.json`, `~/.npmrc`, `~/.cargo/credentials*`, `~/.config/gcloud`, `~/.config/op`, `~/.pypirc`, `~/.azure`) plus non-active providers' auth files, and scrubs cloud/SCM/cross-provider token environment variables.
- **macOS**: A deny-default `sandbox-exec` Seatbelt profile restricts `mach-lookup` to safe system services (excluding `launchservicesd`, `launchd.user`, and AppleEvents), locks workspace writes, denies writes to provider config/hook files (`settings*.json`, `hooks`, `plugins`, `CLAUDE.md`, `GEMINI.md`, and `antigravity-cli/*` config entries), and hides `$ORBIT_HOME` and credential stores (selectively re-allowing only the single validated active account slot with identical config-poisoning denies when an isolated file-backed slot is active).
- **Codex**: Side threads use Codex's native `readOnly` sandbox (`networkAccess: false`, `approvalPolicy: "never"`).
- **Network disclosure**: By default, `/btw` workers retain outbound network access so provider CLIs can reach LLM APIs and read-only lookups. Without a configured host `sandbox_policy`, workers share the host network namespace (so cloud metadata endpoints such as `169.254.169.254` and abstract-namespace sockets remain reachable), and Guardian's remote-mutation blocklist is defense-in-depth rather than a firewall. Configure host `sandbox_policy` (`allowed_domains` or `network_enabled = false`) for strict egress and `--unshare-net` isolation.

### Scoped Per-Agent & Side-Session MCP Capability Tokens

- Launched agents receive stateless HMAC-SHA256 per-agent MCP Bearer tokens (`orbit_ag_<agent_id>.<mac>`, derived from `$ORBIT_HOME/mcp-token` to survive hot daemon restarts) across HTTP MCP (`Authorization: Bearer`) and ACP stdio MCP (`ORBIT_MCP_TOKEN`). Agent-mode `orbit mcp --caller-agent-id` bridges fail closed when `$ORBIT_MCP_TOKEN` is absent rather than falling back to the operator token on disk.
- The daemon pins `caller_agent_id` cryptographically server-side, treats authority/routing labels (`orbit.role`, `orbit.session_tier`, `orbit.routed_by_*`, `orbit.mesh_*`, `orbit.mcp_packs`, `orbit.mode_exact`) as strictly server-owned and immutable across `update_agent` (and strips untrusted `orbit.session_tier`/`orbit.routed_by_*` on wire `CreateAgent` child spawns while enforcing local parent `max_subagent_depth` and `SessionMode` ceilings), and enforces caller ownership and permission ceilings across delegation, schedule creation, forks, and mode changes. Local CLI commands (`orbit run`/`fork`/`send`/`schedule`/`mcp`) additionally recover stripped `$ORBIT_AGENT_ID` from matching-home/server ancestor processes on Linux and default non-interactive headless `orbit run` without `--parent`/`--conversation` to hidden `SessionTier::Automation`. (Same-UID unsandboxed code can still read `$ORBIT_HOME/mcp-token` or `pairing-secret` unless `sandbox_policy` is enabled.)
- Claude `/btw` side sessions receive ephemeral per-worker read-only capability tokens (`SideMcpTokenRegistry`, pinned to `caller_agent_id`, revoked on worker exit), and `POST /mcp/agents` enforces server-side read-only tool filtering with JSON-RPC `-32001`.

### Session-Local SSRF-Safe Egress Proxy

- Outbound HTTP and `CONNECT` traffic authenticates to a session-local proxy owned by the detached `orbit shim` for the child lifetime.
- Deny rules take precedence over `allowed_domains`. The proxy resolves DNS itself, rejects non-public / loopback / link-local / private IP addresses, and dials the validated IP directly (preventing DNS rebinding).
- On Linux inside isolated network namespaces, the loopback listener forwards strictly through a private Unix domain socket.

---

## 5. Tamper-Evident Audit Chain, Supply Chain & Runtime Controls

- **Security Audit Chain**: Events in SQLite `security_audit_chain` hash-chain to the preceding SHA-256 digest and carry an Ed25519 signature using a domain-separated key derived from the host identity. `orbit audit verify` checks sequence continuity, payloads, signatures, and high-water marks; `orbit audit export --output events.jsonl` writes an ordered archive for independent retention against database rollbacks.
- **Supply-Chain Verification**: CLI self-upgrades, desktop updates, and `deploy/install*.sh` enforce HTTPS, GitHub release-host allowlists, downgrade rejection, and SHA-256 verification against `SHA256SUMS.txt`. SSH relay provisioning enforces SSH host-key verification.
- **Secret & Environment Hygiene**: Secrets are never passed via process `argv` (always stdin/pipes or `0600`/`0700` files). Custom ACP agent environment overrides strip dynamic-linker and runtime-injection variables (`LD_PRELOAD`, `DYLD_*`, `NODE_OPTIONS`, `ORBIT_*`). Workspace crates enforce `unsafe_code = "deny"`.

---

## 6. Voice Controls, WASM Plugins & Multi-Account Isolation

- **Voice Capture & Approval**: Voice is opt-in per paired host. Downloaded weights and companion files must match pinned SHA-256 digests. Spoken approvals require explicit confirmation of an exact, assessed Low/Medium request on the selected host and agent, rechecked by the daemon at claim time; plan approvals, `human_only` gates, and High/Critical risk always require visual confirmation.
- **Voice Endpoint Credentials**: The daemon allows only explicit loopback addresses and public HTTPS endpoints, validates and pins DNS, disables proxies, and refuses redirects on audio requests. API keys remain in the host environment (`OPENAI_API_KEY` for `https://api.openai.com/v1`, or host-authorized `ORBIT_VOICE_API_BASE` + `ORBIT_VOICE_API_KEY_ENV` pairs for custom endpoints).
- **WASM Plugins**: Installed plugins execute inside a fuel-metered `wasmi` interpreter with strict per-call memory and wall-clock caps, read-only access limited to declared workspace globs, and HTTPS GET limited to declared public hosts. See [`plugins.md`](plugins.md).
- Guided Hermes login accepts a fixed set of provider and method pairs for the standard host CLI. An explicitly entered API key travels in a single authenticated login submission to the selected host and reaches Hermes on stdin. Hermes owns credential storage. Orbit excludes the key and raw CLI output from login state, responses and broadcasts. Only recognized authorization URLs and device codes are displayed.
- **Multi-Account Slots**: Slot metadata persists under `$ORBIT_HOME/accounts.json` (`0600`) with isolated credential directories under `$ORBIT_HOME/account_slots/<provider>/<slot_id>` (`0700`). Credential paths, tokens, and session secrets are never serialized over wire, MCP, or FFI payloads.
