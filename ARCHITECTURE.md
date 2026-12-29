# Orbit Architecture

This document provides the high-level mental map of the Orbit codebase for contributors — what components exist, how data flows between them, which invariants never break, and **where to start reading** for common changes.

Detailed subsystem contracts live in [`docs/README.md`](docs/README.md).

---

## 1. Bird's-Eye View

Orbit separates **long-lived agent execution** from **daemon orchestration** and **client rendering** across three runtime boundaries:

```mermaid
flowchart LR
  UI["Thin Native UIs\nmacOS / iOS / Android / HarmonyOS"]
  Core["orbit-client-core\nMVU State · Connection Pool · SQLite Replica · Diff / Markdown / VT100"]
  Net["Direct WS / SSH / Noise_NKpsk0 Relay / Peer-Bridge"]
  Daemon["orbit-daemon\nHTTP/WS · Personal Agent · IM · Sandbox · LSP · Git · WASM Plugins"]
  Prov["orbit-providers\nClaude · Codex · Antigravity · Pi · 34+ ACP"]
  Shim["orbit-shim (detached setsid)\nUnix Socket · PTY · Egress Proxy · Write/Resp Ledgers"]
  CLI["AI CLI / Shell Child Process"]

  UI <-->|"UniFFI / C-ABI / N-API"| Core
  Core <--> Net
  Net <--> Daemon
  Daemon <--> Prov
  Prov <-->|"$ORBIT_HOME/shims/*.sock"| Shim
  Shim <--> CLI
```

### End-to-End Prompt & Delta Lifecycle

1. A client submits a prompt through its thin bridge (`UniFFI`, `C-ABI`, or `N-API`) into `OrbitAppCore`.
2. `OrbitAppCore` routes the `WireMessage` over the lowest-latency healthy transport (direct loopback/LAN WS, SSH forward, blind `orbit relay`, or multi-hop Peer-Bridge) encrypted with `Noise_NKpsk0_25519_ChaChaPoly_SHA256`.
3. `orbit-daemon` validates caller authority, persists the event into SQLite WAL (`orbit-store`), and dispatches to the active driver in `orbit-providers`.
4. The provider writes to the detached `orbit shim` over `$ORBIT_HOME/shims/<id>.sock`, receiving confirmed stdin ACKs and sequenced output frames.
5. Streaming events broadcast back to connected clients; `OrbitClientCore` coalesces bursts in its local SQLite replica and emits lightweight `CoreNotification` invalidations so UIs pull only changed turn deltas (`Pull-on-Notify`).

---

## 2. Core Architectural Invariants (What Never Breaks)

1. **Multi-Host Fleet First**: Clients never assume one backend. Every host has a distinct `HostId` and static X25519 public key; `orbit-client-core` tracks concurrent connection pools and independent `(HostId, CursorSeq)` cursors.
2. **Zero-Downtime Shim Isolation**: `orbit daemon` never spawns coding-agent CLIs or interactive PTYs as direct children. Workloads live inside `setsid` `orbit shim` processes so upgrading or restarting `orbit daemon` keeps sessions alive.
3. **Shared Pure-Rust Core + Thin Native UIs**: Domain logic (sidebar tree, stage folding, diff/Markdown/diagram rendering, VT100 emulation, encryption, SQLite replica) lives strictly in `orbit-client-core`. Native UIs own rendering, platform lifecycle, haptics, and transient UI state only.
4. **Zero-Knowledge & Loopback-by-Default Security**: The daemon binds `127.0.0.1:6868` with persisted pairing credentials and strict `Origin` checks. `orbit relay` forwards strictly opaque ciphertext and never sees plaintext. Secrets are never passed via `argv`.
5. **Single Static Binary & Memory Safety**: `crates/orbit-cli` bundles every host role with zero Node.js or Python runtime dependencies. The Rust workspace enforces `unsafe_code = "deny"` and avoids `.unwrap()` in production paths.

---

## 3. Code Map & Crate Layering (17 Crates + 5 Apps)

Crates are organized in strict dependency layers (higher layers may depend on lower layers, never the reverse):

