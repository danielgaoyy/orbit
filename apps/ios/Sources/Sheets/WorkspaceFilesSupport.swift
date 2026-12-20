import SwiftUI
import UIKit
import WebKit

// MARK: - Reusable Inline Breadcrumb Trail (`~ / Code / orbit`, H-40, I21-10)

struct OrbitBreadcrumbSegment: Identifiable, Equatable {
    let id: String
    let label: String
    /// Relative directory target for interactive segments (`""` = workspace root); `nil` for non-interactive prefix/ellipsis.
    let targetDir: String?
    let isEllipsis: Bool
    let isMutedAncestor: Bool
}

private struct OrbitBreadcrumbViewportWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct OrbitBreadcrumbContentWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct OrbitWorkspaceBreadcrumbTrail: View {
    let segments: [OrbitBreadcrumbSegment]
    let onSelectDir: (String) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var viewportWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0

    private var hasHorizontalOverflow: Bool {
        viewportWidth > 0 && contentWidth > viewportWidth + 2
    }

    private var trailingSegmentId: String? {
        segments.last?.id
    }

    static func buildSegments(workspaceCwd: String, relativeDir: String) -> [OrbitBreadcrumbSegment] {
        let compact = OrbitFormatters.compactPath(workspaceCwd)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let relParts = relativeDir
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)

        var prefixSegments: [OrbitBreadcrumbSegment] = []
        let rootSegment: OrbitBreadcrumbSegment

        if compact.isEmpty || compact == "~" {
            rootSegment = OrbitBreadcrumbSegment(
                id: "root:~",
                label: "~",
                targetDir: "",
                isEllipsis: false,
                isMutedAncestor: false
            )
        } else if compact == "/" {
            rootSegment = OrbitBreadcrumbSegment(
                id: "root:/",
                label: "/",
                targetDir: "",
                isEllipsis: false,
                isMutedAncestor: false
            )
        } else if compact.hasPrefix("~/") {
            let subParts = compact.dropFirst(2)
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            if let last = subParts.last {
                prefixSegments.append(
                    OrbitBreadcrumbSegment(
                        id: "prefix:~",
                        label: "~",
                        targetDir: nil,
                        isEllipsis: false,
                        isMutedAncestor: true
                    )
                )
                var running = "~"
                for part in subParts.dropLast() {
                    running += "/\(part)"
                    prefixSegments.append(
                        OrbitBreadcrumbSegment(
                            id: "prefix:\(running)",
                            label: part,
                            targetDir: nil,
                            isEllipsis: false,
                            isMutedAncestor: true
                        )
                    )
                }
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:\(running)/\(last)",
                    label: last,
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            } else {
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:~",
                    label: "~",
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            }
        } else if compact.hasPrefix("/") {
            let subParts = compact
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            if let last = subParts.last {
                prefixSegments.append(
                    OrbitBreadcrumbSegment(
                        id: "prefix:/",
                        label: "/",
                        targetDir: nil,
                        isEllipsis: false,
                        isMutedAncestor: true
                    )
                )
                var running = ""
                for part in subParts.dropLast() {
                    running += "/\(part)"
                    prefixSegments.append(
                        OrbitBreadcrumbSegment(
                            id: "prefix:\(running)",
                            label: part,
                            targetDir: nil,
                            isEllipsis: false,
                            isMutedAncestor: true
                        )
                    )
                }
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:\(running)/\(last)",
                    label: last,
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            } else {
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:/",
                    label: "/",
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            }
        } else {
            let subParts = compact
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            if let last = subParts.last {
                var running = ""
                for part in subParts.dropLast() {
                    running = running.isEmpty ? part : "\(running)/\(part)"
                    prefixSegments.append(
                        OrbitBreadcrumbSegment(
                            id: "prefix:\(running)",
                            label: part,
                            targetDir: nil,
                            isEllipsis: false,
                            isMutedAncestor: true
                        )
                    )
                }
                let rootKey = running.isEmpty ? last : "\(running)/\(last)"
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:\(rootKey)",
                    label: last,
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            } else {
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:\(compact)",
                    label: compact,
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            }
        }

