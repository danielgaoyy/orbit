import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Canonical Per-Tab Inspector Scope & Path Normalization (`P1-INSP-02`, `P1-INSP-05`)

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
            if let inspectorScope = store.activeInspectorScope,
               !inspectorScope.isDraftScope,
               inspectorScope.hostId == resolvedHostId || trimmedTabHost == nil {
                return OrbitMacAppStore.normalizedSideQuestionWireAgentId(inspectorScope.agentId) ?? ""
            }
            if let parentId = OrbitMacAppStore.normalizedSideQuestionWireAgentId(tab?.parentAgentId) {
                return parentId
            }
            if !store.isDraftNewSession,
               let activeScope = store.activeScope,
               activeScope.hostId == resolvedHostId {
                return OrbitMacAppStore.normalizedSideQuestionWireAgentId(activeScope.agentId) ?? ""
            }
            return ""
        }()

        let trimmedTabCwd = tab?.cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawCwd: String = {
            if let c = trimmedTabCwd, !c.isEmpty { return c }
            if !resolvedAgentId.isEmpty,
               let card = store.fleet.hostDetailsById[resolvedHostId]?.agents.first(where: { $0.agentId == resolvedAgentId }),
               !card.cwd.isEmpty {
                return card.cwd
            }
            return store.activeCwd
        }()

        let validCwd = OrbitMacAppStore.validNonHomeCwd(rawCwd)
        let resolvedWorkspaceId = store.resolveWorkspaceId(
            hostId: resolvedHostId,
            agentId: resolvedAgentId.isEmpty ? nil : resolvedAgentId,
            cwd: validCwd ?? rawCwd
        ) ?? (
            resolvedHostId == (store.activeScope?.hostId ?? store.activeComposerHostId)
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

    /// Normalizes a file path relative to `cwd` (stripping leading `./`, trailing slashes, and workspace root prefix).
    static func normalizeWorkspaceRelativePath(_ rawPath: String, cwd: String?) -> String {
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
        var normCwd = rawCwd.replacingOccurrences(of: "\\", with: "/")
        while normCwd.count > 1 && normCwd.hasSuffix("/") {
            normCwd.removeLast()
        }
        if cleaned == normCwd {
            return ""
        }
        let prefix = normCwd.hasSuffix("/") ? normCwd : "\(normCwd)/"
        if cleaned.hasPrefix(prefix) {
            return String(cleaned.dropFirst(prefix.count))
        }
        return cleaned
    }

    /// Compares a requested file path (which may be absolute `/Users/x/repo/src/main.rs` or `./src/main.rs`)
    /// against a daemon-returned `FfiWorkspaceFile` path (`src/main.rs` or `resolvedPath`).
    static func pathsMatchWorkspaceFile(
        requestedPath: String,
        candidatePath: String,
        resolvedCandidatePath: String? = nil,
        cwd: String?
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

        let normReq = normalizeWorkspaceRelativePath(reqTrimmed, cwd: cwd)
        let normCand = normalizeWorkspaceRelativePath(candTrimmed, cwd: cwd)
        if !normReq.isEmpty && normReq == normCand {
            return true
        }
        if let res = resolvedCandidatePath {
            let normRes = normalizeWorkspaceRelativePath(res, cwd: cwd)
            if !normReq.isEmpty && normReq == normRes {
                return true
            }
        }

        // Safe boundary-aware suffix match when one side is absolute and `cwd` is a symlink/worktree alias.
        if reqTrimmed.hasPrefix("/") && !normCand.hasPrefix("/") && !normCand.isEmpty {
            if reqTrimmed.hasSuffix("/\(normCand)") {
                return true
            }
        }
        if candTrimmed.hasPrefix("/") && !normReq.hasPrefix("/") && !normReq.isEmpty {
            if candTrimmed.hasSuffix("/\(normReq)") {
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
        let rel = normalizeWorkspaceRelativePath(trimmed, cwd: expandedBase)
        return rel.isEmpty ? expandedBase : (expandedBase as NSString).appendingPathComponent(rel)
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
        let activeHost = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
        if hostId == activeHost && OrbitPathLogic.areCanonicalPathsEqual(cwd, store.activeCwd) {
            return await store.saveWorkspaceFileWithEtag(
                path: path,
                content: content,
                expectedEtag: expectedEtag
            )
        }
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            return .failure(OrbitWorkbenchFileError.disconnected)
        }
        let relPath = normalizeWorkspaceRelativePath(path, cwd: cwd)
        let wirePath = relPath.isEmpty ? path : relPath
        do {
            let result: FfiWorkspaceFileWriteResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.writeWorkspaceFile(
                    req: FfiWriteWorkspaceFileRequest(
                        hostId: hostId,
                        cwd: cwd,
                        path: wirePath,
                        content: content,
                        expectedEtag: expectedEtag,
                        force: expectedEtag == nil
                    )
                )
            }
            if let conflict = result.conflict {
                return .failure(
                    OrbitWorkbenchFileError.etagConflict(
                        currentEtag: conflict.currentEtag,
                        currentContent: conflict.currentContent
                    )
                )
            }
            let rawKey = OrbitMacAppStore.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: path)
            let normKey = OrbitMacAppStore.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: wirePath)
            store.ui.removeDirtyFileDraft(forKey: rawKey)
            store.ui.removeDirtyFileDraft(forKey: normKey)
            store.ui.staleFileKeys.remove(rawKey)
            store.ui.staleFileKeys.remove(normKey)

            let refreshedFile: FfiWorkspaceFile = await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.fetchGitStatus(hostId: hostId, cwd: cwd)
                if let reloaded = try? core.readWorkspaceFile(hostId: hostId, cwd: cwd, path: wirePath) {
                    return reloaded
                }
                return FfiWorkspaceFile(
                    hostId: result.hostId,
                    cwd: result.cwd,
                    path: result.path,
                    resolvedPath: result.path,
                    language: OrbitFimProtocol.inferLanguage(forPath: result.path),
                    contentKind: "text",
                    mimeType: nil,
                    content: content,
                    sizeBytes: result.sizeBytes,
                    truncated: false,
                    etag: result.etag,
                    mtimeUnixMs: result.mtimeUnixMs,
                    writable: true,
                    lineEnding: nil,
                    highlightedLines: [],
                    markdownBlocks: []
                )
            }
            store.ui.cacheFilePreview(refreshedFile, forKey: rawKey)
            if normKey != rawKey {
                store.ui.cacheFilePreview(refreshedFile, forKey: normKey)
            }
            store.requestGitReview(hostId: hostId, cwd: cwd, staged: false)
            return .success(refreshedFile)
        } catch {
            return .failure(error)
        }
    }
}

