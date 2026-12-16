---
title: Quickstart
description: Install the single static Orbit binary, bring up your first daemon, pair your devices, and activate your Personal Agent in five minutes.
---

Orbit ships as a **single static Rust binary** (`orbit`) with zero Node.js or Python runtime dependencies. Every role (`daemon`, `shim`, `relay`, `pair`, `doctor`, and the multi-host orchestration CLI) compiles into one portable executable.

## 1. Install Orbit

On **macOS (Apple Silicon)**, **Linux (`x86_64` / `aarch64`)**, and **Windows Git Bash**:

```bash
curl -fsSL https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.sh | sh
```

On **Windows (PowerShell 5.1 / 7+)**:

```powershell
irm https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.ps1 | iex
```

You can also pass parameters (`-Version`, `-Arch x64|arm64`, `-InstallDir`, `-NoPath`) by invoking the script block directly, or download Desktop installers (`Orbit-Windows-x64-setup.exe`, `Orbit-Windows-arm64-setup.exe`, `.msi`) from the [Download page](../../download/) or [GitHub Releases](https://github.com/danielgaoyy/orbit/releases).

Both installers request release assets over HTTPS and verify the binary’s SHA-256 digest against `SHA256SUMS.txt` before installation. On Windows, `install.ps1` installs `orbit.exe` to `%USERPROFILE%\.local\bin`, safely renames aside any running `orbit.exe` (`orbit.exe.old.<pid>.<suffix>`) so active sessions survive upgrades, adds the directory to your User `PATH`, and broadcasts `WM_SETTINGCHANGE`. Forks and enterprise mirrors can override the source repository via `ORBIT_GITHUB_REPO=owner/repo`.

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
- **Zero-downtime shim supervision**: Stateful agents and PTYs run inside detached `orbit shim` processes. Future `orbit upgrade` restarts never terminate running sessions.
- **Windows supervision**: On Windows, `orbit daemon up` registers an interactive-token Task Scheduler job (recommended for desktop workstations so your user-profile AI CLI logins and PATH are visible). Use `orbit daemon up --service` only for headless servers or relays that run under `NT AUTHORITY\LocalService`.

### Windows installation, data layout & troubleshooting

- **NSIS vs. MSI upgrades**: Per-user **NSIS** (`Orbit-Windows-*-setup.exe`, installs to `%LOCALAPPDATA%\Orbit`) is recommended for individual workstations; **MSI** (`Orbit-Windows-*.msi`, installs per-machine under `Program Files`) is built for enterprise deployment. Upgrade using the same installer type to avoid duplicate Start Menu entries.
- **Data directory (`%USERPROFILE%\.orbit`)**: Host keys, pairing secrets, `orbit.db`, `config.json`, and detached shim sockets/logs live under `%USERPROFILE%\.orbit` (override with `ORBIT_HOME`). Upgrading or uninstalling Orbit Desktop preserves this directory.
- **Runtime and cleanup**: The user CLI runs from `%USERPROFILE%\.local\bin\orbit.exe`. The machine service uses `%ProgramData%\Orbit\bin\orbit.exe`. To remove a separately installed CLI, stop the daemon and delete the user CLI separately from Desktop. Remove its directory from your user `PATH` only if no other tools use it.
- **Clean uninstall**: Run `orbit daemon down` if you also want to stop the background daemon and remove the scheduled task, then uninstall **Orbit** from **Settings → Apps**. Delete `%USERPROFILE%\.orbit` only if you want to erase local keys and history permanently.
- **PowerShell 5.1 & SmartScreen**: Windows PowerShell 5.1 does not support `&&` — separate commands with `;` (for example, `orbit daemon up; orbit pair`). If Microsoft Defender SmartScreen warns on an unsigned release, verify the hash with `Get-FileHash .\Orbit-Windows-x64-setup.exe -Algorithm SHA256` against `SHA256SUMS.txt` before clicking **More info → Run anyway**, and run `orbit doctor` to check PATH, WebView2, and installed AI CLIs.

## 3. Connect Orbit Desktop, Web WASM, or Mobile

1. Launch **Orbit Desktop** (macOS / Linux / Windows) — it auto-discovers the local `127.0.0.1:6868` daemon immediately.
2. On **iOS**, **Android**, **HarmonyOS 7+**, or **Web WASM PWA**, scan the QR code printed by `orbit pair` (or paste the `orbit://pair/...` URI).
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
2. Elect any always-on machine in your fleet (such as a home Mac Studio or cloud server) as your global **Personal Agent**.
3. Choose your preferred coordinator provider (`Claude Code`, `Codex`, `Antigravity`, `Pi`, or any ACP agent) and optionally connect **Slack Socket Mode**, **Discord Gateway v10**, or **Feishu / Lark** with zero public webhooks.

Your Personal Agent maintains a live view of every online machine, dispatches specialist work across hosts into isolated Git worktrees, and pings you only when an irreversible **Tier-3 human decision** (such as a production push, deploy, or secret rotation) is required.

## Next steps

- [Personal Agent & IM Dispatch](../../guides/personal-agent/) — Cross-host orchestration, 10-role routing, multi-account failover, and IM cards.
- [Multi-Host Fleet & E2EE Relay](../../guides/multi-host-fleet/) — Happy-Eyeballs routing, Cloudflare Tunnel Relay, Peer-Bridge, and Cloud Sync.
- [Security, Sandbox & Audit Chain](../../guides/security-sandbox/) — OS kernel sandboxes, `/btw` isolation, egress allowlists, and signed audit logs.
