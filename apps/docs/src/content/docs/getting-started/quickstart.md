---
title: Quickstart
description: Install the single static Orbit binary on macOS or Linux, bring up your first daemon, pair your devices, and activate your Personal Agent in five minutes.
---

Orbit ships as a **single static Rust binary** (`orbit`) with zero Node.js or Python runtime dependencies. Every role (`daemon`, `shim`, `relay`, `pair`, `doctor`, and the multi-host orchestration CLI) compiles into one portable executable for **macOS (Apple Silicon)** and **Linux (`x86_64` / `aarch64`)**.

## 1. Install Orbit

On **macOS (Apple Silicon)** and **Linux (`x86_64` / `aarch64`)**:

```bash
curl -fsSL https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.sh | sh
```

You can also download the native **macOS Desktop** installer (`Orbit-macOS-AppleSilicon.dmg`, which bundles `OrbitApp` and the `orbit` CLI sidecar) or standalone static host binaries from the [Download page](../../download/) or [GitHub Releases](https://github.com/danielgaoyy/orbit/releases).

The installer fetches release assets over HTTPS, verifies the binary’s SHA-256 digest against `SHA256SUMS.txt` before installation, places `orbit` in `~/.local/bin/orbit`, and creates `/usr/local/bin/orbit` when writable. Host keys, pairing secrets, `orbit.db`, `config.json`, and detached shim sockets live under `~/.orbit` (override with `ORBIT_HOME`). Forks and enterprise mirrors can override the source repository via `ORBIT_GITHUB_REPO=owner/repo`.

:::tip[Importing existing IDE / CLI setups]
Run `orbit migrate` to preview importing MCP servers and rules from Claude Code, Codex, Antigravity, Cursor, or VS Code, then pass `--apply` to commit the migration.
:::

## 2. Inspect host readiness & start the daemon

```bash
orbit doctor        # Verify host identity keys, kernel sandbox backend, and installed AI CLIs
orbit daemon up     # Install and start the persistent loopback daemon on 127.0.0.1:6868
orbit pair          # Print an orbit://pair/... URI and scannable terminal QR code
```

What happens automatically when `orbit daemon up` runs:

- **Loopback-by-default binding**: Listens strictly on `127.0.0.1:6868` with a persisted pairing secret and strict `Origin` validation.
- **Persistent service supervision**: Registers a user `launchd` LaunchAgent on macOS or a `systemd --user` service (with `loginctl enable-linger`) on Linux so the daemon survives logouts and reboots.
- **Zero-downtime shim supervision**: Stateful agents and PTYs run inside detached `setsid` `orbit shim` processes. Future `orbit upgrade` restarts never terminate running sessions.

## 3. Connect Orbit macOS Desktop or Mobile

1. Launch **Orbit for macOS** (Apple Silicon, macOS 14+) — it auto-discovers the local `127.0.0.1:6868` daemon immediately.
2. On **iOS**, **Android**, or **HarmonyOS NEXT**, scan the QR code printed by `orbit pair` (or paste the `orbit://pair/...` URI).
3. Repeat steps 1–2 on your Linux build server, Mac mini, or cloud GPU VM to add them into your multi-host fleet.

## 4. Enable remote Off-LAN access (optional)

Orbit routes directly over LAN, Tailscale, or SSH tunnels whenever reachable. For seamless Off-LAN access behind home or corporate NATs, attach a self-hosted `< 6 MB` zero-knowledge Relay:

```bash
# Option A: Zero inbound public ports via Cloudflare Tunnel
orbit relay tunnel --port 7878 --allow-pubkey <YOUR_HOST_PUBKEY>

# Option B: Direct public TCP port on a cloud VM or bastion host
orbit relay up --port 7878 --allow-pubkey <YOUR_HOST_PUBKEY>

# On each workstation / build server / Mac Studio
orbit use-relay <YOUR_RELAY_HOST>:7878
```

Or synchronize your encrypted host directory and mesh topology across all devices via zero-knowledge Orbit Cloud Sync (1-click GitHub or Google sign-in):

```bash
orbit login --mesh
```

## 5. Activate your Personal Agent

Instead of manually juggling separate threads across machines:

1. Open **Settings → Agents & Safety** in Orbit Desktop and select your **Personal Agent** host.
2. Elect any always-on machine in your fleet (such as a home Mac Studio or Linux server) as your global **Personal Agent**.
3. Choose your preferred coordinator provider (`Claude Code`, `Codex`, `Antigravity`, `Pi`, or any ACP agent) and optionally connect **Slack Socket Mode**, **Discord Gateway v10**, or **Feishu / Lark** with zero public webhooks.

Your Personal Agent maintains a live view of every online machine, dispatches specialist work across hosts into isolated Git worktrees, and pings you only when an irreversible **Tier-3 human decision** (such as a production push, deploy, or secret rotation) is required.

## Next steps

- [Personal Agent & IM Dispatch](../../guides/personal-agent/) — Cross-host orchestration, 10-role routing, multi-account failover, and IM cards.
- [Multi-Host Fleet & E2EE Relay](../../guides/multi-host-fleet/) — Happy-Eyeballs routing, Cloudflare Tunnel Relay, Peer-Bridge, and Cloud Sync.
- [Security, Sandbox & Audit Chain](../../guides/security-sandbox/) — OS kernel sandboxes, `/btw` isolation, egress allowlists, and signed audit logs.