// MARK: - AppKit Non-Interfering Inspector Focus & Slot Tracker (`P1-INSP-03`)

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
        nsView.detachObservers()
    }
}

@MainActor
private final class OrbitInspectorFocusBeaconNSView: NSView {
    weak var store: OrbitMacAppStore?
    var slot: Int?

    private var mouseMonitor: Any?
    private var responderObservation: NSKeyValueObservation?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detachObservers()
        guard let win = window else { return }

        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, let currentWin = self.window, event.window === currentWin else {
                return event
            }
            let localPt = self.convert(event.locationInWindow, from: nil)
            let inside = self.bounds.width > 0 && self.bounds.height > 0 && self.bounds.contains(localPt)
            if let paneSlot = self.slot {
                if inside, let store = self.store {
                    if !store.workbench.isInspectorFocused {
                        store.workbench.isInspectorFocused = true
                    }
                    if store.workbench.focusedInspectorSlot != paneSlot {
                        store.workbench.focusedInspectorSlot = paneSlot
                    }
                }
            } else if !inside, let store = self.store {
                if store.workbench.isInspectorFocused {
                    store.workbench.isInspectorFocused = false
                }
            }
            return event
        }

        responderObservation = win.observe(\.firstResponder, options: [.new]) { [weak self] observedWindow, _ in
            Task { @MainActor [weak self, weak observedWindow] in
                guard let self,
                      let observedWindow,
                      self.window === observedWindow,
                      let responderView = observedWindow.firstResponder as? NSView,
                      responderView !== observedWindow.contentView else {
                    return
                }
                guard self.bounds.width > 0, self.bounds.height > 0 else { return }
                let beaconRectInWin = self.convert(self.bounds, to: nil)
                let responderOriginInWin = responderView.convert(NSPoint(x: responderView.bounds.midX, y: responderView.bounds.midY), to: nil)
                let inside = beaconRectInWin.contains(responderOriginInWin)
                if let paneSlot = self.slot {
                    if inside, let store = self.store {
                        if !store.workbench.isInspectorFocused {
                            store.workbench.isInspectorFocused = true
                        }
                        if store.workbench.focusedInspectorSlot != paneSlot {
                            store.workbench.focusedInspectorSlot = paneSlot
                        }
                    }
                } else if !inside, let store = self.store {
                    if store.workbench.isInspectorFocused {
                        store.workbench.isInspectorFocused = false
                    }
                }
            }
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            detachObservers()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func detachObservers() {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        responderObservation?.invalidate()
        responderObservation = nil
    }
}

