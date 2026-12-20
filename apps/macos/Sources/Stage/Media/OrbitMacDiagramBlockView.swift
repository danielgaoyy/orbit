import AppKit
import Foundation
import OrbitAppleDesign
import SwiftUI

// MARK: - Cost-Bounded 64MB NSCache Diagram Cache + Memory-Pressure Purge

@MainActor
public final class OrbitMacDiagramCache {
    public static let shared = OrbitMacDiagramCache(capacity: 128, isSharedSingleton: true)

    public struct Key: Hashable, Sendable {
        public let language: String
        public let source: String
        public let isDark: Bool

        public init(language: String, source: String, isDark: Bool) {
            self.language = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.source = source
            self.isDark = isDark
        }
    }

    public struct Entry {
        public let view: FfiRenderDiagramView
        public let image: NSImage?
        public let logicalSize: CGSize

        public init(view: FfiRenderDiagramView, image: NSImage?, logicalSize: CGSize) {
            self.view = view
            self.image = image
            self.logicalSize = logicalSize
        }
    }

    private final class KeyBox: NSObject {
        let key: Key

        init(_ key: Key) {
            self.key = key
        }

        override var hash: Int {
            key.hashValue
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? KeyBox else { return false }
            return key == other.key
        }
    }

    private final class EntryBox: NSObject {
        let key: Key
        let entry: Entry

        init(key: Key, entry: Entry) {
            self.key = key
            self.entry = entry
        }
    }

    private final class EvictionTracker: NSObject, NSCacheDelegate {
        var onEvict: ((Key) -> Void)?

        func cache(_ cache: NSCache<AnyObject, AnyObject>, willEvictObject obj: Any) {
            if let box = obj as? EntryBox {
                onEvict?(box.key)
            }
        }
    }

    public let capacity: Int
    private let cache: NSCache<KeyBox, EntryBox>
    private let evictionTracker = EvictionTracker()
    private var liveKeys: Set<Key> = []

    public convenience init(capacity: Int = 128) {
        self.init(capacity: capacity, isSharedSingleton: false)
    }

    private init(capacity: Int, isSharedSingleton: Bool) {
        let clamped = max(1, capacity)
        self.capacity = clamped
        let c = NSCache<KeyBox, EntryBox>()
        c.countLimit = clamped
        c.totalCostLimit = 64 * 1024 * 1024
        self.cache = c
        evictionTracker.onEvict = { [weak self] key in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    _ = self?.liveKeys.remove(key)
                }
            } else {
                Task { @MainActor [weak self] in
                    _ = self?.liveKeys.remove(key)
                }
            }
        }
        c.delegate = evictionTracker

        if isSharedSingleton {
            OrbitDesignCacheManager.registerPurgeHook("OrbitMacDiagramCache") {
                Task { @MainActor in
                    OrbitMacDiagramCache.shared.clear()
                }
            }
        }
    }

    public var count: Int { liveKeys.count }

    /// Side-effect-free O(1) cache lookup safe inside SwiftUI `body` / computed properties.
    public func peek(_ key: Key) -> Entry? {
        cache.object(forKey: KeyBox(key))?.entry
    }

    public func get(_ key: Key) -> Entry? {
        cache.object(forKey: KeyBox(key))?.entry
    }

    public func set(_ entry: Entry, for key: Key) {
        liveKeys.insert(key)
        cache.setObject(
            EntryBox(key: key, entry: entry),
            forKey: KeyBox(key),
            cost: Self.byteCost(of: entry)
        )
    }

    public func clear() {
        liveKeys.removeAll()
        cache.removeAllObjects()
    }

    private static func byteCost(of entry: Entry) -> Int {
        var cost = (entry.view.svg?.utf8.count ?? 0) + (entry.view.error?.utf8.count ?? 0) + 256
        if let img = entry.image {
            var maxRepBytes = 0
            for rep in img.representations {
                if rep.pixelsWide > 0 && rep.pixelsHigh > 0 {
                    maxRepBytes = max(maxRepBytes, rep.pixelsWide * rep.pixelsHigh * 4)
                }
            }
            if maxRepBytes == 0 {
                let approxW = max(1, Int((img.size.width * 2).rounded()))
                let approxH = max(1, Int((img.size.height * 2).rounded()))
                maxRepBytes = approxW * approxH * 4
            }
            cost += maxRepBytes
        }
        return max(256, cost)
    }
}

// MARK: - Native Diagram Block View (Mermaid / D2 / Graphviz / PlantUML / SVG)

