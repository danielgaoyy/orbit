import AppKit
import Foundation
import OrbitAppleLogic
import os
import SwiftUI

// MARK: - Canonical Per-Tab Inspector Scope & Path Normalization (`P1-INSP-02`, `P1-INSP-05`, `P3-MAC-INSP-01`)

struct OrbitInspectorTabScopeContext: Equatable {
    let hostId: String
    let agentId: String
    let parentAgentId: String?
    let parentHostId: String?
    let rawCwd: String
    let validCwd: String?
    let workspaceId: String?
    let isLocalHost: Bool
    let inspectorScopeKey: String
    let paneSlot: Int

    var isHomeOrInvalidCwd: Bool {
        validCwd == nil
    }

    var effectiveCwd: String {
        validCwd ?? rawCwd
    }

    var sessionScope: OrbitSessionScopeKey? {
        guard !hostId.isEmpty, !agentId.isEmpty else { return nil }
        return OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
    }

    /// Returns `true` only when this scope refers to the store's currently active host.
    @MainActor
    func matchesActiveStoreHost(_ store: OrbitMacAppStore) -> Bool {
        guard !hostId.isEmpty else { return true }
        guard let activeHost = store.activeScope?.hostId ?? store.activeComposerHostId else {
            return false
        }
        return hostId == activeHost
    }

    /// Returns `true` only when this scope matches both the store's active host and canonical active CWD.
    @MainActor
    func matchesActiveStoreHostAndCwd(_ store: OrbitMacAppStore) -> Bool {
        guard matchesActiveStoreHost(store) else { return false }
        let candidate = effectiveCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        let active = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, !active.isEmpty else { return false }
        return OrbitPathLogic.areCanonicalPathsEqual(candidate, active)
    }

    @MainActor
    static func resolve(
        tab: OrbitSidePanelTab?,
        paneSlot: Int = 0,
        store: OrbitMacAppStore
    ) -> OrbitInspectorTabScopeContext {
        let trimmedTabHost = tab?.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHostId: String = {
            if let h = trimmedTabHost, !h.isEmpty { return h }
            if let h = store.activeInspectorScope?.hostId, !h.isEmpty { return h }
            if let h = store.activeScope?.hostId, !h.isEmpty { return h }
            if let h = store.fleet.selectedHostId, !h.isEmpty { return h }
            return store.fleet.hosts.first?.hostId ?? ""
        }()

        let resolvedAgentId: String = {
            if let parentId = OrbitMacAppStore.normalizedSideQuestionWireAgentId(tab?.parentAgentId) {
                return parentId
            }
            if let inspectorScope = store.activeInspectorScope,
               !inspectorScope.isDraftScope,
               inspectorScope.hostId == resolvedHostId || trimmedTabHost == nil {
                return OrbitMacAppStore.normalizedSideQuestionWireAgentId(inspectorScope.agentId) ?? ""
            }
            if !store.isDraftNewSession,
               let activeScope = store.activeScope,
               activeScope.hostId == resolvedHostId {
                return OrbitMacAppStore.normalizedSideQuestionWireAgentId(activeScope.agentId) ?? ""
            }
            return ""
        }()

        let trimmedTabCwd = tab?.cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeHostId = store.activeScope?.hostId ?? store.activeComposerHostId
        let rawCwd: String = {
            if let c = trimmedTabCwd, !c.isEmpty { return c }
            if !resolvedAgentId.isEmpty,
               let card = store.fleet.hostDetailsById[resolvedHostId]?.agents.first(where: { $0.agentId == resolvedAgentId }),
               !card.cwd.isEmpty {
                return card.cwd
            }
            // Never fall back to global `store.activeCwd` for a different host.
            if resolvedHostId.isEmpty || activeHostId == resolvedHostId {
                return store.activeCwd
            }
            if let hostWorkspaceCwd = store.fleet.hostDetailsById[resolvedHostId]?.workspaces.first?.cwd,
               !hostWorkspaceCwd.isEmpty {
                return hostWorkspaceCwd
            }
            return ""
        }()

        let validCwd = OrbitMacAppStore.validNonHomeCwd(rawCwd)
        let resolvedWorkspaceId = store.resolveWorkspaceId(
            hostId: resolvedHostId,
            agentId: resolvedAgentId.isEmpty ? nil : resolvedAgentId,
            cwd: validCwd ?? rawCwd
        ) ?? (
            resolvedHostId == activeHostId
                && !rawCwd.isEmpty
                && OrbitPathLogic.areCanonicalPathsEqual(rawCwd, store.activeCwd)
                ? store.activeWorkspaceId
                : nil
        )

        let isLocal = resolvedHostId.isEmpty ? true : store.isHostLocal(resolvedHostId)
        let scopeKey = store.activeInspectorScope?.storageKey
            ?? (resolvedHostId.isEmpty ? "__draft__" : "\(resolvedHostId)::__draft__")

        let cleanParentAgent = tab?.parentAgentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanParentHost = tab?.parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines)

