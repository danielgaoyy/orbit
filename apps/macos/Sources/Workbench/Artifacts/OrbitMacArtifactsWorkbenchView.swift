import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Artifacts Workbench View (Scoped Per-Tab, Live Version Reload, Safe WebKit SVG & Quiet 36pt Header)

private enum OrbitArtifactViewMode: String, CaseIterable, Hashable {
    case preview
    case source
    case history
}

private struct OrbitArtifactRevisionComparison: Equatable {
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

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedArtifactId: String?
    @State private var viewMode: OrbitArtifactViewMode = .preview
    @State private var viewingRevisionDetail: FfiArtifactDetail? = nil
    @State private var svgZoom: CGFloat = 1.0
    @State private var showDeleteConfirm: Bool = false
    @State private var mcpBridgeState = OrbitMcpAppBridgeState()
    @State private var isMcpConfirmLocked: Bool = false
    @State private var highlightedCodeLines: [FfiHighlightedLine] = []
    @State private var highlightedCacheKey: String = ""

    // Cached source lines + capped preview window for large >32 KB line-range commenting
    @State private var cachedSourceLines: [String] = []
    @State private var cachedSourceLinesKey: String = ""
    @State private var largeSourceLineLimit: Int = 500
    @State private var showFullRawLargeSource: Bool = false

    // Inline source line-commenting -> Send to Composer
    @State private var commentStartLine: Int? = nil
    @State private var commentEndLine: Int? = nil
    @State private var inlineCommentDraft: String = ""

    // History revision diff comparison state
    @State private var revisionComparison: OrbitArtifactRevisionComparison? = nil
    @State private var isLoadingRevisionDiff: Bool = false
    @State private var headerWidth: CGFloat = 420

    private var scope: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private var requestedTargetArtifactId: String? {
        if let tabTarget = tab?.targetId?.trimmingCharacters(in: .whitespacesAndNewlines), !tabTarget.isEmpty {
            return tabTarget
        }
        if let initial = initialArtifactId?.trimmingCharacters(in: .whitespacesAndNewlines), !initial.isEmpty {
            return initial
        }
        return nil
    }