```text
Layer 0 (Shared Contracts, Crypto, Zero-Alloc Syntax & OS IPC)
├── crates/orbit-protocol/        # Compact WireMessage (<=160B), state enums, Zstd framing, ORBIT_GITHUB_REPO
├── crates/orbit-crypto/          # Noise_NKpsk0 E2EE, Relay PoP, pairing credentials, Cloud Vault AES-GCM
├── crates/orbit-syntax/          # Zero-alloc UTF-8/UTF-16 incremental syntax, streaming Markdown & OVDL v1 vector engine
└── crates/orbit-os-ipc/          # 1-RTT pairing_secret HMAC-authenticated local Unix Domain Socket binary IPC

Layer 1 (Storage, Process Host, C-ABI Slab & Transport)
├── crates/orbit-store/           # Embedded SQLite WAL (WriteConn + 4-conn ReadPool), FTS5 memory, audit chain
├── crates/orbit-shim/            # Detached setsid process host, PTYs, OS sandbox launchers, write/resp ledgers
├── crates/orbit-ffi-c/           # 32B/64B binary C-ABI, elastic 32-page/Jumbo/BlobRef slab, dual-lane MPSC + Eventcount
└── crates/orbit-relay-transport/ # Shared Relay and parallel ssh+relay tunnel client transport

Layer 2 (Host Runtime & Shared Client Brain)
├── crates/orbit-providers/       # Native drivers (Claude, Codex, Antigravity, Pi) + 34+ universal ACP engine
├── crates/orbit-daemon/          # Host daemon: WS/HTTP, Personal Agent, IM long-conn, LSP, Git, WASM plugins
├── crates/orbit-relay/           # < 6 MB zero-knowledge blind E2EE relay with allowlist & SIGHUP reload
└── crates/orbit-client-core/     # Pure-Rust client MVU core, multi-host pool, stage/sidebar/render, media server
└── crates/orbit-engine/          # Headless v3 client engine, generation-scoped interner, golden conformance suites

Layer 3 (Hot/Cold Bifurcated Client Bridges & Static CLI)
├── crates/orbit-ffi-jni/         # Android @FastNative JNI hot-path bridge (stationary DirectByteBuffer, OVDL v1, syntax)
├── crates/orbit-ffi-uniffi/      # Mozilla UniFFI cold control-plane bindings for Apple (desktop-ffi) and Android
├── crates/orbit-uniffi-bindgen/  # Standalone UniFFI CLI binding generator
├── crates/orbit-ffi-ohos/        # HarmonyOS 7+ N-API binary hot-path (OVDL v1, Fenwick, detach guard) + control facade
└── crates/orbit-cli/             # Single static multi-role executable (`orbit`)

Client Applications & Website
├── apps/apple/                   # Shared Apple SwiftPM package (`OrbitAppleKit`: Logic, CoreFFI, Design, Core)
├── apps/macos/                   # macOS 14.0+ Apple Silicon (Native AppKit + SwiftUI + Metal terminal)
├── apps/ios/                     # iOS 17.0+ / iPadOS / iPhone Duo (Swift + SwiftUI + Live Activity)
├── apps/android/                 # Android 10+ / API 29-36 (Kotlin 2.1 + Jetpack Compose Material 3)
├── apps/harmony/                 # HarmonyOS NEXT 7+ / API 26 (Stage Model + ArkTS + ArkUI V2)
└── apps/docs/                    # Bilingual Astro Starlight showcase & documentation site
```

---

## 4. Where to Start (Contributor Entry Points)

If you want to change a specific area, start here:

| Goal | Start Reading Here |
| --- | --- |
| Add or change a CLI subcommand | `crates/orbit-cli/src/main.rs` + `crates/orbit-cli/src/cli/` |
| Add a wire protocol message or state field | `crates/orbit-protocol/src/wire.rs` + `crates/orbit-daemon/src/server/` |
| Change daemon session lifecycle, Git, LSP, or sandbox | `crates/orbit-daemon/src/manager/`, `git.rs`, `lsp.rs`, `guardian.rs` |
| Integrate or fix a coding-agent provider / ACP agent | `crates/orbit-providers/src/` (`claude.rs`, `codex.rs`, `antigravity/`, `pi.rs`, `acp/`) |
| Change shared sidebar, stage folding, diffs, or media streaming | `crates/orbit-client-core/src/` (`sidebar.rs`, `stage/`, `render/`, `media_server.rs`) |
| Expose a new method across Desktop and Mobile | `crates/orbit-client-core/src/contract.rs` → `crates/orbit-ffi-uniffi/`, `crates/orbit-ffi-ohos/src/{facade,napi}/` |
| Modify macOS Desktop UI tokens, layout, or components | `apps/macos/Sources/`, `apps/apple/Packages/OrbitAppleKit/`, [`docs/design/desktop-design-system.md`](docs/design/desktop-design-system.md) |
| Write a sandboxed WASM plugin | [`docs/architecture/plugins.md`](docs/architecture/plugins.md) + `examples/plugins/` |

---

## 5. Deep-Dive Specifications

- **Documentation Index**: [`docs/README.md`](docs/README.md)
- **Daemon, Shim & Fleet Transport**: [`docs/architecture/daemon-and-shim.md`](docs/architecture/daemon-and-shim.md)
- **Provider Drivers, `/btw` & Task Routing**: [`docs/architecture/providers-and-routing.md`](docs/architecture/providers-and-routing.md)
- **Client Bridge Protocol v2**: [`docs/architecture/client-bridge.md`](docs/architecture/client-bridge.md)
- **Mission Workspaces & Collaboration**: [`docs/architecture/workspace-collab.md`](docs/architecture/workspace-collab.md)
- **Zero-Server Cloud Sync**: [`docs/architecture/cloud-sync.md`](docs/architecture/cloud-sync.md)
- **Security Architecture & Threat Boundaries**: [`SECURITY.md`](SECURITY.md) · [`docs/architecture/security-architecture.md`](docs/architecture/security-architecture.md)
- **WASM Plugin SDK**: [`docs/architecture/plugins.md`](docs/architecture/plugins.md)
