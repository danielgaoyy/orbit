import SwiftUI
import UIKit
import UserNotifications

private typealias OrbitDiagramRendererClosure = @Sendable (FfiDiagramKind, String, Bool) async -> FfiRenderDiagramView?

@main
struct OrbitMobileApp: App {
    @UIApplicationDelegateAdaptor(OrbitAppDelegate.self) private var appDelegate
    @StateObject private var store = OrbitIosStore()
    @AppStorage("orbit.appearance") private var appearanceRaw: String = OrbitAppearanceMode.system.rawValue
    @State private var debugAppearanceOverride: OrbitAppearanceMode?
    @State private var didConfigureLaunch = false
    @State private var didEnterBackground = false
    @State private var hasSeenInitialActivation = false
    @Environment(\.scenePhase) private var scenePhase

    private var appearanceMode: OrbitAppearanceMode {
        debugAppearanceOverride ?? OrbitAppearanceMode.fromStorage(appearanceRaw)
    }

    @MainActor
    private var appearanceBinding: Binding<String> {
        Binding(
            get: { appearanceMode.rawValue },
            set: { newValue in
                debugAppearanceOverride = nil
                let nextMode = OrbitAppearanceMode.fromStorage(newValue)
                OrbitWindowAppearanceSync.resetOverrideStyleIfNeeded(nextMode.userInterfaceStyle)
                appearanceRaw = newValue
            }
        )
    }

    private var isWorkspaceReady: Bool {
        store.isCoreReady || store.hasDemoStageOverlay || store.isDemoChatMode
    }

    var body: some Scene {
        WindowGroup {
            OrbitThemedRootContainer(
                store: store,
                isWorkspaceReady: isWorkspaceReady,
                preferredLocale: store.preferredLocale,
                appearanceRaw: appearanceBinding,
                appearanceMode: appearanceMode
            )
            .onOpenURL { url in
                store.handleDeepLink(url)
            }
            .onAppear {
                guard !didConfigureLaunch else { return }
                didConfigureLaunch = true
                appDelegate.store = store
                store.bindLiveActivityManager()
                store.applyLaunchArguments(CommandLine.arguments) { mode in
                    debugAppearanceOverride = mode
                    OrbitWindowAppearanceSync.resetOverrideStyleIfNeeded(mode.userInterfaceStyle)
                }
                clearAppIconBadge()
            }
            .onChange(of: store.isCoreReady) { isReady in
                if isReady {
                    appDelegate.flushIfReady()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                if didEnterBackground {
                    didEnterBackground = false
                    clearAppIconBadge()
                    OrbitLiveActivityManager.shared.refreshOnForeground()
                    appDelegate.refreshRemoteNotificationRegistrationIfAuthorized()
                    store.onForeground()
                }
            }
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .active:
                clearAppIconBadge()
                OrbitLiveActivityManager.shared.refreshOnForeground()
                if didEnterBackground {
                    didEnterBackground = false
                    appDelegate.refreshRemoteNotificationRegistrationIfAuthorized()
                    store.onForeground()
                } else if hasSeenInitialActivation {
                    appDelegate.refreshRemoteNotificationRegistrationIfAuthorized()
                }
                hasSeenInitialActivation = true
            case .inactive:
                persistComposerDraftForInactive()
            case .background:
                didEnterBackground = true
                store.composerState.flushSqliteDraftNow(store: store)
                OrbitLiveActivityManager.shared.flushPendingPresentationForBackground()
                store.onBackground()
            @unknown default:
                break
            }
        }
    }

    @MainActor
    private func persistComposerDraftForInactive() {
        store.composerState.flushSqliteDraftNow(store: store)
        let hasActiveDraftContent = !store.composerText.isEmpty
            || store.slashDirective != nil
            || !store.attachedContexts.isEmpty
            || !store.quotedDiffSnippets.isEmpty
            || !store.registeredInlineMentions.isEmpty
        if hasActiveDraftContent {
            store.composerState.onDraftMutated?()
        }
    }

    private func clearAppIconBadge() {
        UNUserNotificationCenter.current().setBadgeCount(0) { _ in }
    }
}

private struct OrbitThemedRootContainer: View {
    let store: OrbitIosStore
    let isWorkspaceReady: Bool
    let preferredLocale: Locale
    @Binding var appearanceRaw: String
    let appearanceMode: OrbitAppearanceMode
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var diagramRenderer: OrbitDiagramRendererClosure?

    init(
        store: OrbitIosStore,
        isWorkspaceReady: Bool,
        preferredLocale: Locale,
        appearanceRaw: Binding<String>,
        appearanceMode: OrbitAppearanceMode
    ) {
        self.store = store
        self.isWorkspaceReady = isWorkspaceReady
        self.preferredLocale = preferredLocale
        self._appearanceRaw = appearanceRaw
        self.appearanceMode = appearanceMode
        self._diagramRenderer = State(initialValue: { [weak store] kind, source, isDark in
            guard let store else { return nil }
            return await store.renderDiagram(kind: kind, source: source, isDark: isDark)
        })
    }

    private var resolvedPalette: OrbitPalette {
        appearanceMode.resolvedPalette(systemScheme: systemColorScheme)
    }

    var body: some View {
        Group {
            if !isWorkspaceReady {
                ZStack {
                    resolvedPalette.canvas.ignoresSafeArea()
                    OrbitSpinnerRingView(color: resolvedPalette.primary, size: 22)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(OrbitL10n.tr("Loading Orbit"))
            } else {
                AdaptiveWorkspaceShell(store: store, appearanceRaw: $appearanceRaw)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(resolvedPalette.canvas.ignoresSafeArea())
        .environment(\.orbitPalette, resolvedPalette)
        .environment(\.locale, preferredLocale)
        .environment(\.orbitDiagramRenderer, diagramRenderer)
        .preferredColorScheme(appearanceMode.preferredColorScheme)
        .tint(resolvedPalette.primary)
        .onAppear {
            syncWindowAppearance()
        }
        .onChange(of: appearanceMode) { newMode in
            let nextPalette = newMode.resolvedPalette(systemScheme: systemColorScheme)
            OrbitWindowAppearanceSync.apply(style: newMode.userInterfaceStyle, palette: nextPalette)
        }
        .onChange(of: resolvedPalette) { newPalette in
            OrbitWindowAppearanceSync.apply(style: appearanceMode.userInterfaceStyle, palette: newPalette)
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                syncWindowAppearance()
            }
        }
    }

    private func syncWindowAppearance() {
        OrbitWindowAppearanceSync.apply(style: appearanceMode.userInterfaceStyle, palette: resolvedPalette)
    }
}

@MainActor
private enum OrbitWindowAppearanceSync {
    static func apply(style: UIUserInterfaceStyle, palette: OrbitPalette) {
        let tint = UIColor(palette.primary)
        let background = UIColor(palette.canvas)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                if window.overrideUserInterfaceStyle != style {
                    window.overrideUserInterfaceStyle = style
                }
                if window.tintColor != tint {
                    window.tintColor = tint
                }
                if window.backgroundColor != background {
                    window.backgroundColor = background
                }
            }
        }
    }

    static func resetOverrideStyleIfNeeded(_ style: UIUserInterfaceStyle) {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.overrideUserInterfaceStyle != style {
                window.overrideUserInterfaceStyle = style
            }
        }
    }
}
