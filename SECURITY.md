# Security Policy

Orbit orchestrates local and remote AI coding agents, shell PTYs, and Git worktrees across developer machines. Security boundaries are enforced as core architecture invariants rather than optional add-ons.

---

## Supported Versions

Security fixes are released for the current minor release line:

| Version | Supported |
| --- | --- |
| `0.15.x` | Yes |
| `< 0.15` | No |

---

## Reporting a Vulnerability

**Please do not report security vulnerabilities in public GitHub issues, discussions, or pull requests.**

Report vulnerabilities privately through GitHub's **Private Vulnerability Reporting** flow:

1. Open the repository's **Security** tab.
2. Select **Advisories** -> **Report a vulnerability**.

If private vulnerability reporting is unavailable in your environment or fork, contact the repository maintainers directly via their GitHub profile before disclosing details publicly.

### Human Verification & Report Quality

To protect maintainer triage bandwidth, **every vulnerability report must be human-verified**:

- Include a clear threat model, affected version (`orbit --version`), and a working minimal reproduction or protocol transcript (with personal keys/tokens redacted).
- Do not submit unverified raw output from automated vulnerability scanners or LLM audit prompts without validating real exploitability against Orbit's threat model. Unverified automated dumps may be closed without response.

### Safe Harbor

We welcome good-faith security research conducted against your own local `orbit daemon`, `orbit relay`, and client instances. Do not test against third-party relays, user accounts, or hosts you do not own or have explicit authorization to test.

### Response & Disclosure Process

- **Acknowledgement**: Within **72 hours** of report receipt.
- **Triage & Severity Assessment**: Within **7 days**, confirming scope and target remediation window.
- **Coordinated Disclosure**: We aim to ship fixes and publish a GitHub Security Advisory within **30–90 days** depending on severity and complexity. Reporters are credited in the advisory unless they prefer to remain anonymous.

---

## Verifying Release Artifacts

Every official release publishes a `SHA256SUMS.txt` manifest alongside its binaries on [GitHub Releases](https://github.com/danielgaoyy/orbit/releases). `deploy/install.sh`, `orbit upgrade`, and Desktop self-updates verify SHA-256 digests automatically; to verify a manually downloaded archive:

```bash
sha256sum --ignore-missing -c SHA256SUMS.txt
```

---

## Security Architecture Summary

Orbit is built around defense-in-depth and zero-knowledge infrastructure:

- **Loopback-by-default daemon & anti-CSWSH**: `orbit daemon` listens on `127.0.0.1:6868` by default, requiring a persisted per-host `pairing_secret` and strict `Origin` header validation.
- **End-to-end encryption & blind relay**: Remote client-to-daemon traffic uses `Noise_NKpsk0_25519_ChaChaPoly_SHA256` (`orbit-relay-e2ee/2`) with contributory X25519 checks; `orbit relay` enforces `--allow-pubkey` / optional `fleet_token` admission and forwards only opaque ciphertext.
- **Revocable scoped mesh tokens & SSRF-guarded peer bridges**: Peer daemons authenticate with revocable per-mesh tokens constrained by a server-side wire security wall, and multi-hop Peer-Bridge hosts dial only explicitly allowlisted peers.
- **OS kernel sandboxes & DNS-pinned egress proxy**: `sandbox_policy` confines agents, PTYs, hooks, and local MCP servers via macOS Seatbelt or Linux `bubblewrap` namespaces (with default-on read-only / copy-on-write sandboxes for `/btw` side sessions), hides host credentials, and routes permitted outbound HTTP/CONNECT traffic through an SSRF-safe session egress proxy.
- **Tamper-evident audit chain & supply-chain checks**: Host security events link into an Ed25519-signed SHA-256 chain (`orbit audit verify`). Self-updates and installer scripts enforce HTTPS, GitHub host allowlists, downgrade rejection, and SHA-256 verification.
- **Memory safety & secret handling**: All workspace crates enforce `unsafe_code = "deny"`, secrets are never passed via process `argv`, and installed WASM plugins execute in a fuel- and memory-bounded `wasmi` interpreter with explicit file/host capabilities.

For full threat-model details, sandbox profiles, scoped MCP capability tokens, voice credential binding, browser pairing, and multi-account credential isolation, see [`docs/architecture/security-architecture.md`](docs/architecture/security-architecture.md).

---

## Out of Scope

- Vulnerabilities inside third-party AI provider CLIs themselves (please report those directly to the upstream provider).
- Attacks that require pre-existing arbitrary code execution as the same OS user account running `orbit daemon`.
- Denial-of-service against a self-hosted `orbit relay` caused by network-level flooding without a protocol bypass.