        return OrbitInspectorTabScopeContext(
            hostId: resolvedHostId,
            agentId: resolvedAgentId,
            parentAgentId: (cleanParentAgent?.isEmpty == false) ? cleanParentAgent : nil,
            parentHostId: (cleanParentHost?.isEmpty == false) ? cleanParentHost : nil,
            rawCwd: rawCwd,
            validCwd: validCwd,
            workspaceId: resolvedWorkspaceId,
            isLocalHost: isLocal,
            inspectorScopeKey: scopeKey,
            paneSlot: paneSlot
        )
    }

    @MainActor
    static func isSlotFocused(paneSlot: Int, store: OrbitMacAppStore) -> Bool {
        let hasSplit = store.sidePanel.splitSecondaryTab != nil
            && store.sidePanel.splitSecondaryTab?.id != store.sidePanel.activeTab?.id
        if hasSplit {
            return store.workbench.focusedInspectorSlot == paneSlot
        }
        return paneSlot == 0
    }

    private static let localSymlinkResolutionCache = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    private static let localSymlinkResolutionCacheLimit = 512

    /// Returns `true` for macOS `autofs` mount roots (`/home`, `/net`, `/Network`) and Linux-only
    /// virtual/system roots where calling `FileManager` or `URL.resolvingSymlinksInPath()` on macOS
    /// synchronously blocks on `automountd` kernel VFS IPC (25–60ms+ per uncached lookup!) and can
    /// never refer to a local macOS workspace directory.
    static func isUnsafeLocalFilesystemProbePath(_ rawPath: String) -> Bool {
        let path = rawPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        guard path.hasPrefix("/") else { return false }
        let blockedRoots = [
            "/home",
            "/System/Volumes/Data/home",
            "/net",
            "/System/Volumes/Data/net",
            "/Network",
            "/root",
            "/proc",
            "/sys",
        ]
        for root in blockedRoots {
            if path == root || path.hasPrefix(root + "/") {
                return true
            }
        }
        return false
    }

    /// Pure zero-syscall lexical normalization of standard macOS `/private/{tmp,var,etc}` root aliases.
    private static func stripMacPrivateAliasPrefix(_ path: String) -> String {
        for alias in ["/private/tmp", "/private/var", "/private/etc"] {
            if path == alias || path.hasPrefix(alias + "/") {
                return String(path.dropFirst("/private".count))
            }
        }
        return path
    }

    private static func resolveLocalSymlinkCached(_ path: String) -> String {
        guard path.hasPrefix("/"), !isUnsafeLocalFilesystemProbePath(path) else {
            return path
        }
        if let cached = localSymlinkResolutionCache.withLock({ $0[path] }) {
            return cached
        }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        localSymlinkResolutionCache.withLock { cache in
            if cache.count >= localSymlinkResolutionCacheLimit {
                cache.removeAll(keepingCapacity: true)
            }
            cache[path] = resolved
        }
        return resolved
    }

    private static func stripPathPrefix(_ path: String, base: String) -> String? {
        var normBase = base.replacingOccurrences(of: "\\", with: "/")
        while normBase.count > 1 && normBase.hasSuffix("/") {
            normBase.removeLast()
        }
        guard !normBase.isEmpty else { return nil }
        if path == normBase {
            return ""
        }
        let prefix = normBase.hasSuffix("/") ? normBase : "\(normBase)/"
        if path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count))
        }
        return nil
    }

    /// Normalizes a file path relative to `cwd` (stripping leading `./`, trailing slashes, and workspace root prefix).
    ///
    /// - Strictly zero-syscall by default (`allowLocalSymlinkResolution == false`) so remote Linux/SSH
    ///   paths (especially `/home/...` on macOS `autofs` `auto_home`) NEVER trigger local VFS / `automountd`
    ///   stalls or bogus local tilde expansion on `@MainActor`.
    /// - Standard macOS `/private/{tmp,var,etc}` aliases are matched purely lexically with zero syscalls.
    /// - When `allowLocalSymlinkResolution == true` on a confirmed local host, symlink resolution is
    ///   guarded against `autofs` paths and memoized in a bounded cache.
    static func normalizeWorkspaceRelativePath(
        _ rawPath: String,
        cwd: String?,
        allowLocalSymlinkResolution: Bool = false
    ) -> String {
        var cleaned = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while cleaned.hasPrefix("./") {
            cleaned.removeFirst(2)
        }
        while cleaned.count > 1 && cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard let rawCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty,
              rawCwd != "~" else {
            return cleaned
        }
        if let stripped = stripPathPrefix(cleaned, base: rawCwd) {
            return stripped
        }

        guard cleaned.hasPrefix("/") else { return cleaned }

        // Pure lexical match for standard macOS `/private/{tmp,var,etc}` aliases (zero syscalls).
        let lexCwd = stripMacPrivateAliasPrefix(rawCwd)
        let lexPath = stripMacPrivateAliasPrefix(cleaned)
        if lexCwd != rawCwd || lexPath != cleaned {
            if let stripped = stripPathPrefix(lexPath, base: lexCwd) {
                return stripped
            }
        }

        // Only probe the local macOS filesystem when explicitly authorized for a local host
        // AND neither path enters a macOS `autofs` mount point (`/home`, `/net`, etc.).
        guard allowLocalSymlinkResolution else { return cleaned }

        let expandedCwd = rawCwd.hasPrefix("~")
            ? (rawCwd as NSString).expandingTildeInPath
            : rawCwd
        if expandedCwd != rawCwd, let stripped = stripPathPrefix(cleaned, base: expandedCwd) {
            return stripped
        }
        guard expandedCwd.hasPrefix("/"),
              !isUnsafeLocalFilesystemProbePath(expandedCwd),
              !isUnsafeLocalFilesystemProbePath(cleaned) else {
            return cleaned
        }

        let resolvedCwd = resolveLocalSymlinkCached(expandedCwd)
        if resolvedCwd != expandedCwd, let stripped = stripPathPrefix(cleaned, base: resolvedCwd) {
            return stripped
        }
        let resolvedPath = resolveLocalSymlinkCached(cleaned)
        if resolvedPath != cleaned {
            if let stripped = stripPathPrefix(resolvedPath, base: resolvedCwd) {
                return stripped
            }
            if let stripped = stripPathPrefix(resolvedPath, base: expandedCwd) {
                return stripped
            }
        }
        return cleaned
    }

    /// Compares a requested file path (which may be absolute `/Users/x/repo/src/main.rs` or `./src/main.rs`)
    /// against a daemon-returned `FfiWorkspaceFile` path (`src/main.rs` or `resolvedPath`).
    /// Never matches distinct paths by arbitrary `/basename` suffix.
    static func pathsMatchWorkspaceFile(
        requestedPath: String,
        candidatePath: String,
        resolvedCandidatePath: String? = nil,
        cwd: String?,
        allowLocalSymlinkResolution: Bool = false
    ) -> Bool {
        let reqTrimmed = requestedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let candTrimmed = candidatePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reqTrimmed.isEmpty, !candTrimmed.isEmpty else { return false }
        if reqTrimmed == candTrimmed { return true }
        if let res = resolvedCandidatePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !res.isEmpty,
           reqTrimmed == res {
            return true
        }

        let normReq = normalizeWorkspaceRelativePath(
            reqTrimmed,
            cwd: cwd,
            allowLocalSymlinkResolution: allowLocalSymlinkResolution
        )
        let normCand = normalizeWorkspaceRelativePath(
            candTrimmed,
            cwd: cwd,
            allowLocalSymlinkResolution: allowLocalSymlinkResolution
        )
        if !normReq.isEmpty && normReq == normCand {
            return true
        }
        if let res = resolvedCandidatePath?.trimmingCharacters(in: .whitespacesAndNewlines), !res.isEmpty {
            let normRes = normalizeWorkspaceRelativePath(
                res,
                cwd: cwd,
                allowLocalSymlinkResolution: allowLocalSymlinkResolution
            )
            if !normReq.isEmpty && normReq == normRes {
                return true
            }
        }
        return false
    }

    /// Resolves a strictly local filesystem path for Finder / external editor operations.
    /// Returns `nil` for remote hosts or uninitialized `"~"` / empty working directories.
    @MainActor
    static func localFilesystemPath(
        for path: String,
        tab: OrbitSidePanelTab?,
        store: OrbitMacAppStore
    ) -> String? {
        let scope = resolve(tab: tab, store: store)
        guard scope.isLocalHost else { return nil }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            return trimmed
        }
        guard let baseCwd = scope.validCwd else { return nil }
        let expandedBase = baseCwd.hasPrefix("~")
            ? (baseCwd as NSString).expandingTildeInPath
            : baseCwd
        guard expandedBase.hasPrefix("/") else { return nil }
        let rel = normalizeWorkspaceRelativePath(
            trimmed,
            cwd: expandedBase,
            allowLocalSymlinkResolution: true
        )
        return rel.isEmpty ? expandedBase : (expandedBase as NSString).appendingPathComponent(rel)
    }

    /// Opens an Inspector tab inheriting this tab's `(hostId, cwd, agentId)` scope automatically.
    @MainActor
    func openInspectorTab(
        _ kind: OrbitSidePanelTabKind,
        title: String? = nil,
        targetId: String? = nil,
        source: OrbitSidePanelOpenSource = .user,
        focusLine: Int? = nil,
        focusEndLine: Int? = nil,
        focusColumn: Int? = nil,
        providerSubagentId: String? = nil,
        parentAgentId explicitParentAgentId: String? = nil,
        threadKey: String? = nil,
        store: OrbitMacAppStore
    ) {
        let forwardedHost = hostId.isEmpty ? nil : hostId
        let forwardedCwd = validCwd ?? (effectiveCwd.isEmpty ? nil : effectiveCwd)
        let forwardedAgent = explicitParentAgentId ?? (agentId.isEmpty ? nil : agentId)
        store.openInspectorTab(
            kind,
            title: title,
            targetId: targetId,
            source: source,
            focusLine: focusLine,
            focusEndLine: focusEndLine,
            focusColumn: focusColumn,
            providerSubagentId: providerSubagentId,
            parentAgentId: forwardedAgent,
            threadKey: threadKey,
            explicitHostId: forwardedHost,
            explicitCwd: forwardedCwd
        )
    }

    /// Opens a workspace file at optional `(line, endLine, column)` inheriting this tab's `(hostId, cwd)` scope.
    @MainActor
    func openFileAtLocation(
        path: String,
        line: Int? = nil,
        endLine: Int? = nil,
        column: Int? = nil,
        store: OrbitMacAppStore
    ) {
        let forwardedHost = hostId.isEmpty ? nil : hostId
        let forwardedCwd = validCwd ?? (effectiveCwd.isEmpty ? nil : effectiveCwd)
        store.openFileAtLocation(
            path: path,
            line: line,
            endLine: endLine,
            column: column,
            hostId: forwardedHost,
            cwd: forwardedCwd
        )
    }

    /// Opens a `/btw` Side Question tab inheriting this tab's `(hostId, agentId, cwd)` scope and attaches `contextSnippet`.
    @MainActor
    func openSideQuestionWithContext(
        title: String = OrbitL10n.tr("Side Question"),
        contextSnippet: String,
        seedQuestion: String? = nil,
        threadKey explicitThreadKey: String? = nil,
        store: OrbitMacAppStore
    ) {
        let targetHostId = hostId.isEmpty
            ? (store.activeInspectorScope?.hostId ?? store.fleet.selectedHostId ?? "")
            : hostId
        guard !targetHostId.isEmpty else { return }
        let resolvedThreadKey = (explicitThreadKey?.isEmpty == false) ? explicitThreadKey! : "default"
        let normalizedAgentId = OrbitMacAppStore.normalizedSideQuestionWireAgentId(agentId)
            ?? (targetHostId == store.activeInspectorScope?.hostId
                ? (OrbitMacAppStore.normalizedSideQuestionWireAgentId(store.activeInspectorScope?.agentId) ?? "")
                : "")
        let storageKey = store.sideQuestionStorageKey(
            hostId: targetHostId,
            agentId: normalizedAgentId,
            threadKey: resolvedThreadKey
        )
        let trimmedContext = contextSnippet.trimmingCharacters(in: .whitespacesAndNewlines)

        openInspectorTab(
            .sideQuestion,
            title: title,
            parentAgentId: normalizedAgentId.isEmpty ? nil : normalizedAgentId,
            threadKey: resolvedThreadKey,
            store: store
        )

        if let seed = seedQuestion?.trimmingCharacters(in: .whitespacesAndNewlines), !seed.isEmpty {
            store.workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
            Task { @MainActor [weak store] in
                await store?.askSideQuestionScoped(
                    hostId: targetHostId,
                    agentId: normalizedAgentId,
                    threadKey: resolvedThreadKey,
                    question: seed,
                    contextSnippet: trimmedContext.isEmpty ? nil : trimmedContext
                )
            }
        } else {
            if !trimmedContext.isEmpty {
                store.workbench.pendingSideQuestionContextByThreadKey[storageKey] = trimmedContext
                var quotes = store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] ?? []
                if !quotes.contains(trimmedContext) {
                    quotes.append(trimmedContext)
                    store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] = quotes
                }
            }
            Task { @MainActor [weak store] in
                await store?.warmSideQuestionSession(hostId: targetHostId, agentId: normalizedAgentId)
            }
            store.showToast(OrbitL10n.tr("Added context to Side Question"), style: .info)
        }
    }

    /// Scoped `writeWorkspaceFile` helper so primary and secondary split tabs save against their own `(hostId, cwd)`.
    @MainActor
    static func saveWorkspaceFileScoped(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        path: String,
        content: String,
        expectedEtag: String?
    ) async -> Result<FfiWorkspaceFile, Error> {
        let isLocal = hostId.isEmpty ? true : store.isHostLocal(hostId)
        let relPath = normalizeWorkspaceRelativePath(path, cwd: cwd, allowLocalSymlinkResolution: isLocal)
        let wirePath = relPath.isEmpty ? path : relPath
        let result = await store.saveWorkspaceFileWithEtag(
            path: wirePath,
            content: content,
            expectedEtag: expectedEtag,
            hostId: hostId.isEmpty ? nil : hostId,
            cwd: cwd.isEmpty ? nil : cwd
        )
        if case let .success(savedFile) = result {
            let rawKey = OrbitMacAppStore.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: path)
            let normKey = OrbitMacAppStore.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: wirePath)
            store.ui.removeDirtyFileDraft(forKey: rawKey)
            store.ui.removeDirtyFileDraft(forKey: normKey)
            store.ui.staleFileKeys.remove(rawKey)
            store.ui.staleFileKeys.remove(normKey)
            if rawKey != normKey {
                store.ui.cacheFilePreview(savedFile, forKey: rawKey)
            }
        }
        return result
    }
}

