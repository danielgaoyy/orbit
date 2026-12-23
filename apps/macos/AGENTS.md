# apps/macos/AGENTS.md — Native macOS Flagship Client Guardrails

Scoped engineering contract for the native macOS 14+ (`arm64`) Orbit desktop flagship (`apps/macos/`). Authoritative architecture lives in [`docs/architecture/apple-native-client-rfc.md`](../../docs/architecture/apple-native-client-rfc.md).

## 1. Platform & Binary Invariants

1. **Deployment Baseline**: macOS 14.0+ (Sonoma), Apple Silicon (`arm64`) only, Hardened Runtime (`com.apple.security.app-sandbox = false` so local daemon/shim/PTY and user workspaces operate cleanly).
2. **Executable Name vs Bundled CLI Sidecar**: The GUI binary MUST be named `OrbitApp` (`Orbit.app/Contents/MacOS/OrbitApp`) while the bundled Rust CLI sidecar lives at `Orbit.app/Contents/MacOS/orbit`. Never name the GUI executable `Orbit`, which collides with `orbit` on default case-insensitive APFS volumes.
3. **Database Isolation & Keychain Policy**:
   - Production / Beta builds open `~/.orbit/macos-client.sqlite` via `OrbitDesktopBootstrap.openDesktopCore(...)` with exclusive advisory file locking (`requireExclusiveLock: true`), non-destructive online backup seeding from legacy `~/.orbit/desktop-client.sqlite`, and Data Protection Keychain (`OrbitKeychainPolicy.macOSDefault`, zero silent file fallback).
   - Unsigned `#if DEBUG` builds failing Data Protection Keychain with `-34018` (`errSecMissingEntitlement`) MUST isolate to `~/.orbit/macos-client-dev.sqlite` + a separate debug Keychain service (`dev.orbit.desktop.beta.debug`) and NEVER mutate production `macos-client.sqlite` or `desktop-client.sqlite`.
4. **Zero Main-Thread FFI & Pull-on-Notify**: All `OrbitMobileCore` / `OrbitDesktopCore` calls MUST run off `@MainActor` through `OrbitCoreExecutor` (`OrbitCoreLane`). Events enter exclusively through non-blocking `OrbitCoreEventBridge`.

## 2. Raycast Agents + Apple HIG Visual Craft

1. **Do NOT Clone Legacy WebView Chrome**: Never reintroduce fake browser tab strips beside traffic lights, Web-style `.help()` overlay panels, pointing-hand cursors on standard controls, or permanent 4-column clutter.
2. **Automatic Native Vibrancy & Liquid Glass**: Build the root split sidebar strictly with `NSSplitViewItem(sidebarWithViewController:)` so macOS 14/15 vibrancy and macOS 26/27 Liquid Glass work automatically.
3. **Calm 2-Column Resting State & Unified 52pt Inspector Header**: Rest in `Translucent Sidebar` + `Focused StreamStage` (with the optional Liquid Glass floating/docked Overview card). Open the Right Inspector on demand (`⌘\` or clicking a Diff/File/Subagent card) with strict per-`(hostId, agentId)` state via `OrbitSidePanelScopeStore`. While expanded, Inspector tabs (`ToolbarID.inspectorTabStrip`) mount dynamically in the native 52pt `NSToolbar` Liquid Glass header after `workbenchTrackingSeparator` with only `toggleInspector` (`◫`) on the trailing edge, closing the last tab collapses the right inspector panel cleanly (Launchpad opens explicitly via `+` / `⌘T`, and `⌘W` on an empty Launchpad collapses the panel), image hyperlinks open directly in the native in-app media preview lightbox instead of the Inspector, and `inspectorSplitItem` stays `.default` (non-glass) so code, diffs, and terminals stay crisp on `palette.canvas`.
4. **120Hz Virtualized Stage, Native Diff & Native Input**:
   - `StreamStage` (`OrbitStageContainerViewController`) mounts `OrbitMacStageConversationView` + AppKit `OrbitMacScrollViewObserver` (O(1) per-turn `turnVersion` `.equatable()` skipping, exact-height viewport windowing for `>48` paginated turns, multi-pass anchor-stabilized prepend compensation, bounded `NSCache` markdown/code/ImageIO caches with dedicated streaming-tail slots, native STIX inline-math and CoreSVG fast paths ahead of cancellable offscreen WebKit snapshotting with 45s idle reclamation; `OrbitStageDocumentView` remains available for CoreText benchmark regression coverage).
   - Review single-file unified diff (`OrbitMacNativeUnifiedDiffTableView`) renders through a genuine recycled AppKit `NSTableView` with native multi-row `⌘C` copy, O(1) unwrapped row height, and cached syntax-highlighted `NSAttributedString` lines.
   - `OmniComposer` uses an AppKit `NSTextView` honoring CJK IME `hasMarkedText()`, `Enter` submit / `Shift+Enter` newline, `NSPasteboard` multi-image paste, and `NSDraggingDestination`.
   - Hot-path host account slots and session telemetry cross UniFFI as strongly-typed records (`FfiAccountSlotsSnapshot`, `FfiSessionTelemetrySnapshot`) with zero JSON serialization/decoding on refresh ticks.
5. **Workbench, Terminal & System Integration**:
   - Terminal panes bridge local and remote `orbit shim` PTYs through `orbit term-relay` (`0700`/`0600` Unix socket, peer UID check, env-only 32B secret, raw mode, `ESC c` resync) with surface-scoped subscriptions in `OrbitTerminalSurfaceRegistry` for zero-replay floating `NSWindow` reparenting (`#if canImport(GhosttyKit)` Metal rendering + live PTY fallback).
   - Embedded web panes (`Artifacts` / `Browser`) use strictly sandboxed `WKWebView` (`.nonPersistent()`, blocking `file://` and `javascript:`).
   - System entrypoints use Carbon `RegisterEventHotKey` (`⌃⌥Space` default, `-9868` conflict guard), `NSStatusItem` MenuBar HUD, `UNUserNotificationCenter` interactive approvals, `SMAppService.mainApp` (migrating legacy Tauri desktop LaunchAgent plists while never touching `dev.orbit.daemon.plist`), and Sparkle 2 with remote-first fleet upgrade ordering.

## 3. Verification & Packaging Commands (Apple Silicon macOS)

```bash
swift test --package-path apps/apple/Packages/OrbitAppleKit
swift build --package-path apps/apple/Packages/OrbitAppleKit --target OrbitAppleCore
bash scripts/build-apple-xcframework.sh --platform macos --profile ci-sim
(cd apps/macos && xcodegen generate)
xcodebuild -project apps/macos/OrbitMac.xcodeproj -scheme OrbitMac -destination 'platform=macOS,arch=arm64' test
# Optional signed DMG + sidecar + Sparkle 2 packaging (beta or ga):
bash scripts/package-macos-native.sh --channel beta
```
