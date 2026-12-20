import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Artifacts Source Mode, History Revision Diff, Actions & Off-Main Safe SVG Preview

extension OrbitMacArtifactsWorkbenchView {

    // MARK: - Source Mode with Inline Line-Range Commenting -> Composer

    @ViewBuilder
    func artifactSourceBody(detail: FfiArtifactDetail, palette: OrbitPalette) -> some View {
        let contentKey = "\(detail.summary.artifactId)::v\(detail.summary.version)::\(detail.content.utf8.count)"
        let isLargeFile = detail.content.utf8.count > 32_768
        let allLines = cachedSourceLines
        let visibleLimit = isLargeFile ? min(allLines.count, largeSourceLineLimit) : allLines.count
        let visibleLines = isLargeFile ? Array(allLines.prefix(visibleLimit)) : allLines

        VStack(spacing: 0) {
            if isLargeFile {
                ViewThatFits(in: .horizontal) {
                    largeSourceHeaderBar(
                        detail: detail,
                        visibleLimit: visibleLimit,
                        totalLines: allLines.count,
                        compact: false,
                        palette: palette
                    )
                    largeSourceHeaderBar(
                        detail: detail,
                        visibleLimit: visibleLimit,
                        totalLines: allLines.count,
                        compact: true,
                        palette: palette
                    )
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
            } else if isSplittingSourceLines && allLines.isEmpty {
                OrbitInspectorStateView(
                    kind: .loading,
                    title: OrbitL10n.tr("Preparing source lines…"),
                    palette: palette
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
                            .padding(.vertical, 2)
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
                                .lineLimit(1)
                            Spacer()
                            Button {
                                commentStartLine = nil
                                commentEndLine = nil
                                inlineCommentDraft = ""
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                        }
                        HStack(spacing: 6) {
                            TextField(OrbitL10n.tr("Add feedback about these lines…"), text: $inlineCommentDraft)
                                .font(.system(size: 13))
                                .orbitQuietFieldChrome(palette: palette, height: 26, cornerRadius: 6)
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

    @ViewBuilder
    private func largeSourceHeaderBar(
        detail: FfiArtifactDetail,
        visibleLimit: Int,
        totalLines: Int,
        compact: Bool,
        palette: OrbitPalette
    ) -> some View {
        let sizeStr = orbitFormatInspectorByteSize(UInt64(detail.content.utf8.count))
        let labelText = showFullRawLargeSource
            ? OrbitL10n.fmt("Full raw text (%@ · %d lines)", sizeStr, totalLines)
            : (compact
                ? OrbitL10n.fmt("L1–%d/%d (%@)", visibleLimit, totalLines, sizeStr)
                : OrbitL10n.fmt("Showing lines 1–%d of %d (%@) — click lines to comment", visibleLimit, totalLines, sizeStr))

        HStack(spacing: 6) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
            Text(labelText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if !showFullRawLargeSource && visibleLimit < totalLines {
                Button(compact ? "+500" : OrbitL10n.tr("Load +500 lines")) {
                    largeSourceLineLimit = min(totalLines, largeSourceLineLimit + 500)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize()
            }
            Button(
                showFullRawLargeSource
                    ? (compact ? OrbitL10n.tr("Lines") : OrbitL10n.tr("Line Comments"))
                    : (compact ? OrbitL10n.tr("Raw") : OrbitL10n.tr("Raw Full Text"))
            ) {
                showFullRawLargeSource.toggle()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .fixedSize()
        }
    }

    // MARK: - History Mode with Responsive Inline Revision Diff Comparison (320pt Safe)

    @ViewBuilder
    func artifactHistoryBody(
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
                        historyRevisionRow(
                            detail: detail,
                            rev: rev,
                            previousRev: previousRev,
                            resolvedLatest: resolvedLatest,
                            isActive: isActive,
                            scope: scope,
                            palette: palette
                        )
                    }
                }
            }
            .padding(12)
        }
        .background(palette.canvas)
    }

    @ViewBuilder
    private func historyRevisionRow(
        detail: FfiArtifactDetail,
        rev: FfiArtifactRevisionMeta,
        previousRev: FfiArtifactRevisionMeta?,
        resolvedLatest: UInt32,
        isActive: Bool,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        let primaryInfo = Button {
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
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        let fullDiffAction: AnyView? = {
            if rev.version != resolvedLatest {
                return AnyView(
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
                    .fixedSize()
                )
            } else if let prev = previousRev {
                return AnyView(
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
                    .fixedSize()
                )
            }
            return nil
        }()

        let compactDiffAction: AnyView? = {
            if rev.version != resolvedLatest {
                return AnyView(
                    Button(OrbitL10n.tr("Diff")) {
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
                    .fixedSize()
                    .help(OrbitL10n.tr("Compare with Latest"))
                )
            } else if let prev = previousRev {
                return AnyView(
                    Button("v\(prev.version)↔") {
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
                    .fixedSize()
                    .help(OrbitL10n.fmt("Diff vs v%u", prev.version))
                )
            }
            return nil
        }()

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                primaryInfo
                if let fullDiffAction { fullDiffAction }
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                }
            }

            HStack(spacing: 6) {
                primaryInfo
                if let compactDiffAction { compactDiffAction }
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                }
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
                            .font(.system(size: 11, weight: .bold))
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
                                        .font(.system(size: preferences.density.codeFontSize, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .textSelection(.enabled)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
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

    func deleteArtifact(artifactId: String, scope: OrbitInspectorTabScopeContext) async {
        guard let core = store.session?.core, !scope.hostId.isEmpty else { return }
        let hid = scope.hostId
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deleteArtifact(hostId: hid, artifactId: artifactId)
            }
            viewingRevisionDetail = nil
            revisionComparison = nil
            let cachePrefix = "\(hid)::\(artifactId)::"
            let staleKeys = store.workbench.artifactDetailByCacheKey.keys.filter { $0.hasPrefix(cachePrefix) }
            for key in staleKeys {
                store.workbench.artifactDetailByCacheKey.removeValue(forKey: key)
            }
            if scope.matchesActiveStoreHost(store),
               store.activeArtifactDetail?.summary.artifactId == artifactId
            {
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

    func downloadArtifact(_ detail: FfiArtifactDetail) {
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
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.nameFieldStringValue = "\(baseName)-v\(detail.summary.version).\(ext)"
        panel.canCreateDirectories = true
        let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let targetUrl = panel.url else { return }
            do {
                try Data(detail.content.utf8).write(to: targetUrl, options: .atomic)
                store.showToast(OrbitL10n.fmtKey("media.savedTo", defaultValue: "Saved %@", targetUrl.lastPathComponent), style: .success)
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
}

// MARK: - Safe SVG Preview (Off-Main Sanitization & NSImage Decode + Sandboxed WebKit Fallback + 25–400% Zoom)

private struct OrbitDecodedSvgArtifactBox: @unchecked Sendable {
    let sanitized: String
    let image: NSImage?
    let useWebKit: Bool
    let hasSvgTag: Bool
}

struct OrbitSafeSvgArtifactView: View {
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
    @State private var isDecodingSvg: Bool = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if isDecodingSvg && cachedContentKey != contentKey {
                OrbitInspectorStateView(
                    kind: .loading,
                    title: OrbitL10n.tr("Rendering SVG preview…"),
                    palette: palette
                )
            } else if !cachedUseWebKit, let img = cachedNsImage {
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
                        .font(.system(size: 11, weight: .bold))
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
                        .font(.system(size: 11, weight: .bold))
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
        .task(id: contentKey) {
            guard contentKey != cachedContentKey else { return }
            isDecodingSvg = true
            defer { isDecodingSvg = false }
            let rawSvg = svgContent
            let worker = Task.detached(priority: .userInitiated) {
                let sanitized = OrbitSafeSvgRenderingLogic.sanitizeSvgMarkup(rawSvg)
                let hasSvgTag = sanitized.lowercased().contains("<svg")
                let img = hasSvgTag ? sanitized.data(using: .utf8).flatMap { NSImage(data: $0) } : nil
                let useWebKit = OrbitSafeSvgRenderingLogic.requiresWebKitFallback(
                    sanitizedSvg: sanitized,
                    imageSize: img?.size
                )
                return OrbitDecodedSvgArtifactBox(
                    sanitized: sanitized,
                    image: img,
                    useWebKit: useWebKit,
                    hasSvgTag: hasSvgTag
                )
            }
            let decoded = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            cachedContentKey = contentKey
            cachedSanitizedSvg = decoded.sanitized
            cachedNsImage = decoded.image
            cachedUseWebKit = decoded.useWebKit
            cachedHasSvgTag = decoded.hasSvgTag
        }
    }
}