// MARK: - Single Shared Per-Window Inspector Focus & Slot Observer (`P1-INSP-03`, `P2-PERF-06`)

struct OrbitInspectorFocusTrackingView<Content: View>: View {
    let store: OrbitMacAppStore
    /// `nil` observes root Inspector focus boundary; `0` = primary pane, `1` = secondary split pane.
    let slot: Int?
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .background(
                OrbitInspectorFocusBeaconRepresentable(store: store, slot: slot)
                    .allowsHitTesting(false)
            )
    }
}

private struct OrbitInspectorFocusBeaconRepresentable: NSViewRepresentable {
    let store: OrbitMacAppStore
    let slot: Int?

    func makeNSView(context: Context) -> OrbitInspectorFocusBeaconNSView {
        let view = OrbitInspectorFocusBeaconNSView()
        view.store = store
        view.slot = slot
        return view
    }

    func updateNSView(_ nsView: OrbitInspectorFocusBeaconNSView, context: Context) {
        nsView.store = store
        nsView.slot = slot
    }

    static func dismantleNSView(_ nsView: OrbitInspectorFocusBeaconNSView, coordinator: ()) {
        nsView.detachFromWindowObserver()
    }
}

@MainActor
private final class OrbitInspectorWindowFocusObserver {
    private static var observersByWindowId: [ObjectIdentifier: OrbitInspectorWindowFocusObserver] = [:]

