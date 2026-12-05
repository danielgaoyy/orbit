# Security Policy

Orbit orchestrates local and remote AI coding agents, shell PTYs, and Git worktrees across developer machines. Security boundaries are treated as core architecture invariants rather than optional add-ons.

## Supported Versions

Security fixes are released for the current minor release line:

| Version | Supported |
| ------- | --------- |
| `0.9.x` | Yes       |
| `< 0.9` | No        |

## Security Architecture Summary

Orbit is designed around defense-in-depth and zero-knowledge infrastructure:

- **Loopback-by-Default Daemon & Anti-CSWSH Protection**: `orbit daemon` binds to `127.0.0.1:6868` by default. WebSocket connections require a persisted per-host `pairing_secret` and enforce strict `Origin` header validation to block cross-site WebSocket hijacking (CSWSH) from local browsers.
- **Zero-Knowledge Relay & Mutual E2EE (`Noise_NKpsk0`)**: Remote client-to-daemon traffic traversing `orbit relay` is encrypted end-to-end with `Noise_NKpsk0_25519_ChaChaPoly_SHA256` (domain-separated prologue `orbit-relay-e2ee/2`) using a 32-byte pre-shared key derived from the host's `pairing_secret` and contributory X25519 DH validation (rejecting low-order Curve25519 points). Rotating a host's `pairing_secret` actively disconnects existing E2EE sessions and cascades revocation to all Scoped Mesh Tokens.
- **Revocable Least-Privilege Scoped Mesh Tokens**: Peer daemons joining an Auto-Scoped Fleet Mesh authenticate using per-mesh `StoredMeshToken` secrets (issued via `IssueMeshToken`, capped at `MAX_ACTIVE_MESH_TOKENS = 64`, stored hashed/indexed in SQLite WAL with constant-time validation) rather than copying a host's master `pairing_secret` onto shared developer machines. Both `/ws` Bearer auth and `Noise_NKpsk0` (`/ws/e2ee`, `/v1/daemon/tunnel`) accept active Scoped Mesh Tokens and enforce a server-side wire security wall:
  - Administrative, terminal/PTY, credential/secret, relay/sandbox/hook/trigger/plugin configuration, peer-bridge, preview-tunnel, and mesh-mutation RPCs are denied with `mesh_token_forbidden`.
  - Agent, schedule, broadcast stream, and token-revocation operations outside the token's `mesh_id` / `allowed_host_ids` are denied with `mesh_scope_forbidden` (including cross-mesh `RevokeMeshToken` by `token_id`).
  - `RevokeMeshToken`, disabling `mesh_participate`, or rotating `pairing_secret` wakes the session revocation supervisor and closes active E2EE/WS peer sessions immediately.
- **Relay Admission & Control Channel Hardening**: `orbit relay` enforces `--allow-pubkey` allowlisting and optional constant-time `fleet_token` Bearer admission (`Authorization: Bearer` / daemon-client `--fleet-token-stdin` persisted `0600`, always redacted from `?ft=` / `&ft=` query parameters in logs and UI) before WebSocket upgrades, authenticates the daemon control channel via 1-RTT `Noise_NK` Proof-of-Possession (`orbit-relay-pop/1`), and authenticates `/v1/daemon/tunnel` attachment via HMAC-SHA256. For intranet/firewalled hosts (`orbit relay tunnel`), `orbit relay` binds strictly to `127.0.0.1:<port>` behind an outbound-only `cloudflared` tunnel (with Named Tunnel tokens stored `0600` in `$ORBIT_HOME/cloudflared-tunnel.env`), while `orbit daemon` validates matching `fleet_token`/allowlists before engaging loopback Relay fallback. The relay forwards only opaque ciphertext and cannot inspect prompts, diffs, or terminal streams.
- **Peer-Bridged Multi-Hop E2EE Tunneling & SSRF Guards**: Daemons expose an `Origin`-validated, semaphore-bounded `/ws/e2ee` endpoint enforcing `Noise_NKpsk0` mutual authentication directly between the client and the target LAN-isolated daemon. An intermediate bridge daemon (`PeerBridgeOpen` / `PeerBridgeData`) only dials targets explicitly allowlisted in its `connected_hosts` store (blocking arbitrary SSRF) and forwards strictly opaque encrypted bytes without ever holding target `pairing_secret`s or plaintext.
- **Zero-Knowledge Cloud Sync Vault & Device Link**: Optional GitHub Gist synchronization encrypts client state locally with `AES-256-GCM` (`orbit-cloud-vault/v1`). By default, Dual-Gist Instant Unlock pairs the encrypted vault gist with an account-scoped auto-unlock key gist (`orbit-cloud-vault-key.v1.json`) for zero-passphrase setup; security-conscious users can opt into manual-only `Argon2id` passphrase entry (which deletes the remote key gist). Self-contained `orbit://sync-login?...` Device Link QR/URIs pass sessions directly via camera scan or `--device-link-stdin` and are never written to logs or process `argv`.
- **Voice capture and approval**. Voice is opt-in per paired host. Model weights and companion files must match pinned SHA-256 digests. A voice approval requires an explicit confirmation of an exact, assessed Low/Medium request on the selected host and agent. The daemon rechecks its eligibility when claiming the request. Plan approval, human-only requests and High/Critical risk require visual confirmation.
- **Voice endpoint credentials**. The daemon permits explicit loopback addresses and public HTTPS endpoints, validates and pins DNS results, disables proxies and refuses redirects on audio requests. An API key stays in the host environment. `OPENAI_API_KEY` can be used with `https://api.openai.com/v1`. For a custom endpoint, set `ORBIT_VOICE_API_BASE` and `ORBIT_VOICE_API_KEY_ENV` on the daemon to authorize that base and key variable, then use the same names in the voice settings. This binds secret access to a host-authorized destination.
- **Supply-Chain & Runtime Controls**:
  - CLI self-upgrades, desktop one-click updates, and `deploy/install*.sh` scripts enforce HTTPS and mandatory SHA-256 verification against `SHA256SUMS.txt`, downgrade rejection, and strict GitHub download-host allowlists.
  - SSH relay provisioning and tunneling enforce SSH host-key verification.
  - Secrets are never passed via process `argv`; sensitive material is passed over stdin/pipes or stored in private `0600`/`0700` files.
  - Custom ACP agent environment overrides block dynamic-linker and runtime-injection variables (`LD_PRELOAD`, `DYLD_*`, `NODE_OPTIONS`, `ORBIT_*`, etc.).
  - Rust crates enforce `unsafe_code = "deny"` workspace-wide.