struct OrbitMacDiagramBlockView: View, Equatable {
    private let store: OrbitMacAppStore?
    let language: String
    let source: String
    let palette: OrbitPalette
    let lines: [FfiHighlightedLine]
    let contentHash: String
    let codeFontSize: CGFloat
    let highlightQuery: String
    let isStreaming: Bool
    let onRenderDiagram: ((FfiRenderDiagramRequest) async -> FfiRenderDiagramView?)?

    private struct TaggedRenderedDiagram {
        let language: String
        let source: String
        let isDark: Bool
        let entry: OrbitMacDiagramCache.Entry
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSource: Bool = false
    @State private var taggedRendered: TaggedRenderedDiagram?
    @State private var isRendering: Bool = false
    @State private var errorMessage: String?
    @State private var copiedKind: CopiedKind = .none
    @State private var copyResetTask: Task<Void, Never>?

    private enum CopiedKind {
        case none
        case svg
        case source
    }

    static func == (lhs: OrbitMacDiagramBlockView, rhs: OrbitMacDiagramBlockView) -> Bool {
        lhs.store === rhs.store
            && (lhs.onRenderDiagram == nil) == (rhs.onRenderDiagram == nil)
            && lhs.isStreaming == rhs.isStreaming
            && lhs.language == rhs.language
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.codeFontSize == rhs.codeFontSize
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.contentHash == rhs.contentHash
            && lhs.source == rhs.source
            && (lhs.contentHash.isEmpty ? lhs.lines == rhs.lines : true)
    }

    init(
        store: OrbitMacAppStore,
        language: String,
        source: String,
        palette: OrbitPalette
    ) {
        self.store = store
        self.language = language
        self.source = source
        self.palette = palette
        self.lines = []
        self.contentHash = ""
        self.codeFontSize = 13
        self.highlightQuery = ""
        self.isStreaming = false
        self.onRenderDiagram = nil
    }

    init(
        optionalStore: OrbitMacAppStore?,
        language: String,
        source: String,
        palette: OrbitPalette,
        lines: [FfiHighlightedLine] = [],
        contentHash: String = "",
        codeFontSize: CGFloat = 13,
        highlightQuery: String = "",
        isStreaming: Bool = false,
        onRenderDiagram: ((FfiRenderDiagramRequest) async -> FfiRenderDiagramView?)? = nil
    ) {
        self.store = optionalStore
        self.language = language
        self.source = source
        self.palette = palette
        self.lines = lines
        self.contentHash = contentHash
        self.codeFontSize = codeFontSize
        self.highlightQuery = highlightQuery
        self.isStreaming = isStreaming
        self.onRenderDiagram = onRenderDiagram
    }

    private var diagramLanguage: OrbitMacDiagramLanguage {
        OrbitMacDiagramLanguage.detect(language: language, source: source) ?? .mermaid
    }

    private var cacheKey: OrbitMacDiagramCache.Key {
        OrbitMacDiagramCache.Key(language: diagramLanguage.rawValue, source: source, isDark: palette.isDark)
    }

    /// Strictly rejects cross-theme (`isDark` mismatch) or cross-source settled `@State` bitmaps
    /// so dark-mode diagrams never flash in light mode (or vice versa).
    private var resolvedEntry: OrbitMacDiagramCache.Entry? {
        if let hit = OrbitMacDiagramCache.shared.peek(cacheKey) {
            return hit
        }
        guard let tagged = taggedRendered,
              tagged.isDark == palette.isDark,
              tagged.language == diagramLanguage.rawValue else {
            return nil
        }
        if tagged.source == source {
            return tagged.entry
        }
        if isStreaming && errorMessage == nil {
            return tagged.entry
        }
        return nil
    }

    private var readySVG: String? {
        guard let entry = resolvedEntry, entry.view.error == nil,
              let svg = entry.view.svg, !svg.isEmpty else {
            return nil
        }
        return svg
    }

    private var headerTitle: String {
        let base = diagramLanguage.displayName
        if let label = resolvedEntry?.view.diagramTypeLabel, !label.isEmpty, label != base {
            return "\(base) · \(label)"
        }
        return base
    }

