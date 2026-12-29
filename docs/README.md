# Orbit Documentation Index

Authoritative documentation map and source-of-truth registry for the Orbit repository.

CI enforces documentation hygiene via [`scripts/check-docs-index.sh`](../scripts/check-docs-index.sh): every governed markdown file must be registered here, every relative link must resolve, root [`AGENTS.md`](../AGENTS.md) must stay slim (`<= 140` lines / `8192` bytes), numbered headings must not duplicate, and no single line may exceed `4096` bytes.

## Governance Rules

1. **Single source of truth**: Each topic has one authoritative document below; other documents link to it rather than copying rules.
2. **Code and docs evolve together**: Any PR changing wire protocols, FFI/IPC contracts, design tokens, security boundaries, or CI gates updates the matching document in the same PR.
3. **Keep prose readable**: Architecture specs document invariants, contracts, and data flows — keep micro-level implementation details in code comments and tests.

---

## 1. Repository Root (Open-Source & Overview)

| Path | Scope | Source of Truth |
| --- | --- | --- |
| [`README.md`](../README.md) | Project overview | English project overview, quick start, and source build guide |
| [`README.zh-CN.md`](../README.zh-CN.md) | Project overview (zh-CN) | Simplified Chinese mirror of `README.md` |
| [`ARCHITECTURE.md`](../ARCHITECTURE.md) | `crates/**`, `apps/**` | High-level system architecture, process isolation, and crate/app topology |
| [`CONTRIBUTING.md`](../CONTRIBUTING.md) | `**` | Contributor prerequisites, redlines, verification commands, and PR guidelines |
| [`SECURITY.md`](../SECURITY.md) | Security policy | Supported versions, vulnerability disclosure process, and security summary |
| [`CODE_OF_CONDUCT.md`](../CODE_OF_CONDUCT.md) | Community | Contributor Covenant v2.1 community standards |
| [`CHANGELOG.md`](../CHANGELOG.md) | Releases | Release stream highlights and link to GitHub Releases |
| [`AGENTS.md`](../AGENTS.md) | `**` | Slim AI-contributor guardrails, redlines, and doc routing table |

---

## 2. Architecture Specifications (`docs/architecture/`)