## Tool sandbox and security history

A host can set `sandbox_policy` in `$ORBIT_HOME/config.json` or through the authenticated sandbox configuration RPC. Existing sessions retain their launch policy. Every enabled policy protects SSH, AWS, GnuPG, Kubernetes and Orbit host credentials. macOS uses Seatbelt. Linux requires working bubblewrap user and network namespaces. The Windows backend removes credential environment variables and sets workspace-local temporary directories. Its filesystem and network restrictions are cooperative. `orbit doctor` reports the available backend and kernel enforcement.

`/btw` side sessions enable an OS-level workspace-read-only / copy-on-write sandbox automatically by default (and intersect with any configured host `sandbox_policy`):
- **Linux**: `bubblewrap` (`>= 0.8`, kernel `>= 5.11`) mounts disk-backed copy-on-write overlays over `$HOME` and `<cwd>` (falling back to read-only mounts on older `bwrap 0.6.x`), unconditionally hides `$ORBIT_HOME`, blocks local IPC sockets (`/run/user/$UID`, `/run/podman`, `docker.sock`, `$SSH_AUTH_SOCK`), hides expanded host credentials (`~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.config/gh`, `~/.git-credentials`, `~/.netrc`, `~/.docker/config.json`, `~/.npmrc`, `~/.cargo/credentials*`, `~/.config/gcloud`, `~/.config/op`, `~/.pypirc`, `~/.azure`) plus non-active providers' auth files, and scrubs cloud/SCM/cross-provider token environment variables.
- **macOS**: A deny-default `sandbox-exec` Seatbelt profile restricts `mach-lookup` to safe system services (excluding `launchservicesd`, `launchd.user`, and AppleEvents), locks workspace writes, denies writes to provider config/hook files (`settings*.json`, `hooks`, `plugins`, `CLAUDE.md`, `GEMINI.md`), and unconditionally hides `$ORBIT_HOME` and credential stores.
- **Codex & Scoped MCP Capability Tokens**: Codex side threads use Codex's native `readOnly` sandbox with `networkAccess: false` and `approvalPolicy: "never"`. Launched agents receive stateless HMAC-SHA256 per-agent MCP Bearer tokens (`orbit_ag_<agent_id>.<mac>`, derived from `$ORBIT_HOME/mcp-token` for zero-downtime hot daemon restarts) across both HTTP MCP (`Authorization: Bearer`) and ACP stdio MCP server environments (`ORBIT_MCP_TOKEN`), while agent-mode `orbit mcp --caller-agent-id` bridges fail closed if `$ORBIT_MCP_TOKEN` is absent rather than falling back to the operator token on disk. The daemon pins `caller_agent_id` cryptographically server-side, treats security/authority/routing labels (`orbit.role`, `orbit.session_tier`, `orbit.routed_by_*`, `orbit.mesh_*`, `orbit.mcp_packs`, `orbit.mode_exact`) as strictly server-owned and immutable across `update_agent`, and enforces caller ownership and permission ceilings across delegation, schedule creation, forks, and mode mutations. Trust boundary note: without a configured host `sandbox_policy` hiding `$ORBIT_HOME`, arbitrary unsandboxed code running under the same OS UID can still read `$ORBIT_HOME/mcp-token` (consistent with the same-UID out-of-scope boundary below); enable `sandbox_policy` when OS-level credential isolation is required. Claude side sessions receive an ephemeral per-worker read-only MCP capability token (`SideMcpTokenRegistry`, pinned to `caller_agent_id`, revoked on worker exit) rather than the daemon's global `mcp_token`; `POST /mcp/agents` enforces read-only tool filtering server-side with JSON-RPC `-32001`.
- **Network & Threat-Model Disclosure**: By default, `/btw` workers retain outbound network access so provider CLIs can reach LLM APIs, local read-only MCP endpoints, and read-only web lookups. When no host `sandbox_policy` is configured, workers share the host network namespace (so cloud instance metadata such as `169.254.169.254` and Linux abstract-namespace Unix sockets remain reachable to arbitrary scripts), the active provider CLI can read its own auth file, and Guardian's remote-mutation blocklist (`git push`, `gh pr merge`, `npm/cargo publish`, etc.) is defense-in-depth guidance rather than a network firewall. Hosts requiring strict egress isolation—including blocking cloud metadata and isolating the Linux network namespace (`--unshare-net`)—should configure `sandbox_policy` (`allowed_domains` or `allow_network = false`), which `/btw` inherits and enforces through the authenticated session egress proxy.

