import SwiftUI
import UIKit

// MARK: - Inline Diagram Block View (Zero WKWebView Inside Cells, Native Image Preview + Lightbox)

struct DiagramBlockView: View, Equatable {
    let kind: FfiDiagramKind
    let language: String
    let rawCode: String
    let lines: [FfiHighlightedLine]
    var isStreaming: Bool = false
    var contentHash: String = ""
    var onExpandLightbox: ((OrbitLightboxContent) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitDiagramRenderer) private var diagramRenderer
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.orbitManualDisclosureHandler) private var manualDisclosureHandler

    @State private var rendered: FfiRenderDiagramView?
    @State private var rasterizedImage: UIImage?
    @State private var rasterizeFailed: Bool = false
    @State private var rasterizeRetryNonce: Int = 0
    @State private var isLoading: Bool = true
    @State private var showCode: Bool = false
    @State private var lightboxContent: OrbitLightboxContent? = nil
    @State private var copied: Bool = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    static func == (lhs: DiagramBlockView, rhs: DiagramBlockView) -> Bool {
        lhs.kind == rhs.kind
            && lhs.language == rhs.language
            && lhs.rawCode == rhs.rawCode
            && lhs.lines == rhs.lines
            && lhs.isStreaming == rhs.isStreaming
            && lhs.contentHash == rhs.contentHash
            && (lhs.onExpandLightbox == nil) == (rhs.onExpandLightbox == nil)
    }

    private var kindTitle: String {
        switch kind {
        case .mermaid: return "Mermaid"
        case .graphviz: return "Graphviz"
        case .svg: return "SVG"
        }
    }

    private var headerTitle: String {
        if let label = rendered?.diagramTypeLabel, !label.isEmpty, label != kindTitle {
            return "\(kindTitle) · \(label)"
        }
        return kindTitle
    }

    private var hasValidSvg: Bool {
        guard let rendered else { return false }
        return rendered.error == nil && rendered.svg != nil
    }

    private static let svgOpeningTag = try? NSRegularExpression(pattern: #"<svg\b[^>]*>"#, options: .caseInsensitive)
    private static let svgDimensions = try? NSRegularExpression(
        pattern: #"\s(viewBox|width|height)\s*=\s*["']([^"']+)["']"#,
        options: .caseInsensitive
    )

    private static func svgSize(_ source: String) -> CGSize? {
        let header = String(source.prefix(4096))
        guard let tag = svgOpeningTag?.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)),
              let attributes = svgDimensions?.matches(in: header, range: tag.range) else { return nil }

        var viewBox: CGSize?
        var width: CGFloat?
        var height: CGFloat?
        for attribute in attributes {
            guard let name = Range(attribute.range(at: 1), in: header),
                  let value = Range(attribute.range(at: 2), in: header) else { continue }
            let field = header[name].lowercased()
            let raw = header[value].trimmingCharacters(in: .whitespacesAndNewlines)
            if field == "viewbox" {
                let parts = raw.split { $0.isWhitespace || $0 == "," }
                if parts.count == 4, let w = Double(parts[2]), let h = Double(parts[3]),
                   w.isFinite, h.isFinite, w > 0, h > 0 {
                    viewBox = CGSize(width: w, height: h)
                }
            } else {
                let number = raw.hasSuffix("px") ? String(raw.dropLast(2)) : raw
                guard let size = Double(number), size.isFinite, size > 0 else { continue }
                if field == "width" { width = CGFloat(size) }
                else { height = CGFloat(size) }
            }
        }
        if let viewBox { return viewBox }
        guard let width, let height else { return nil }
        return CGSize(width: width, height: height)
    }

    private func resolvedPreviewSize(for render: FfiRenderDiagramView?, hashKey: String) -> CGSize? {
        let isRawSvg = kind == .svg
        let source = isRawSvg ? rawCode : render?.svg
        if let source, !source.isEmpty {
            let sizeKey = "\(hashKey)::\(isRawSvg ? "raw" : "out")::\(source.utf8.count)"
            if let cached = OrbitDiagramDiskCache.cachedSvgSize(forKey: sizeKey, compute: { Self.svgSize(source) }) {
                return cached
            }
        }
        guard let render, render.width > 0, render.height > 0 else { return nil }
        return CGSize(width: CGFloat(render.width), height: CGFloat(render.height))
    }

    /// Computes proportional raster snapshot dimensions preserving the diagram's natural aspect ratio
    /// (avoiding empty transparent letterboxing on wide/tall diagrams).
    private static func rasterTargetSize(for sourceSize: CGSize?) -> CGSize {
        let fallback = CGSize(width: 360, height: 220)
        guard let sourceSize,
              sourceSize.width.isFinite, sourceSize.height.isFinite,
              sourceSize.width > 0, sourceSize.height > 0 else {
            return fallback
        }
        let maxW: CGFloat = 680
        let maxH: CGFloat = 420
        let preferredScale: CGFloat = 1.15
        let minLongEdge: CGFloat = 280

        let w = sourceSize.width
        let h = sourceSize.height
        let longEdge = max(w, h)
        let floorScale = longEdge < minLongEdge ? (minLongEdge / longEdge) : preferredScale
        let desiredScale = max(preferredScale, floorScale)
        let boundedScale = min(desiredScale, maxW / w, maxH / h)
        let targetW = max(120, min(maxW, (w * boundedScale).rounded(.up)))
        let targetH = max(72, min(maxH, (h * boundedScale).rounded(.up)))
        return CGSize(width: targetW, height: targetH)
    }

    private func previewSurface<Content: View>(size: CGSize, @ViewBuilder content: () -> Content) -> some View {
        let ratio = max(0.35, min(3.0, size.width / max(size.height, 1)))
        let heightLimit = min(max(size.height * 1.15, 112), 420)
        // Outer card is 12pt radius; 4pt (OrbitSpacing.xs) inset -> 8pt concentric inner radius.
        return RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(palette.subtleFill.opacity(palette.isDark ? 0.55 : 0.45))
            .aspectRatio(ratio, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: heightLimit)
            .overlay { content() }
            .clipped()
            .padding(OrbitSpacing.xs)
    }

    var body: some View {
        // Skip SHA-256 `hashKey` computation while actively streaming raw diagram tokens.
        let hashKey = isStreaming
            ? "streaming::\(kind)::\(palette.isDark ? 1 : 0)"
            : OrbitDiagramDiskCache.hashKey(
                kind: kind,
                isDark: palette.isDark,
                rawCode: rawCode,
                contentHash: contentHash
            )
        let currentPreviewSize = isStreaming ? nil : resolvedPreviewSize(for: rendered, hashKey: hashKey)
        let strokeWidth = 1.0 / max(displayScale, 1.0)
        let borderColor = palette.isDark ? palette.borderDefault : palette.hairline
        let needsLocalLightbox = onExpandLightbox == nil && hasValidSvg

        VStack(alignment: .leading, spacing: 0) {
            OrbitBlockHeaderBar {
                HStack(spacing: 6) {
                    Image(systemName: iconName)
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)

                    Text(headerTitle)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let err = rendered?.error, !err.isEmpty {
                        Text(OrbitL10n.tr("Code view"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.warning)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(palette.warning.opacity(palette.isDark ? 0.16 : 0.12)))
                    }
                }
            } trailing: {
                HStack(spacing: 0) {
                    if hasValidSvg {
                        if dynamicTypeSize.isAccessibilitySize {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                let nextShowCode = !showCode
                                manualDisclosureHandler.notify(expanding: nextShowCode)
                                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                    showCode = nextShowCode
                                }
                            } label: {
                                Text(showCode ? OrbitL10n.tr("Diagram") : OrbitL10n.tr("Code"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 8)
                                    .frame(minHeight: 26)
                                    .background(palette.subtleFill, in: Capsule())
                                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(showCode ? .isSelected : [])
                        } else {
                            HStack(spacing: 2) {
                                modeChip(title: OrbitL10n.tr("Diagram"), active: !showCode) {
                                    OrbitHaptics.trigger(.selection)
                                    manualDisclosureHandler.notify(expanding: false)
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                        showCode = false
                                    }
                                }
                                modeChip(title: OrbitL10n.tr("Code"), active: showCode) {
                                    OrbitHaptics.trigger(.selection)
                                    manualDisclosureHandler.notify(expanding: true)
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                        showCode = true
                                    }
                                }
                            }
                            .padding(.horizontal, 2)
                            .background {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(palette.subtleFill)
                                    .frame(height: 28)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.trailing, 2)
                        }

                        Button {
                            openDiagramLightbox()
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Expand Diagram"))
                    }

                    Button {
                        copySource()
                    } label: {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copied ? palette.direct : palette.fgMuted)
                            .orbitSymbolReplaceTransition()
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? OrbitL10n.tr("Copied Diagram Source") : OrbitL10n.tr("Copy Diagram Source"))
                }
            }

            OrbitHairline()

            if isStreaming {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(OrbitL10n.fmt("Streaming %@ source…", kindTitle))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    rawDiagramSourceBody
                }
                .padding(OrbitSpacing.sm)
            } else if !showCode, let rendered, rendered.error == nil, rendered.svg != nil {
                let size = currentPreviewSize ?? CGSize(width: 320, height: 180)
                if let rasterizedImage {
                    previewSurface(size: size) {
                        Image(uiImage: rasterizedImage)
                            .resizable()
                            .scaledToFit()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openDiagramLightbox() }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(OrbitL10n.fmt("%@ diagram", headerTitle))
                    .accessibilityHint(OrbitL10n.tr("Double tap to expand"))
                    .accessibilityAddTraits(.isButton)
                } else if rasterizeFailed {
                    VStack(spacing: OrbitSpacing.xs) {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.warning)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Preview unavailable"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        HStack(spacing: OrbitSpacing.xs) {
                            Button {
                                OrbitHaptics.trigger(.light)
                                rasterizeFailed = false
                                rasterizeRetryNonce += 1
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(OrbitTypography.iconMicro)
                                        .accessibilityHidden(true)
                                    Text(OrbitL10n.tr("Retry"))
                                        .font(OrbitTypography.meta(.semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 30)
                                .background(palette.elevated, in: Capsule())
                                .overlay(Capsule().strokeBorder(borderColor, lineWidth: strokeWidth))
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                openDiagramLightbox()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(OrbitTypography.iconMicro)
                                        .accessibilityHidden(true)
                                    Text(OrbitL10n.tr("Open"))
                                        .font(OrbitTypography.meta(.semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 30)
                                .background(palette.subtleFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(borderColor, lineWidth: strokeWidth))
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 108)
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, OrbitSpacing.sm)
                    .background(
                        palette.subtleFill.opacity(palette.isDark ? 0.55 : 0.45),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .padding(OrbitSpacing.xs)
                } else {
                    previewSurface(size: size) {
                        renderingStatus(OrbitL10n.fmt("%@ diagram", kindTitle))
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openDiagramLightbox() }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(OrbitL10n.fmt("Rendering %@…", kindTitle))
                    .accessibilityHint(OrbitL10n.tr("Double tap to expand"))
                    .accessibilityAddTraits(.isButton)
                }
            } else if isLoading && !showCode {
                if let size = currentPreviewSize {
                    previewSurface(size: size) {
                        renderingStatus(OrbitL10n.fmt("Rendering %@…", kindTitle))
                    }
                } else {
                    renderingStatus(OrbitL10n.fmt("Rendering %@…", kindTitle))
                        .frame(maxWidth: .infinity, minHeight: 96)
                }
            } else {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    if let err = rendered?.error, !err.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.warning)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(err)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(3)
                        }
                        .padding(.horizontal, OrbitSpacing.sm)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            palette.warning.opacity(palette.isDark ? 0.14 : 0.10),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.warning.opacity(palette.isDark ? 0.28 : 0.22), lineWidth: strokeWidth)
                        )
                    }
                    rawDiagramSourceBody
                }
                .padding(OrbitSpacing.sm)
            }
        }
        .orbitBlockCard(cornerRadius: 12)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .task(id: "\(hashKey)::\(isStreaming)::\(rasterizeRetryNonce)") {
            guard !isStreaming else {
                rendered = nil
                rasterizedImage = nil
                isLoading = false
                rasterizeFailed = false
                return
            }

            rasterizedImage = nil
            rendered = OrbitDiagramDiskCache.shared.cachedRenderInMemory(hashKey: hashKey)
            isLoading = true
            rasterizeFailed = false

            // 1. Instant in-memory hit (zero flicker on virtualized row reuse)
            if let memRender = OrbitDiagramDiskCache.shared.cachedRenderInMemory(hashKey: hashKey),
               let memImage = OrbitDiagramDiskCache.shared.cachedImageInMemory(hashKey: hashKey) {
                rendered = memRender
                rasterizedImage = memImage
                isLoading = false
                rasterizeFailed = false
                return
            }

            // Dwell briefly on RAM-cache miss so diagrams swept past during fast scrollbar scrubbing
            // cancel cleanly before touching disk I/O or the shared offscreen WKWebView rasterizer.
            do {
                try await Task.sleep(nanoseconds: OrbitScrollScrubLogic.rowAsyncMissDebounceNanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }

            // 2. Bounded disk cache hit (<= 48 items LRU, async off-main-thread init)
            let (diskRender, diskImage) = await OrbitDiagramDiskCache.shared.loadCachedRender(
                hashKey: hashKey,
                kind: kind,
                isDark: palette.isDark,
                displayScale: displayScale
            )
            guard !Task.isCancelled else { return }

            var resolvedRender = diskRender
            if resolvedRender == nil {
                isLoading = true
                resolvedRender = await diagramRenderer?(kind, rawCode, palette.isDark)
                guard !Task.isCancelled else { return }
                if let resolvedRender {
                    OrbitDiagramDiskCache.shared.storeRender(resolvedRender, hashKey: hashKey)
                }
            }
            rendered = resolvedRender
            isLoading = false

            if let diskImage {
                rasterizedImage = diskImage
                rasterizeFailed = false
                return
            }

            // 3. Offscreen single-WebView rasterization -> aspect-preserving UIImage cached to disk & RAM
            if let resolvedRender, resolvedRender.error == nil, let svg = resolvedRender.svg, !svg.isEmpty {
                let targetSize = Self.rasterTargetSize(
                    for: resolvedPreviewSize(for: resolvedRender, hashKey: hashKey)
                )
                let snapshot = await OrbitDiagramOffscreenRasterizer.shared.rasterize(
                    hashKey: hashKey,
                    render: resolvedRender,
                    width: targetSize.width,
                    height: targetSize.height,
                    isDark: palette.isDark
                )
                guard !Task.isCancelled else { return }
                if let snapshot {
                    rasterizedImage = snapshot
                    rasterizeFailed = false
                } else {
                    rasterizeFailed = true
                }
            }
        }
        .background {
            if needsLocalLightbox {
                Color.clear
                    .frame(width: 0, height: 0)
                    .fullScreenCover(item: $lightboxContent) { content in
                        OrbitMediaLightboxView(content: content) {
                            lightboxContent = nil
                        }
                        .environment(\.orbitPalette, palette)
                    }
            }
        }
    }

    private func renderingStatus(_ title: String) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            ProgressView().controlSize(.small)
            Text(title)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgMuted)
        }
    }

    private func openDiagramLightbox() {
        guard let svg = rendered?.svg, !svg.isEmpty else { return }
        OrbitHaptics.trigger(.light)
        let content = OrbitLightboxContent.diagram(title: headerTitle, svg: svg, rawCode: rawCode)
        if let onExpandLightbox {
            onExpandLightbox(content)
        } else {
            lightboxContent = content
        }
    }

    private var rawDiagramSourceBody: some View {
        let codeSize = OrbitDynamicType.scaledValue(12, textStyle: .footnote, dynamicTypeSize: dynamicTypeSize, maximum: 20)
        return OrbitHorizontalScrollFadeContainer(showsIndicators: true) {
            Text(rawCode)
                .font(.system(size: codeSize, weight: .regular, design: .monospaced))
                .foregroundStyle(palette.fgSecondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, OrbitSpacing.xs)
        }
    }

    private var iconName: String {
        switch kind {
        case .mermaid: return "point.3.connected.trianglepath.dotted"
        case .graphviz: return "arrow.triangle.branch"
        case .svg: return "photo"
        }
    }

    @ViewBuilder
    private func modeChip(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(OrbitTypography.meta(active ? .semibold : .medium))
                .foregroundStyle(active ? palette.fgPrimary : palette.fgMuted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: 24, maxHeight: 24)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(active ? palette.elevated : Color.clear)
                )
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func copySource() {
        UIPasteboard.general.string = rawCode
        OrbitHaptics.trigger(.light)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
            copyResetTask = nil
        }
    }
}
