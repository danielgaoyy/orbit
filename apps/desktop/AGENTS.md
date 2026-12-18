# `apps/desktop/` Engineering Guidelines

In addition to [`../AGENTS.md`](../AGENTS.md), changes to the Desktop React frontend or Tauri Rust backend must satisfy:

0. **Platform Scope & Maintenance Freeze Policy** (see [`docs/architecture/apple-native-client-rfc.md`](../../docs/architecture/apple-native-client-rfc.md)):
   - `apps/desktop` (Tauri v2 + React) is in **low-frequency maintenance mode exclusively for Windows (`x64`/`arm64`) and Linux (`x64`/`arm64`)**, plus the mandatory Bridge macOS release that enforces the `LSMinimumSystemVersion` (`os_version >= 14.0`) and Apple Team-ID cutover gates in `src-tauri/src/updater.rs`.
   - New flagship macOS desktop UX, AppKit/SwiftUI craft, and `libghostty` terminal work belongs in [`apps/macos/`](../macos/AGENTS.md). Limit `apps/desktop/` edits to bug fixes, security updates, backend protocol compatibility, and Windows/Linux maintenance—never regress Windows/Linux tests or CI gates.

1. **React 19 `useSyncExternalStore` Selector Stability (Prevent Error `#185`)**:
   - Selectors passed to `useOrbitSelector` must return referentially stable values; never return fresh `.map()` / `.filter()` / `{ ... }` allocations directly inside a selector.
2. **Trilingual Localization (`en` / `zh-CN` / `ja`)**:
   - Keep default copy in restrained English (`src/lib/i18n/locales/en.ts`) and keep keys and placeholders 100% in sync across `zh-CN.ts` and `ja.ts` (enforced by `i18n.test.ts`).
3. **Tauri IPC & Mock Parity**:
   - When adding or modifying `#[tauri::command]` handlers, IPC event enums, or fallback versions in `src-tauri/src/`, update `src/lib/ipc/` (re-exported via `src/lib/orbit-ipc.ts`), `scripts/smoke-render.mjs`, and `scripts/capture-showcase-screenshots.mjs` mocks in the same change.
   - Verify handler registration parity with `node scripts/check-desktop-guards.mjs`.
4. **UI Primitives, Tokens & 13px Root Scaling**:
   - Follow [`docs/design/desktop-design-system.md`](../../docs/design/desktop-design-system.md) (Tailwind CSS v4 + Base UI `@base-ui/react` primitives in `src/components/ui/` + semantic CSS tokens). Reuse existing primitives (`Button`, `Input`, `Field`, `Dialog`, `DropdownMenu`, `IconButton`, `OrbitSpinner`, `settings-primitives.tsx`) rather than hand-rolling controls or hardcoding theme-breaking colors.
   - Desktop sets `html { font-size: 13px }`, so Tailwind `rem` classes scale off `13px`. Whenever the design system specifies exact pixels (the `15 / 13 / 11px` reading/UI/meta scale, control heights, alignments), use explicit `px` classes or calibrated semantic tokens.
5. **Parallel View Parity & Dock/ScrollArea Coupling**:
   - **Shared Stage primitives**: Keep turn spacing, step folding, subagent/peer rows, sticky scroll, and typography unified across `StreamStage`, `SubagentTab`, and `AgentStagePane` (`TurnStageSection`, `PeerMessageRow`, `StageActivityWave`).
   - **Dock/ScrollArea coupling**: Any change to bottom docks (`DecisionDock`, `ComposerPlanShelf`, `ComposerQueueStrip`, `OmniComposer`) must verify `ScrollArea` height compensation, sticky-bottom lock, `scrollTop` clamping, and outside-click dismissal bounds.
6. **Pre-Submit Verification**:
   ```bash
   node scripts/check-desktop-guards.mjs
   (cd apps/desktop && npx tsc -p tsconfig.app.json --noEmit && npm test && npm run build && npm run test:smoke)
   cargo fmt --manifest-path apps/desktop/src-tauri/Cargo.toml -- --check
   cargo clippy --manifest-path apps/desktop/src-tauri/Cargo.toml --all-targets -- -D warnings
   cargo test --manifest-path apps/desktop/src-tauri/Cargo.toml
   ```
