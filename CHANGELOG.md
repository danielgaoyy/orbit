# Changelog

All notable changes to Orbit are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and Orbit adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Prebuilt binaries and `SHA256SUMS.txt` manifests for every tag live on [GitHub Releases](https://github.com/danielgaoyy/orbit/releases).

---

## [Unreleased]

---

## [0.15.17] - 2026-12-13

### Fixed
- Scoped Personal Agent Briefing (`needs_you`, `missions`, `other_active`, `waiting`, and badge counts) strictly to the Conversation dimension across Rust Core, Desktop, Web, iOS, Android, and HarmonyOS—excluding internal `Subagent` sessions, clearing acknowledged Conversation errors on read/dismiss, and aligning Desktop tooltips and Android sidebar badges ([#229](https://github.com/danielgaoyy/orbit/pull/229)).
- Tightened HarmonyOS stage spacing, fixed the async status wave, and enabled direct-open image previews ([#227](https://github.com/danielgaoyy/orbit/pull/227)).

### Changed
- Unified repository technical documentation, architecture specs, and `AGENTS.md` guides in English, removing vendored third-party skill files and deduplicating showcase screenshots ([#228](https://github.com/danielgaoyy/orbit/pull/228)).
- Added automated broken-link, duplicate-heading, and single-line length checks to `scripts/check-docs-index.sh`, and synced `apps/docs/src/data/landing-copy.ts` into the 16-file release version check ([#228](https://github.com/danielgaoyy/orbit/pull/228)).

---

## [0.15.16] - 2026-12-12

### Added
- Zero-Base64 binary multimodal Range streaming (`ReadMediaRange`, `MediaBinaryFrame`, and local authenticated HTTP/1.1 `206 Partial Content` media server) for images, video, audio, and PDFs across Desktop, iOS, Android, and HarmonyOS ([#225](https://github.com/danielgaoyy/orbit/pull/225)).
- O(K) upward history pagination reusing unchanged suffix turns across Rust Core and all native clients ([#225](https://github.com/danielgaoyy/orbit/pull/225)).

## [0.15.15] - 2026-12-12

### Fixed
- Prevented a divide-by-zero panic in daemon session telemetry fallback ([#223](https://github.com/danielgaoyy/orbit/pull/223)).

## [0.15.14] - 2026-12-12

### Added
- External composer footer bar with branch switcher, session/token telemetry popovers, and remaining-quota balance indicators ([#221](https://github.com/danielgaoyy/orbit/pull/221)).
- Multi-thread `/btw` side questions with per-invocation tabs and isolated warm workers ([#221](https://github.com/danielgaoyy/orbit/pull/221)).

## [0.15.12] - 2026-12-11

### Changed
- Introduced the orthogonal session activity state machine (`AgentActivityState`, `ForegroundTurnPhase`, `AgentStatus::Waiting`) across protocol, providers, daemon, client core, and all UIs ([#217](https://github.com/danielgaoyy/orbit/pull/217)).

### Fixed
- Hardened multi-host file access, Plan shelf completion lifecycle, Usage layout responsiveness, and HarmonyOS drawer-swipe arbitration ([#216](https://github.com/danielgaoyy/orbit/pull/216)).

## [0.15.11] - 2026-12-11

### Changed
- Published gzipped CLI release assets and shrank compiled static binary footprint by ~45% ([#214](https://github.com/danielgaoyy/orbit/pull/214)).

### Fixed
- Hardened remote fleet self-upgrades, surfaced live auto-compaction indicators, and enabled mobile return-key send ([#213](https://github.com/danielgaoyy/orbit/pull/213), [#214](https://github.com/danielgaoyy/orbit/pull/214)).

## [0.15.7] - 2026-12-11

### Added
- One-click interactive OAuth multi-account login, inline account switching, and quota exhaustion failover recovery ([#204](https://github.com/danielgaoyy/orbit/pull/204)).

## [0.15.6] - 2026-12-11

### Added
- Orchestrator / Executor tier pins for 10-role task routing and hardened `/btw` activity-aware turn timeouts ([#202](https://github.com/danielgaoyy/orbit/pull/202)).

## [0.15.5] - 2026-12-11

### Added
- Closed-loop Mission Workspace Conflict Radar self-resolution with cross-platform Windows and mobile parity ([#198](https://github.com/danielgaoyy/orbit/pull/198)).
- Desktop-parity multi-host iOS Sidebar and Chrome-style TopBar session tabs ([#199](https://github.com/danielgaoyy/orbit/pull/199)).

## [0.15.4] - 2026-12-10

### Fixed
- Preserved settled subagent outcomes across idle runtime cleanup, added bounded subagent admission scheduling, and upgraded Barrier-First `wait` orchestration ([#196](https://github.com/danielgaoyy/orbit/pull/196)).

---

Earlier releases (`v0.1.0` – `v0.15.3`) are listed with full auto-generated notes on [GitHub Releases](https://github.com/danielgaoyy/orbit/releases).

[Unreleased]: https://github.com/danielgaoyy/orbit/compare/v0.15.16...HEAD
[0.15.16]: https://github.com/danielgaoyy/orbit/compare/v0.15.15...v0.15.16
[0.15.15]: https://github.com/danielgaoyy/orbit/compare/v0.15.14...v0.15.15
[0.15.14]: https://github.com/danielgaoyy/orbit/compare/v0.15.13...v0.15.14
[0.15.12]: https://github.com/danielgaoyy/orbit/compare/v0.15.11...v0.15.12
[0.15.11]: https://github.com/danielgaoyy/orbit/compare/v0.15.10...v0.15.11
[0.15.7]: https://github.com/danielgaoyy/orbit/compare/v0.15.6...v0.15.7
[0.15.6]: https://github.com/danielgaoyy/orbit/compare/v0.15.5...v0.15.6
[0.15.5]: https://github.com/danielgaoyy/orbit/compare/v0.15.4...v0.15.5
[0.15.4]: https://github.com/danielgaoyy/orbit/compare/v0.15.3...v0.15.4
