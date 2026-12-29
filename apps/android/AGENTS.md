# `apps/android/` Engineering Guidelines

In addition to [`../AGENTS.md`](../AGENTS.md) and [`docs/architecture/client-bridge.md`](../../docs/architecture/client-bridge.md), changes to the Android client must satisfy:

1. **SDK Baseline & Hot/Cold FFI Bifurcation**: Stay aligned with `app/build.gradle.kts` (`minSdk 29`, `targetSdk 36`), Kotlin 2.1, Jetpack Compose Material 3, and `RecyclerView`/`PrecomputedTextCompat`:
   - **30–120Hz Hot Data & Vector Plane (`crates/orbit-ffi-jni`, `liborbit_ffi_jni.so`)**: Registered via `JNI_OnLoad` + `RegisterNatives` exclusively with `@FastNative` (never `@CriticalNative` on `minSdk 29`), using a stationary thread-bound `DirectByteBuffer` exchange slot (`OrbitFastJniBridge.kt`) and direct `android.graphics.Canvas` replay of `OVDL` v1 vector display lists (`OrbitOvdlCanvas.kt`, zero offscreen `WebView` for diagrams/2D TeX math).
   - **Cold Control Plane (`crates/orbit-ffi-uniffi`, `liborbit_ffi_uniffi.so`)**: Consumes low-frequency domain CRUD, pairing, Cloud Sync, Git, and Settings state through UniFFI Contract v2.
2. **JNI Build & 16KB ELF Alignment**: After modifying `crates/orbit-ffi-jni`, `crates/orbit-client-core`, or `crates/orbit-ffi-uniffi`, run `bash scripts/sync-bindings.sh` and `./apps/android/scripts/build-rust-android.sh` to refresh both 16KB-aligned `.so` libraries (`liborbit_ffi_jni.so` + `liborbit_ffi_uniffi.so`).
3. **Versioning**: Keep `versionCode` and `versionName` in `app/build.gradle.kts` aligned via [`docs/engineering/release-workflow.md`](../../docs/engineering/release-workflow.md).
4. **Android-Specific UI, Asset & Store Guardrails**:
   - **Navigation, Sheets & Links**: Keep `(hostId, agentId)`-deduplicated Pinned rows, `PullToRefreshBox` in Settings, single-stage modal bottom sheets (`skipPartiallyExpanded = true`), `openNonce`-keyed 160-line viewport highlighting in File Preview, and `OrbitExternalLinkRouter` (API 30+ `FLAG_ACTIVITY_REQUIRE_NON_BROWSER` native probe first, fallback to Chrome Custom Tabs, OAuth in system browser).
   - **Generated Assets**: Keep Lucide VectorDrawables (`ic_lucide_*.xml` + `OrbitLucideIcons.kt`, generated from `assets/icons/lucide/`) and 24 static subagent portraits (`orbit_avatar_*.xml` + `OrbitSubagentAvatar.kt`, generated from `assets/avatars/`) synchronized via `node scripts/gen-android-lucide-icons.mjs` and `node scripts/gen-mobile-avatars.mjs`.
   - **Store Scope**: Keep UniFFI parity extensions in `store/OrbitAndroidStoreParity.kt` guarded by `OrbitHostRequestScope` / `OrbitScopedOutcome`.
5. **Local Verification**:
   ```bash
   bash scripts/sync-bindings.sh --check
   node scripts/gen-android-lucide-icons.mjs --check
   node scripts/gen-mobile-avatars.mjs --check
   node scripts/check-mobile-guards.mjs
   ./apps/android/scripts/build-rust-android.sh
   cd apps/android && gradle testDebugUnitTest lintDebug assembleDebug --no-daemon
   ```