        var relSegments: [OrbitBreadcrumbSegment] = []
        relSegments.reserveCapacity(relParts.count)
        var relRunning = ""
        for part in relParts {
            relRunning = relRunning.isEmpty ? part : "\(relRunning)/\(part)"
            relSegments.append(
                OrbitBreadcrumbSegment(
                    id: "rel:\(relRunning)",
                    label: part,
                    targetDir: relRunning,
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            )
        }

        if relSegments.isEmpty {
            let base = prefixSegments + [rootSegment]
            if base.count > 4, let first = base.first, let secondLast = base.dropLast().last {
                return [
                    first,
                    OrbitBreadcrumbSegment(
                        id: "ellipsis:prefix",
                        label: "…",
                        targetDir: nil,
                        isEllipsis: true,
                        isMutedAncestor: true
                    ),
                    secondLast,
                    rootSegment
                ]
            }
            return base
        }

        let full = prefixSegments + [rootSegment] + relSegments
        if full.count <= 5 {
            return full
        }

        if relSegments.count <= 2 {
            let collapsedPrefix: [OrbitBreadcrumbSegment]
            if prefixSegments.count > 1, let first = prefixSegments.first {
                collapsedPrefix = [
                    first,
                    OrbitBreadcrumbSegment(
                        id: "ellipsis:prefix",
                        label: "…",
                        targetDir: nil,
                        isEllipsis: true,
                        isMutedAncestor: true
                    )
                ]
            } else {
                collapsedPrefix = prefixSegments
            }
            return collapsedPrefix + [rootSegment] + relSegments
        }

        let tail = Array(relSegments.suffix(2))
        return [
            rootSegment,
            OrbitBreadcrumbSegment(
                id: "ellipsis:rel",
                label: "…",
                targetDir: nil,
                isEllipsis: true,
                isMutedAncestor: true
            )
        ] + tail
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(segments.enumerated()), id: \.element.id) { idx, seg in
                        let isLast = idx == segments.count - 1
                        if idx > 0 && segments[idx - 1].label != "/" {
                            Text("/")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted.opacity(0.55))
                                .accessibilityHidden(true)
                        }

                        if seg.isEllipsis {
                            Text(seg.label)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .id(seg.id)
                                .accessibilityHidden(true)
                        } else if isLast {
                            Text(seg.label)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .id(seg.id)
                        } else if let targetDir = seg.targetDir {
                            Button {
                                onSelectDir(targetDir)
                            } label: {
                                Text(seg.label)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                    .padding(.leading, idx == 0 ? 0 : 2)
                                    .padding(.trailing, 2)
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(seg.id)
                        } else {
                            Text(seg.label)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .id(seg.id)
                        }
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(key: OrbitBreadcrumbContentWidthKey.self, value: geo.size.width)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onAppear {
                if let targetId = trailingSegmentId {
                    proxy.scrollTo(targetId, anchor: .trailing)
                }
            }
            .onChange(of: trailingSegmentId) { _, targetId in
                guard let targetId else { return }
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    proxy.scrollTo(targetId, anchor: .trailing)
                }
            }
        }
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: OrbitBreadcrumbViewportWidthKey.self, value: geo.size.width)
            }
        }
        .onPreferenceChange(OrbitBreadcrumbViewportWidthKey.self) { next in
            if abs(next - viewportWidth) > 0.5 {
                viewportWidth = next
            }
        }
        .onPreferenceChange(OrbitBreadcrumbContentWidthKey.self) { next in
            if abs(next - contentWidth) > 0.5 {
                contentWidth = next
            }
        }
        .transformPreference(OrbitBreadcrumbViewportWidthKey.self) { $0 = 0 }
        .transformPreference(OrbitBreadcrumbContentWidthKey.self) { $0 = 0 }
        .mask {
            if hasHorizontalOverflow {
                HStack(spacing: 0) {
                    LinearGradient(
                        colors: [Color.black.opacity(0.08), Color.black],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 14)
                    Color.black
                    LinearGradient(
                        colors: [Color.black, Color.black.opacity(0.08)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 16)
                }
            } else {
                Color.black
            }
        }
    }
}