    static func register(_ beacon: OrbitInspectorFocusBeaconNSView, in window: NSWindow) {
        let key = ObjectIdentifier(window)
        let observer: OrbitInspectorWindowFocusObserver
        if let existing = observersByWindowId[key] {
            observer = existing
        } else {
            let created = OrbitInspectorWindowFocusObserver(window: window, key: key)
            observersByWindowId[key] = created
            observer = created
        }
        observer.addBeacon(beacon)
    }

    static func unregister(_ beacon: OrbitInspectorFocusBeaconNSView, from window: NSWindow?) {
        guard let window else {
            for (key, obs) in observersByWindowId {
                obs.removeBeacon(beacon)
                if obs.isEmpty {
                    obs.teardown()
                    observersByWindowId.removeValue(forKey: key)
                }
            }
            return
        }
        let key = ObjectIdentifier(window)
        guard let obs = observersByWindowId[key] else { return }
        obs.removeBeacon(beacon)
        if obs.isEmpty {
            obs.teardown()
            observersByWindowId.removeValue(forKey: key)
        }
    }

    private weak var window: NSWindow?
    private let key: ObjectIdentifier
    private let beacons = NSHashTable<OrbitInspectorFocusBeaconNSView>.weakObjects()
    private var mouseMonitor: Any?
    private var responderObservation: NSKeyValueObservation?
    private var closeObserver: NSObjectProtocol?