// MARK: - Orbital Quiet Precision Shared Inspector Chrome Primitives (`docs/design/side-panel.md`)

/// Canonical 36pt single quiet pane header for all Right Inspector workbench surfaces.
struct OrbitInspectorPaneHeader<Content: View>: View {
    let palette: OrbitPalette
    var height: CGFloat = 36
    var horizontalPadding: CGFloat = 10
    var showBottomHairline: Bool = true
    @ViewBuilder let content: () -> Content

    init(
        palette: OrbitPalette,
        height: CGFloat = 36,
        horizontalPadding: CGFloat = 10,
        showBottomHairline: Bool = true,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.palette = palette
        self.height = height
        self.horizontalPadding = horizontalPadding
        self.showBottomHairline = showBottomHairline
        self.content = content
    }

    init<Leading: View, Trailing: View>(
        palette: OrbitPalette,
        height: CGFloat = 36,
        horizontalPadding: CGFloat = 10,
        showBottomHairline: Bool = true,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) where Content == HStack<TupleView<(Leading, Spacer, Trailing)>> {
        self.palette = palette
        self.height = height
        self.horizontalPadding = horizontalPadding
        self.showBottomHairline = showBottomHairline
        self.content = {
            HStack(spacing: 6) {
                leading()
                Spacer(minLength: 4)
                trailing()
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                content()
            }
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .background(palette.drawer)

            if showBottomHairline {
                OrbitMacHairline()
            }
        }
    }
}

/// Quiet 24×24pt monochrome icon action button (hover-aware, zero resting chrome clutter).
struct OrbitInspectorIconButton: View {
    let systemName: String
    let palette: OrbitPalette
    var isActive: Bool = false
    var isDisabled: Bool = false
    var activeColor: Color? = nil
    var restingTint: Color? = nil
    var size: CGFloat = 24
    var iconSize: CGFloat = 11
    var tooltip: String? = nil
    let action: () -> Void

    @State private var isHovered: Bool = false

    init(
        systemName: String,
        palette: OrbitPalette,
        isActive: Bool = false,
        activeColor: Color? = nil,
        size: CGFloat = 24,
        iconSize: CGFloat = 11,
        isDisabled: Bool = false,
        tooltip: String? = nil,
        action: @escaping () -> Void
    ) {
        self.systemName = systemName
        self.palette = palette
        self.isActive = isActive
        self.activeColor = activeColor
        self.restingTint = nil
        self.size = size
        self.iconSize = iconSize
        self.isDisabled = isDisabled
        self.tooltip = tooltip
        self.action = action
    }

    init(
        systemName: String,
        help: String? = nil,
        isActive: Bool = false,
        isDisabled: Bool = false,
        tint: Color? = nil,
        size: CGFloat = 24,
        iconSize: CGFloat = 11,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) {
        self.systemName = systemName
        self.palette = palette
        self.isActive = isActive
        self.isDisabled = isDisabled
        self.activeColor = tint
        self.restingTint = tint
        self.size = size
        self.iconSize = iconSize
        self.tooltip = help
        self.action = action
    }

