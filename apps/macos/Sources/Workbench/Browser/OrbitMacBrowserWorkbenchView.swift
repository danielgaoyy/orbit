import AppKit
import Foundation
import ImageIO
import OrbitAppleLogic
import SwiftUI
import WebKit

// MARK: - Scoped Browser Workbench View (Quiet 36pt Bar + Live Local URL Quick Launch + Live CDP)

public struct OrbitMacBrowserWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public var initialUrl: String?
    public var tabId: String
    public var isVisible: Bool
    var tab: OrbitSidePanelTab?
    var paneSlot: Int

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        initialUrl: String? = nil,
        tabId: String = "browser",
        isVisible: Bool = true,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.initialUrl = initialUrl
        self.tabId = tabId
        self.isVisible = isVisible
        self.tab = tab
        self.paneSlot = paneSlot
    }

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        initialUrl: String? = nil,
        tabId: String = "browser",
        isVisible: Bool = true
    ) {
        self.init(
            store: store,
            preferences: preferences,
            initialUrl: initialUrl,
            tabId: tabId,
            isVisible: isVisible,
            tab: nil,
            paneSlot: 0
        )
    }

    @Environment(\.colorScheme) private var colorScheme
    @State var mode: OrbitBrowserMode = .preview
    @State var urlInput: String = ""
    @State var loadedURL: URL?
    @State var viewportPreset: OrbitBrowserViewportPreset = .fluid
    @State var navController = OrbitBrowserNavController()
    @State var isOpeningTunnel: Bool = false
    @State var isTunnelsPopoverOpen: Bool = false
    @State var didRestoreSurfaceKey: String = ""
    @FocusState var isAddressBarFocused: Bool

    // Live CDP mode state
    @State var cdpSessions: [OrbitCdpSessionSummary] = []
    @State var activeCdpSessionId: String? = nil
    @State var cdpChromeBinary: String? = nil
    @State var cdpBusy: Bool = false
    @State var pickElementMode: Bool = false
    @State var consoleDrawerOpen: Bool = false
    @State var auditDrawerOpen: Bool = false
    @State var cdpTypeInput: String = ""
    @State var cdpTypeSubmitOnEnter: Bool = true
    @State var cdpAutoRefreshEnabled: Bool = false
    @State var pickedHighlight: (box: OrbitCdpPickedElementBox, vw: Double, vh: Double)? = nil
    @State var highlightClearTask: Task<Void, Never>? = nil
    @State var cachedCdpScreenshotImage: NSImage? = nil
    @State var cachedCdpScreenshotSource: String? = nil
    @State var cdpScreenshotDecodeTask: Task<Void, Never>? = nil
    @State var cdpBarWidth: CGFloat = 420

    var scope: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private var resolvedTabId: String {
        if let tid = tab?.id, !tid.isEmpty {
            return tid
        }
        return tabId
    }

    private var requestedInitialUrl: String? {
        if let target = tab?.targetId?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            return target
        }
        if let initial = initialUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !initial.isEmpty {
            return initial
        }
        return nil
    }

    var browserSurfaceKey: String {
        let sc = scope
        return "\(sc.inspectorScopeKey)::browser::\(resolvedTabId)"
    }

    var isSlotKeyboardOwner: Bool {
        guard isVisible else { return false }
        if store.workbench.isInspectorFocused {
            return store.workbench.focusedInspectorSlot == paneSlot
        }
        return paneSlot == 0
    }

    var activeCdpSession: OrbitCdpSessionSummary? {
        if let activeCdpSessionId, let matched = cdpSessions.first(where: { $0.sessionId == activeCdpSessionId }) {
            return matched
        }
        return cdpSessions.first
    }

    func detectedLocalUrls(for sc: OrbitInspectorTabScopeContext) -> [String] {
        let rawList: [String]
        if let sessionScope = sc.sessionScope {
            rawList = store.stagePool.existingStore(for: sessionScope)?.insights?.detectedLocalUrls
                ?? (sc.hostId == store.activeScope?.hostId && sc.agentId == store.activeScope?.agentId
                    ? (store.activeStageStore?.insights?.detectedLocalUrls ?? [])
                    : [])
        } else if sc.matchesActiveStoreHostAndCwd(store) {
            rawList = store.activeStageStore?.insights?.detectedLocalUrls ?? []
        } else {
            rawList = []
        }
        var seen = Set<String>()
        var out: [String] = []
        for item in rawList {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }

    func persistBrowserState() {
        OrbitMacBrowserSurfaceRegistry.shared.saveState(
            OrbitMacBrowserSurfaceRegistry.PersistedBrowserState(
                urlInput: urlInput,
                loadedURLString: loadedURL?.absoluteString,
                viewportPresetRaw: viewportPreset.rawValue,
                modeRaw: mode.rawValue
            ),
            for: browserSurfaceKey
        )
    }

    private func resetTransientPerTabState() {
        navController.reset()
        isOpeningTunnel = false
        isTunnelsPopoverOpen = false
        cdpSessions = []
        activeCdpSessionId = nil
        cdpChromeBinary = nil
        cdpBusy = false
        pickElementMode = false
        consoleDrawerOpen = false
        auditDrawerOpen = false
        cdpTypeInput = ""
        cdpAutoRefreshEnabled = false
        pickedHighlight = nil
        highlightClearTask?.cancel()
        highlightClearTask = nil
        cdpScreenshotDecodeTask?.cancel()
        cdpScreenshotDecodeTask = nil
        cachedCdpScreenshotImage = nil
        cachedCdpScreenshotSource = nil
    }

    private func restoreBrowserStateIfNeeded() {
        let key = browserSurfaceKey
        guard didRestoreSurfaceKey != key else { return }
        didRestoreSurfaceKey = key
        resetTransientPerTabState()

        if let saved = OrbitMacBrowserSurfaceRegistry.shared.state(for: key) {
            urlInput = saved.urlInput
            if let loadedStr = saved.loadedURLString,
               let url = Self.normalizeSmartURL(loadedStr),
               OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                loadedURL = url
            } else {
                loadedURL = nil
            }
            viewportPreset = OrbitBrowserViewportPreset(rawValue: saved.viewportPresetRaw) ?? .fluid
            mode = OrbitBrowserMode(rawValue: saved.modeRaw) ?? .preview
            return
        }
        if let liveURL = OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: key)?.url {
            urlInput = liveURL.absoluteString
            loadedURL = liveURL
            viewportPreset = .fluid
            mode = .preview
            persistBrowserState()
            return
        }
        urlInput = ""
        loadedURL = nil
        viewportPreset = .fluid
        mode = .preview
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sc = scope
        let allTunnels = OrbitActivePreviewTunnelLogic.parseTunnels(from: store.workbench.activePreviewTunnelsByKey)
        // Strictly scope preview tunnels to this Browser tab's hostId — never leak foreign-host tunnels!
        let activeTunnels = sc.hostId.isEmpty ? [] : allTunnels.filter { $0.hostId == sc.hostId }
        let isDetached = OrbitMacBrowserSurfaceRegistry.shared.isDetached(surfaceKey: browserSurfaceKey)
        let reattachNonce = OrbitMacBrowserSurfaceRegistry.shared.reattachNonce(for: browserSurfaceKey)
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible

        VStack(spacing: 0) {
            browserHeader(palette: palette, scope: sc, activeTunnels: activeTunnels)

            // Remote loopback tunnel helper bar
            if mode == .preview, !sc.isLocalHost, let loopbackPort = extractLoopbackPort(from: urlInput) {
                HStack(spacing: 8) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.accentSky)
                    Text(OrbitL10n.fmt("Remote host localhost:%u can be forwarded over an E2EE tunnel.", loopbackPort))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        openTunnelForPort(loopbackPort, hostId: sc.hostId)
                    } label: {
                        Text(isOpeningTunnel ? OrbitL10n.tr("Tunneling…") : OrbitL10n.tr("Open Tunnel"))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(isOpeningTunnel)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.accentSky.opacity(0.08))
                OrbitMacHairline()
            }

            if mode == .preview {
                previewCanvas(
                    palette: palette,
                    scope: sc,
                    activeTunnels: activeTunnels,
                    isDetached: isDetached,
                    reattachNonce: reattachNonce
                )
            } else {
                liveCdpBody(palette: palette, scope: sc)
            }
        }
        .background(palette.canvas)
        .background {
            if isSlotKeyboardOwner {
                Group {
                    Button("") { isAddressBarFocused = true }
                        .keyboardShortcut("l", modifiers: .command)
                    Button("") { reloadActiveBrowser() }
                        .keyboardShortcut("r", modifiers: .command)
                }
                .frame(width: 0, height: 0)
                .opacity(0)
            }
        }
        .onChange(of: store.workbench.browserReloadNonce) { _, _ in
            guard isSlotKeyboardOwner else { return }
            reloadActiveBrowser()
        }
        .onChange(of: reattachNonce) { _, _ in
            if let liveURL = OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: browserSurfaceKey)?.url {
                urlInput = liveURL.absoluteString
                loadedURL = liveURL
                persistBrowserState()
            }
        }
        .onChange(of: navController.currentURLString) { _, updated in
            if !updated.isEmpty && !isAddressBarFocused && mode == .preview {
                urlInput = updated
                if let parsed = Self.normalizeSmartURL(updated),
                   OrbitSandboxedWebPolicy.isAllowedNavigationURL(parsed, isInlineHtmlMode: false) {
                    loadedURL = parsed
                }
                persistBrowserState()
            }
        }
        .onChange(of: mode) { _, _ in
            persistBrowserState()
        }
        .onChange(of: viewportPreset) { _, _ in
            persistBrowserState()
        }
        .onChange(of: tab?.focusNonce ?? 0) { _, _ in
            if let target = requestedInitialUrl {
                urlInput = target
                navigate(scope: sc)
            }
        }
        .onChange(of: activeCdpSession?.lastScreenshotBase64, initial: true) { _, nextBase64 in
            cdpScreenshotDecodeTask?.cancel()
            guard let nextBase64, !nextBase64.isEmpty else {
                cachedCdpScreenshotSource = nil
                cachedCdpScreenshotImage = nil
                return
            }
            if cachedCdpScreenshotSource == nextBase64, cachedCdpScreenshotImage != nil {
                return
            }
            let payload = nextBase64
            cdpScreenshotDecodeTask = Task { @MainActor in
                let decoded: (cgImage: CGImage, size: CGSize)? = await Task.detached(priority: .userInitiated) {
                    guard let data = Data(base64Encoded: payload),
                          let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                        return nil
                    }
                    return (cgImage, CGSize(width: cgImage.width, height: cgImage.height))
                }.value
                guard !Task.isCancelled else { return }
                cachedCdpScreenshotSource = payload
                if let decoded {
                    cachedCdpScreenshotImage = NSImage(cgImage: decoded.cgImage, size: decoded.size)
                } else {
                    cachedCdpScreenshotImage = nil
                }
            }
        }
        .onDisappear {
            highlightClearTask?.cancel()
            highlightClearTask = nil
            cdpScreenshotDecodeTask?.cancel()
            cdpScreenshotDecodeTask = nil
        }
        .onAppear {
            restoreBrowserStateIfNeeded()
            if !sc.hostId.isEmpty, let wsId = sc.workspaceId {
                store.requestWorkspaceScripts(hostId: sc.hostId, workspaceId: wsId)
            }
        }
        .task(id: "\(browserSurfaceKey)::\(requestedInitialUrl ?? "")") {
            restoreBrowserStateIfNeeded()
            if !sc.hostId.isEmpty, let wsId = sc.workspaceId {
                store.requestWorkspaceScripts(hostId: sc.hostId, workspaceId: wsId)
            }
            if loadedURL == nil, let initial = requestedInitialUrl {
                urlInput = initial
                navigate(scope: sc)
            }
        }
        .task(id: "\(mode.rawValue)::\(sc.hostId)") {
            if mode == .liveCdp {
                await refreshCdpSessions(hostId: sc.hostId)
            }
        }
        .task(id: "\(mode.rawValue)::\(activeCdpSession?.sessionId ?? "")::\(cdpAutoRefreshEnabled)::\(isVisible)::\(isAppVisible)") {
            guard mode == .liveCdp,
                  cdpAutoRefreshEnabled,
                  isVisible,
                  isAppVisible,
                  let sessionId = activeCdpSession?.sessionId else {
                return
            }
            while !Task.isCancelled && isVisible && OrbitMacAppVisibilityState.shared.isVisible {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    break
                }
                guard !Task.isCancelled && isVisible && OrbitMacAppVisibilityState.shared.isVisible else { break }
                if !cdpBusy {
                    await executeCdpAction(
                        hostId: sc.hostId,
                        sessionId: sessionId,
                        action: ["kind": "screenshot", "full_page": false]
                    )
                }
            }
        }
    }

    private func reloadActiveBrowser() {
        let sc = scope
        if mode == .preview {
            navController.reloadOrStop()
        } else if let session = activeCdpSession {
            Task { @MainActor in
                await executeCdpAction(hostId: sc.hostId, sessionId: session.sessionId, action: ["kind": "reload"])
            }
        }
    }

    // MARK: - Quiet 36pt Browser Header (Fits 320pt Cleanly Without Clipping)

    @ViewBuilder
    private func browserHeader(
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext,
        activeTunnels: [OrbitActivePreviewTunnelEntry]
    ) -> some View {
        let effectiveExternalURL = mode == .liveCdp ? (activeCdpSession?.url ?? urlInput) : (loadedURL?.absoluteString ?? urlInput)
        let hasExternalURL = !effectiveExternalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canReload = mode == .preview ? (loadedURL != nil) : (activeCdpSession != nil)

        OrbitInspectorPaneHeader(palette: palette) {
            HStack(spacing: 1) {
                OrbitInspectorIconButton(
                    systemName: "chevron.left",
                    palette: palette,
                    size: 22,
                    iconSize: 11,
                    isDisabled: mode == .preview ? !navController.canGoBack : activeCdpSession == nil,
                    tooltip: OrbitL10n.tr("Back")
                ) {
                    if mode == .preview {
                        navController.goBack()
                    } else if let s = activeCdpSession {
                        Task { @MainActor in
                            await executeCdpAction(hostId: scope.hostId, sessionId: s.sessionId, action: ["kind": "back"])
                        }
                    }
                }

                if mode == .preview && navController.canGoForward {
                    OrbitInspectorIconButton(
                        systemName: "chevron.right",
                        palette: palette,
                        size: 22,
                        iconSize: 11,
                        tooltip: OrbitL10n.tr("Forward")
                    ) {
                        navController.goForward()
                    }
                }

                if canReload {
                    OrbitInspectorIconButton(
                        systemName: (mode == .preview && navController.isLoading) ? "xmark" : "arrow.clockwise",
                        palette: palette,
                        size: 22,
                        iconSize: 11,
                        tooltip: (mode == .preview && navController.isLoading) ? OrbitL10n.tr("Stop Loading") : OrbitL10n.tr("Reload Page"),
                        action: reloadActiveBrowser
                    )
                }
            }

            // Borderless Quiet Smart URL Capsule (`⌘L`)
            HStack(spacing: 5) {
                if mode == .preview && navController.isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                } else {
                    Image(systemName: mode == .liveCdp ? "display" : "globe")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }

                TextField(OrbitL10n.tr(":3000, localhost, or https://…"), text: $urlInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .focused($isAddressBarFocused)
                    .onSubmit { navigate(scope: scope) }

                if !urlInput.isEmpty && isAddressBarFocused {
                    Button {
                        urlInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .frame(minWidth: 96, maxWidth: .infinity)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isAddressBarFocused ? palette.borderStrong : palette.hairline, lineWidth: 0.5)
            )

            // Active Preview Tunnels Popover Trigger (`<= 280pt`)
            if !activeTunnels.isEmpty {
                Button {
                    isTunnelsPopoverOpen.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "network.badge.shield.half.filled")
                            .font(.system(size: 11, weight: .semibold))
                        Text("\(activeTunnels.count)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                    }
                    .foregroundStyle(palette.accentSky)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(palette.accentSky.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Active Remote Preview Tunnels"))
                .popover(isPresented: $isTunnelsPopoverOpen, arrowEdge: .bottom) {
                    activePreviewTunnelsPopover(tunnels: activeTunnels, scope: scope, palette: palette)
                }
            }

            OrbitInspectorIconButton(
                systemName: "macwindow.badge.plus",
                palette: palette,
                size: 24,
                iconSize: 11,
                isDisabled: !hasExternalURL,
                tooltip: OrbitL10n.tr("Pop Out to Floating Browser Window")
            ) {
                popoutBrowser(effectiveExternalURL: effectiveExternalURL, hostId: scope.hostId)
            }

            Menu {
                Section(OrbitL10n.tr("Browser Engine")) {
                    Button {
                        mode = .preview
                    } label: {
                        Label(
                            OrbitL10n.tr("Sandboxed Preview"),
                            systemImage: mode == .preview ? "checkmark" : "safari"
                        )
                    }

                    Button {
                        mode = .liveCdp
                    } label: {
                        Label(
                            OrbitL10n.tr("Live Chromium CDP"),
                            systemImage: mode == .liveCdp ? "checkmark" : "display"
                        )
                    }
                }

                if mode == .preview {
                    Divider()
                    Menu(OrbitL10n.fmt("Viewport (%@)", viewportPreset.label)) {
                        ForEach(OrbitBrowserViewportPreset.allCases) { preset in
                            Button {
                                viewportPreset = preset
                            } label: {
                                Label(preset.label, systemImage: viewportPreset == preset ? "checkmark" : preset.symbolName)
                            }
                        }
                    }
                }

                Divider()

                Button {
                    popoutBrowser(effectiveExternalURL: effectiveExternalURL, hostId: scope.hostId)
                } label: {
                    Label(OrbitL10n.tr("Pop Out to Floating Window"), systemImage: "macwindow.badge.plus")
                }
                .disabled(!hasExternalURL)

                Button {
                    openExternalBrowser(urlString: effectiveExternalURL)
                } label: {
                    Label(OrbitL10n.tr("Open in Default Browser"), systemImage: "arrow.up.right.square")
                }
                .disabled(!hasExternalURL)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Browser Options"))
        }
    }

    @ViewBuilder
    private func activePreviewTunnelsPopover(
        tunnels: [OrbitActivePreviewTunnelEntry],
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.fmt("Active Preview Tunnels (%d)", tunnels.count))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
            }

            OrbitMacHairline()

            VStack(alignment: .leading, spacing: 6) {
                ForEach(tunnels) { entry in
                    let hostName = store.fleet.hosts.first(where: { $0.hostId == entry.hostId })?.displayName ?? entry.hostId
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(hostName) :\(entry.port)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text(entry.localUrl)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)

                        OrbitInspectorIconButton(
                            systemName: "doc.on.doc",
                            palette: palette,
                            size: 20,
                            iconSize: 11,
                            tooltip: OrbitL10n.tr("Copy URL")
                        ) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(entry.localUrl, forType: .string)
                            store.showToast(OrbitL10n.tr("Copied tunnel URL"), style: .info)
                        }

                        OrbitInspectorIconButton(
                            systemName: "arrow.up.right.square",
                            palette: palette,
                            size: 20,
                            iconSize: 11,
                            tooltip: OrbitL10n.tr("Open in Browser")
                        ) {
                            urlInput = entry.localUrl
                            mode = .preview
                            navigate(scope: scope)
                            isTunnelsPopoverOpen = false
                        }

                        OrbitInspectorIconButton(
                            systemName: "xmark",
                            palette: palette,
                            size: 20,
                            iconSize: 11,
                            tooltip: OrbitL10n.tr("Close Tunnel")
                        ) {
                            Task { @MainActor in
                                let closed = await store.closeRemotePreviewTunnel(hostId: entry.hostId, port: entry.port)
                                if closed {
                                    store.showToast(OrbitL10n.fmt("Closed tunnel :%u", entry.port), style: .info)
                                }
                            }
                        }
                    }
                    .padding(8)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
    }

    private func popoutBrowser(effectiveExternalURL: String, hostId: String) {
        let title = navController.pageTitle.isEmpty ? (loadedURL?.host ?? "Browser") : navController.pageTitle
        if mode == .preview {
            OrbitBrowserPopoutWindowController.shared.openReparentedPopout(
                surfaceKey: browserSurfaceKey,
                urlString: effectiveExternalURL,
                title: title,
                hostId: hostId,
                preferences: preferences
            )
        } else {
            OrbitBrowserPopoutWindowController.shared.openPopout(
                urlString: effectiveExternalURL,
                title: title,
                hostId: hostId
            )
        }
    }

    private func openExternalBrowser(urlString: String) {
        if let url = Self.normalizeSmartURL(urlString),
           OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Smart URL Normalization Forwarding (`OrbitSandboxedWebPolicy`) & Navigation

    public static func normalizeSmartURL(_ raw: String) -> URL? {
        OrbitSandboxedWebPolicy.normalizeSmartURL(raw)
    }

    func navigate(scope: OrbitInspectorTabScopeContext) {
        guard let parsed = Self.normalizeSmartURL(urlInput),
              OrbitSandboxedWebPolicy.isAllowedNavigationURL(parsed, isInlineHtmlMode: false) else {
            store.showToast(OrbitL10n.tr("Blocked URL — only HTTPS and loopback HTTP are allowed"), style: .warning)
            return
        }
        urlInput = parsed.absoluteString
        if mode == .preview {
            loadedURL = parsed
            persistBrowserState()
        } else if let session = activeCdpSession {
            persistBrowserState()
            Task { @MainActor in
                await executeCdpAction(
                    hostId: scope.hostId,
                    sessionId: session.sessionId,
                    action: ["kind": "navigate", "url": parsed.absoluteString]
                )
            }
        } else {
            persistBrowserState()
            Task { @MainActor in await startNewCdpSession(scope: scope) }
        }
    }

    func extractLoopbackPort(from raw: String) -> UInt16? {
        guard let url = Self.normalizeSmartURL(raw),
              url.scheme?.lowercased() == "http",
              let host = url.host,
              OrbitSandboxedWebPolicy.isLoopbackOrLocalHTTPHost(host),
              let port = url.port,
              port > 0 && port <= 65535 else {
            return nil
        }
        return UInt16(port)
    }

    func openTunnelForPort(_ port: UInt16, hostId: String) {
        guard !hostId.isEmpty else { return }
        isOpeningTunnel = true
        Task { @MainActor in
            defer { isOpeningTunnel = false }
            if let localUrl = await store.openRemotePreviewTunnel(hostId: hostId, port: port),
               let parsed = URL(string: localUrl),
               OrbitSandboxedWebPolicy.isAllowedNavigationURL(parsed, isInlineHtmlMode: false) {
                urlInput = parsed.absoluteString
                loadedURL = parsed
                persistBrowserState()
                store.showToast(OrbitL10n.fmt("Tunneled remote :%u -> %@", port, localUrl), style: .success)
            }
        }
    }
}