    private init(window: NSWindow, key: ObjectIdentifier) {
        self.window = window
        self.key = key

        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleMouseEvent(event)
            }
            return event
        }

        responderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] observedWindow, _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleFirstResponderChanged(in: observedWindow)
                }
            } else {
                Task { @MainActor [weak self, weak observedWindow] in
                    guard let observedWindow else { return }
                    self?.handleFirstResponderChanged(in: observedWindow)
                }
            }
        }

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.teardown()
                Self.observersByWindowId.removeValue(forKey: self.key)
            }
        }
    }

    var isEmpty: Bool {
        beacons.allObjects.isEmpty
    }

    func addBeacon(_ beacon: OrbitInspectorFocusBeaconNSView) {
        beacons.add(beacon)
    }

    func removeBeacon(_ beacon: OrbitInspectorFocusBeaconNSView) {
        beacons.remove(beacon)
    }

    private func handleMouseEvent(_ event: NSEvent) {
        guard let currentWin = window, event.window === currentWin else { return }
        evaluatePointInWindow(event.locationInWindow, in: currentWin)
    }

    private func handleFirstResponderChanged(in observedWindow: NSWindow) {
        guard let currentWin = window,
              currentWin === observedWindow,
              let responderView = observedWindow.firstResponder as? NSView,
              responderView !== observedWindow.contentView else {
            return
        }
        let responderPoint = responderView.convert(
            NSPoint(x: responderView.bounds.midX, y: responderView.bounds.midY),
            to: nil
        )
        evaluatePointInWindow(responderPoint, in: currentWin)
    }

    private func evaluatePointInWindow(_ winPoint: NSPoint, in currentWin: NSWindow) {
        let activeBeacons = beacons.allObjects.filter { $0.window === currentWin }
        guard !activeBeacons.isEmpty else { return }

        var matchedSlot: Int? = nil
        var matchedStore: OrbitMacAppStore? = nil
        var rootBeaconOutsideStore: OrbitMacAppStore? = nil
        var insideAnyBeacon = false

        for beacon in activeBeacons {
            guard beacon.bounds.width > 0, beacon.bounds.height > 0 else { continue }
            let localPt = beacon.convert(winPoint, from: nil)
            let inside = beacon.bounds.contains(localPt)
            if inside {
                insideAnyBeacon = true
            }
            if let paneSlot = beacon.slot {
                if inside {
                    matchedSlot = paneSlot
                    matchedStore = beacon.store
                }
            } else if !inside {
                rootBeaconOutsideStore = beacon.store
            }
        }

        if let paneSlot = matchedSlot, let store = matchedStore {
            if !store.workbench.isInspectorFocused {
                store.workbench.isInspectorFocused = true
            }
            if store.workbench.focusedInspectorSlot != paneSlot {
                store.workbench.focusedInspectorSlot = paneSlot
            }
        } else if !insideAnyBeacon, let store = rootBeaconOutsideStore {
            if store.workbench.isInspectorFocused {
                store.workbench.isInspectorFocused = false
            }
        }
    }

    func teardown() {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        responderObservation?.invalidate()
        responderObservation = nil
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
        beacons.removeAllObjects()
    }
}

@MainActor
private final class OrbitInspectorFocusBeaconNSView: NSView {
    weak var store: OrbitMacAppStore?
    var slot: Int?
    private weak var observedWindow: NSWindow?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if observedWindow !== window {
            detachFromWindowObserver()
        }
        if let win = window {
            observedWindow = win
            OrbitInspectorWindowFocusObserver.register(self, in: win)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            detachFromWindowObserver()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func detachFromWindowObserver() {
        OrbitInspectorWindowFocusObserver.unregister(self, from: observedWindow)
        observedWindow = nil
    }
}
