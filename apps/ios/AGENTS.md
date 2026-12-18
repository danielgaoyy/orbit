# `apps/ios/` Engineering Guidelines

In addition to [`../AGENTS.md`](../AGENTS.md) and [`docs/architecture/client-bridge.md`](../../docs/architecture/client-bridge.md), changes to the iOS client must satisfy:

1. **UniFFI Binding Sync**: When changing exposed interfaces or DTOs in `crates/orbit-client-core` or `crates/orbit-ffi-uniffi`, run `bash scripts/sync-bindings.sh` to refresh `apps/apple/Packages/OrbitAppleKit/Sources/{OrbitCoreFFI,orbit_ffi_uniffiFFI/include}` (shared across iOS 17+ and macOS 14+).
2. **XcodeGen Project Management**: `project.yml` is the source of truth for the Xcode project. After adding/removing Swift files or changing `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`, run `cd apps/ios && xcodegen generate`; never hand-edit generated `.pbxproj` files.
3. **Storage Protection & Signing**:
   - Configure database and sidecar paths through `OrbitStorageProtection` (`prepareProtectedDatabaseURL`) to preserve backup exclusion and file protection classes.
   - Follow [`docs/engineering/release-signing.md`](../../docs/engineering/release-signing.md) for TestFlight CI; never commit Apple certificates, provisioning profiles, or API keys.
4. **iOS-Specific UI & Store Guardrails**:
   - **SwiftUI `List` / `.equatable()` pitfall**: Place `listRow*` modifiers and `.swipeActions` **outside** `.equatable()` so `EquatableView` never swallows row styles or swipe gestures. Keep collapsed Curated Workspaces routed through `WorkspaceSessionDirectorySheet`.
   - **Navigation, Preview & Links**: Use `.fullScreenCover` for Settings, `.large`-only detent for the tool drawer, `openNonce`-keyed 160-line viewport highlighting for File Preview, and `OrbitExternalLinkRouter` (universal links first, fallback to top-VC `SFSafariViewController`, OAuth in system browser).
   - **Store & Assets**: Keep UniFFI parity extensions in `Sources/Store/OrbitIosStore+HarmonyParity.swift` guarded by `OrbitHostRequestScope` / `OrbitScopedOutcome`, and regenerate static subagent portraits via `node scripts/gen-mobile-avatars.mjs`.
5. **Local Verification (macOS arm64 Simulator)**:
   ```bash
   bash scripts/sync-bindings.sh --check
   node scripts/gen-mobile-avatars.mjs --check
   node scripts/check-mobile-guards.mjs
   swift test --package-path apps/apple/Packages/OrbitAppleKit
   ./apps/ios/scripts/build-rust-xcframework.sh
   cd apps/ios && xcodegen generate
   xcodebuild -project OrbitMobile.xcodeproj -scheme OrbitMobile -configuration Debug \
     -destination "platform=iOS Simulator,id=<SIM_ID>" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
     -only-testing:OrbitMobileLogicTests CODE_SIGN_ALLOWED=NO test
   ```