    var body: some View {
        let entry = resolvedEntry
        let hasVisualPreview = !showSource && readySVG != nil && entry?.image != nil

        VStack(alignment: .leading, spacing: 0) {
            diagramHeaderBar(hasSVG: readySVG != nil)

            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.5)

            if hasVisualPreview, let image = entry?.image, let svg = readySVG {
                ScrollView(.horizontal, showsIndicators: true) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(
                            maxWidth: max(260, entry?.logicalSize.width ?? image.size.width),
                            maxHeight: 420
                        )
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .frame(minWidth: 260, alignment: .center)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            openLightbox(svg: svg, previewImage: image, naturalSize: entry?.logicalSize ?? image.size)
                        }
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .frame(maxWidth: .infinity)
                .background(palette.elevated)
                .help(OrbitL10n.tr("Double-click to expand diagram"))
            } else if !showSource && isRendering {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(OrbitL10n.fmt("Rendering %@ diagram…", diagramLanguage.displayName))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, minHeight: 96)
                .background(palette.elevated)
            } else {
                sourceFallbackView(errorText: errorMessage ?? entry?.view.error)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.code)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .task(id: "\(cacheKey.hashValue):\(isStreaming ? 1 : 0)") {
            await loadDiagramIfNeeded()
        }
    }

    @ViewBuilder
    private func diagramHeaderBar(hasSVG: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: diagramLanguage.symbolName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            Text(headerTitle)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)

            if let err = errorMessage ?? resolvedEntry?.view.error, !err.isEmpty {
                Text(OrbitL10n.tr("Source fallback"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.warning.opacity(0.12), in: Capsule())
                    .help(err)
            }

            Spacer(minLength: 6)

            if hasSVG {
                HStack(spacing: 2) {
                    modeToggleButton(title: OrbitL10n.tr("Preview"), active: !showSource) {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            showSource = false
                        }
                    }
                    modeToggleButton(title: OrbitL10n.tr("sidePanel.viewSource", defaultValue: "Source"), active: showSource) {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            showSource = true
                        }
                    }
                }
                .padding(2)
                .background(palette.subtleFill, in: Capsule())
            }

            if let svg = readySVG {
                Button {
                    copyToPasteboard(svg, kind: .svg)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copiedKind == .svg ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                        Text(copiedKind == .svg ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy SVG"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(copiedKind == .svg ? palette.added : palette.fgSecondary)
                    .padding(.horizontal, 5)
                    .frame(height: 20)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Copy SVG markup"))

                Button {
                    saveSVGWithPanel(svg: svg, language: diagramLanguage.rawValue)
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Download SVG…"))

                Button {
                    openLightbox(
                        svg: svg,
                        previewImage: resolvedEntry?.image,
                        naturalSize: resolvedEntry?.logicalSize ?? CGSize(width: 720, height: 420)
                    )
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Expand Lightbox"))
            } else {
                Button {
                    copyToPasteboard(source, kind: .source)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copiedKind == .source ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                        Text(copiedKind == .source ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(copiedKind == .source ? palette.added : palette.fgSecondary)
                    .padding(.horizontal, 5)
                    .frame(height: 20)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.subtleFill)
    }

    private func modeToggleButton(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? palette.fgPrimary : palette.fgMuted)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(active ? palette.elevated : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func sourceFallbackView(errorText: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorText, !errorText.isEmpty, !showSource {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.warning)
                    Text(errorText)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.warning.opacity(0.08))
            }

            ScrollView(.horizontal, showsIndicators: true) {
                Text(buildFormattedSourceAttributedString())
                    .lineSpacing(5.0)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .textSelection(.enabled)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }

    private func buildFormattedSourceAttributedString() -> AttributedString {
        let roundedFontSize = codeFontSize.rounded()
        return OrbitStageMarkdownCache.cachedCode(
            contentHash: contentHash,
            rawCode: source,
            lines: lines,
            lineCount: lines.count,
            codeFontSize: roundedFontSize,
            isDark: palette.isDark,
            highlightQuery: highlightQuery,
            skipCacheWrite: isStreaming
        ) {
            if lines.isEmpty {
                var plain = AttributedString(source)
                plain.font = .system(size: roundedFontSize, design: .monospaced)
                plain.foregroundColor = palette.fgPrimary
                OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &plain)
                return plain
            }
            return OrbitStageMarkdownCache.buildHighlightedCodeAttributedString(
                lines: lines,
                codeFontSize: roundedFontSize,
                isDark: palette.isDark,
                highlightQuery: highlightQuery,
                useStreamingPrefixCache: isStreaming
            )
        }
    }

    private func loadDiagramIfNeeded() async {
        let key = cacheKey
        let currentLang = diagramLanguage.rawValue
        let currentIsDark = palette.isDark

        if let hit = OrbitMacDiagramCache.shared.get(key) {
            if hit.view.error == nil {
                taggedRendered = TaggedRenderedDiagram(
                    language: currentLang,
                    source: source,
                    isDark: currentIsDark,
                    entry: hit
                )
            } else {
                taggedRendered = nil
            }
            errorMessage = hit.view.error
            isRendering = false
            return
        }

        // Purge any cross-theme or stale non-streaming bitmap immediately.
        if let tagged = taggedRendered,
           tagged.isDark != currentIsDark || tagged.language != currentLang || (!isStreaming && tagged.source != source) {
            taggedRendered = nil
        }

        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            taggedRendered = nil
            errorMessage = OrbitL10n.tr("Empty diagram source")
            return
        }

        guard let ffiKind = diagramLanguage.ffiKind else {
            taggedRendered = nil
            errorMessage = OrbitL10n.fmt("%@ diagram preview is unavailable; showing formatted source.", diagramLanguage.displayName)
            return
        }

        if isStreaming {
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
        }

        let hadValidPreview = resolvedEntry?.image != nil
        if !hadValidPreview {
            isRendering = true
        }
        errorMessage = nil
        defer { isRendering = false }

        let theme: FfiDiagramTheme = currentIsDark ? .dark : .light
        let request = FfiRenderDiagramRequest(kind: ffiKind, source: source, theme: theme)

        let view: FfiRenderDiagramView?
        if let customRenderer = onRenderDiagram {
            view = await customRenderer(request)
        } else if let core = (store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore)?.session?.core {
            view = await OrbitCoreExecutor.shared.runCancellable(lane: .utility) {
                core.renderDiagram(req: request)
            }
        } else {
            view = nil
        }

        guard !Task.isCancelled else { return }
        guard let view else {
            taggedRendered = nil
            errorMessage = OrbitL10n.tr("Diagram renderer unavailable; showing source.")
            return
        }

        var snapshotImage: NSImage?
        var logicalSize = CGSize(width: CGFloat(max(240, view.width)), height: CGFloat(max(120, view.height)))

        if view.error == nil, let svg = view.svg, !svg.isEmpty {
            if let snap = await OrbitOffscreenWebKitSnapshotter.shared.snapshotSVG(
                svg,
                maxWidth: 1120,
                maxHeight: 820,
                isDark: currentIsDark,
                scaleBoost: 1.0
            ) {
                snapshotImage = snap.image
                logicalSize = snap.logicalSize
            }
        }

        guard !Task.isCancelled else { return }
        let entry = OrbitMacDiagramCache.Entry(view: view, image: snapshotImage, logicalSize: logicalSize)
        OrbitMacDiagramCache.shared.set(entry, for: key)
        if view.error == nil && snapshotImage != nil {
            taggedRendered = TaggedRenderedDiagram(
                language: currentLang,
                source: source,
                isDark: currentIsDark,
                entry: entry
            )
        } else {
            taggedRendered = nil
        }
        errorMessage = view.error
    }

    private func copyToPasteboard(_ content: String, kind: CopiedKind) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(content, forType: .string)
        copiedKind = kind
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch {
                return
            }
            if !Task.isCancelled {
                copiedKind = .none
            }
        }
    }

    private func saveSVGWithPanel(svg: String, language: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "orbit-\(language)-diagram.svg"
        panel.canCreateDirectories = true
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }
        let targetStore = store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    guard let data = svg.data(using: .utf8) else {
                        targetStore?.showToast(OrbitL10n.tr("Failed to encode SVG as UTF-8"), style: .error)
                        return
                    }
                    try await Task.detached(priority: .utility) {
                        try data.write(to: url, options: .atomic)
                    }.value
                    targetStore?.showToast("\(OrbitL10n.tr("Saved")) \(url.lastPathComponent)")
                } catch {
                    targetStore?.showToast(error.localizedDescription, style: .error)
                }
            }
        }
        if var targetWindow = NSApp?.keyWindow {
            while let attached = targetWindow.attachedSheet {
                targetWindow = attached
            }
            panel.beginSheetModal(for: targetWindow, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private func openLightbox(svg: String, previewImage: NSImage?, naturalSize: CGSize) {
        let targetStore = store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore
        OrbitMacDiagramLightboxWindow.shared.present(
            title: headerTitle,
            language: diagramLanguage.rawValue,
            svg: svg,
            rawSource: source,
            previewImage: previewImage,
            naturalSize: naturalSize,
            palette: palette,
            onToast: { msg, isError in
                targetStore?.showToast(msg, style: isError ? .error : .info)
            }
        )
    }
}
