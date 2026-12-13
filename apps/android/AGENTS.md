# `apps/android/` Engineering Guidelines

In addition to [`../AGENTS.md`](../AGENTS.md) and [`docs/architecture/client-bridge.md`](../../docs/architecture/client-bridge.md), changes to the Android client must satisfy:

1. **SDK Baseline & Contract v2**: Stay aligned with `app/build.gradle.kts` (`minSdk 29`, `targetSdk 36`), Kotlin 2.1, and Jetpack Compose Material 3, consuming all domain state through UniFFI Contract v2.
2. **UniFFI Bindings & JNI Build**: After modifying `crates/orbit-client-core` or `crates/orbit-ffi-uniffi` DTOs, run `bash scripts/sync-bindings.sh` and `./apps/android/scripts/build-rust-android.sh` to refresh Kotlin bindings and JNI `.so` libraries.
3. **Versioning**: Keep `versionCode` and `versionName` in `app/build.gradle.kts` aligned via [`docs/engineering/release-workflow.md`](../../docs/engineering/release-workflow.md).
4. **Android-Specific UI, Asset & Store Guardrails**:
   - **Navigation, Sheets & Links**: Keep `(hostId, agentId)`-deduplicated Pinned rows, `PullToRefreshBox` in Settings, single-stage modal bottom sheets (`skipPartiallyExpanded = true`), `openNonce`-keyed 160-line viewport highlighting in File Preview, and `OrbitExternalLinkRouter` (API 30+ `FLAG_ACTIVITY_REQUIRE_NON_BROWSER` native probe first, fallback to Chrome Custom Tabs, OAuth in system browser).
   - **Generated Assets**: Keep Lucide VectorDrawables (`ic_lucide_*.xml` + `OrbitLucideIcons.kt`) and 24 static subagent portraits (`orbit_avatar_*.xml` + `OrbitSubagentAvatar.kt`) synchronized via `node scripts/gen-android-lucide-icons.mjs` and `node scripts/gen-mobile-avatars.mjs`.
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
