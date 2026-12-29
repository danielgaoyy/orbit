# `apps/harmony/` Engineering Guidelines

In addition to [`../AGENTS.md`](../AGENTS.md) and [`docs/architecture/client-bridge.md`](../../docs/architecture/client-bridge.md), changes to the HarmonyOS client must satisfy:

1. **Platform & N-API Contract**:
   - Target **HarmonyOS 7+ (API 26)** using Stage Model + ArkTS + ArkUI V2 (`@ComponentV2` / `@ObservedV2` / `@Trace`).
   - Build `liborbit_ohos.so` from `crates/orbit-ffi-ohos` and keep `entry/src/main/cpp/types/liborbit_ohos/index.d.ts` strictly synchronized with Contract v2 exports (verified by `bash scripts/check-ohos-dts-sync.sh --print-count`; never manually reorder `legacy_core_order` — use `--write` to append new exports).
   - Keep all `.rs` files under `crates/orbit-ffi-ohos/src/` `<= 600` lines, with zero `napi_ohos` imports inside `facade/`.
2. **Never Commit Local Signing Paths**:
   - DevEco Studio writes machine-local signing paths into `build-profile.json5`. Always inspect `git diff` before committing; CI strips signing configs via `scripts/strip-signing.py` per [`docs/engineering/release-signing.md`](../../docs/engineering/release-signing.md).
3. **No `<Web>` Inside Virtualized Lists**:
   - Never embed ArkWeb `<Web>` inside `List` / `Repeat` / Stage conversation rows or sidebar rows. Render Mermaid/Graphviz/SVG diagrams and 2D TeX/LaTeX Math blocks directly via zero-JSON binary `OVDL` v1 vector display lists (`compileDiagramOvdlBinary` / `compileMathOvdlBinary` -> native `CanvasRenderingContext2D` in `OrbitOvdlCanvasView.ets`, with `OrbitDiagramSvgCache` retained only as fallback), and mount the single lazy `OrbitWebviewHost` (`javaScriptAccess(false)`) only inside the full-screen Lightbox (`OrbitModalContentRouter`).
   - Route external web links through `OrbitExternalLinkLogic` + `openExternalLinkSmart` (AppLinking probe first, fallback to dedicated `OrbitExternalBrowserOverlay` with persisted cookies, isolated from `modalRoute` and `OrbitWebviewHost`).
   - Render inline images/video/audio with native ArkUI `Image` / `Video` streaming from loopback HTTP Range URLs (`resolveMediaUrlJson`), never `<Web>`.
4. **HarmonyOS Store & Modal Isolation**:
   - Side-panel views under `components/panel/` must read explicit `tab.*` fields (`hostId`, `agentId`, `cwd`, `path`, `workspaceId`, `terminalSlot`, `gitStaged`) and `scopeKey` — never global `selectedHostId` / `activeCwd`.
   - Scoped async actions on `OrbitHarmonyStore` return `OrbitScopedActionOutcome<T>` and must never write global toast/`lastError` directly; views guard late replies with `OrbitSettingsRequestGuard` or explicit `(hostId, epoch)` tokens.
   - Maintain single-modal serialization (`AdaptiveWorkspace` hosts one `bindSheet` + one full-screen Lightbox keyed by immutable `presentationId`) and single-stack 4-group Settings (`Navigation` + `NavPathStack`, never Sheet-inside-Sheet).
5. **Generated Resources & Performance Hooks**:
   - Regenerate trilingual resources via `node scripts/gen-harmony-strings.mjs` (`apps/harmony/i18n-keys.txt` + `apps/harmony/i18n-harmony-only.json`) and static subagent avatars via `node scripts/gen-harmony-avatars.mjs`.
   - For stage replay benchmarks, build with `--features perf-hooks` (`debugReplayStageDeltasJson` + `scripts/perf/fixtures/stream-500.json`).
6. **Local Hvigor JBR Environment (macOS without global JDK)**:
   ```bash
   export DEVECO="/Applications/DevEco-Studio.app/Contents"
   export JAVA_HOME="${JAVA_HOME:-$DEVECO/jbr/Contents/Home}"
   export DEVECO_SDK_HOME="$DEVECO/sdk"
   export OHOS_NDK_HOME="$DEVECO_SDK_HOME/default/openharmony"
   export PATH="$JAVA_HOME/bin:$DEVECO/tools/ohpm/bin:$DEVECO/tools/node/bin:$DEVECO/sdk/default/openharmony/toolchains:$PATH"
   ```
7. **Verification Checklist**:
   ```bash
   bash scripts/check-ohos-dts-sync.sh --print-count
   cargo run -p orbit-ffi-ohos --bin export_dto_fixtures -- --check
   node scripts/check-harmony-dto-contract.mjs
   node scripts/gen-harmony-strings.mjs --check
   bash scripts/check-harmony-i18n.sh
   node scripts/gen-harmony-avatars.mjs --check
   bash scripts/sync-bindings.sh --check
   node scripts/check-mobile-guards.mjs
   ./apps/harmony/scripts/build-rust-ohos.sh
   (cd apps/harmony && hvigorw assembleHap --mode module -p module=entry@default -p product=default -p buildMode=debug --no-daemon --no-incremental)
   (cd apps/harmony && hvigorw assembleHap --mode module -p module=entry@ohosTest -p product=default -p buildMode=debug --no-daemon --no-incremental)
   ```