| Path | Scope | Source of Truth |
| --- | --- | --- |
| [`docs/README.md`](README.md) | `**/*.md` | Authoritative documentation map and governance rules |
| [`docs/architecture/daemon-and-shim.md`](architecture/daemon-and-shim.md) | `crates/orbit-{daemon,shim,protocol,store,relay-transport}/**` | Shim isolation, delivery/reattach ledgers, frame attribution, activity state SSOT, finish and wait settlement, creation retries, provider timeline retention and catchup cursors, pagination, media Range streaming, fleet mesh and peer RPC lifetimes, memory, voice, push, and observability, supervised Quick Tunnel recovery and paired address publication |
| [`docs/architecture/providers-and-routing.md`](architecture/providers-and-routing.md) | `crates/orbit-providers/**`, `crates/orbit-daemon/src/{goals,side_session,task_router,account_slots,account_login}.rs` | Provider drivers, Codex native subagents, ACP engine, managed Codex and Antigravity packages, remote CLI sign-in, Hermes and CLI updates, non-destructive steer, permission parity, `/goal`, warm `/btw` sandbox and parent context sync, 10-role task routing, isolated OAuth verification, and multi-account failover |
| [`docs/architecture/client-bridge.md`](architecture/client-bridge.md) | `crates/orbit-client-core/**`, `crates/orbit-ffi-*/**`, `apps/**` | Client Bridge Protocol v2 and shared timeline projection, including provider subagent paging and reconnection, mid-turn steering, confirmed schedule creation, and feature-gated `desktop-ffi` Apple desktop parity across UniFFI (macOS/iOS/Android) and HarmonyOS N-API |
| [`docs/architecture/apple-native-client-rfc.md`](architecture/apple-native-client-rfc.md) | `crates/orbit-ffi-uniffi/**`, `apps/{apple,macos,ios}/**` | RFC for macOS 14+ AppKit/SwiftUI/`libghostty` native flagship, shared `OrbitAppleKit` SPM architecture, iOS 17+ / iPhone Duo foldable support, UniFFI desktop parity, and `apps/web` retirement |
| [`docs/architecture/native-v3-convergence-rfc.md`](architecture/native-v3-convergence-rfc.md) | `crates/orbit-{engine,ffi-c,ffi-jni,ffi-ohos,syntax,os-ipc}/**`, `apps/{apple,macos,ios,android,harmony}/**` | RFC for Orbit Native v3 full-native convergence and zero-copy Arena C-ABI architecture across macOS Native Desktop, Linux Static CLI, iOS, Android, and HarmonyOS NEXT (retiring Tauri `apps/desktop`, Windows support, and UniFFI) |
| [`docs/architecture/workspace-collab.md`](architecture/workspace-collab.md) | `crates/orbit-{daemon,store}/**` | Parallel Mission Workspaces, worktree handoff, shared `BOARD.md` CAS, conflict radar, handle aliases, and barrier orchestration |
| [`docs/architecture/cloud-sync.md`](architecture/cloud-sync.md) | `crates/orbit-client-core/src/cloud_sync.rs`, `services/cloud-sync-worker/**`, `crates/orbit-crypto/**` | Orbit Cloud Sync (Cloudflare Workers + D1) 1-click GitHub/Google OAuth, E2EE vault, Instant Unlock, Device Link v2 QR, and dual-path UI preference sync, conditional encrypted relay rotation and account-independent paired route discovery |
| [`docs/architecture/security-architecture.md`](architecture/security-architecture.md) | `crates/orbit-{crypto,relay,daemon,shim}/**` | Threat boundaries, Noise E2EE, Scoped Mesh Tokens, OS kernel sandboxes, `/btw` isolation, egress proxy, audit chain, and voice/account security, Quick Tunnel admission and macOS provider root protection |
| [`docs/architecture/plugins.md`](architecture/plugins.md) | `crates/orbit-{protocol,daemon,cli}/**`, `examples/plugins/**` | Sandboxed `wasmi` WASM plugin ABI (`orbit_abi_v1`), capability bounds, MCP bridge, and declarative UI |

---

## 3. Design System & UX (`docs/design/`)

| Path | Scope | Source of Truth |
| --- | --- | --- |
| [`docs/design/README.md`](design/README.md) | `apps/**` | Cross-platform UX principles, seven motion standards, and UI verification workflow |
| [`docs/design/desktop-design-system.md`](design/desktop-design-system.md) | `apps/macos/**`, `apps/apple/**` | *Orbital Quiet Precision* color tokens, typography scale, motion tokens, primitives, spatial contracts, fleet update controls, and conversation scroll behavior |
| [`docs/design/side-panel.md`](design/side-panel.md) | `apps/macos/**` | Desktop per-session right side panel scoping, auto-open policy, width clamping, persistence, and `/btw` tab |
| [`docs/design/brand.md`](design/brand.md) | `docs/assets/brand/**`, `scripts/brand/**`, app icons | "Sliced O" brand mark, SVG sources, icon regeneration pipeline, and macOS menu bar template rules |

---

## 4. Engineering, CI & Release (`docs/engineering/` & `deploy/`)