    private func resolvedEffectiveArtifactId(in artifacts: [FfiArtifactSummary]) -> String? {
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

    private func tabLatestDetail(for artifactId: String?, hostId: String) -> FfiArtifactDetail? {
        guard let artifactId, !artifactId.isEmpty, !hostId.isEmpty else { return nil }
        let cacheKey = "\(hostId)::\(artifactId)::latest"
        if let cached = store.workbench.artifactDetailByCacheKey[cacheKey] {
            return cached
        }
        if store.resolvedWorkbenchHostId() == hostId,
           let global = store.activeArtifactDetail,
           global.summary.artifactId == artifactId {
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
        let latestDetail = tabLatestDetail(for: targetId, hostId: sc.hostId)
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
               detail.summary.version != latest {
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
                      updatedArtifacts.contains(where: { $0.artifactId == current }) {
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
                  let summaryVer = activeSummary?.version else {
                return
            }
            let cachedVer = tabLatestDetail(for: targetId, hostId: sc.hostId)?.summary.version
            if cachedVer == nil || cachedVer != summaryVer {
                Task { @MainActor in
                    _ = await store.loadArtifactDetailForTab(artifactId: targetId, version: nil, hostId: sc.hostId)
                }
            }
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
        .onChange(of: sourceKey, initial: true) { _, nextKey in
            guard nextKey != cachedSourceLinesKey else { return }
            cachedSourceLinesKey = nextKey
            largeSourceLineLimit = 500
            showFullRawLargeSource = false
            if let content = activeDetail?.content {
                cachedSourceLines = content
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map(String.init)
            } else {
                cachedSourceLines = []
            }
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
                  let core = store.session?.core else {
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
                        .font(.system(size: 9, weight: .semibold))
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
                .init(id: .source, value: .source, label: OrbitL10n.tr("Source")),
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
                .font(.system(size: 12, weight: .medium))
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
                    .font(.system(size: 12, weight: .semibold))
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
                        if let sessionScope = scope.sessionScope ?? store.activeScope {
                            Task { @MainActor in
                                await store.sendDirectMessage(to: sessionScope, prompt: text)
                            }
                        } else {
                            orbitAppendInspectorTextToComposer(text, store: store)
                        }
                        resolve(true, true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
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
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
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
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "bolt.slash.circle.fill")
                .font(.system(size: 12))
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
            Spacer(minLength: 6)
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
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)

            Button {
                mcpBridgeState.unboundToolFallback = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Dismiss"))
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
                    scope: scope
                )
                .padding(14)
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
            let hex = isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
            var t = Text(token.text).foregroundColor(hex.isEmpty ? fallback : Color(hex: hex))
            if token.bold { t = t.bold() }
            if token.italic { t = t.italic() }
            return acc + t
        }
    }

    // MARK: - Source Mode with Inline Line-Range Commenting -> Composer

    @ViewBuilder
    private func artifactSourceBody(detail: FfiArtifactDetail, palette: OrbitPalette) -> some View {
        let contentKey = "\(detail.summary.artifactId)::v\(detail.summary.version)::\(detail.content.utf8.count)"
        let isLargeFile = detail.content.utf8.count > 32_768
        let allLines = cachedSourceLines
        let visibleLimit = isLargeFile ? min(allLines.count, largeSourceLineLimit) : allLines.count
        let visibleLines = isLargeFile ? Array(allLines.prefix(visibleLimit)) : allLines

        VStack(spacing: 0) {
            if isLargeFile {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                    Text(
                        showFullRawLargeSource
                            ? OrbitL10n.fmt("Full raw text (%@ · %d lines)", orbitFormatInspectorByteSize(UInt64(detail.content.utf8.count)), allLines.count)
                            : OrbitL10n.fmt("Showing lines 1–%d of %d (%@) — click lines to comment", visibleLimit, allLines.count, orbitFormatInspectorByteSize(UInt64(detail.content.utf8.count)))
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    Spacer(minLength: 4)
                    if !showFullRawLargeSource && visibleLimit < allLines.count {
                        Button(OrbitL10n.tr("Load +500 lines")) {
                            largeSourceLineLimit = min(allLines.count, largeSourceLineLimit + 500)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    Button(showFullRawLargeSource ? OrbitL10n.tr("Line Comments") : OrbitL10n.tr("Raw Full Text")) {
                        showFullRawLargeSource.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.elevated)
                OrbitMacHairline()
            }

            if isLargeFile && showFullRawLargeSource {
                OrbitReadOnlyArtifactTextView(
                    content: detail.content,
                    contentKey: contentKey,
                    palette: palette,
                    fontSize: preferences.density.codeFontSize
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(visibleLines.enumerated()), id: \.offset) { idx, lineText in
                            let lineNum = idx + 1
                            let isSelected = isLineInSelection(lineNum)
                            HStack(alignment: .top, spacing: 8) {
                                Button {
                                    handleLineClick(lineNum)
                                } label: {
                                    Text("\(lineNum)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgFaint)
                                        .frame(minWidth: 34, alignment: .trailing)
                                }
                                .buttonStyle(.plain)
                                .help(OrbitL10n.tr("Click line to comment (Shift+Click for range)"))

                                Text(lineText.isEmpty ? " " : lineText)
                                    .font(.system(size: preferences.density.codeFontSize, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 1.5)
                            .background(isSelected ? palette.activeRowFill : Color.clear)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .background(palette.code)

                if let start = commentStartLine {
                    let end = commentEndLine ?? start
                    let rangeTag = start == end ? "L\(start)" : "L\(min(start, end))-L\(max(start, end))"
                    OrbitMacHairline()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(OrbitL10n.fmt("Comment on %@ (v%u, %@)", detail.summary.title, detail.summary.version, rangeTag))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer()
                            Button {
                                commentStartLine = nil
                                commentEndLine = nil
                                inlineCommentDraft = ""
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                        }
                        HStack(spacing: 6) {
                            TextField(OrbitL10n.tr("Add feedback about these lines…"), text: $inlineCommentDraft)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13))
                                .padding(.horizontal, 8)
                                .frame(height: 26)
                                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                                .onSubmit { sendInlineLineComment(detail: detail, start: min(start, end), end: max(start, end)) }
                            Button(OrbitL10n.tr("Send to Composer")) {
                                sendInlineLineComment(detail: detail, start: min(start, end), end: max(start, end))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(inlineCommentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(10)
                    .background(palette.drawer)
                }
            }
        }
    }

    // MARK: - History Mode with Inline Revision Diff Comparison

    @ViewBuilder
    private func artifactHistoryBody(
        detail: FfiArtifactDetail,
        scope: OrbitInspectorTabScopeContext,
        latestVersion: UInt32?,
        palette: OrbitPalette
    ) -> some View {
        let sorted = detail.revisions.sorted { $0.version > $1.version }
        let resolvedLatest = latestVersion ?? sorted.first?.version ?? detail.summary.version

        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if isLoadingRevisionDiff {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(OrbitL10n.tr("Computing revision diff…"))
                            .font(.system(size: 13))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if let comp = revisionComparison {
                    artifactRevisionDiffCard(comparison: comp, palette: palette)
                }

                if sorted.isEmpty {
                    Text(OrbitL10n.tr("Only one revision recorded."))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                        .padding(12)
                } else {
                    ForEach(Array(sorted.enumerated()), id: \.element.version) { idx, rev in
                        let isActive = detail.summary.version == rev.version
                        let previousRev = idx + 1 < sorted.count ? sorted[idx + 1] : nil
                        HStack(spacing: 8) {
                            Button {
                                loadArtifactRevision(
                                    artifactId: detail.summary.artifactId,
                                    version: rev.version,
                                    scope: scope
                                )
                            } label: {
                                HStack(spacing: 8) {
                                    Text("v\(rev.version)")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(palette.subtleFill, in: Capsule())

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(rev.summaryNote?.isEmpty == false ? (rev.summaryNote ?? "") : OrbitL10n.fmt("Revision %u", rev.version))
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(2)
                                        Text("\(orbitFormatInspectorByteSize(rev.byteLen)) · \(OrbitMacSidebarPresentation.formatCompactRelativeTime(rfc3339: rev.createdAtRfc3339))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                    }
                                    Spacer(minLength: 4)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if rev.version != resolvedLatest {
                                Button(OrbitL10n.tr("Compare with Latest")) {
                                    compareArtifactRevisions(
                                        artifactId: detail.summary.artifactId,
                                        baseVersion: rev.version,
                                        targetVersion: resolvedLatest,
                                        scope: scope
                                    )
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(isLoadingRevisionDiff)
                            } else if let prev = previousRev {
                                Button(OrbitL10n.fmt("Diff vs v%u", prev.version)) {
                                    compareArtifactRevisions(
                                        artifactId: detail.summary.artifactId,
                                        baseVersion: prev.version,
                                        targetVersion: rev.version,
                                        scope: scope
                                    )
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(isLoadingRevisionDiff)
                            }

                            if isActive {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                        }
                        .padding(10)
                        .background(
                            isActive ? palette.activeRowFill : palette.elevated,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                    }
                }
            }
            .padding(12)
        }
        .background(palette.canvas)
    }

    @ViewBuilder
    private func artifactRevisionDiffCard(
        comparison: OrbitArtifactRevisionComparison,
        palette: OrbitPalette
    ) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 9, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Text("v\(comparison.baseVersion) → v\(comparison.targetVersion)")
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                    Text("+\(comparison.diff.additions)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.added)
                    Text("-\(comparison.diff.deletions)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.removed)
                    if comparison.diff.truncated {
                        Text(OrbitL10n.tr("(truncated)"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Spacer()
                    Button {
                        revisionComparison = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Close Revision Diff"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(palette.drawer)

                OrbitMacHairline()

                if comparison.diff.additions == 0 && comparison.diff.deletions == 0 {
                    Text(OrbitL10n.tr("No line differences between these revisions."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .padding(10)
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(comparison.diff.lines) { line in
                                let bg: Color = {
                                    switch line.kind {
                                    case .added: return palette.added.opacity(0.14)
                                    case .removed: return palette.removed.opacity(0.14)
                                    case .unchanged: return Color.clear
                                    }
                                }()
                                let prefix: String = {
                                    switch line.kind {
                                    case .added: return "+"
                                    case .removed: return "-"
                                    case .unchanged: return " "
                                    }
                                }()
                                let prefixColor: Color = {
                                    switch line.kind {
                                    case .added: return palette.added
                                    case .removed: return palette.removed
                                    case .unchanged: return palette.fgFaint
                                    }
                                }()

                                HStack(spacing: 6) {
                                    Text(line.oldLineNumber.map(String.init) ?? "")
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.fgFaint)
                                        .frame(width: 28, alignment: .trailing)
                                    Text(line.newLineNumber.map(String.init) ?? "")
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.fgFaint)
                                        .frame(width: 28, alignment: .trailing)
                                    Text(prefix)
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(prefixColor)
                                    Text(line.text.isEmpty ? " " : line.text)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .textSelection(.enabled)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(bg)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(maxHeight: 280)
                    .background(palette.code)
                }
            }
        }
    }

    // MARK: - Artifact Actions

    private func isLineInSelection(_ lineNum: Int) -> Bool {
        guard let start = commentStartLine else { return false }
        let end = commentEndLine ?? start
        return lineNum >= min(start, end) && lineNum <= max(start, end)
    }

    private func handleLineClick(_ lineNum: Int) {
        let shiftHeld = NSEvent.modifierFlags.contains(.shift)
        if shiftHeld, commentStartLine != nil {
            commentEndLine = lineNum
        } else {
            commentStartLine = lineNum
            commentEndLine = lineNum
        }
    }

    private func sendInlineLineComment(detail: FfiArtifactDetail, start: Int, end: Int) {
        let note = inlineCommentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return }
        let range = start == end ? "L\(start)" : "L\(start)-L\(end)"
        let cleanTitle = detail.summary.title.replacingOccurrences(of: "\"", with: "'")
        let formatted = "Artifact \"\(cleanTitle)\" (v\(detail.summary.version), \(range)): \(note)"
        orbitAppendInspectorTextToComposer(formatted, store: store, toastMessage: OrbitL10n.tr("Sent artifact line comment to Composer"))
        inlineCommentDraft = ""
        commentStartLine = nil
        commentEndLine = nil
    }

    private func loadArtifactRevision(
        artifactId: String,
        version: UInt32,
        scope: OrbitInspectorTabScopeContext
    ) {
        let cacheKey = "\(scope.hostId)::\(artifactId)::v\(version)"
        if let cached = store.workbench.artifactDetailByCacheKey[cacheKey] {
            viewingRevisionDetail = cached
            viewMode = .preview
            return
        }
        Task { @MainActor in
            if let loaded = await store.loadArtifactDetailForTab(
                artifactId: artifactId,
                version: version,
                hostId: scope.hostId
            ) {
                viewingRevisionDetail = loaded
                viewMode = .preview
            }
        }
    }

    private func compareArtifactRevisions(
        artifactId: String,
        baseVersion: UInt32,
        targetVersion: UInt32,
        scope: OrbitInspectorTabScopeContext
    ) {
        isLoadingRevisionDiff = true
        Task { @MainActor in
            defer { isLoadingRevisionDiff = false }
            let baseKey = "\(scope.hostId)::\(artifactId)::v\(baseVersion)"
            let targetKey = "\(scope.hostId)::\(artifactId)::v\(targetVersion)"
            let baseDetail: FfiArtifactDetail?
            if let cached = store.workbench.artifactDetailByCacheKey[baseKey] {
                baseDetail = cached
            } else {
                baseDetail = await store.loadArtifactDetailForTab(
                    artifactId: artifactId,
                    version: baseVersion,
                    hostId: scope.hostId
                )
            }
            let targetDetail: FfiArtifactDetail?
            if let cached = store.workbench.artifactDetailByCacheKey[targetKey] {
                targetDetail = cached
            } else {
                targetDetail = await store.loadArtifactDetailForTab(
                    artifactId: artifactId,
                    version: targetVersion,
                    hostId: scope.hostId
                )
            }
            guard let oldContent = baseDetail?.content, let newContent = targetDetail?.content else {
                return
            }
            let diff = await Task.detached(priority: .userInitiated) {
                OrbitArtifactRevisionDiffLogic.diff(oldText: oldContent, newText: newContent)
            }.value
            guard !Task.isCancelled else { return }
            revisionComparison = OrbitArtifactRevisionComparison(
                baseVersion: baseVersion,
                targetVersion: targetVersion,
                diff: diff
            )
        }
    }

    private func deleteArtifact(artifactId: String, scope: OrbitInspectorTabScopeContext) async {
        guard let core = store.session?.core, !scope.hostId.isEmpty else { return }
        let hid = scope.hostId
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deleteArtifact(hostId: hid, artifactId: artifactId)
            }
            viewingRevisionDetail = nil
            revisionComparison = nil
            store.workbench.artifactDetailByCacheKey.removeValue(forKey: "\(hid)::\(artifactId)::latest")
            if store.activeArtifactDetail?.summary.artifactId == artifactId {
                store.activeArtifactDetail = nil
            }
            selectedArtifactId = nil
            await store.refreshArtifactsScoped(hostId: hid, workspaceId: scope.workspaceId)
            let nextList = store.artifacts(hostId: hid, workspaceId: scope.workspaceId)
            if let first = nextList.first {
                selectedArtifactId = first.artifactId
                _ = await store.loadArtifactDetailForTab(artifactId: first.artifactId, version: nil, hostId: hid)
            }
            store.showToast(OrbitL10n.tr("Deleted artifact"), style: .success)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func downloadArtifact(_ detail: FfiArtifactDetail) {
        let slug = detail.summary.title
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9._-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let baseName = slug.isEmpty ? "artifact" : slug
        let ext: String = {
            switch detail.summary.kind {
            case .markdown: return "md"
            case .html, .mcpApp: return "html"
            case .svg: return "svg"
            case .mermaid: return "mmd"
            case .code:
                let lang = (detail.summary.language ?? "").lowercased()
                return lang.isEmpty ? "txt" : lang
            }
        }()

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(baseName)-v\(detail.summary.version).\(ext)"
        panel.canCreateDirectories = true
        let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let targetUrl = panel.url else { return }
            do {
                try Data(detail.content.utf8).write(to: targetUrl, options: .atomic)
                store.showToast(OrbitL10n.fmt("Saved %@", targetUrl.lastPathComponent), style: .success)
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in
                Task { @MainActor in handleResponse(response) }
            }
        } else {
            panel.begin { response in
                Task { @MainActor in handleResponse(response) }
            }
        }
    }

    private func sfSymbolForArtifactKind(_ kind: FfiArtifactKind) -> String {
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

// MARK: - Safe SVG Preview (NSImage Fast-Path + Sandboxed WebKit CSS/Modern SVG Renderer + 25–400% Zoom)

private struct OrbitSafeSvgArtifactView: View {
    let svgContent: String
    let contentKey: String
    let hostId: String
    let artifactId: String
    let artifactVersion: UInt32
    @Binding var zoom: CGFloat
    let palette: OrbitPalette
    let bridgeState: OrbitMcpAppBridgeState

    @State private var cachedContentKey: String = ""
    @State private var cachedSanitizedSvg: String = ""
    @State private var cachedNsImage: NSImage? = nil
    @State private var cachedUseWebKit: Bool = false
    @State private var cachedHasSvgTag: Bool = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if !cachedUseWebKit, let img = cachedNsImage {
                ScrollView([.horizontal, .vertical]) {
                    let baseSize = img.size.width > 0 && img.size.height > 0
                        ? img.size
                        : CGSize(width: 480, height: 320)
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: max(60, baseSize.width * zoom), height: max(60, baseSize.height * zoom))
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(palette.canvas)
            } else if cachedHasSvgTag {
                let baseHtml = OrbitSafeSvgRenderingLogic.buildZoomedSvgDocument(
                    sanitizedSvg: cachedSanitizedSvg,
                    zoom: 1.0,
                    isDark: palette.isDark
                )
                OrbitMcpAppWebView(
                    htmlContent: baseHtml,
                    contentKey: "svg::\(contentKey)::\(palette.isDark)",
                    hostId: hostId,
                    artifactId: artifactId,
                    artifactVersion: artifactVersion,
                    isDark: palette.isDark,
                    enableMcpBridge: false,
                    allowInlineScripts: false,
                    svgZoom: zoom,
                    desktop: nil,
                    bridgeState: bridgeState
                )
            } else {
                OrbitInspectorStateView(
                    kind: .empty(systemImage: "photo.artframe"),
                    title: OrbitL10n.tr("Unable to render SVG preview"),
                    palette: palette
                )
            }

            // Floating 25%–400% Zoom Pill
            HStack(spacing: 6) {
                Button {
                    zoom = max(0.25, ((zoom - 0.25) * 100).rounded() / 100)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.plain)
                .disabled(zoom <= 0.25)

                Button {
                    zoom = 1.0
                } label: {
                    Text("\(Int((zoom * 100).rounded()))%")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .frame(minWidth: 40)
                }
                .buttonStyle(.plain)

                Button {
                    zoom = min(4.0, ((zoom + 0.25) * 100).rounded() / 100)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.plain)
                .disabled(zoom >= 4.0)
            }
            .foregroundStyle(palette.fgPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .orbitLiquidGlassSurface(cornerRadius: 14, interactive: true)
            .padding(12)
        }
        .onChange(of: contentKey, initial: true) { _, nextKey in
            guard nextKey != cachedContentKey else { return }
            cachedContentKey = nextKey
            let sanitized = OrbitSafeSvgRenderingLogic.sanitizeSvgMarkup(svgContent)
            let img = sanitized.data(using: .utf8).flatMap { NSImage(data: $0) }
            cachedSanitizedSvg = sanitized
            cachedNsImage = img
            cachedUseWebKit = OrbitSafeSvgRenderingLogic.requiresWebKitFallback(
                sanitizedSvg: sanitized,
                nsImage: img
            )
            cachedHasSvgTag = sanitized.lowercased().contains("<svg")
        }
    }
}