    var body: some View {
        let fg: Color = {
            if isDisabled { return palette.fgFaint.opacity(0.6) }
            if isActive { return activeColor ?? palette.fgPrimary }
            if let restingTint { return restingTint }
            if isHovered { return palette.fgPrimary }
            return palette.fgMuted
        }()
        let bg: Color = {
            if isActive { return palette.activeRowFill }
            if isHovered && !isDisabled { return palette.subtleFill }
            return .clear
        }()

        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: isActive ? .semibold : .medium))
                .foregroundStyle(fg)
                .frame(width: size, height: size)
                .background(bg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .help(tooltip ?? "")
    }
}

/// Quiet compact 24pt segmented pill bar using integer 11pt typography (never clips at 320pt).
struct OrbitInspectorSegmentedControl<Option: Hashable>: View {
    struct Segment: Identifiable {
        var id: Option { value }
        let value: Option
        let label: String
        var countBadge: String? = nil

        init(
            id: Option? = nil,
            value: Option,
            label: String,
            countBadge: String? = nil
        ) {
            _ = id
            self.value = value
            self.label = label
            self.countBadge = countBadge
        }
    }

    let segments: [Segment]
    @Binding var selection: Option
    let palette: OrbitPalette

    init(
        segments: [Segment],
        selection: Binding<Option>,
        palette: OrbitPalette
    ) {
        self.segments = segments
        self._selection = selection
        self.palette = palette
    }