Outbound HTTP and CONNECT authenticate to a session-local proxy. The proxy gives deny rules precedence, checks every DNS answer for non-public addresses and dials the selected address directly. Linux forwards the isolated namespace's loopback listener through a Unix socket. A detached shim owns its provider's proxy for the child lifetime.

Security events in `security_audit_chain` link to the preceding SHA-256 digest. Each host entry has an Ed25519 signature using a domain-separated signing seed derived from the host identity. `orbit audit verify` checks sequence continuity, payloads, signatures and SQLite's sequence high-water mark. `orbit audit export --output events.jsonl` writes an ordered copy. Independent retention of exports provides evidence across complete database rollbacks.

`GET /metrics` requires a loopback peer, an accepted Origin and the active pairing secret as a bearer token. The endpoint emits aggregate counts. Diagnostic bundles export allowlisted configuration and per-line log severity. OTLP sends static event metadata.

### Browser pairing

Web clients authenticate the daemon static key and pairing PSK with the same Noise handshake as native clients. Compression negotiation is encrypted. A browser never sends the pairing secret as a WebSocket URL parameter. IndexedDB stores encrypted profiles and cached views, with a non-extractable origin-bound wrapping key. Scripts served by the PWA origin can use that key, so the shell, service worker and WASM distribution are trusted client code. To keep a third-party relay outside that trust boundary, host the PWA independently.

## Reporting a Vulnerability

**Please do not report security vulnerabilities in public GitHub issues or pull requests.**

Report vulnerabilities privately through GitHub's **Private Vulnerability Reporting** flow:

1. Open the repository's **Security** tab.
2. Select **Advisories** -> **Report a vulnerability**.

If private vulnerability reporting is unavailable in your environment or fork, contact the repository maintainers directly via their GitHub profile contact before disclosing details publicly.

### What to Include

To help us reproduce and fix the issue quickly, please include:

- Affected component(s) (e.g., `orbit-crypto`, `orbit-daemon`, `orbit-relay`, Desktop, iOS, Android, HarmonyOS, installer scripts) and exact version (`orbit --version` or app version).
- Clear reproduction steps, minimal proof-of-concept, or protocol transcript (with personal keys/tokens redacted).
- Threat model and security impact (e.g., auth bypass, cross-origin access, E2EE downgrade, privilege escalation, RCE).
- Suggested remediation or patch, if available.

## Response & Disclosure Process

- **Acknowledgement**: Within **72 hours** of report receipt.
- **Triage & Severity Assessment**: Within **7 days**, including confirmation of scope and target remediation window.
- **Coordinated Disclosure**: We aim to ship fixes and publish an advisory within **30–90 days** depending on severity and complexity. Reporters will be credited in the advisory unless they prefer to remain anonymous.

## Out of Scope

- Vulnerabilities inside third-party AI provider CLIs themselves (please report those directly to the upstream provider).
- Attacks that require pre-existing arbitrary code execution as the same OS user account running `orbit daemon`.
- Denial-of-service against a self-hosted `orbit relay` caused by network-level flooding without a protocol bypass.

## WASM plugins

Installed plugins execute in a fuel-metered interpreter with per-call memory and wall-clock limits. Imports grant read-only access to explicitly matched regular files within an authorized workspace and HTTPS GET to declared public hosts. See the [plugin SDK](docs/architecture/plugins.md) for the complete boundary and UI rendering contract.

## QA verification and multi-account slots

`RunQaVerification` authorizes `workspace_cwd` against registered host workspaces via `authorize_workspace_mutation_cwd` and verifies containment inside the target agent's workspace when present. Paired clients supplying `criteria_override` are trusted control-plane callers for check commands; deterministic commands run through Orbit's OS sandbox (`SideSandboxCommand` with `allow_network: false` on Linux/macOS, bounded capture, and process-group kill on timeout) and treat missing OS sandbox primitives via the documented fallback boundary while hiding `$ORBIT_HOME/accounts.json`, `$ORBIT_HOME/account_slots`, and `$ORBIT_HOME/task_routing.json`. Multi-account slot metadata persists under `$ORBIT_HOME/accounts.json` (`0o600`) with slot credential directories under `$ORBIT_HOME/account_slots/<provider>/<slot_id>` (`0o700`), and credential paths, tokens, and session secrets are never serialized over wire, MCP, or FFI payloads.
