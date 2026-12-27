import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Artifacts Workbench View (Scoped Per-Tab, Live Version Reload, Safe WebKit SVG & Quiet 36pt Header)

enum OrbitArtifactViewMode: String, CaseIterable, Hashable {
    case preview
    case source
    case history
}

struct OrbitArtifactRevisionComparison: Equatable {
    let baseVersion: UInt32
    let targetVersion: UInt32
    let diff: OrbitArtifactRevisionDiffLogic.DiffResult
}

struct OrbitMacArtifactsWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var initialArtifactId: String? = nil
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @Environment(\.colorScheme) var colorScheme
    @State var selectedArtifactId: String?
    @State var viewMode: OrbitArtifactViewMode = .preview
    @State var viewingRevisionDetail: FfiArtifactDetail? = nil
    @State var svgZoom: CGFloat = 1.0
    @State var showDeleteConfirm: Bool = false
    @State var mcpBridgeState = OrbitMcpAppBridgeState()
    @State var isMcpConfirmLocked: Bool = false
    @State var highlightedCodeLines: [FfiHighlightedLine] = []
    @State var highlightedCacheKey: String = ""

    // Deferred off-main source line cache (populated only when entering `.source` mode)
    @State var cachedSourceLines: [String] = []
    @State var cachedSourceLinesKey: String = ""
    @State var isSplittingSourceLines: Bool = false
    @State var largeSourceLineLimit: Int = 500
    @State var showFullRawLargeSource: Bool = false

    // Inline source line-commenting -> Send to Composer
    @State var commentStartLine: Int? = nil
    @State var commentEndLine: Int? = nil
    @State var inlineCommentDraft: String = ""

    // History revision diff comparison state
    @State var revisionComparison: OrbitArtifactRevisionComparison? = nil
    @State var isLoadingRevisionDiff: Bool = false
    @State var headerWidth: CGFloat = 420

    var scope: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    var requestedTargetArtifactId: String? {
        if let tabTarget = tab?.targetId?.trimmingCharacters(in: .whitespacesAndNewlines), !tabTarget.isEmpty {
            return tabTarget
        }
        if let initial = initialArtifactId?.trimmingCharacters(in: .whitespacesAndNewlines), !initial.isEmpty {
            return initial
        }
        return nil
    }

    func resolvedEffectiveArtifactId(in artifacts: [FfiArtifactSummary]) -> String? {
        if let selected = selectedArtifactId, !selected.isEmpty {
            if artifacts.isEmpty || artifacts.contains(where: { $0.artifactId == selected }) {
                return selected
            }
        }
        if let requested = requestedTargetArtifactId {
            return requested
        }
        return artifacts.first?.artifactId
    }

    func tabLatestDetail(for artifactId: String?, scope: OrbitInspectorTabScopeContext) -> FfiArtifactDetail? {
        guard let artifactId, !artifactId.isEmpty, !scope.hostId.isEmpty else { return nil }
        let cacheKey = "\(scope.hostId)::\(artifactId)::latest"
        if let cached = store.workbench.artifactDetailByCacheKey[cacheKey] {
            return cached
        }
        if scope.matchesActiveStoreHost(store),
           let global = store.activeArtifactDetail,
           global.summary.artifactId == artifactId
        {
            return global
        }
        return nil
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sc = scope
        let artifacts = store.artifacts(hostId: sc.hostId, workspaceId: sc.workspaceId)
        let isLoadingArtifacts = store.workbench.inFlightArtifactHosts.contains(sc.hostId)
        let targetId = resolvedEffectiveArtifactId(in: artifacts)
        let activeSummary = targetId.flatMap { id in artifacts.first(where: { $0.artifactId == id }) }
        let latestDetail = tabLatestDetail(for: targetId, scope: sc)
        let activeDetail: FfiArtifactDetail? = {
            if let rev = viewingRevisionDetail, rev.summary.artifactId == targetId {
                return rev
            }
            return latestDetail
        }()
        let latestVersion = activeSummary?.version ?? latestDetail?.summary.version
        let sourceKey = activeDetail.map { "\($0.summary.artifactId)::v\($0.summary.version)::\($0.content.utf8.count)" } ?? ""
        let liveVersionWatchKey = "\(sc.hostId)::\(targetId ?? "")::v\(activeSummary?.version ?? 0)"

        VStack(spacing: 0) {
            artifactsHeader(
                palette: palette,
                scope: sc,
                artifacts: artifacts,
                activeSummary: activeSummary,
                detail: activeDetail
            )

            if showDeleteConfirm, let detail = activeDetail {
                OrbitInspectorInlineConfirmBar(
                    message: OrbitL10n.fmt("Remove '%@' and all its revisions from this host?", detail.summary.title),
                    confirmTitle: OrbitL10n.tr("Delete"),
                    isDestructive: true,
                    palette: palette,
                    onConfirm: {
                        showDeleteConfirm = false
                        Task { @MainActor in
                            await deleteArtifact(artifactId: detail.summary.artifactId, scope: sc)
                        }
                    },
                    onCancel: {
                        showDeleteConfirm = false
                    }
                )
            }

            if let detail = activeDetail,
               let latest = latestVersion,
               detail.summary.version != latest
            {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.warning)
                    Text(OrbitL10n.fmt("Viewing historical revision v%u (latest is v%u)", detail.summary.version, latest))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Spacer()
                    Button(OrbitL10n.tr("Latest")) {
                        viewingRevisionDetail = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(palette.warning.opacity(0.10))
                OrbitMacHairline()
            }

            if let pending = mcpBridgeState.pendingConfirmation {
                mcpConfirmationBanner(pending: pending, scope: sc, palette: palette)
                OrbitMacHairline()
            }

            if let fallback = mcpBridgeState.unboundToolFallback, let detail = activeDetail {
                mcpUnboundFallbackBanner(fallback: fallback, detail: detail, palette: palette)
                OrbitMacHairline()
            }

            if let detail = activeDetail {
                switch viewMode {
                case .preview:
                    artifactPreviewBody(detail: detail, scope: sc, palette: palette)
                case .source:
                    artifactSourceBody(detail: detail, palette: palette)
                case .history:
                    artifactHistoryBody(detail: detail, scope: sc, latestVersion: latestVersion, palette: palette)
                }
            } else if isLoadingArtifacts || (targetId != nil && latestDetail == nil && !artifacts.isEmpty) {
                OrbitInspectorStateView(
                    kind: .loading,
                    title: OrbitL10n.tr("Loading artifact…"),
                    palette: palette
                )
            } else {
                OrbitInspectorStateView(
                    kind: .empty(systemImage: "sparkles.rectangle.stack"),
                    title: OrbitL10n.tr("No artifacts yet"),
                    detail: OrbitL10n.tr("Generated documents, diagrams, tables, and interactive previews appear here."),
                    palette: palette
                )
            }
        }
        .background(palette.canvas)
        .task(id: "\(sc.hostId)::\(sc.workspaceId ?? "")::\(sc.agentId)::\(requestedTargetArtifactId ?? "")") {
            guard !sc.hostId.isEmpty else { return }
            viewingRevisionDetail = nil
            revisionComparison = nil
            showDeleteConfirm = false
            mcpBridgeState.pendingConfirmation = nil
            mcpBridgeState.unboundToolFallback = nil
            await store.refreshArtifactsScoped(hostId: sc.hostId, workspaceId: sc.workspaceId)
            let updatedArtifacts = store.artifacts(hostId: sc.hostId, workspaceId: sc.workspaceId)
            if let requested = requestedTargetArtifactId {
                selectedArtifactId = requested
                _ = await store.loadArtifactDetailForTab(artifactId: requested, version: nil, hostId: sc.hostId)
            } else if let current = selectedArtifactId,
                      updatedArtifacts.contains(where: { $0.artifactId == current })
            {
                _ = await store.loadArtifactDetailForTab(artifactId: current, version: nil, hostId: sc.hostId)
            } else if let first = updatedArtifacts.first {
                selectedArtifactId = first.artifactId
                _ = await store.loadArtifactDetailForTab(artifactId: first.artifactId, version: nil, hostId: sc.hostId)
            }
        }
        .onChange(of: tab?.focusNonce ?? 0) { _, _ in
            guard let target = requestedTargetArtifactId, !sc.hostId.isEmpty else { return }
            selectedArtifactId = target
            viewingRevisionDetail = nil
            revisionComparison = nil
            showDeleteConfirm = false
            mcpBridgeState.pendingConfirmation = nil
            mcpBridgeState.unboundToolFallback = nil
            Task { @MainActor in
                store.requestArtifacts(hostId: sc.hostId, workspaceId: sc.workspaceId)
                _ = await store.loadArtifactDetailForTab(artifactId: target, version: nil, hostId: sc.hostId)
            }
        }
        .onChange(of: liveVersionWatchKey) { _, _ in
            guard let targetId,
                  !sc.hostId.isEmpty,
                  let summaryVer = activeSummary?.version else
            {
                return
            }
            let cachedVer = tabLatestDetail(for: targetId, scope: sc)?.summary.version
            if cachedVer == nil || cachedVer != summaryVer {
                Task { @MainActor in
                    _ = await store.loadArtifactDetailForTab(artifactId: targetId, version: nil, hostId: sc.hostId)
                }
            }
        }
        .task(id: "ensure-detail::\(sc.hostId)::\(targetId ?? "")::\(latestDetail == nil ? 0 : 1)::\(artifacts.isEmpty ? 0 : 1)") {
            guard latestDetail == nil,
                  let targetId,
                  !targetId.isEmpty,
                  !sc.hostId.isEmpty,
                  !artifacts.isEmpty else { return }
            _ = await store.loadArtifactDetailForTab(artifactId: targetId, version: nil, hostId: sc.hostId)
        }
        .task(id: mcpBridgeState.pendingConfirmation) {
            guard mcpBridgeState.pendingConfirmation != nil else {
                isMcpConfirmLocked = false
                return
            }
            let remaining = mcpBridgeState.confirmReadyAt.timeIntervalSinceNow
            if remaining > 0 {
                isMcpConfirmLocked = true
                let delayNs = UInt64(ceil(remaining * 1_000_000_000))
                try? await Task.sleep(nanoseconds: delayNs)
                if !Task.isCancelled {
                    isMcpConfirmLocked = false
                }
            } else {
                isMcpConfirmLocked = false
            }
        }
        .onChange(of: sourceKey) { _, nextKey in
            if nextKey != cachedSourceLinesKey {
                cachedSourceLines = []
                cachedSourceLinesKey = ""
                largeSourceLineLimit = 500
                showFullRawLargeSource = false
            }
        }
        // Defer source line splitting until `.source` mode and offload off-main via `Task.detached`!
        .task(id: "src-split::\(viewMode == .source ? 1 : 0)::\(sourceKey)") {
            guard viewMode == .source else { return }
            guard !sourceKey.isEmpty, let content = activeDetail?.content else {
                cachedSourceLines = []
                cachedSourceLinesKey = ""
                isSplittingSourceLines = false
                return
            }
            guard sourceKey != cachedSourceLinesKey else { return }
            isSplittingSourceLines = true
            defer { isSplittingSourceLines = false }
            let raw = content
            let worker = Task.detached(priority: .userInitiated) {
                raw
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map(String.init)
            }
            let lines = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            cachedSourceLines = lines
            cachedSourceLinesKey = sourceKey
        }
        .onChange(of: selectedArtifactId) { _, _ in
            mcpBridgeState.pendingConfirmation = nil
            mcpBridgeState.unboundToolFallback = nil
            mcpBridgeState.requestedHeight = nil
            revisionComparison = nil
            showDeleteConfirm = false
        }
        .onChange(of: activeDetail?.summary.artifactId) { _, _ in
            mcpBridgeState.pendingConfirmation = nil
            mcpBridgeState.unboundToolFallback = nil
            mcpBridgeState.requestedHeight = nil
            revisionComparison = nil
            showDeleteConfirm = false
        }
        .onChange(of: viewMode) { _, _ in
            mcpBridgeState.pendingConfirmation = nil
        }
        .task(id: highlightTaskId(for: activeDetail)) {
            guard let detail = activeDetail,
                  detail.summary.kind == .code,
                  detail.content.utf8.count <= 65_536,
                  let core = store.session?.core else
            {
                return
            }
            let key = highlightTaskId(for: detail)
            guard key != highlightedCacheKey else { return }
            let lang = detail.summary.language ?? "text"
            let code = detail.content
            let result: FfiHighlightedCode = await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.highlightWorkspaceCode(
                    req: FfiHighlightWorkspaceCodeRequest(language: lang, code: code, maxLines: 500, plainLineNumbers: [])
                )
            }
            guard !Task.isCancelled else { return }
            highlightedCodeLines = result.lines
            highlightedCacheKey = key
        }
    }

    private func highlightTaskId(for detail: FfiArtifactDetail?) -> String {
        guard let detail else { return "" }
        return "\(detail.summary.artifactId)::v\(detail.summary.version)::\(detail.content.utf8.count)"
    }

    // MARK: - Responsive Quiet Header (`36pt` Wide / Compact 2-Row Below `380pt`)

    @ViewBuilder
    private func artifactsHeader(
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext,
        artifacts: [FfiArtifactSummary],
        activeSummary: FfiArtifactSummary?,
        detail: FfiArtifactDetail?
    ) -> some View {
        let displayTitle = detail?.summary.title ?? activeSummary?.title ?? OrbitL10n.tr("Artifacts")
        let displayKind = detail?.summary.kind ?? activeSummary?.kind
        let displayVersion = detail?.summary.version ?? activeSummary?.version
        let isCompactHeader = detail != nil && headerWidth < 380

        VStack(spacing: 0) {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    artifactPickerPill(
                        displayTitle: displayTitle,
                        displayKind: displayKind,
                        displayVersion: displayVersion,
                        artifacts: artifacts,
                        scope: scope,
                        palette: palette
                    )

                    Spacer(minLength: 4)

                    if let detail {
                        if !isCompactHeader {
                            artifactModeSegmentedControl(palette: palette)
                        }
                        artifactActionsOverflowMenu(detail: detail, palette: palette)
                    }
                }
                .frame(height: 24)

                if isCompactHeader, detail != nil {
                    HStack(spacing: 0) {
                        artifactModeSegmentedControl(palette: palette)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                GeometryReader { geo in
                    palette.drawer
                        .onAppear { headerWidth = geo.size.width }
                        .onChange(of: geo.size.width) { _, nextWidth in headerWidth = nextWidth }
                }
            )

            OrbitMacHairline()
        }
    }

    @ViewBuilder
    private func artifactPickerPill(
        displayTitle: String,
        displayKind: FfiArtifactKind?,
        displayVersion: UInt32?,
        artifacts: [FfiArtifactSummary],
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        if artifacts.count > 1 {
            Menu {
                ForEach(artifacts, id: \.artifactId) { item in
                    Button {
                        selectArtifact(item.artifactId, scope: scope)
                    } label: {
                        Label("\(item.title) (v\(item.version))", systemImage: sfSymbolForArtifactKind(item.kind))
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: displayKind.map(sfSymbolForArtifactKind) ?? "sparkles.rectangle.stack")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Text(displayTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if let ver = displayVersion {
                        Text("v\(ver)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
        } else {
            HStack(spacing: 5) {
                Image(systemName: displayKind.map(sfSymbolForArtifactKind) ?? "sparkles.rectangle.stack")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                Text(displayTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                if let ver = displayVersion {
                    Text("v\(ver)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(palette.subtleFill, in: Capsule())
                }
            }
        }
    }

    @ViewBuilder
    private func artifactModeSegmentedControl(palette: OrbitPalette) -> some View {
        OrbitInspectorSegmentedControl(
            segments: [
                .init(id: .preview, value: .preview, label: OrbitL10n.tr("Preview")),
                .init(id: .source, value: .source, label: OrbitL10n.tr("sidePanel.viewSource", defaultValue: "Source")),
                .init(id: .history, value: .history, label: OrbitL10n.tr("History")),
            ],
            selection: $viewMode,
            palette: palette
        )
    }

    @ViewBuilder
    private func artifactActionsOverflowMenu(detail: FfiArtifactDetail, palette: OrbitPalette) -> some View {
        Menu {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(detail.content, forType: .string)
                store.showToast(OrbitL10n.tr("Copied artifact content"), style: .info)
            } label: {
                Label(OrbitL10n.tr("Copy Content"), systemImage: "doc.on.doc")
            }

            Button {
                downloadArtifact(detail)
            } label: {
                Label(OrbitL10n.tr("Save Artifact As…"), systemImage: "arrow.down.circle")
            }

            Divider()

            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                Label(OrbitL10n.tr("Delete Artifact…"), systemImage: "trash")
            }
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
        .help(OrbitL10n.tr("Artifact Actions"))
    }

    private func selectArtifact(_ artifactId: String, scope: OrbitInspectorTabScopeContext) {
        selectedArtifactId = artifactId
        viewingRevisionDetail = nil
        revisionComparison = nil
        commentStartLine = nil
        commentEndLine = nil
        showDeleteConfirm = false
        mcpBridgeState.pendingConfirmation = nil
        mcpBridgeState.unboundToolFallback = nil
        Task { @MainActor in
            _ = await store.loadArtifactDetailForTab(artifactId: artifactId, version: nil, hostId: scope.hostId)
        }
    }

    // MARK: - MCP App Confirmation & Fallback Banners

    @ViewBuilder
    private func mcpConfirmationBanner(
        pending: OrbitMcpPendingConfirmation,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                switch pending {
                case let .openLink(_, url):
                    Text(OrbitL10n.fmt("MCP App requests opening %@", url.absoluteString))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                case let .message(_, text):
                    Text(OrbitL10n.fmt("MCP App wants to send message: \"%@\"", String(text.prefix(120))))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                case let .updateModelContext(_, note):
                    Text(OrbitL10n.fmt("MCP App context update: \"%@\"", String(note.prefix(120))))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                case let .toolCall(_, name, _, _):
                    Text(OrbitL10n.fmt("Allow MCP tool call '%@'?", name))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                }
                Spacer()
            }

            if case let .toolCall(_, _, _, preview) = pending {
                Text(preview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(5)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.code, in: RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 6) {
                Spacer()
                Button(OrbitL10n.tr("Deny")) {
                    if let resolve = mcpBridgeState.resolveConfirmation {
                        resolve(false, false)
                    } else {
                        mcpBridgeState.pendingConfirmation = nil
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                if case let .message(_, text) = pending {
                    Button(OrbitL10n.tr("Insert in Composer")) {
                        guard !isMcpConfirmLocked, Date() >= mcpBridgeState.confirmReadyAt else { return }
                        guard let resolve = mcpBridgeState.resolveConfirmation else {
                            mcpBridgeState.pendingConfirmation = nil
                            return
                        }
                        orbitAppendInspectorTextToComposer(text, store: store, toastMessage: OrbitL10n.tr("Inserted MCP App message"))
                        resolve(true, false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isMcpConfirmLocked)

                    Button(OrbitL10n.tr("Send to Agent")) {
                        guard !isMcpConfirmLocked, Date() >= mcpBridgeState.confirmReadyAt else { return }
                        guard let resolve = mcpBridgeState.resolveConfirmation else {
                            mcpBridgeState.pendingConfirmation = nil
                            return
                        }
                        let targetScope = scope.sessionScope ?? (scope.matchesActiveStoreHost(store) ? store.activeScope : nil)
                        if let targetScope {
                            Task { @MainActor in
                                await store.sendDirectMessage(to: targetScope, prompt: text)
                            }
                        } else {
                            orbitAppendInspectorTextToComposer(text, store: store)
                        }
                        resolve(true, true)
                    }
                    .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                    .disabled(isMcpConfirmLocked)
                } else {
                    Button(OrbitL10n.tr("Allow")) {
                        guard !isMcpConfirmLocked, Date() >= mcpBridgeState.confirmReadyAt else { return }
                        guard let resolve = mcpBridgeState.resolveConfirmation else {
                            mcpBridgeState.pendingConfirmation = nil
                            return
                        }
                        if case let .updateModelContext(_, note) = pending {
                            orbitAppendInspectorTextToComposer(note, store: store, toastMessage: OrbitL10n.tr("Attached MCP context"))
                        }
                        resolve(true, false)
                    }
                    .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                    .disabled(isMcpConfirmLocked)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.accentSky.opacity(0.09))
    }

    @ViewBuilder
    private func mcpUnboundFallbackBanner(
        fallback: OrbitMcpUnboundToolFallback,
        detail: FfiArtifactDetail,
        palette: OrbitPalette
    ) -> some View {
        let infoRow = HStack(alignment: .top, spacing: 8) {
            Image(systemName: "bolt.slash.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.warning)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(OrbitL10n.fmt("MCP server unbound for '%@'", fallback.toolName))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(fallback.errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(2)
            }
        }

        let actionsRow = HStack(spacing: 6) {
            Button(OrbitL10n.tr("Send Request to Composer")) {
                let cleanTitle = detail.summary.title.replacingOccurrences(of: "\"", with: "'")
                let prompt = """
                Run MCP tool `\(fallback.toolName)` requested by Artifact "\(cleanTitle)" (v\(detail.summary.version)):
                ```json
                \(fallback.argumentsJson)
                ```
                """
                store.sendPromptTextToComposer(prompt, autoSubmit: false)
                mcpBridgeState.unboundToolFallback = nil
            }
            .buttonStyle(OrbitMacProminentCapsuleButtonStyle())

            Button {
                mcpBridgeState.unboundToolFallback = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Dismiss"))
        }
        .fixedSize()

        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 8) {
                infoRow
                Spacer(minLength: 6)
                actionsRow
            }
            VStack(alignment: .leading, spacing: 6) {
                infoRow
                HStack {
                    Spacer(minLength: 0)
                    actionsRow
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.warning.opacity(0.10))
    }

    // MARK: - Kind-Specific Artifact Preview Renderers

    @ViewBuilder
    private func artifactPreviewBody(
        detail: FfiArtifactDetail,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        let contentKey = "\(detail.summary.artifactId)::v\(detail.summary.version)::\(detail.summary.updatedAtRfc3339)::\(detail.content.utf8.count)"
        let lang = (detail.summary.language ?? "").lowercased()
        let mime = (detail.summary.mimeType ?? "").lowercased()

        switch detail.summary.kind {
        case .markdown:
            ScrollView {
                OrbitInspectorAsyncMarkdownView(
                    markdown: detail.content,
                    density: preferences.density,
                    compact: false,
                    store: store,
                    cacheKey: "art-md::\(contentKey)",
                    scope: scope,
                    virtualized: true
                )
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(OrbitMacMarkdownScrollViewBridge().allowsHitTesting(false))
            }
            .background(palette.canvas)

        case .html, .mcpApp:
            let isMcpApp = detail.summary.kind == .mcpApp
            mcpAppWebPreviewContainer(
                htmlContent: detail.content,
                contentKey: contentKey,
                scope: scope,
                artifactId: detail.summary.artifactId,
                artifactVersion: detail.summary.version,
                isMcpApp: isMcpApp,
                palette: palette
            )
            .id("mcp-web::\(isMcpApp ? "mcp" : "html")")

        case .svg:
            OrbitSafeSvgArtifactView(
                svgContent: detail.content,
                contentKey: contentKey,
                hostId: scope.hostId,
                artifactId: detail.summary.artifactId,
                artifactVersion: detail.summary.version,
                zoom: $svgZoom,
                palette: palette,
                bridgeState: mcpBridgeState
            )

        case .mermaid:
            ScrollView {
                OrbitMacDiagramBlockView(
                    store: store,
                    language: "mermaid",
                    source: detail.content,
                    palette: palette
                )
                .padding(12)
            }
            .background(palette.canvas)

        case .code:
            let parseCacheKey = "\(detail.summary.artifactId)::v\(detail.summary.version)::\(detail.content.utf8.count)"
            if lang == "json" || mime.contains("json") {
                OrbitArtifactJsonTreeView(rawJson: detail.content, cacheKey: parseCacheKey, palette: palette)
            } else if lang == "csv" || lang == "tsv" || mime.contains("csv") {
                OrbitArtifactCsvTableView(
                    rawCsv: detail.content,
                    cacheKey: parseCacheKey,
                    delimiter: lang == "tsv" ? "\t" : ",",
                    palette: palette
                )
            } else if OrbitSandboxedWebPolicy.looksLikeInlineHtml(detail.content) && (lang == "html" || mime.contains("html")) {
                mcpAppWebPreviewContainer(
                    htmlContent: detail.content,
                    contentKey: contentKey,
                    scope: scope,
                    artifactId: detail.summary.artifactId,
                    artifactVersion: detail.summary.version,
                    isMcpApp: false,
                    palette: palette
                )
            } else if detail.content.utf8.count > 65_536 {
                OrbitReadOnlyArtifactTextView(
                    content: detail.content,
                    contentKey: contentKey,
                    palette: palette,
                    fontSize: preferences.density.codeFontSize
                )
            } else {
                highlightedCodePreview(detail: detail, palette: palette)
            }
        }
    }

    @ViewBuilder
    private func mcpAppWebPreviewContainer(
        htmlContent: String,
        contentKey: String,
        scope: OrbitInspectorTabScopeContext,
        artifactId: String,
        artifactVersion: UInt32,
        isMcpApp: Bool,
        palette: OrbitPalette
    ) -> some View {
        GeometryReader { geo in
            let viewportHeight = max(160, geo.size.height)
            let requested = mcpBridgeState.requestedHeight.map { min(4_000, max(160, $0)) }
            let targetHeight = max(viewportHeight, requested ?? viewportHeight)

            ScrollView(.vertical, showsIndicators: (requested ?? 0) > viewportHeight) {
                OrbitMcpAppWebView(
                    htmlContent: htmlContent,
                    contentKey: contentKey,
                    hostId: scope.hostId,
                    artifactId: artifactId,
                    artifactVersion: artifactVersion,
                    isDark: palette.isDark,
                    enableMcpBridge: isMcpApp,
                    desktop: isMcpApp ? store.desktopBridge : nil,
                    bridgeState: mcpBridgeState
                )
                .frame(width: max(120, geo.size.width), height: targetHeight)
            }
        }
    }

    @ViewBuilder
    private func highlightedCodePreview(detail: FfiArtifactDetail, palette: OrbitPalette) -> some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 1) {
                if !highlightedCodeLines.isEmpty {
                    ForEach(highlightedCodeLines, id: \.lineNumber) { line in
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(line.lineNumber)")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgFaint)
                                .frame(minWidth: 34, alignment: .trailing)
                            highlightedLineText(line, isDark: palette.isDark, fallback: palette.fgPrimary)
                                .font(.system(size: preferences.density.codeFontSize, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                } else {
                    Text(detail.content)
                        .font(.system(size: preferences.density.codeFontSize, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
        }
        .background(palette.code)
    }

    private func highlightedLineText(_ line: FfiHighlightedLine, isDark: Bool, fallback: Color) -> Text {
        if line.tokens.isEmpty { return Text(" ") }
        return line.tokens.reduce(Text("")) { acc, token in
            let rgb = isDark ? token.fgRgb : (token.lightFgRgb != 0 ? token.lightFgRgb : token.fgRgb)
            let tokenColor: Color
            if rgb != 0, let fast = OrbitSyntaxHighlightRenderer.packedRgbSwiftUIColor(rgb) {
                tokenColor = fast
            } else {
                let hex = isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
                tokenColor = hex.isEmpty ? fallback : Color(hex: hex)
            }
            var t = Text(token.text).foregroundColor(tokenColor)
            if token.bold { t = t.bold() }
            if token.italic { t = t.italic() }
            return acc + t
        }
    }

    func sfSymbolForArtifactKind(_ kind: FfiArtifactKind) -> String {
        switch kind {
        case .markdown: return "doc.richtext"
        case .html: return "safari"
        case .mcpApp: return "app.dashed"
        case .svg: return "photo.artframe"
        case .mermaid: return "point.3.connected.trianglepath.dotted"
        case .code: return "chevron.left.forwardslash.chevron.right"
        }
    }
}