    init(
        options: [(value: Option, label: String)],
        selection: Binding<Option>,
        palette: OrbitPalette
    ) {
        self.segments = options.map { Segment(value: $0.value, label: $0.label) }
        self._selection = selection
        self.palette = palette
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(segments) { seg in
                let isSelected = selection == seg.value
                Button {
                    selection = seg.value
                } label: {
                    HStack(spacing: 4) {
                        Text(seg.label)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                        if let badge = seg.countBadge, !badge.isEmpty {
                            Text(badge)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? palette.fgSecondary : palette.fgFaint)
                        }
                    }
                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(
                        isSelected ? palette.elevated : Color.clear,
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(isSelected ? palette.hairline : Color.clear, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// Borderless quiet filter field replacing system `NSSearchField` rounded bezels.
struct OrbitInspectorFilterBar: View {
    let placeholder: String
    @Binding var text: String
    let palette: OrbitPalette
    var isFocused: FocusState<Bool>.Binding? = nil
    var onSubmit: (() -> Void)? = nil
    var onEscape: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            Group {
                if let focusBinding = isFocused {
                    TextField(placeholder, text: $text)
                        .focused(focusBinding)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(palette.fgPrimary)
            .onSubmit {
                onSubmit?()
            }
            .onKeyPress(.escape) {
                if !text.isEmpty {
                    text = ""
                    return .handled
                }
                if let onEscape {
                    onEscape()
                    return .handled
                }
                return .ignored
            }

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Clear Filter"))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }
}

/// Non-blocking inline confirmation strip replacing modal `NSAlert` dialogs inside the Inspector.
struct OrbitInspectorInlineConfirmBar: View {
    let message: String
    let confirmTitle: String
    var cancelTitle: String? = nil
    var isDestructive: Bool = true
    let palette: OrbitPalette
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isDestructive ? "exclamationmark.triangle.fill" : "questionmark.circle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isDestructive ? palette.danger : palette.warning)

                Text(message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(2)

                Spacer(minLength: 4)

                Button(cancelTitle ?? OrbitL10n.tr("Cancel"), action: onCancel)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                Button(confirmTitle, action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .tint(isDestructive ? palette.danger : palette.primary)
                    .controlSize(.mini)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background((isDestructive ? palette.danger : palette.warning).opacity(0.09))

            OrbitMacHairline()
        }
    }
}

/// Calm loading / empty / error + Retry state view adhering strictly to the 15/13/11pt integer ramp.
struct OrbitInspectorStateView: View {
    enum Kind {
        case loading
        case empty(systemImage: String)
        case error

        static var empty: Kind {
            .empty(systemImage: "tray")
        }
    }

    let kind: Kind
    let title: String
    var detail: String? = nil
    var retryTitle: String? = nil
    let palette: OrbitPalette
    var onRetry: (() -> Void)? = nil

    init(
        kind: Kind,
        systemImage: String? = nil,
        title: String,
        detail: String? = nil,
        message: String? = nil,
        retryTitle: String? = nil,
        palette: OrbitPalette,
        onRetry: (() -> Void)? = nil
    ) {
        if let systemImage, case .empty = kind {
            self.kind = .empty(systemImage: systemImage)
        } else {
            self.kind = kind
        }
        self.title = title
        self.detail = detail ?? message
        self.retryTitle = retryTitle
        self.palette = palette
        self.onRetry = onRetry
    }

    var body: some View {
        VStack(spacing: 10) {
            switch kind {
            case .loading:
                ProgressView()
                    .controlSize(.small)
            case let .empty(systemImage):
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(palette.fgFaint)
            case .error:
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(palette.danger)
            }

            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .multilineTextAlignment(.center)

            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
            }

            if let onRetry {
                Button(retryTitle ?? OrbitL10n.tr("Retry"), action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 2)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }
}

// MARK: - Shared Off-Main Async Markdown Preview Helper (Zero Main-Thread FFI)

struct OrbitInspectorAsyncMarkdownView: View {
    let markdown: String
    let density: OrbitPlatformDensity
    let compact: Bool
    let store: OrbitMacAppStore
    var cacheKey: String = ""

    @State private var parsedBlocks: [FfiRichBlock] = []
    @State private var lastParsedKey: String = ""
    @State private var router: OrbitMacStageActionRouter

    init(
        markdown: String,
        density: OrbitPlatformDensity,
        compact: Bool = true,
        store: OrbitMacAppStore,
        cacheKey: String = ""
    ) {
        self.markdown = markdown
        self.density = density
        self.compact = compact
        self.store = store
        self.cacheKey = cacheKey
        self._router = State(initialValue: Self.makeRouter(store: store))
    }

    var body: some View {
        let taskKey = cacheKey.isEmpty ? "\(markdown.utf8.count)::\(markdown.hashValue)" : cacheKey
        OrbitMacStageMarkdownView(
            blocks: parsedBlocks,
            fallbackText: markdown,
            density: density,
            compact: compact,
            highlightQuery: "",
            router: router
        )
        .task(id: taskKey) {
            guard taskKey != lastParsedKey else { return }
            let raw = markdown
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                parsedBlocks = []
                lastParsedKey = taskKey
                return
            }
            let blocks: [FfiRichBlock] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                parseMarkdownPreview(markdown: raw, streaming: false)
            }
            guard !Task.isCancelled else { return }
            parsedBlocks = blocks
            lastParsedKey = taskKey
        }
    }

    private static func makeRouter(store: OrbitMacAppStore) -> OrbitMacStageActionRouter {
        OrbitMacStageActionRouter(
            onOpenFile: { [weak store] path in
                store?.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(path), targetId: path)
            },
            onOpenDiff: { [weak store] path in
                store?.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: path)
            },
            onOpenSubagent: { [weak store] hostId, agentId in
                store?.openInspectorTab(.subagent, title: OrbitL10n.tr("Subagent"), targetId: "\(hostId)::\(agentId)")
            },
            onOpenLink: { raw in
                if let url = URL(string: raw), OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                    NSWorkspace.shared.open(url)
                }
            },
            store: store,
            onOpenBrowser: { [weak store] raw in
                store?.openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: raw)
            }
        )
    }
}

@MainActor
func orbitAppendInspectorTextToComposer(
    _ text: String,
    store: OrbitMacAppStore,
    toastMessage: String? = nil
) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if store.composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        store.composer.text = trimmed
    } else {
        store.composer.text = "\(store.composer.text)\n\n\(trimmed)"
    }
    store.scheduleComposerDraftPersist()
    if let toastMessage {
        store.showToast(toastMessage, style: .success)
    }
}

func orbitFormatInspectorByteSize(_ bytes: UInt64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 {
        return String(format: "%.1f KB", Double(bytes) / 1024.0)
    }
    return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
}
