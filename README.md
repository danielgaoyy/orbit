<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/brand/orbit-mark-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/brand/orbit-mark-light.svg" />
  <img alt="Orbit" src="docs/assets/brand/orbit-mark-light.svg" width="56" height="56" />
</picture>

# Orbit

**One Personal Agent. Every machine in your fleet.**

Pure-Rust multi-host control plane for Claude Code, Codex, Antigravity, and 34+ coding agents.

**English** | [简体中文](README.zh-CN.md) · [Docs](https://danielgaoyy.github.io/orbit/) · [Download](https://danielgaoyy.github.io/orbit/download/) · [Changelog](CHANGELOG.md)

[![Release](https://img.shields.io/github/v/release/danielgaoyy/orbit?style=flat&label=release&labelColor=1F232B&color=0F7B55)](https://github.com/danielgaoyy/orbit/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/danielgaoyy/orbit/ci.yml?branch=main&style=flat&label=CI&labelColor=1F232B)](https://github.com/danielgaoyy/orbit/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-MIT%20%2F%20Apache--2.0-475569?style=flat&labelColor=1F232B)](LICENSE-MIT)

</div>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/orbit-desktop-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/orbit-desktop-light.png" />
    <img alt="Orbit Desktop showing multi-host fleet sidebar, Personal Agent orchestrating cross-host subagents, Plan shelf, and Tier-3 Briefing approval rail" src="docs/assets/orbit-desktop-dark.png" width="100%" />
  </picture>
</p>

---

## What Is Orbit?

Orbit does **not** lock you into one LLM vendor or wrap a single local terminal tab. It runs as a single static Rust binary on every machine you own — your Mac, Linux build servers, and cloud GPUs — and unifies your existing coding-agent CLIs under **one persistent Personal Agent** and **five native clients**.

| | Single-Host CLI / `tmux` | Cloud SaaS Agent | **Orbit** |
| --- | --- | --- | --- |
| **Execution scope** | One terminal tab on one machine | Remote vendor sandbox | **Your own Mac + Linux + GPU fleet** |
| **Provider lock-in** | Single vendor CLI | Single platform | **Claude Code, Codex, Antigravity, Pi & 34+ ACP** |
| **Session resilience** | Dies on restart or SSH drop | Cloud-hosted | **Detached `orbit shim` survives daemon upgrades** |
| **Privacy & network** | Manual SSH / port forwarding | Code uploaded to third party | **Loopback-default + `Noise_NKpsk0` E2EE + BYO Relay** |
| **Mobile & IM control** | None | Proprietary web app | **Native Desktop, Web PWA, iOS, Android, HarmonyOS & IM cards** |

---

## Highlights

- **Single static Rust binary** — Bundles `daemon`, `shim`, `relay`, `pair`, `doctor`, `audit`, `migrate`, `plugin`, and `voice` with zero Node.js or Python runtime dependencies.
- **Persistent Personal Agent & zero-webhook IM** — Elect any online host as your global coordinator to dispatch parallel workers in isolated Git worktrees, coordinate via CAS-protected `BOARD.md`, and escalate irreversible **Tier-3 approvals** to Desktop, Mobile, Slack Socket Mode, Discord Gateway, or Feishu/Lark behind NATs.
- **Zero-downtime shim isolation** — Every agent session and raw PTY runs inside a detached `orbit shim` process. Upgrading or restarting `orbit daemon` never kills live sessions.
- **Zero-knowledge multi-host mesh** — Happy-Eyeballs racing across direct LAN, Tailscale/SSH, Peer-Bridge multi-hop tunnels, and a `< 6 MB` blind relay (TCP or zero-inbound-port Cloudflare Tunnel), plus encrypted GitHub Secret Gist Cloud Sync.
- **Kernel sandboxes & tamper-evident audit chain** — Confines agent workloads via macOS Seatbelt and Linux `bubblewrap` (with default-on copy-on-write/read-only isolation for `/btw` side questions), pins DNS in a session Egress Proxy, and signs every security event with Ed25519 + SHA-256 (`orbit audit verify`).
- **10-role routing & multi-account failover** — Routes subtasks across Orchestrator/Executor roles and supports up to 3 isolated account slots per provider with in-place failover when quotas exhaust.
- **Full engineering loop & offline voice** — CodeMirror 6 + remote LSP + FIM ghost text, warm `/btw` side questions, conversation & file rewind, 3-way Git conflict resolution, Two-Stage **Orbit Patrol** PR review, Git-friendly `.orbit/memory/` (FTS5 + RRF), sandboxed `wasmi` WASM plugins, and on-device Whisper voice input.

---

## Quick Start

### 1. Install Orbit

- **Desktop & Mobile Apps**: Download prebuilt installers for macOS (`.dmg`), Linux (`.deb`), Windows (`.msi` / `.exe`), Android (`.apk`), and HarmonyOS (`.hap`) from [GitHub Releases](https://github.com/danielgaoyy/orbit/releases) or the [Download page](https://danielgaoyy.github.io/orbit/download/).
- **Host CLI / Daemon / Relay (macOS, Linux & Windows Git Bash)**:

```bash
curl -fsSL https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.sh | sh
```

- **Host CLI / Daemon / Relay (Windows PowerShell 5.1 / 7+)**:

```powershell
irm https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.ps1 | iex
```

  Installs `orbit.exe` (`x64` or `arm64`, SHA-256 verified) to `%USERPROFILE%\.local\bin`, updates your User `PATH`, and safely renames aside any running `orbit.exe` during upgrades. Orbit stores host state in `%USERPROFILE%\.orbit` (preserved across Desktop NSIS/MSI upgrades and uninstalls).

> Forks and organizations can override the release repository via `ORBIT_GITHUB_REPO=owner/repo`.

### 2. Start & Pair Your First Host

```bash
orbit doctor        # Verify host keys, sandbox backend, and installed AI CLIs
orbit daemon up     # Start the persistent loopback daemon on 127.0.0.1:6868
orbit pair          # Print an orbit://pair/... URI and scannable terminal QR code
```

Launch **Orbit Desktop** (auto-discovers `127.0.0.1:6868`) or scan the QR code from **iOS**, **Android**, **HarmonyOS**, or the **Web WASM PWA**.

### 3. Everyday Workflows & Optional Off-LAN Relay

```bash
# Run an agent in an isolated Git worktree and stream output
orbit run -p claude --worktree "Audit auth token rotation and add regression tests"

# Run Two-Stage Orbit Patrol PR review or verify the signed host audit chain
orbit review-pr
orbit audit verify

# Optional: Expose a zero-inbound-port blind relay (or use `orbit relay up --port 7878`)
orbit relay tunnel --port 7878 --allow-pubkey <YOUR_HOST_PUBKEY>
orbit use-relay <YOUR_RELAY_URL>

# Optional: Sync your encrypted host fleet across devices via GitHub Secret Gist
orbit login --mesh
```

See [deploy/README.md](deploy/README.md) for full self-hosted relay and firewall setup, or the [5-Minute Quickstart Guide](https://danielgaoyy.github.io/orbit/getting-started/quickstart/) for Personal Agent and IM setup.

---

## How It Works

```mermaid
flowchart TB
  Human["You · Desktop · Web PWA · iOS / Android / HarmonyOS · Slack / Discord / Feishu"]
  PA["Personal Agent (Global Coordinator)\nLive Fleet Context · Conditional Timers · 3-Tier Guardian"]
  E2EE["Noise_NKpsk0_25519_ChaChaPoly_SHA256\nHappy-Eyeballs Direct LAN / Tailscale / SSH or <6 MB Blind Relay"]

  H1["Mac Studio\nClaude Code · 1 ms LAN\norbit shim (detached)"]
  H2["linux-build-01\nCodex · Git Worktree\norbit shim (detached)"]
  H3["gpu-h100-cloud\nAntigravity · SSH + Relay\norbit shim (detached)"]
  H4["34+ ACP Agents\nShared BOARD.md · Worktrees\norbit shim (detached)"]

  Human <-->|"Intent & Tier-3 Approvals"| PA
  PA <--> E2EE
  E2EE <--> H1
  E2EE <--> H2
  E2EE <--> H3
  E2EE <--> H4
```

---

## Clients & Supported Platforms

All connection pooling, encryption, SQLite WAL caching, Markdown/GFM parsing, syntax highlighting, structured Git diffs, Mermaid/DOT diagram rendering, binary media streaming, and VT100 terminal grids live once in [`crates/orbit-client-core`](crates/orbit-client-core).

| Platform | Target Baseline | Stack & Bridge | Directory |
| --- | --- | --- | --- |
| **Desktop** | macOS (Apple Silicon), Linux (`x64`/`arm64`), Windows (`x64`/`arm64`) | Tauri v2 + React 19 + Base UI + CodeMirror 6 + xterm.js WebGL | [`apps/desktop`](apps/desktop) |
| **Web PWA** | Modern desktop & mobile browsers | React 19 + `orbit-client-wasm` (`Noise_NKpsk0` in WASM) | [`apps/web`](apps/web) |
| **iOS** | iOS `16.4+` | Swift + SwiftUI + Live Activity · Mozilla UniFFI | [`apps/ios`](apps/ios) |
| **Android** | Android 10+ (`API 29–36`) | Kotlin 2.1 + Jetpack Compose Material 3 · Mozilla UniFFI | [`apps/android`](apps/android) |
| **HarmonyOS** | HarmonyOS `7.0+` (`API 26`) | Stage Model + ArkTS + ArkUI V2 · `ohos-rs` N-API | [`apps/harmony`](apps/harmony) |
| **Host CLI** | macOS, Linux (`x64`/`arm64`), Windows (`x64`/`arm64`) | Single static Rust binary (`daemon` / `shim` / `relay` / CLI) | [`crates/orbit-cli`](crates/orbit-cli) |

---

## Building from Source

Requires Rust stable (Edition 2024) and Node.js 22+ (for Desktop / Web / Docs). See [CONTRIBUTING.md](CONTRIBUTING.md) for platform SDK prerequisites.

<details>
<summary>Show build commands for Rust Workspace, Desktop, Web PWA, Docs, and Mobile</summary>

```bash
# Rust workspace (format, strict clippy, full tests)
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
TMPDIR=/tmp cargo test --workspace -- --test-threads=4

# Desktop app (Tauri v2)
cd apps/desktop && npm ci && npm test
npm run tauri dev      # Local dev (auto-discovers 127.0.0.1:6868)
npm run tauri build    # Native installer (.dmg / .deb / .msi / .exe)

# Web WASM PWA
rustup target add wasm32-unknown-unknown
(cd apps/web && npm ci && npm run build)

# Bilingual documentation site (Astro Starlight + Pagefind)
(cd apps/docs && npm ci && npm run dev)

# Native mobile clients
./apps/ios/scripts/build-rust-xcframework.sh && (cd apps/ios && xcodegen generate)
./apps/android/scripts/build-rust-android.sh && (cd apps/android && gradle assembleDebug --no-daemon)
./apps/harmony/scripts/build-rust-ohos.sh
```

</details>

---

## Documentation & Community

- **User Guides**: [Orbit Documentation Site (EN / 中文)](https://danielgaoyy.github.io/orbit/) · [Self-Hosted Relay Guide](deploy/README.md) · [Getting Help](.github/SUPPORT.md)
- **Engineering & Security**: [ARCHITECTURE.md](ARCHITECTURE.md) · [SECURITY.md](SECURITY.md) · [Documentation Index](docs/README.md)
- **Contributing**: [CONTRIBUTING.md](CONTRIBUTING.md) · [CHANGELOG.md](CHANGELOG.md) · [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)

## License

Dual-licensed under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option.