// MARK: - Chunk Merge Validator (Strict Parity with HarmonyOS `mergeWorkspaceFileChunk`)

enum OrbitWorkspaceFileChunkMerge {
    struct Outcome {
        let ok: Bool
        let etagMismatch: Bool
        let binaryTail: Bool
        let mergedView: FfiWorkspaceFile
        let nextLoadedRawBytes: UInt64
    }

    static func merge(
        current: FfiWorkspaceFile,
        currentLoadedRawBytes: UInt64,
        chunk: FfiWorkspaceFile,
        expectedHostId: String,
        expectedCwd: String,
        expectedPath: String,
        expectedEtag: String,
        appendContent: Bool
    ) -> Outcome {
        let cleanExpectedEtag = expectedEtag.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanChunkEtag = (chunk.etag ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if chunk.etagMismatch {
            return Outcome(
                ok: false,
                etagMismatch: true,
                binaryTail: false,
                mergedView: lockedView(current, loadedRawBytes: currentLoadedRawBytes),
                nextLoadedRawBytes: currentLoadedRawBytes
            )
        }

        let sameTarget = chunk.hostId == expectedHostId
            && OrbitPathLogic.areCanonicalPathsEqual(chunk.cwd, expectedCwd)
            && OrbitPathLogic.areCanonicalPathsEqual(chunk.path, expectedPath)
        let sameEtag = !cleanExpectedEtag.isEmpty && cleanChunkEtag == cleanExpectedEtag
        let isText = chunk.contentKind == "text"
        let totalSourceBytes = chunk.sizeBytes > 0 ? chunk.sizeBytes : current.sizeBytes
        let strictForwardProgress = chunk.offsetBytes == currentLoadedRawBytes
            && chunk.nextOffsetBytes > currentLoadedRawBytes
            && chunk.nextOffsetBytes <= totalSourceBytes

        guard sameTarget && sameEtag && isText && strictForwardProgress else {
            return Outcome(
                ok: false,
                etagMismatch: !sameEtag && !cleanExpectedEtag.isEmpty && !cleanChunkEtag.isEmpty,
                binaryTail: !isText,
                mergedView: lockedView(current, loadedRawBytes: currentLoadedRawBytes),
                nextLoadedRawBytes: currentLoadedRawBytes
            )
        }

        let nextLoadedRawBytes = chunk.nextOffsetBytes
        let isCompleteText = !chunk.truncated && nextLoadedRawBytes == totalSourceBytes
        let nextContent = appendContent ? (current.content + chunk.content) : current.content
        let merged = FfiWorkspaceFile(
            hostId: current.hostId,
            cwd: current.cwd,
            path: current.path,
            resolvedPath: current.resolvedPath,
            language: current.language,
            contentKind: "text",
            mimeType: current.mimeType,
            content: nextContent,
            sizeBytes: totalSourceBytes,
            truncated: !isCompleteText,
            etag: chunk.etag ?? current.etag,
            mtimeUnixMs: chunk.mtimeUnixMs ?? current.mtimeUnixMs,
            writable: false,
            lineEnding: current.lineEnding,
            highlightedLines: current.highlightedLines,
            markdownBlocks: current.markdownBlocks,
            offsetBytes: 0,
            nextOffsetBytes: nextLoadedRawBytes,
            etagMismatch: false,
            highlightTruncated: current.highlightTruncated
        )
        return Outcome(
            ok: true,
            etagMismatch: false,
            binaryTail: false,
            mergedView: merged,
            nextLoadedRawBytes: nextLoadedRawBytes
        )
    }

    private static func lockedView(_ view: FfiWorkspaceFile, loadedRawBytes: UInt64) -> FfiWorkspaceFile {
        FfiWorkspaceFile(
            hostId: view.hostId,
            cwd: view.cwd,
            path: view.path,
            resolvedPath: view.resolvedPath,
            language: view.language,
            contentKind: view.contentKind,
            mimeType: view.mimeType,
            content: view.content,
            sizeBytes: view.sizeBytes,
            truncated: true,
            etag: view.etag,
            mtimeUnixMs: view.mtimeUnixMs,
            writable: false,
            lineEnding: view.lineEnding,
            highlightedLines: view.highlightedLines,
            markdownBlocks: view.markdownBlocks,
            offsetBytes: 0,
            nextOffsetBytes: loadedRawBytes,
            etagMismatch: view.etagMismatch,
            highlightTruncated: view.highlightTruncated
        )
    }
}

struct OrbitFileSvgPreviewCanvas: UIViewRepresentable {
    let svg: String
    let isDark: Bool
    var foregroundHex: String? = nil
    var backgroundHex: String = "transparent"

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastLoadedHtml: String?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.navigationType == .other,
               navigationAction.request.url == nil || navigationAction.request.url?.absoluteString == "about:blank" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.bouncesZoom = true
        web.scrollView.minimumZoomScale = 0.5
        web.scrollView.maximumZoomScale = 5.0
        loadIfNeeded(web, coordinator: context.coordinator)
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        loadIfNeeded(uiView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.loadHTMLString("", baseURL: nil)
        coordinator.lastLoadedHtml = nil
    }