| Path | Scope | Source of Truth |
| --- | --- | --- |
| [`docs/engineering/release-workflow.md`](engineering/release-workflow.md) | `.github/**`, release version files | PR-first workflow, branch protection, 10-file version bump checklist, macOS native packaging, tagging, and yank recovery |
| [`docs/engineering/release-signing.md`](engineering/release-signing.md) | `.github/workflows/{release,testflight}.yml`, `scripts/package-macos-native.sh` | Optional CI signing & notarization setup for macOS Developer ID, iOS TestFlight, Android APK, and HarmonyOS HAP |
| [`docs/engineering/testing-and-ci.md`](engineering/testing-and-ci.md) | `.github/workflows/**`, `crates/orbit-cli/tests/**` | CI/Release parallel matrix, E2E pitfall regressions, Apple macOS/iOS native gates, Android/HarmonyOS gates, and docs showcase verification |
| [`docs/engineering/refactor/HANDOFF.zh-CN.md`](engineering/refactor/HANDOFF.zh-CN.md) | `refactor/orbit-slimdown` | Temporary branch handoff and verification status |
| [`docs/engineering/refactor/PLAN.zh-CN.md`](engineering/refactor/PLAN.zh-CN.md) | `refactor/orbit-slimdown` | Refactor scope, sequence, and acceptance criteria |
| [`docs/engineering/refactor/PROGRESS.zh-CN.md`](engineering/refactor/PROGRESS.zh-CN.md) | `refactor/orbit-slimdown` | Review ledger, [coverage calculator](engineering/refactor/coverage.py), per-batch tests and [Linux samples](engineering/refactor/evidence/) |
| [`deploy/README.md`](../deploy/README.md) | `deploy/**`, `crates/orbit-relay/**` | Self-hosted zero-knowledge Relay (Cloudflare Tunnel / TCP) and host service setup |

---

## 5. Scoped Directory Guides (`**/AGENTS.md`)

| Path | Scope | Source of Truth |
| --- | --- | --- |
| [`crates/AGENTS.md`](../crates/AGENTS.md) | `crates/**` | Rust workspace lints, compatibility rules, and local verification chain |
| [`assets/AGENTS.md`](../assets/AGENTS.md) | `assets/**` | Canonical language-neutral JSON/SVG avatars, trilingual i18n, and filled-outline Lucide icons |
| [`apps/AGENTS.md`](../apps/AGENTS.md) | `apps/**` | Cross-client Thin-UI boundaries, multi-host scoping, and shared design requirements |
| [`apps/macos/AGENTS.md`](../apps/macos/AGENTS.md) | `apps/macos/**` | Native macOS 14+ AppKit/SwiftUI flagship, `OrbitApp` sidecar isolation, 120Hz Stage, and XcodeGen checks |
| [`apps/ios/AGENTS.md`](../apps/ios/AGENTS.md) | `apps/ios/**` | SwiftUI UniFFI sync, XcodeGen project management, storage protection, and Simulator tests |
| [`apps/android/AGENTS.md`](../apps/android/AGENTS.md) | `apps/android/**` | Kotlin/Compose SDK baseline, UniFFI JNI build, generated icons/avatars, and Gradle checks |
| [`apps/harmony/AGENTS.md`](../apps/harmony/AGENTS.md) | `apps/harmony/**` | HarmonyOS 7+ (API 26) ArkUI V2 guardrails, N-API/DTO/i18n verification, and Hvigor build |
| [`.github/AGENTS.md`](../.github/AGENTS.md) | `.github/**` | Required CI status-check lockstep with branch protection and release dependency invariants |

---

## 6. Website & Plugin Examples

| Path | Scope | Source of Truth |
| --- | --- | --- |
| [`apps/docs/README.md`](../apps/docs/README.md) | `apps/docs/**` | Bilingual Astro Starlight documentation site build, asset sync, and GitHub Pages deployment |
| [`examples/plugins/pr-dashboard/README.md`](../examples/plugins/pr-dashboard/README.md) | `examples/plugins/pr-dashboard/**` | Example WASM plugin fetching GitHub PRs/issues into a side panel tab |
| [`examples/plugins/project-health/README.md`](../examples/plugins/project-health/README.md) | `examples/plugins/project-health/**` | Example WASM plugin checking workspace manifest files into a stage card |

> **Runtime Note**: `crates/orbit-daemon/skills/*/SKILL.md` contains bundled runtime agent prompt templates distributed inside `orbit-daemon` and is intentionally excluded from repository engineering documentation governance.
