# `apps/` Engineering Guidelines (Shared Client Rules)

Applies to `apps/desktop`, `apps/web`, `apps/ios`, `apps/android`, and `apps/harmony`. For `apps/docs/` (bilingual Astro Starlight site), follow [`apps/docs/README.md`](docs/README.md).

1. **Design & Motion Standards**:
   - Before adding or modifying any view, layout, token, modal, or interaction under `apps/`, read [`docs/design/README.md`](../docs/design/README.md) and [`docs/design/desktop-design-system.md`](../docs/design/desktop-design-system.md).
2. **Thin-UI Boundary** (see [`docs/architecture/client-bridge.md`](../docs/architecture/client-bridge.md)):
   - Clients own rendering, platform lifecycle/permissions, local composer drafts, file/media pickers, and GPU transitions only.
   - Never reimplement sidebar tree grouping, incremental stage folding, model/slash/mention ranking, transport route racing, or security/encryption logic in TypeScript, Swift, Kotlin, or ArkTS — consume `orbit-client-core` contracts and synchronize bindings per each platform's `AGENTS.md`.
3. **Multi-Host Scoping & Anti-Bleed Async Discipline**:
   - Scope all UI state, caches, side panels, and actions explicitly by `(host_id, agent_id)` or `host_id`; never introduce single-host global assumptions or read global active host/cwd inside scoped subviews.
   - Guard scoped async writes and error reporting with request-scope/epoch checks so late replies from host A never overwrite host B or pollute global toasts/`lastError`.
   - Never `.trim()` non-blank POSIX `cwd` or file paths — validate emptiness with length checks after trimming only so trailing spaces are preserved end-to-end.
4. **Cross-View & Cross-Client Parity (Features & Fixes)**:
   - When adding a feature or fixing a defect, inspect sibling views (Main Stage, Subagent/Peer views, Side Panel, Settings) and note cross-platform contract impact across Desktop, Web, iOS, Android, and HarmonyOS.
   - Preserve shared UX contracts across clients: multi-host sidebar with explicit host-scoped actions, single-row top session tabs, full-screen 4-group Settings with trilingual search, single-detent tool drawer, flattened virtualized Stage rows, read-only chunked File Preview (with viewport syntax highlighting), and two-step native-first external link routing (OAuth in system browser).
   - `apps/web/` is a thin Vite + `orbit-client-wasm` shell sharing Desktop React components — keep browser-safe guards intact whenever modifying shared Desktop UI or transport calls.
5. **Trilingual Localization & Generated Assets**:
   - Keep `en`, `zh-CN`, and `ja` localization keys and placeholders 100% synchronized.
   - Never hand-edit generated FFI bindings, icon drawables, string tables, or static subagent avatars — regenerate them via the repo scripts (`sync-bindings.sh`, `gen-*.mjs`) and run `node scripts/check-desktop-guards.mjs` or `node scripts/check-mobile-guards.mjs` before finishing.