    private func loadIfNeeded(_ web: WKWebView, coordinator: Coordinator) {
        let fgHex = foregroundHex ?? (isDark ? "#F1F2F7" : "#14161D")
        let colorScheme = isDark ? "dark" : "light"
        let html = """
        <!doctype html>
        <html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:;"><meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">
        <style>:root{color-scheme:\(colorScheme);}html,body{margin:0;padding:12px;background:\(backgroundHex);color:\(fgHex);display:flex;align-items:center;justify-content:center;}svg{max-width:100%;height:auto;}</style>
        </head><body>\(svg)</body></html>
        """
        guard coordinator.lastLoadedHtml != html else { return }
        coordinator.lastLoadedHtml = html
        web.loadHTMLString(html, baseURL: nil)
    }
}

// MARK: - Workspace File Formatting & Path Helpers

extension WorkspaceFilesPanel {
    static func isNoiseDir(_ segment: Substring) -> Bool {
        switch segment {
        case ".sqlx",
             ".git",
             "node_modules",
             "target",
             ".next",
             ".cache",
             "dist",
             "build",
             "__pycache__",
             ".venv",
             ".idea",
             ".hvigor",
             "oh_modules",
             ".gradle",
             ".cargo",
             ".pytest_cache",
             ".mypy_cache":
            return true
        default:
            return false
        }
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        }
        if bytes < 1024 * 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024.0)
        }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    static func isHiddenOrNoisePath(_ relPath: String) -> Bool {
        var idx = relPath.startIndex
        let end = relPath.endIndex
        while idx < end {
            while idx < end && relPath[idx] == "/" {
                idx = relPath.index(after: idx)
            }
            guard idx < end else { break }
            let segEnd = relPath[idx...].firstIndex(of: "/") ?? end
            let seg = relPath[idx..<segEnd]

            if isNoiseDir(seg) || seg == ".DS_Store" {
                return true
            }

            // Check whether another non-empty path segment follows (matching `split(separator: "/")`).
            var nextNonSlash = segEnd
            while nextNonSlash < end && relPath[nextNonSlash] == "/" {
                nextNonSlash = relPath.index(after: nextNonSlash)
            }
            // Hide dot-directories (`.git`, `.sqlx`, `.github`), while keeping root dotfiles (`.gitignore`, `.env`) visible
            if nextNonSlash < end && seg.first == "." {
                return true
            }
            idx = nextNonSlash
        }
        return false
    }

    static func parentDirectoryPath(_ path: String) -> String {
        guard let slashIdx = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slashIdx])
    }

    static func resolvedHexString(for color: Color, isDark: Bool, fallback: String) -> String {
        let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        let uiColor = UIColor(color).resolvedColor(with: traits)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        guard uiColor.getRed(&r, green: &g, blue: &b, alpha: &a) else {
            return fallback
        }
        let ri = Int((min(max(r, 0), 1) * 255).rounded())
        let gi = Int((min(max(g, 0), 1) * 255).rounded())
        let bi = Int((min(max(b, 0), 1) * 255).rounded())
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }
}
